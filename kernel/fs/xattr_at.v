// SPDX-License-Identifier: GPL-2.0-or-later
module fs

import errno
import memory
import file
import proc
import usercopy

struct XattrArgs {
	value u64
	size  u32
	flags u32
}

// Linux accepts extensions only when the unknown bytes are all zero.
fn import_xattr_args(addr u64, length u64) ?XattrArgs {
	if length < sizeof(XattrArgs) {
		errno.set(errno.einval)
		return none
	}
	if length > memory.page_size {
		errno.set(errno.e2big)
		return none
	}
	mut args := XattrArgs{}
	if !usercopy.user_range(addr, length) || !usercopy.copy_from_user(unsafe { &args }, addr, sizeof(XattrArgs)) {
		errno.set(errno.efault)
		return none
	}
	mut tail := [64]u8{}
	for offset := u64(sizeof(XattrArgs)); offset < length; offset += 64 {
		n := if length - offset < 64 { length - offset } else { u64(64) }
		if !usercopy.copy_from_user(unsafe { &tail[0] }, addr + offset, n) {
			errno.set(errno.efault)
			return none
		}
		for i in 0 .. int(n) {
			if tail[i] != 0 {
				errno.set(errno.e2big)
				return none
			}
		}
	}
	return args
}

enum XattrOp {
	set
	get
	list
	remove
}

fn xattr_apply(op XattrOp, target XAttrTarget, name charptr, value voidptr, size u64, flags int) (u64, u64) {
	match op {
		.set { return xattr_set(target, name, value, size, flags) }
		.get { return xattr_get(target, name, value, size) }
		.list { return xattr_list(target, value, size) }
		.remove { return xattr_remove(target, name) }
	}
}

fn xattr_at(op XattrOp, dirfd int, pathname charptr, at_flags int, name charptr, value voidptr, size u64, flags int) (u64, u64) {
	if at_flags & ~(at_empty_path | at_symlink_nofollow) != 0 {
		return errno.err, errno.einval
	}
	empty := at_flags & at_empty_path != 0
	path := if empty && u64(pathname) == 0 {
		''
	} else {
		usercopy.copy_cstring_from_user(u64(pathname), 4096) or { return errno.err, errno.get() }
	}
	defer {
		if u64(pathname) != 0 {
			unsafe { path.free() }
		}
	}
	change := op == .set || op == .remove
	if path.len == 0 {
		if !empty { return errno.err, errno.enoent }
		if dirfd != at_fdcwd {
			// AT_EMPTY_PATH also accepts O_PATH descriptors.
			mut fd := file.fd_from_fdnum(unsafe { nil }, dirfd) or { return errno.err, errno.get() }
			defer { fd.unref() }
			access := if change {
				proc.mac_metadata
			} else if op == .list {
				proc.mac_inspect
			} else {
				proc.mac_read
			}
			fd.handle.mac_check(access) or { return errno.err, errno.get() }
			return xattr_apply(op, xattr_target_of_fd(fd), name, value, size, flags)
		}
	}
	access := if change { proc.policy_fattr } else { proc.policy_read }
	target := xattr_resolve(dirfd, if path.len == 0 { '.' } else { path }, at_flags & at_symlink_nofollow == 0, access) or { return errno.err, errno.get() }
	defer { release_path_target(target.owned_path) }
	return xattr_apply(op, target, name, value, size, flags)
}

pub fn syscall_setxattrat(_ voidptr, dirfd i32, path charptr, flags i32, name charptr, addr u64, length u64) (u64, u64) {
	args := import_xattr_args(addr, length) or { return errno.err, errno.get() }
	return xattr_at(.set, dirfd, path, flags, name, voidptr(args.value), args.size, int(args.flags))
}

pub fn syscall_getxattrat(_ voidptr, dirfd i32, path charptr, flags i32, name charptr, addr u64, length u64) (u64, u64) {
	args := import_xattr_args(addr, length) or { return errno.err, errno.get() }
	if args.flags != 0 { return errno.err, errno.einval }
	return xattr_at(.get, dirfd, path, flags, name, voidptr(args.value), args.size, 0)
}

pub fn syscall_listxattrat(_ voidptr, dirfd i32, path charptr, flags i32, list voidptr, size u64) (u64, u64) {
	return xattr_at(.list, dirfd, path, flags, unsafe { nil }, list, size, 0)
}

pub fn syscall_removexattrat(_ voidptr, dirfd i32, path charptr, flags i32, name charptr) (u64, u64) {
	return xattr_at(.remove, dirfd, path, flags, name, unsafe { nil }, 0, 0)
}
