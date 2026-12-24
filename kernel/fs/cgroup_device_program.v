// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
@[has_globals]
module fs

import errno
import event.eventstruct
import file
import katomic
import kbudget
import klock
import memory
import proc
import resource
import stat
import usercopy

pub const cgroup_device_max_instructions = 1024

const bpf_device_load_word = u8(0x61)
const bpf_device_and32 = u8(0x54)
const bpf_device_rsh32 = u8(0x74)
const bpf_device_mov32 = u8(0xb4)
const bpf_device_mov32_reg = u8(0xbc)
const bpf_device_mov64 = u8(0xb7)
const bpf_device_jeq = u8(0x15)
const bpf_device_jne = u8(0x55)
const bpf_device_jne_reg = u8(0x5d)
const bpf_device_exit = u8(0x95)

struct CGroupDeviceInsn {
	code u8
	registers u8
	offset i16
	immediate i32
}

const device_context_register = u16(1) << 11
const device_reachable = u16(1) << 15

fn merge_device_path(mut states [cgroup_device_max_instructions]u16, index int, state u16) {
	states[index] = if states[index] == 0 { state } else { states[index] & state }
}

// Recognize the forward-only register subset used by OCI runtimes. There
// are no helpers, memory stores, arbitrary memory reads, maps or back edges.
fn valid_device_program(program &CGroupDeviceInsn, length int) bool {
	mut states := [cgroup_device_max_instructions]u16{}
	states[0] = device_reachable | device_context_register
	for i in 0 .. length {
		mut state := states[i]
		if state == 0 { return false }
		insn := unsafe { program[i] }
		dst := insn.registers & 15
		src := insn.registers >> 4
		if dst > 9 || src > 9 { return false }
		read_dst := state & (u16(1) << dst) != 0
		read_src := state & (u16(1) << src) != 0
		match insn.code {
			bpf_device_load_word {
				if src != 1 || state & device_context_register == 0 || insn.immediate != 0
					|| insn.offset !in [i16(0), 4, 8]! { return false }
			}
			bpf_device_mov32, bpf_device_mov64 {
				if src != 0 || insn.offset != 0 { return false }
			}
			bpf_device_mov32_reg {
				if !read_src || insn.offset != 0 || insn.immediate != 0 { return false }
			}
			bpf_device_and32, bpf_device_rsh32 {
				if !read_dst || src != 0 || insn.offset != 0 { return false }
				if insn.code == bpf_device_rsh32 && (insn.immediate < 0 || insn.immediate > 31) {
					return false
				}
			}
			bpf_device_jeq, bpf_device_jne, bpf_device_jne_reg {
				if !read_dst || insn.offset < 0 { return false }
				if insn.code == bpf_device_jne_reg {
					if !read_src || insn.immediate != 0 { return false }
				} else if src != 0 { return false }
				target := i + 1 + int(insn.offset)
				if target >= length { return false }
				merge_device_path(mut states, target, state)
			}
			bpf_device_exit {
				if insn.registers != 0 || insn.immediate != 0 || insn.offset != 0
					|| state & 1 == 0 { return false }
				continue
			}
			else { return false }
		}
		if i + 1 >= length { return false }
		if insn.code !in [bpf_device_jeq, bpf_device_jne, bpf_device_jne_reg]! {
			state |= u16(1) << dst
			if dst == 1 { state &= ~device_context_register }
		}
		merge_device_path(mut states, i + 1, state)
	}
	return true
}

struct CGroupDeviceContext {
	access_type u32
	major u32
	minor u32
}

fn (program &CGroupDeviceProgram) permits(context CGroupDeviceContext) bool {
	mut registers := [10]u64{}
	mut i := 0
	for i < program.length {
		insn := unsafe { program.instructions[i] }
		dst := insn.registers & 15
		src := insn.registers >> 4
		immediate := u64(i64(insn.immediate))
		match insn.code {
			bpf_device_load_word {
				registers[dst] = match insn.offset {
					0 { u64(context.access_type) }
					4 { u64(context.major) }
					else { u64(context.minor) }
				}
			}
			bpf_device_mov32 { registers[dst] = u64(u32(insn.immediate)) }
			bpf_device_mov32_reg { registers[dst] = u64(u32(registers[src])) }
			bpf_device_mov64 { registers[dst] = immediate }
			bpf_device_and32 { registers[dst] = u64(u32(registers[dst]) & u32(insn.immediate)) }
			bpf_device_rsh32 { registers[dst] = u64(u32(registers[dst]) >> u32(insn.immediate)) }
			bpf_device_jeq { if registers[dst] == immediate { i += int(insn.offset) } }
			bpf_device_jne { if registers[dst] != immediate { i += int(insn.offset) } }
			bpf_device_jne_reg { if registers[dst] != registers[src] { i += int(insn.offset) } }
			bpf_device_exit { return u32(registers[0]) != 0 }
			else { return false }
		}
		i++
	}
	return false
}

@[heap]
struct CGroupDeviceProgram {
pub mut:
	stat stat.Stat
	refcount int
	l klock.Lock
	event eventstruct.Event
	status int
	can_mmap bool
mut:
	id u32
	length int
	instructions &CGroupDeviceInsn = unsafe { nil }
	kernel_charge kbudget.Charge
	box &resource.Resource = unsafe { nil }
	next &CGroupDeviceProgram = unsafe { nil }
}

__global (
	cgroup_device_programs &CGroupDeviceProgram
	cgroup_device_next_id = u32(1)
	cgroup_device_program_lock klock.Lock
)

fn (mut _p CGroupDeviceProgram) read(_handle voidptr, _buf voidptr, _offset u64, _count u64) ?i64 {
	errno.set(errno.einval)
	return none
}

fn (mut _p CGroupDeviceProgram) write(_handle voidptr, _buf voidptr, _offset u64, _count u64) ?i64 {
	errno.set(errno.einval)
	return none
}

fn (mut _p CGroupDeviceProgram) ioctl(_handle voidptr, _request u64, _arg voidptr) ?int {
	errno.set(errno.enotty)
	return none
}

fn (mut _p CGroupDeviceProgram) mmap(_handle voidptr, _page u64, _flags int) voidptr { return unsafe { nil } }
fn (mut _p CGroupDeviceProgram) link(_handle voidptr) ? {}
fn (mut _p CGroupDeviceProgram) unlink(_handle voidptr) ? {}
fn (mut _p CGroupDeviceProgram) grow(_handle voidptr, _size u64) ? {}

fn (mut program CGroupDeviceProgram) unref(_handle voidptr) ? {
	if katomic.dec(mut &program.refcount) { return }
	cgroup_device_program_lock.acquire()
	mut slot := unsafe { &cgroup_device_programs }
	for unsafe { *slot } != unsafe { nil } {
		mut current := unsafe { *slot }
		if voidptr(current) == voidptr(program) {
			unsafe { *slot = current.next }
			break
		}
		slot = unsafe { &current.next }
	}
	cgroup_device_program_lock.release()
	kbudget.release(program.kernel_charge)
	memory.free(program.instructions)
	memory.free(program.box)
	memory.free(program)
}

fn register_device_program(mut program CGroupDeviceProgram) bool {
	cgroup_device_program_lock.acquire()
	defer { cgroup_device_program_lock.release() }
	if cgroup_device_next_id == 0x7fffffff { return false }
	program.id = cgroup_device_next_id
	cgroup_device_next_id++
	program.next = cgroup_device_programs
	cgroup_device_programs = unsafe { &program }
	return true
}

pub fn load_cgroup_device_program(address u64, length u32) ?int {
	if length == 0 || length > cgroup_device_max_instructions {
		errno.set(errno.e2big)
		return none
	}
	bytes := u64(length) * sizeof(CGroupDeviceInsn)
	charge := proc.reserve_kernel(.file, bytes + 1024)?
	instructions := memory.malloc_packed_fallible(bytes)
	if instructions == unsafe { nil } {
		kbudget.release(charge)
		errno.set(errno.enomem)
		return none
	}
	mut transferred := false
	defer {
		if !transferred {
			memory.free(instructions)
			kbudget.release(charge)
		}
	}
	if !usercopy.copy_from_user(instructions, address, bytes) {
		errno.set(errno.efault)
		return none
	}
	if !valid_device_program(unsafe { &CGroupDeviceInsn(instructions) }, int(length)) {
		errno.set(errno.einval)
		return none
	}
	data := memory.malloc_packed_fallible(sizeof(CGroupDeviceProgram))
	if data == unsafe { nil } { errno.set(errno.enomem); return none }
	box := memory.malloc_packed_fallible(sizeof(resource.Resource))
	if box == unsafe { nil } {
		memory.free(data)
		errno.set(errno.enomem)
		return none
	}
	mut program := unsafe { &CGroupDeviceProgram(data) }
	unsafe {
		*program = CGroupDeviceProgram{
			refcount: 1
			length: int(length)
			instructions: &CGroupDeviceInsn(instructions)
			kernel_charge: charge
		}
		*(&voidptr(&program.box)) = box
		*program.box = resource.Resource(program)
	}
	if !register_device_program(mut program) {
		memory.free(box)
		memory.free(data)
		errno.set(errno.enospc)
		return none
	}
	transferred = true
	return create_device_program_descriptor(program)
}

// Consumes the caller's retained reference even if publishing the fd fails.
fn create_device_program_descriptor(program &CGroupDeviceProgram) ?int {
	return create_bpf_descriptor(program.box, 0)
}

fn create_bpf_descriptor(box &resource.Resource, access int) ?int {
	mut fd := file.fd_create_from_opened(resource.OpenedResource{resource: box, owned: true},
		resource.o_cloexec | access)?
	fdnum := file.fdnum_create_from_fd(unsafe { nil }, fd, 0, false) or {
		failure := errno.get()
		fd.unref()
		errno.set(failure)
		return none
	}
	return fdnum
}

// Registration prepends monotonically increasing IDs. The last live entry
// above start is the smallest successor, even when programs have been closed.
pub fn next_cgroup_device_program_id(start u32) u32 {
	cgroup_device_program_lock.acquire()
	defer { cgroup_device_program_lock.release() }
	mut candidate := u32(0)
	mut current := cgroup_device_programs
	for current != unsafe { nil } && current.id > start {
		// The last unref can be waiting for this lock to unlink the entry.
		if katomic.load(&current.refcount) != 0 { candidate = current.id }
		current = current.next
	}
	return candidate
}

pub fn cgroup_device_program_from_id(id u32) ?int {
	cgroup_device_program_lock.acquire()
	mut current := cgroup_device_programs
	for current != unsafe { nil } && current.id != id { current = current.next }
	if current != unsafe { nil } {
		for {
			refs := katomic.load(&current.refcount)
			if refs == 0 {
				current = unsafe { nil }
				break
			}
			if katomic.cas(mut &current.refcount, refs, refs + 1) { break }
		}
	}
	cgroup_device_program_lock.release()
	if current == unsafe { nil } { errno.set(errno.enoent); return none }
	return create_device_program_descriptor(current)
}

fn cgroup_device_program_from_fd(fd &file.FD) ?&CGroupDeviceProgram {
	mut object := fd.handle.resource
	if object != unsafe { nil } {
		if mut object is CGroupDeviceProgram { return unsafe { &CGroupDeviceProgram(object) } }
	}
	errno.set(errno.einval)
	return none
}

// Both Linux info layouts start with type and ID. Only maps have the four
// additional fields here. Resolve the descriptor once, even across close.
pub fn bpf_object_info(fdnum int, mut info [6]u32) ?u32 {
	mut fd := file.fd_from_fdnum(unsafe { nil }, fdnum)?
	defer { fd.unref() }
	mut object := fd.handle.resource
	if mut object is BpfArray {
		info[0] = 2
		info[1] = object.id
		info[2] = 4
		info[3] = object.width
		info[4] = object.entries
		info[5] = 0
		return 24
	}
	program := cgroup_device_program_from_fd(fd)?
	info[0] = 15
	info[1] = program.id
	return 8
}
