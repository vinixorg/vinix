// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module table

import errno
import fs
import kbudget
import memory
import proc
import usercopy

const bpf_map_create = 0
const bpf_map_lookup = 1
const bpf_map_update = 2
const bpf_map_delete = 3
const bpf_map_next_key = 4
const bpf_prog_load = 5
const bpf_prog_attach = 8
const bpf_prog_detach = 9
const bpf_prog_get_next_id = 11
const bpf_map_get_next_id = 12
const bpf_prog_get_fd_by_id = 13
const bpf_map_get_fd_by_id = 14
const bpf_obj_get_info_by_fd = 15
const bpf_prog_query = 16
const bpf_map_freeze = 22
const bpf_prog_type_cgroup_device = u32(15)
const bpf_attach_cgroup_device = u32(6)
const bpf_f_allow_multi = u32(2)
const bpf_f_replace = u32(4)
const bpf_f_query_effective = u32(1)

struct LinuxBpfProgramLoad {
	program_type u32
	instruction_count u32
	instructions u64
	license u64
	log_level u32
	log_size u32
	log_buffer u64
	kernel_version u32
	program_flags u32
	name [16]u8
	interface_index u32
	expected_attach_type u32
}

struct LinuxBpfProgramAttach {
	target u32
	program u32
	attach_type u32
	flags u32
	replace_program u32
}

struct LinuxBpfProgramQuery {
	target u32
	attach_type u32
	query_flags u32
	attach_flags u32
	ids u64
	count u32
	reserved u32
}

struct LinuxBpfProgramInfo {
	fd u32
	length u32
	info u64
}

// Linux extends bpf_attr by appending fields. Accept older short layouts
// where upper fields are optional, and require any unsupported fields to be zero.
fn copy_bpf_attrs(address u64, size u32, minimum u64, buffer voidptr, known u64) ? {
	if u64(size) < minimum || size > memory.page_size {
		errno.set(if size > memory.page_size { errno.e2big } else { errno.einval })
		return none
	}
	length := if u64(size) < known { u64(size) } else { known }
	if !usercopy.copy_from_user(buffer, address, length) { errno.set(errno.efault); return none }
	mut cursor := known
	mut tail := [64]u8{}
	for cursor < size {
		chunk := if u64(size) - cursor < u64(tail.len) { u64(size) - cursor } else { u64(tail.len) }
		if !usercopy.copy_from_user(unsafe { &tail[0] }, address + cursor, chunk) {
			errno.set(errno.efault)
			return none
		}
		for i in 0 .. int(chunk) {
			if tail[i] != 0 { errno.set(errno.e2big); return none }
		}
		cursor += chunk
	}
}

fn syscall_linux_bpf(_ voidptr, cmd i32, address u64, size u32) (u64, u64) {
	if cmd !in [bpf_map_create, bpf_map_lookup, bpf_map_update, bpf_map_delete, bpf_map_next_key,
		bpf_map_freeze, bpf_prog_load, bpf_prog_attach, bpf_prog_detach, bpf_prog_query,
		bpf_prog_get_next_id, bpf_prog_get_fd_by_id, bpf_map_get_next_id, bpf_map_get_fd_by_id,
		bpf_obj_get_info_by_fd]! {
		return errno.err, errno.enosys
	}
	if !proc.mac_trusted() || !proc.current_has_capability(proc.cap_sys_admin) {
		return errno.err, errno.eperm
	}
	match cmd {
		bpf_map_create {
			mut fields := [5]u32{}
			copy_bpf_attrs(address, size, 16, unsafe { &fields[0] }, sizeof(fields)) or {
				return errno.err, errno.get()
			}
			if fields[0] != 2 { return errno.err, errno.eopnotsupp }
			if fields[1] != 4 { return errno.err, errno.einval }
			fd := fs.create_bpf_array(fields[2], fields[3], fields[4]) or { return errno.err, errno.get() }
			return u64(fd), 0
		}
		bpf_map_lookup, bpf_map_update, bpf_map_delete, bpf_map_next_key, bpf_map_freeze {
			return bpf_map_element(cmd, address, size)
		}
		bpf_prog_load { return load_bpf_program(address, size) }
		bpf_prog_query { return query_bpf_programs(address, size) }
		bpf_prog_attach, bpf_prog_detach { return change_bpf_attachment(cmd, address, size) }
		bpf_prog_get_next_id, bpf_map_get_next_id {
			// start_id and next_id share the lookup layout with open_flags,
			// which must be zero for enumeration.
			mut ids := [3]u32{}
			copy_bpf_attrs(address, size, 0, unsafe { &ids[0] }, sizeof(ids)) or {
				return errno.err, errno.get()
			}
			if ids[0] >= 0x7fffffff || ids[2] != 0 { return errno.err, errno.einval }
			next := if cmd == bpf_map_get_next_id {
				fs.next_bpf_array_id(ids[0])
			} else {
				fs.next_cgroup_device_program_id(ids[0])
			}
			if next == 0 { return errno.err, errno.enoent }
			if !usercopy.copy_to_user(address + sizeof(u32), unsafe { &next }, sizeof(u32)) {
				return errno.err, errno.efault
			}
			return 0, 0
		}
		bpf_map_get_fd_by_id {
			mut ids := [3]u32{}
			copy_bpf_attrs(address, size, sizeof(u32), unsafe { &ids[0] }, sizeof(ids)) or {
				return errno.err, errno.get()
			}
			fd := fs.bpf_array_from_id(ids[0], ids[2]) or { return errno.err, errno.get() }
			return u64(fd), 0
		}
		bpf_prog_get_fd_by_id {
			mut id := u32(0)
			copy_bpf_attrs(address, size, sizeof(u32), unsafe { &id }, sizeof(u32)) or {
				return errno.err, errno.get()
			}
			fd := fs.cgroup_device_program_from_id(id) or { return errno.err, errno.get() }
			return u64(fd), 0
		}
		bpf_obj_get_info_by_fd { return get_bpf_program_info(address, size) }
		else { return errno.err, errno.enosys }
	}
}

struct LinuxBpfMapElement {
	fd u32
	padding u32
	key u64
	value u64
	flags u64
}

fn bpf_map_element(cmd i32, address u64, size u32) (u64, u64) {
	mut attr := LinuxBpfMapElement{}
	minimum := match cmd {
		bpf_map_freeze { 4 }
		bpf_map_delete { 16 }
		else { 24 }
	}
	copy_bpf_attrs(address, size, u64(minimum), unsafe { &attr }, sizeof(LinuxBpfMapElement)) or {
		return errno.err, errno.get()
	}
	if (cmd == bpf_map_freeze && (attr.padding != 0 || attr.key != 0))
		|| (cmd in [bpf_map_freeze, bpf_map_delete]! && attr.value != 0)
		|| (cmd !in [bpf_map_lookup, bpf_map_update]! && attr.flags != 0) {
		return errno.err, errno.einval
	}
	op := match cmd {
		bpf_map_lookup { fs.BpfArrayOp.lookup }
		bpf_map_update { fs.BpfArrayOp.update }
		bpf_map_delete { fs.BpfArrayOp.delete }
		bpf_map_next_key { fs.BpfArrayOp.next_key }
		else { fs.BpfArrayOp.freeze }
	}
	return fs.bpf_array_operation(int(attr.fd), op, attr.key, attr.value, attr.flags)
}

fn load_bpf_program(address u64, size u32) (u64, u64) {
	mut attr := LinuxBpfProgramLoad{}
	copy_bpf_attrs(address, size, 24, unsafe { &attr }, sizeof(LinuxBpfProgramLoad)) or {
		return errno.err, errno.get()
	}
	if attr.program_type != bpf_prog_type_cgroup_device || attr.program_flags != 0
		|| attr.interface_index != 0 || attr.expected_attach_type !in [u32(0), bpf_attach_cgroup_device]!
		|| attr.log_level & ~u32(7) != 0 || attr.name[0] != 0 {
		return errno.err, errno.einval
	}
	if attr.log_level != 0 {
		if attr.log_buffer == 0 || attr.log_size == 0 { return errno.err, errno.einval }
		mut nul := u8(0)
		if !usercopy.copy_to_user(attr.log_buffer, unsafe { &nul }, 1) { return errno.err, errno.efault }
	}
	license := usercopy.copy_cstring_from_user(attr.license, 128) or { return errno.err, errno.get() }
	defer { unsafe { license.free() } }
	fd := fs.load_cgroup_device_program(attr.instructions, attr.instruction_count) or {
		return errno.err, errno.get()
	}
	return u64(fd), 0
}

fn change_bpf_attachment(cmd int, address u64, size u32) (u64, u64) {
	mut attr := LinuxBpfProgramAttach{}
	copy_bpf_attrs(address, size, 12, unsafe { &attr }, sizeof(LinuxBpfProgramAttach)) or {
		return errno.err, errno.get()
	}
	if attr.attach_type != bpf_attach_cgroup_device {
		return errno.err, errno.einval
	}
	if cmd == bpf_prog_detach {
		if attr.flags != 0 || attr.replace_program != 0 { return errno.err, errno.einval }
		fs.detach_cgroup_device_program(int(attr.target), int(attr.program)) or {
			return errno.err, errno.get()
		}
		return 0, 0
	}
	if attr.flags & ~bpf_f_replace != bpf_f_allow_multi
		|| (attr.flags & bpf_f_replace == 0 && attr.replace_program != 0) {
		return errno.err, errno.einval
	}
	if attr.flags & bpf_f_replace != 0 && attr.replace_program > 0x7fffffff {
		return errno.err, errno.ebadf
	}
	replace := if attr.flags & bpf_f_replace != 0 { int(attr.replace_program) } else { -1 }
	fs.attach_cgroup_device_program(int(attr.target), int(attr.program), replace) or {
		return errno.err, errno.get()
	}
	return 0, 0
}

fn query_bpf_programs(address u64, size u32) (u64, u64) {
	mut attr := LinuxBpfProgramQuery{}
	copy_bpf_attrs(address, size, 28, unsafe { &attr }, sizeof(LinuxBpfProgramQuery)) or {
		return errno.err, errno.get()
	}
	if attr.attach_type != bpf_attach_cgroup_device || attr.query_flags & ~bpf_f_query_effective != 0
		|| attr.reserved != 0 {
		return errno.err, errno.einval
	}
	effective := attr.query_flags == bpf_f_query_effective
	limit := if effective { u32(fs.cgroup_device_max_effective) } else { u32(fs.cgroup_device_max_attached) }
	capacity := if attr.ids == 0 { u32(0) } else if attr.count < limit { attr.count } else { limit }
	bytes := u64(capacity) * sizeof(u32)
	charge := if bytes == 0 { kbudget.Charge{} } else {
		proc.reserve_kernel(.scratch, bytes) or { return errno.err, errno.get() }
	}
	defer { kbudget.release(charge) }
	ids := if bytes == 0 { unsafe { nil } } else { memory.malloc_packed_fallible(bytes) }
	if bytes != 0 && ids == unsafe { nil } { return errno.err, errno.enomem }
	defer { if ids != unsafe { nil } { memory.free(ids) } }
	mut count, mut flags := fs.query_cgroup_device_programs(int(attr.target), effective,
		unsafe { &u32(ids) }, capacity) or { return errno.err, errno.get() }
	if !usercopy.copy_to_user(address + 12, unsafe { &flags }, sizeof(u32))
		|| !usercopy.copy_to_user(address + 24, unsafe { &count }, sizeof(u32)) {
		return errno.err, errno.efault
	}
	if attr.ids == 0 || attr.count == 0 { return 0, 0 }
	copied := if count > capacity { capacity } else { count }
	if copied != 0 && !usercopy.copy_to_user(attr.ids, ids, u64(copied) * sizeof(u32)) {
		return errno.err, errno.efault
	}
	if count > capacity { return errno.err, errno.enospc }
	return 0, 0
}

fn get_bpf_program_info(address u64, size u32) (u64, u64) {
	mut attr := LinuxBpfProgramInfo{}
	copy_bpf_attrs(address, size, sizeof(LinuxBpfProgramInfo), unsafe { &attr }, sizeof(LinuxBpfProgramInfo)) or {
		return errno.err, errno.get()
	}
	mut info := [6]u32{}
	available := fs.bpf_object_info(int(attr.fd), mut info) or { return errno.err, errno.get() }
	mut length := if attr.length < available { attr.length } else { available }
	if length != 0 && !usercopy.copy_to_user(attr.info, unsafe { &info[0] }, u64(length)) {
		return errno.err, errno.efault
	}
	if !usercopy.copy_to_user(address + 4, unsafe { &length }, sizeof(u32)) { return errno.err, errno.efault }
	return 0, 0
}
