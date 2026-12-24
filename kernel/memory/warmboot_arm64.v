// SPDX-License-Identifier: GPL-2.0-or-later
@[has_globals]
module memory

import aarch64.cpu
import errno
import katomic
import lib
import limine
import warmboot.image

// The bridge is mapped to the same physical page in both translation
// regimes. It runs with interrupts masked and never uses the old stack.
const warm_bridge_va = u64(0xffffffff40000000)
const warm_table_space = u64(517) * kernel_page_size
const warm_stack_space = u64(0x10000)
const warm_arena_size = u64(32) * 1024 * 1024
// This ID identifies the handoff response layout, including the original
// firmware root and memory map needed by later replacements.
const warm_id = image.RequestId{0x91d2376df61b1af9, 0x85a07b80fa62d0f9}
const warm_smp_id = image.RequestId{0x95a67b819a1b857e, 0xa0b61b723b6a73e0}
const warm_max_regions = 1024
pub const warm_max_cpus = 64
pub const warm_max_file = u64(128) * 1024 * 1024

struct WarmRequest {
mut:
	id       [4]u64 = [u64(0xc7b1dd30df4c8b88), 0x0a82e883a194f07b, 0x91d2376df61b1af9,
		0x85a07b80fa62d0f9]!
	revision u64
	response u64
}

@[_linker_section: '.requests']
@[cinit]
__global (
	volatile warm_request = WarmRequest{}
)

struct WarmRegisters {
	root u64
	low  u64
	mair u64
	tcr  u64
}

struct WarmOrigin {
	registers WarmRegisters
	map       &limine.LimineMemmapResponse = unsafe { nil }
}

__global warm_registers WarmRegisters

struct WarmArena {
mut:
	physical u64
	used bool
}

__global warm_arenas [2]WarmArena

// Called before PID 1 starts. Limine's kernel address response describes a
// contiguous physical image. Hold two arenas so a failed load can leave the
// previous image staged even after ordinary allocations fragment RAM.
pub fn reserve_warm_arenas() {
	for mut arena in warm_arenas {
		arena.physical = u64(pmm_alloc_nozero_fallible(warm_arena_size / page_size))
		if arena.physical == 0 {
			C.kprintf(c'warmboot: could not reserve a replacement arena at boot\n')
		}
	}
	$if warmboot_selftest ? {
		if warm_arenas[0].physical != 0 && warm_arenas[1].physical != 0 {
			C.kprintf(c'WARMBOOT TEST both replacement arenas reserved\n')
		}
	}
}

// The runtime caller serializes allocation and release with the power
// transition lock. The early entry test runs alone on its boot CPU.
fn take_warm_arena(span u64) u64 {
	if span <= warm_arena_size {
		for mut arena in warm_arenas {
			if arena.physical != 0 && !arena.used {
				arena.used = true
				unsafe { C.memset(voidptr(arena.physical + higher_half), 0, span) }
				return arena.physical
			}
		}
	}
	$if warmboot_selftest ? {
		// The runtime test must exercise the reservations. Early entry runs
		// before either reservation has been made.
		if warm_arenas[0].physical != 0 || warm_arenas[1].physical != 0 { return 0 }
	}
	return u64(pmm_alloc_fallible(span / page_size))
}

fn release_warm_arena(physical u64, span u64) {
	for mut arena in warm_arenas {
		if arena.physical == physical {
			arena.used = false
			return
		}
	}
	pmm_free(voidptr(physical), span / page_size)
}

// ELF input needs a contiguous virtual view for validation. Its backing
// pages can be anywhere because Limine never sees this temporary copy.
pub fn warm_file_buffer(length u64) voidptr {
	return vmap_alloc(lib.div_roundup(length, page_size))
}

pub fn release_warm_file_buffer(buffer voidptr) {
	vmap_free(u64(buffer))
}

pub fn capture_warm_registers() {
	if arrived_from_warmboot() {
		origin := unsafe { &WarmOrigin(warm_request.response) }
		warm_registers = origin.registers
		return
	}
	warm_registers = WarmRegisters{
		root: cpu.read_ttbr1_el1() & kernel_pte_address_mask
		low:  cpu.read_ttbr0_el1()
		mair: cpu.read_mair_el1()
		tcr:  cpu.read_tcr_el1()
	}
}

pub fn arrived_from_warmboot() bool {
	return warm_request.response != 0
}

struct WarmTables {
mut:
	next u64
	end  u64
}

fn (mut tables WarmTables) take() ?u64 {
	if tables.next >= tables.end {
		return none
	}
	page := tables.next
	tables.next += kernel_page_size
	return page
}

fn warm_table(physical u64) &u64 {
	return unsafe { &u64(physical + higher_half) }
}

fn (mut tables WarmTables) get_child(parent u64, index u64) ?u64 {
	ptr := warm_table(parent)
	entry := unsafe { ptr[index] }
	if entry == 0 {
		child := tables.take()?
		unsafe { ptr[index] = child | 3 }
		return child
	}
	if entry & 3 != 3 {
		return none
	}
	return entry & kernel_pte_address_mask
}

fn (mut tables WarmTables) map_page(l1 u64, address u64, physical u64, flags u64) ? {
	l2 := tables.get_child(l1, (address >> 30) & 511)?
	l3 := tables.get_child(l2, (address >> 21) & 511)?
	ptr := warm_table(l3)
	index := (address >> 12) & 511
	if unsafe { ptr[index] } != 0 {
		return none
	}
	unsafe { ptr[index] = physical | flags | arm64_pte_af | arm64_pte_sh_inner | arm64_pte_uxn | 3 }
}

type WarmJump = fn (u64, u64, u64, u64, u64, u64, u64, u64)

fn put_warm_bridge(destination u64) bool {
	mut start := u64(0)
	mut end := u64(0)
	asm volatile aarch64 {
		adr start, f1
		adr end, f2
		b f2
		1:
		msr daifset, #15
		msr pan, #0
		msr tpidr_el1, xzr
		dsb sy
		msr ttbr0_el1, x1
		msr ttbr1_el1, x0
		msr mair_el1, x2
		msr tcr_el1, x3
		isb
		tlbi vmalle1
		dsb ish
		ic iallu
		isb
		// Limine enters on SP_EL0. The new kernel installs its exception
		// stack in the inactive SP_EL1 before enabling interrupts.
		msr spsel, #0
		mov sp, x4
		cbz x6, f3
		// x6 is an original Limine MP record. The replacement BSP
		// releases it through goto_address, just as during a cold boot.
		// Acknowledge after the last access to old code, stack and tables.
		mov w9, #1
		stlr w9, [x7]
		add x8, x6, #24
		sevl
		4:
		wfe
		ldar x7, [x8]
		cbz x7, b4
		mov x0, x6
		br x7
		3:
		br x5
		2:
		; =r (start)
		  =r (end)
		; ; memory
	}
	length := end - start
	if length == 0 || length > kernel_page_size {
		return false
	}
	unsafe { C.memcpy(voidptr(destination), voidptr(start), length) }
	cpu.sync_instruction_cache(destination, length)
	return true
}

pub struct WarmImage {
	physical u64
	span     u64
	bridge   u64
	stack    u64
	root     u64
	entry    u64
	acks     u64
	clock    &limine.LimineBootTimeResponse = unsafe { nil }
}

pub fn prepare_warm_image(raw []u8, cpus int, status &u64) ?WarmImage {
	unsafe { *status = errno.enoexec }
	saved := warm_registers
	if saved.root == 0 || (saved.tcr >> 16) & 0x3f != 16 || (saved.tcr >> 30) & 3 != 2 {
		return none
	}
	memmap := if arrived_from_warmboot() {
		unsafe { (&WarmOrigin(warm_request.response)).map }
	} else {
		memmap_req.response
	}
	if cpus < 1 || cpus > warm_max_cpus || memmap == unsafe { nil }
		|| memmap.entry_count > warm_max_regions {
		return none
	}
	plan := image.arm64(raw)?
	map_count := int(memmap.entry_count)
	scratch_pages := lib.div_roundup(u64(2 * map_count + 2) * sizeof(image.MemoryRegion), page_size)
	scratch := pmm_alloc_fallible(scratch_pages)
	if scratch == unsafe { nil } {
		unsafe { *status = errno.enomem }
		return none
	}
	defer { pmm_free(scratch, scratch_pages) }
	map_buffer := u64(scratch) + higher_half
	mut original := array{data: voidptr(map_buffer), len: map_count, cap: map_count, element_size: int(sizeof(image.MemoryRegion))}
	mut next := array{data: voidptr(map_buffer + u64(map_count) * sizeof(image.MemoryRegion)),
		len: map_count + 2, cap: map_count + 2, element_size: int(sizeof(image.MemoryRegion))}
	mut original_regions := unsafe { *&[]image.MemoryRegion(&original) }
	mut next_regions := unsafe { *&[]image.MemoryRegion(&next) }
	for i in 0 .. map_count {
		entry := unsafe { memmap.entries[i] }
		original_regions[i] = image.MemoryRegion{entry.base, entry.length, entry.@type}
	}
	// One 16 KiB metadata page, followed by the packed memory records and
	// pointers. Each record occupies 24 bytes and each pointer 8 bytes.
	meta_size := lib.align_up(page_size + u64(next.len) * 32, page_size)
	span := lib.align_up(plan.image_size + warm_table_space + kernel_page_size +
		warm_stack_space * u64(cpus) + meta_size, page_size)
	physical := take_warm_arena(span)
	if physical == 0 {
		unsafe { *status = errno.enomem }
		return none
	}
	mut keep := false
	defer {
		if !keep { release_warm_arena(physical, span) }
	}
	virt := physical + higher_half
	count := image.reserve_arm64_arena(original_regions, physical, span, mut next_regions)?
	mut staged := unsafe { (&u8(virt)).vbytes(int(plan.image_size)) }
	image.stage_arm64(raw, mut staged)?

	bridge := physical + plan.image_size
	stack := bridge + kernel_page_size
	metadata := stack + warm_stack_space * u64(cpus)
	meta := metadata + higher_half
	address := unsafe { &limine.LimineKernelAddressResponse(meta) }
	map_response := unsafe { &limine.LimineMemmapResponse(meta + 32) }
	origin := unsafe { &WarmOrigin(meta + 64) }
	clock := unsafe { &limine.LimineBootTimeResponse(meta + 128) }
	regions := unsafe { &limine.LimineMemmapEntry(meta + page_size) }
	list := unsafe { &&limine.LimineMemmapEntry(meta + page_size + u64(next.len) * 24) }
	unsafe {
		*address = limine.LimineKernelAddressResponse{
			physical_base: physical
			virtual_base:  image.arm64_base
		}
		*map_response = limine.LimineMemmapResponse{
			entry_count: u64(count)
			entries:     list
		}
		*origin = WarmOrigin{registers: saved, map: memmap}
		for i in 0 .. count {
			region := next_regions[i]
			regions[i] = limine.LimineMemmapEntry{region.base, region.length, region.kind}
			list[i] = &regions[i]
		}
	}
	mut records := unsafe {
		(&u8(virt + plan.requests_start)).vbytes(int(plan.requests_end -
			plan.requests_start))
	}
	responses := [
		image.Response{image.RequestId{0x71ba76863cc55f63, 0xb2644a48c516a487}, u64(address)},
		image.Response{image.RequestId{0x67cf3d9d378a806f, 0xe304acdfc50c3c62}, u64(map_response)},
		image.Response{image.RequestId{0x502746e184c088aa, 0xfbc5ec83e6327893}, u64(clock)},
		image.Response{warm_id, u64(origin)},
	]!
	overrides := array{
		data: unsafe { voidptr(&responses[0]) }
		len: responses.len
		cap: responses.len
		element_size: int(sizeof(image.Response))
	}
	current := limine.request_records()
	if image.has_request(current, warm_smp_id) != image.has_request(records, warm_smp_id)
		|| !image.bind_requests(current, mut records, unsafe { *&[]image.Response(&overrides) }) {
		return none
	}

	mut tables := WarmTables{
		next: metadata + meta_size
		end:  physical + span
	}
	root := tables.take()?
	l1 := tables.take()?
	old_root := warm_table(saved.root)
	old_l1 := unsafe { old_root[511] }
	if old_l1 & 3 != 3 {
		return none
	}
	root_ptr := warm_table(root)
	l1_ptr := warm_table(l1)
	unsafe {
		C.memcpy(root_ptr, old_root, kernel_page_size)
		C.memcpy(l1_ptr, warm_table(old_l1 & kernel_pte_address_mask), kernel_page_size)
		root_ptr[511] = l1 | 3
		l1_ptr[509] = 0
		l1_ptr[510] = 0
	}
	mut attr_index := u64(0)
	for attr_index < 8 && (saved.mair >> (attr_index * 8)) & 0xff != 0xff {
		attr_index++
	}
	if attr_index == 8 {
		return none
	}
	normal := attr_index << 2
	for i, segment in plan.segments {
		flags := normal | if i == 0 {
			arm64_pte_ap_ro
		} else if i == 1 {
			arm64_pte_ap_ro | arm64_pte_pxn
		} else {
			arm64_pte_pxn
		}
		for offset := u64(0); offset < segment.memory_size; offset += kernel_page_size {
			index := segment.image_offset + offset
			tables.map_page(l1, image.arm64_base + index, physical + index, flags)?
		}
	}
	tables.map_page(l1, warm_bridge_va, bridge, normal | arm64_pte_ap_ro)?
	if !put_warm_bridge(bridge + higher_half) {
		return none
	}
	cpu.sync_instruction_cache(virt, plan.segments[0].file_size)
	keep = true
	return WarmImage{physical, span, bridge, stack, root, plan.entry, meta + 256, clock}
}

pub fn (prepared WarmImage) release() {
	release_warm_arena(prepared.physical, prepared.span)
}

pub fn (prepared WarmImage) map_bridge() bool {
	kernel_pagemap.map_page(warm_bridge_va, prepared.bridge, pte_present) or { return false }
	return true
}

pub fn (prepared WarmImage) set_boot_time(seconds i64) {
	mut clock := unsafe { prepared.clock }
	clock.boot_time = seconds
}

pub fn unmap_warm_bridge() {
	kernel_pagemap.l.acquire()
	defer { kernel_pagemap.l.release() }
	mut pte := kernel_pagemap.kernel_virt2pte(warm_bridge_va, false) or { return }
	install_arm64_pte(mut pte, warm_bridge_va, 0, true)
}

pub fn (prepared WarmImage) enter(cpu_number u64, ap &limine.LimineSMPInfo) {
	saved := warm_registers
	instructions := unsafe { WarmJump(voidptr(warm_bridge_va)) }
	stack_top := prepared.stack + (cpu_number + 1) * warm_stack_space + higher_half
	ack := prepared.acks + cpu_number * sizeof(u32)
	instructions(prepared.root, saved.low, saved.mair, saved.tcr, stack_top, prepared.entry, u64(ap), ack)
	panic('ARM64 warmboot bridge returned')
}

pub fn (prepared WarmImage) ap_entered(cpu_number u64) bool {
	ack := unsafe { &u32(prepared.acks + cpu_number * sizeof(u32)) }
	return katomic.load(ack) != 0
}

pub fn warmboot_entry_selftest(epoch i64) ? {
	file := unsafe { limine.kernel_file() }
	if file == unsafe { nil } || file.address == unsafe { nil } || file.size > warm_max_file {
		return none
	}
	raw := unsafe { (&u8(file.address)).vbytes(int(file.size)) }
	status := u64(0)
	prepared := prepare_warm_image(raw, 1, unsafe { &status })?
	defer { prepared.release() }
	prepared.set_boot_time(epoch)
	if !prepared.map_bridge() { return none }
	prepared.enter(0, unsafe { nil })
}
