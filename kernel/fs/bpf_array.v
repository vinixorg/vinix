// SPDX-License-Identifier: GPL-2.0-or-later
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

// Values follow the header in the same charged allocation. No element
// pointers escape the descriptor reference held by bpf_array_operation.
@[heap]
struct BpfArray {
pub mut:
	stat stat.Stat
	refcount int
	l klock.Lock
	event eventstruct.Event
	status int
	can_mmap bool
mut:
	id u32
	width u32
	entries u32
	frozen bool
	charge kbudget.Charge
	box &resource.Resource = unsafe { nil }
	next &BpfArray = unsafe { nil }
}

__global (
	bpf_array_next_id = u32(1)
	bpf_arrays &BpfArray
	bpf_arrays_lock klock.Lock
)

fn (mut a BpfArray) read(_ voidptr, _ voidptr, _ u64, _ u64) ?i64 {
	errno.set(errno.einval)
	return none
}

fn (mut a BpfArray) write(_ voidptr, _ voidptr, _ u64, _ u64) ?i64 {
	errno.set(errno.einval)
	return none
}

fn (mut a BpfArray) ioctl(_ voidptr, _ u64, _ voidptr) ?int {
	errno.set(errno.enotty)
	return none
}

fn (mut a BpfArray) mmap(_ voidptr, _ u64, _ int) voidptr { return unsafe { nil } }
fn (mut a BpfArray) link(_ voidptr) ? {}
fn (mut a BpfArray) unlink(_ voidptr) ? {}
fn (mut a BpfArray) grow(_ voidptr, _ u64) ? {}

fn (mut a BpfArray) unref(_ voidptr) ? {
	if katomic.dec(mut &a.refcount) { return }
	bpf_arrays_lock.acquire()
	mut slot := unsafe { &bpf_arrays }
	for unsafe { *slot } != unsafe { nil } {
		mut current := unsafe { *slot }
		if voidptr(current) == voidptr(a) {
			unsafe { *slot = a.next }
			break
		}
		slot = unsafe { &current.next }
	}
	bpf_arrays_lock.release()
	kbudget.release(a.charge)
	memory.free(a.box)
	memory.free(a)
}

// Assign IDs under the insertion lock so the list stays in descending order.
fn register_bpf_array(mut a BpfArray) bool {
	bpf_arrays_lock.acquire()
	defer { bpf_arrays_lock.release() }
	if bpf_array_next_id >= 0x7fffffff { return false }
	a.id = bpf_array_next_id
	bpf_array_next_id++
	a.next = bpf_arrays
	bpf_arrays = unsafe { &a }
	return true
}

pub fn next_bpf_array_id(start u32) u32 {
	bpf_arrays_lock.acquire()
	defer { bpf_arrays_lock.release() }
	mut result := u32(0)
	mut current := bpf_arrays
	for current != unsafe { nil } && current.id > start {
		if katomic.load(&current.refcount) != 0 { result = current.id }
		current = current.next
	}
	return result
}

// The last unref may already be waiting to unlink the map. Never revive
// a zero count. Descriptor creation consumes the pin after we drop the lock.
fn pin_bpf_array(id u32) ?&BpfArray {
	bpf_arrays_lock.acquire()
	defer { bpf_arrays_lock.release() }
	mut current := bpf_arrays
	for current != unsafe { nil } && current.id > id { current = current.next }
	if current != unsafe { nil } && current.id == id {
		for {
			refs := katomic.load(&current.refcount)
			if refs == 0 { break }
			if katomic.cas(mut &current.refcount, refs, refs + 1) { return current }
		}
	}
	errno.set(errno.enoent)
	return none
}

// BPF_F_RDONLY and BPF_F_WRONLY apply only to the new file description.
fn bpf_array_access(flags u32) ?int {
	return match flags {
		0 { resource.o_rdwr }
		8 { resource.o_rdonly }
		16 { resource.o_wronly }
		else { errno.set(errno.einval); return none }
	}
}

pub fn bpf_array_from_id(id u32, flags u32) ?int {
	access := bpf_array_access(flags)?
	a := pin_bpf_array(id)?
	return create_bpf_descriptor(a.box, access)
}

pub fn create_bpf_array(width u32, entries u32, flags u32) ?int {
	access := bpf_array_access(flags)?
	if width == 0 || entries == 0 { errno.set(errno.einval); return none }
	bytes := u64(width) * entries
	if width > 4096 || bytes > 16 * 1024 * 1024 {
		errno.set(errno.e2big)
		return none
	}
	size := sizeof(BpfArray) + bytes
	charge := proc.reserve_kernel(.file, memory.packed_allocation_charge(size)
		+ memory.packed_allocation_charge(sizeof(resource.Resource)))?
	data := memory.malloc_packed_fallible(size)
	if data == unsafe { nil } {
		kbudget.release(charge)
		errno.set(errno.enomem)
		return none
	}
	box := memory.malloc_packed_fallible(sizeof(resource.Resource))
	if box == unsafe { nil } {
		memory.free(data)
		kbudget.release(charge)
		errno.set(errno.enomem)
		return none
	}
	mut a := unsafe { &BpfArray(data) }
	unsafe {
		*a = BpfArray{refcount: 1, width: width, entries: entries, charge: charge}
		C.memset(voidptr(u64(data) + sizeof(BpfArray)), 0, bytes)
		*(&voidptr(&a.box)) = box
		*a.box = resource.Resource(a)
	}
	if !register_bpf_array(mut a) {
		memory.free(box)
		memory.free(data)
		kbudget.release(charge)
		errno.set(errno.enospc)
		return none
	}
	return create_bpf_descriptor(a.box, access)
}

pub enum BpfArrayOp {
	lookup
	update
	delete
	next_key
	freeze
}

pub fn bpf_array_operation(fdnum int, op BpfArrayOp, key u64, value u64, flags u64) (u64, u64) {
	mut fd := file.fd_from_fdnum(unsafe { nil }, fdnum) or { return errno.err, errno.get() }
	defer { fd.unref() }
	mut object := fd.handle.resource
	if mut object is BpfArray {
		access := fd.handle.flags & resource.o_accmode
		if op == .lookup || op == .next_key {
			if access == resource.o_wronly { return errno.err, errno.eperm }
		} else if access == resource.o_rdonly {
			return errno.err, errno.eperm
		}
		return object.operate(op, key, value, flags)
	}
	return errno.err, errno.einval
}

fn (mut a BpfArray) operate(op BpfArrayOp, key u64, value u64, flags u64) (u64, u64) {
	if op == .freeze || op == .update || op == .delete {
		a.l.acquire()
		already_frozen := a.frozen
		if op == .freeze { a.frozen = true }
		a.l.release()
		if already_frozen { return errno.err, errno.eperm }
		if op == .freeze { return 0, 0 }
	}
	mut index := u32(0)
	if (key != 0 || op != .next_key) && !usercopy.copy_from_user(unsafe { &index }, key, sizeof(u32)) {
		return errno.err, errno.efault
	}
	if op == .next_key {
		next := if key == 0 || index >= a.entries { u32(0) } else { index + 1 }
		if next == a.entries { return errno.err, errno.enoent }
		if !usercopy.copy_to_user(value, unsafe { &next }, sizeof(u32)) { return errno.err, errno.efault }
		return 0, 0
	}
	if op == .delete { return errno.err, errno.einval }
	if op == .update {
		if flags > 2 { return errno.err, errno.einval }
		if index >= a.entries { return errno.err, errno.e2big }
		if flags == 1 { return errno.err, errno.eexist }
	} else {
		if flags != 0 { return errno.err, errno.einval }
		if index >= a.entries { return errno.err, errno.enoent }
	}
	// Stage a whole value outside the lock so a user fault cannot leave a
	// partially written element or sleep while holding the map lock.
	charge := proc.reserve_kernel(.scratch, memory.packed_allocation_charge(a.width)) or {
		return errno.err, errno.get()
	}
	defer { kbudget.release(charge) }
	buf := memory.malloc_packed_fallible(a.width)
	if buf == unsafe { nil } { return errno.err, errno.enomem }
	defer { memory.free(buf) }
	slot := unsafe { voidptr(u64(a) + sizeof(BpfArray) + u64(index) * a.width) }
	if op == .update {
		if !usercopy.copy_from_user(buf, value, a.width) { return errno.err, errno.efault }
		a.l.acquire()
		defer { a.l.release() }
		if a.frozen { return errno.err, errno.eperm }
		unsafe { C.memcpy(slot, buf, a.width) }
	} else {
		a.l.acquire()
		unsafe { C.memcpy(buf, slot, a.width) }
		a.l.release()
		if !usercopy.copy_to_user(value, buf, a.width) { return errno.err, errno.efault }
	}
	return 0, 0
}
