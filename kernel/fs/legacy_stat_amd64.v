// SPDX-License-Identifier: GPL-2.0-or-later
module fs

import errno
import proc
import resource
import usercopy

// The System V filesystem query, independent of the /sys mount.
pub fn syscall_sysfs(_ voidptr, option i32, arg u64, output u64) (u64, u64) {
	count := filesystem_type_count()
	match option {
		1 {
			name := usercopy.copy_cstring_from_user(arg, path_max) or { return errno.err, errno.get() }
			defer { unsafe { name.free() } }
			if name.len == 0 { return errno.err, errno.enoent }
			for index in 0 .. count {
				if name == filesystem_type_name(index) { return u64(index), 0 }
			}
			return errno.err, errno.einval
		}
		2 {
			index := int(u32(arg))
			if index < 0 || index >= count { return errno.err, errno.einval }
			name := filesystem_type_name(index)
			if !usercopy.copy_to_user(output, name.str, u64(name.len) + 1) {
				return errno.err, errno.efault
			}
			return 0, 0
		}
		3 { return u64(count), 0 }
		else { return errno.err, errno.einval }
	}
}

// Pin the selected node while its mount is still visible. Drop both locks
// before policy checks, backend I/O or a potentially faulting user copy.
fn pin_ustat_node(device u32) ?&VFSNode {
	vfs_lock.acquire()
	defer { vfs_lock.release() }
	ns := query_mount_namespace(0)?
	view := mount_query_view(ns)?
	mut table := unsafe { view.table }
	table.lock.acquire()
	defer { table.lock.release() }
	if !table.released {
		if view.root.resource.stat.dev == device {
			retain_handle_node(view.root)
			return view.root
		}
		root_entry := unsafe { mount_by_route_locked(table, view.identity, true) }
		for entry in table.mounts {
			if !entry.detached && entry.root.resource.stat.dev == device
				&& mount_query_visible_locked(view, root_entry, entry) {
				retain_handle_node(entry.root)
				return entry.root
			}
		}
	}
	errno.set(errno.einval)
	return none
}

pub fn syscall_ustat(_ voidptr, device u32, output u64) (u64, u64) {
	node := pin_ustat_node(device) or { return errno.err, errno.get() }
	defer { release_handle_node(node) }
	if !policy_check(node, proc.policy_inspect) { return errno.err, errno.get() }
	mut res := node.resource
	info := resource.filesystem_stat(mut res) or { return errno.err, errno.get() }
	// x86-64 ustat has a 32-bit block count, four padding bytes, a native
	// inode count and two unused six-byte names. Zero all padding as well.
	mut words := [4]u64{}
	words[0] = u64(u32(info.bfree))
	words[1] = info.ffree
	if !usercopy.copy_to_user(output, unsafe { &words[0] }, sizeof(words)) {
		return errno.err, errno.efault
	}
	return 0, 0
}
