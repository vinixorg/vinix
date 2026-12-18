// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov

module proc

import errno
import katomic
import lib

const user_id_map_extents = 5
pub const user_id_map_write_max = 4095
pub const overflow_id = u32(65534)
const unmapped_id = u32(0xffffffff)

struct UserIDExtent {
mut:
	inside  u32
	outside u32
	length  u32
	global  u32
}

struct UserIDMap {
mut:
	count   int
	extents [user_id_map_extents]UserIDExtent
}

@[heap]
struct UserNamespace {
mut:
	base    Namespace
	uid_map UserIDMap
	gid_map UserIDMap
}

fn new_user_namespace(id u64) &Namespace {
	mut user := &UserNamespace{
		base: Namespace{
			kind:     clone_newuser
			id:       id
			refcount: 1
		}
	}
	user.base.data = voidptr(user)
	return &user.base
}

// User namespaces and their embedded maps share the same lifetime.
fn user_id_map(ns &Namespace, group bool) &UserIDMap {
	user := unsafe { &UserNamespace(ns.data) }
	return if group { &user.gid_map } else { &user.uid_map }
}

fn (extent &UserIDExtent) contains(id u32, start u32) bool {
	return id >= start && id - start < extent.length
}

// The ID 'global' as a process in user namespace 'ns' sees it.
pub fn visible_id(ns &Namespace, global u32, group bool) u32 {
	if is_initial_namespace(ns) {
		return global
	}
	mapping := user_id_map(ns, group)
	for i in 0 .. katomic.load(&mapping.count) {
		extent := unsafe { &mapping.extents[i] }
		if extent.contains(global, extent.global) {
			return extent.inside + (global - extent.global)
		}
	}
	return overflow_id
}

// The global ID that 'id', as user namespace 'ns' names it, stands for.
pub fn global_id(ns &Namespace, id u32, group bool) ?u32 {
	if is_initial_namespace(ns) {
		return id
	}
	mapping := user_id_map(ns, group)
	for i in 0 .. katomic.load(&mapping.count) {
		extent := unsafe { &mapping.extents[i] }
		if extent.contains(id, extent.inside) {
			return extent.global + (id - extent.inside)
		}
	}
	return none
}

pub fn own_visible_id(process &Process, global u32, group bool) u32 {
	if process == unsafe { nil } {
		return global
	}
	return visible_id(process.ns.user, global, group)
}

// Read the outside column in the target's parent namespace.
pub fn id_map_text(pid int, group bool) string {
	lock_table()
	defer { unlock_table() }
	process := unsafe { process_at(pid) }
	if process == unsafe { nil } || is_initial_namespace(process.ns.user) {
		return '         0          0 4294967295\n'
	}
	mapping := user_id_map(process.ns.user, group)
	count := katomic.load(&mapping.count)
	if count == 0 {
		return ''
	}
	mut text := unsafe { &lib.Text(C.vinix_stack_alloc(sizeof(lib.Text))) }
	unsafe { *text = lib.new_text(33 * count + 1) }
	for index in 0 .. count {
		extent := unsafe { &mapping.extents[index] }
		fields := [extent.inside, extent.outside, extent.length]!
		for i in 0 .. 3 {
			value := unsafe { fields[i] }
			mut digits := 1
			for rest := value / 10; rest > 0; rest /= 10 {
				digits++
			}
			for pad := digits; pad < 10; pad++ {
				text.add_byte(` `)
			}
			text.add_decimal(i64(value))
			text.add_byte(if i == 2 { `\n` } else { ` ` })
		}
	}
	return text.str()
}

pub fn setgroups_text(pid int) string {
	lock_table()
	defer { unlock_table() }
	process := unsafe { process_at(pid) }
	if process != unsafe { nil } && !is_initial_namespace(process.ns.user)
		&& process.ns.user.setgroups_deny {
		return 'deny\n'
	}
	return 'allow\n'
}

// Called with the process table locked. Only the target namespace and its
// direct parent may configure the map, subject to capabilities and peer MAC.
fn configurable_user_namespace(pid int, cap int) ?&Namespace {
	writer := current_thread().process
	target := unsafe { process_at(pid) }
	if target == unsafe { nil } {
		errno.set(errno.esrch)
		return none
	}
	user := target.ns.user
	writer_ns := user_namespace_of(writer)
	if is_initial_namespace(user) || (writer_ns != user.id && writer_ns != user.parent_user)
		|| !mac_peer_allowed(writer, target) {
		errno.set(errno.eperm)
		return none
	}
	if !owns_child_user_namespace(writer, user) && !has_namespace_capability(writer, cap, user.id) {
		errno.set(errno.eperm)
		return none
	}
	return user
}

fn id_map_space(byte u8) bool {
	return byte == ` ` || byte == `\t`
}

fn parse_user_id_extent(line string) ?UserIDExtent {
	mut fields := [3]u32{}
	mut at := 0
	for i in 0 .. 3 {
		for at < line.len && id_map_space(line[at]) {
			at++
		}
		start := at
		mut value := u64(0)
		for at < line.len && line[at] >= `0` && line[at] <= `9` {
			value = value * 10 + u64(line[at] - `0`)
			if value > u64(unmapped_id) {
				return none
			}
			at++
		}
		if start == at {
			return none
		}
		unsafe { fields[i] = u32(value) }
	}
	for at < line.len && id_map_space(line[at]) {
		at++
	}
	if at != line.len || fields[2] == 0 || u64(fields[0]) + fields[2] > u64(unmapped_id)
		|| u64(fields[1]) + fields[2] > u64(unmapped_id) {
		return none
	}
	return UserIDExtent{
		inside:  fields[0]
		outside: fields[1]
		length:  fields[2]
	}
}

fn id_extents_overlap(start u32, length u32, other u32, other_length u32) bool {
	return start < other + other_length && other < start + length
}

pub fn write_id_map(pid int, group bool, bytes string) ? {
	// Some Linux runtimes include the string terminator in the write count.
	// The remaining bytes still have to form a complete, valid mapping.
	text := if bytes.len > 0 && bytes[bytes.len - 1] == 0 {
		unsafe { tos(bytes.str, bytes.len - 1) }
	} else {
		bytes
	}
	mut extents := [user_id_map_extents]UserIDExtent{}
	mut count := 0
	mut start := 0
	for start < text.len {
		if count == user_id_map_extents {
			errno.set(errno.einval)
			return none
		}
		mut end := start
		for end < text.len && text[end] != `\n` {
			end++
		}
		line := unsafe { tos(text.str + start, end - start) }
		extent := parse_user_id_extent(line) or {
			errno.set(errno.einval)
			return none
		}
		for i in 0 .. count {
			other := unsafe { &extents[i] }
			if id_extents_overlap(extent.inside, extent.length, other.inside, other.length)
				|| id_extents_overlap(extent.outside, extent.length, other.outside, other.length) {
				errno.set(errno.einval)
				return none
			}
		}
		unsafe { extents[count] = extent }
		count++
		start = end + 1
	}
	if count == 0 {
		errno.set(errno.einval)
		return none
	}

	lock_table()
	defer { unlock_table() }
	cap := if group { cap_setgid } else { cap_setuid }
	user := configurable_user_namespace(pid, cap)?
	mut mapping := unsafe { user_id_map(user, group) }
	if katomic.load(&mapping.count) != 0 || (group && !user.setgroups_deny) {
		errno.set(errno.eperm)
		return none
	}
	writer := current_thread().process
	in_parent := user_namespace_of(writer) == user.parent_user
	privileged := in_parent && has_capability(writer, cap)
	if privileged {
		// The trusted writer is in the initial namespace. Its IDs are global.
		for i in 0 .. count {
			unsafe { extents[i].global = extents[i].outside }
		}
	} else {
		// An ordinary creator can map only its own effective UID or GID.
		own := if group { writer.egid } else { writer.euid }
		global := global_id(unsafe { &Namespace(user.parent_ns) }, extents[0].outside,
			group) or {
			errno.set(errno.eperm)
			return none
		}
		if count != 1 || extents[0].length != 1 || writer.euid != user.user_owner_uid
			|| global != own {
			errno.set(errno.eperm)
			return none
		}
		extents[0].global = global
	}
	if !group {
		// A mapping of parent UID 0 must preserve the file capability check.
		can_map_root := if in_parent {
			has_own_capability(writer, cap_setfcap)
		} else {
			user.user_creator_setfcap
		}
		if !can_map_root {
			for i in 0 .. count {
				if unsafe { extents[i].outside == 0 } {
					errno.set(errno.eperm)
					return none
				}
			}
		}
	}

	// Publication is one-way. Readers acquire the count before accessing
	// the immutable extents, so a failed write cannot expose a partial map.
	mapping.extents = extents
	katomic.store(mut &mapping.count, count)
}

// Denying setgroups is permanent. Neither setting can change after the GID
// map is published.
pub fn write_setgroups(pid int, deny bool) ? {
	lock_table()
	defer { unlock_table() }
	mut user := configurable_user_namespace(pid, cap_sys_admin)?
	mapping := user_id_map(user, true)
	if katomic.load(&mapping.count) != 0 || (user.setgroups_deny && !deny) {
		errno.set(errno.eperm)
		return none
	}
	user.setgroups_deny = deny
}
