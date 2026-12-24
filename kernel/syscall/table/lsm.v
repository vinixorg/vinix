// SPDX-License-Identifier: GPL-2.0-or-later
module table

import errno
import memory
import proc
import usercopy

// Use the private Vinix MAC selector as the module ID. A context contains
// the four Linux lsm_ctx header words followed by one native u64 domain.
const lsm_vinix = u64(proc.mac_prctl)
const lsm_current = u32(100)
const lsm_exec = u32(101)
const lsm_single = u32(1)
const lsm_header_size = 32
const lsm_record_size = 40

fn syscall_lsm_list_modules(_ voidptr, ids u64, size u64, flags u32) (u64, u64) {
	if flags != 0 { return errno.err, errno.einval }
	mut available := u32(0)
	required := u32(sizeof(u64))
	if !usercopy.copy_from_user(unsafe { &available }, size, sizeof(u32))
		|| !usercopy.copy_to_user(size, unsafe { &required }, sizeof(u32)) {
		return errno.err, errno.efault
	}
	if available < required { return errno.err, errno.e2big }
	id := lsm_vinix
	if !usercopy.copy_to_user(ids, unsafe { &id }, sizeof(u64)) {
		return errno.err, errno.efault
	}
	return 1, 0
}

fn syscall_lsm_get_self_attr(_ voidptr, attr u32, ctx u64, size u64, flags u32) (u64, u64) {
	if attr == 0 || size == 0 { return errno.err, errno.einval }
	mut available := u32(0)
	if !usercopy.copy_from_user(unsafe { &available }, size, sizeof(u32)) {
		return errno.err, errno.efault
	}
	mut selected := true
	if flags != 0 {
		if flags != lsm_single || ctx == 0 { return errno.err, errno.einval }
		mut header := [4]u64{}
		if !usercopy.copy_from_user(unsafe { &header[0] }, ctx, lsm_header_size) {
			return errno.err, errno.efault
		}
		if header[0] == 0 { return errno.err, errno.einval }
		selected = header[0] == lsm_vinix
	}
	supported := selected && (attr == lsm_current || attr == lsm_exec)
	required := if supported { u32(lsm_record_size) } else { u32(0) }
	if supported && ctx != 0 && available >= required {
		process := proc.current_thread().process
		domain := if attr == lsm_current {
			proc.mac_domain_of(process)
		} else {
			process.mac_next_domain
		}
		record := [lsm_vinix, u64(0), u64(lsm_record_size), u64(8), u64(domain)]!
		if !usercopy.copy_to_user(ctx, unsafe { &record[0] }, required) {
			return errno.err, errno.efault
		}
	}
	if !usercopy.copy_to_user(size, unsafe { &required }, sizeof(u32)) {
		return errno.err, errno.efault
	}
	if available < required { return errno.err, errno.e2big }
	return if supported { u64(1) } else { u64(0) }, 0
}

fn syscall_lsm_set_self_attr(_ voidptr, attr u32, ctx u64, size u32, flags u32) (u64, u64) {
	if flags != 0 || size < lsm_header_size { return errno.err, errno.einval }
	if size > memory.page_size { return errno.err, errno.e2big }
	// Snapshot the header and payload once. Probe any remaining bytes before
	// changing process state, without reserving a page on the kernel stack.
	mut record := [5]u64{}
	first := if size < lsm_record_size { size } else { u32(lsm_record_size) }
	if !usercopy.user_range(ctx, size) || !usercopy.copy_from_user(unsafe { &record[0] }, ctx, first) {
		return errno.err, errno.efault
	}
	mut tail := [64]u8{}
	for offset := first; offset < size; offset += 64 {
		n := if size - offset < 64 { size - offset } else { u32(64) }
		if !usercopy.copy_from_user(unsafe { &tail[0] }, ctx + offset, n) {
			return errno.err, errno.efault
		}
	}
	if record[2] > size || record[2] < lsm_header_size || record[3] > record[2] - lsm_header_size {
		return errno.err, errno.einval
	}
	if record[0] != lsm_vinix || attr != lsm_exec { return errno.err, errno.eopnotsupp }
	if record[1] != 0 || record[3] != sizeof(u64) { return errno.err, errno.einval }
	// The native operation checks privilege, sealed policy, domain bounds
	// and single-threaded execution. Never change the active domain in place.
	return proc.mac_control(3, record[4], 0, 0)
}
