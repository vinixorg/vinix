// SPDX-License-Identifier: GPL-2.0-or-later
module xattratfixture

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

fn C.syscall(i64, ...) i64
fn C.__errno_location() &i32
fn C.printf(&char, ...) i32
fn C.puts(&char) i32
fn C.fflush(voidptr) i32
fn C.pause() i32
fn C.getpagesize() i32
fn C.open(&char, i32, ...) i32
fn C.symlink(&char, &char) i32
fn C.mkdir(&char, u32) i32
fn C.strcmp(&char, &char) i32

struct Args {
mut:
	value voidptr
	size  u32
	flags u32
	extra u64
}

fn check(id int, got i64, want int) {
	unsafe {
		result := if got == -1 { -*C.__errno_location() } else { int(got) }
		if result != want {
			C.printf(c'LINUX XATTRAT FAIL case=%d got=%d want=%d\n', id, result, want)
			C.fflush(nil)
			for { C.pause() }
		}
	}
}

@[export: 'main']
pub fn run() i32 {
	unsafe {
		check(1, C.mkdir(c'/xa', 0o755), 0)
		dir := C.open(c'/xa', C.O_DIRECTORY)
		file := C.open(c'/xa/file', C.O_CREAT | C.O_RDWR, 0o600)
		if dir < 0 || file < 0 { C.puts(c'LINUX XATTRAT FAIL open') }
		fd := C.open(c'/xa/file', C.O_PATH)
		check(2, C.symlink(c'file', c'/xa/link'), 0)
		name := c'user.test'
		mut args := Args{ value: c'abc', size: 3, flags: 1 }
		check(3, C.syscall(463, dir, c'file', 0, name, &args, 24), 0)
		check(4, C.syscall(463, dir, c'file', 0, name, &args, 16), -C.EEXIST)
		check(5, C.syscall(464, dir, c'file', 0, name, &args, 16), -C.EINVAL)
		mut buf := [32]u8{}
		args = Args{ value: &buf[0], size: 32 }
		check(6, C.syscall(464, dir, c'link', 0, name, &args, 16), 3)
		check(7, C.strcmp(&char(&buf[0]), c'abc'), 0)
		check(8, C.syscall(464, dir, c'link', 0x100, name, &args, 16), -C.ENODATA)
		check(9, C.syscall(465, fd, c'', 0x1000, &buf[0], 32), 10)
		check(10, C.strcmp(&char(&buf[0]), name), 0)
		check(11, C.syscall(464, file, nil, 0x1000, name, &args, 16), 3)
		check(12, C.syscall(464, dir, c'file', 0, name, &args, 15), -C.EINVAL)
		args.extra = 1
		check(13, C.syscall(464, dir, c'file', 0, name, &args, 24), -C.E2BIG)
		check(14, C.syscall(463, dir, c'file', 0, name, nil, 16), -C.EFAULT)
		check(15, C.syscall(465, dir, c'file', 1, nil, 0), -C.EINVAL)
		check(16, C.syscall(466, file, c'', 0, name), -C.ENOENT)
		check(17, C.syscall(466, dir, c'file', 0, name), 0)
		check(18, C.syscall(465, dir, c'file', 0, nil, 0), 0)
		check(19, C.syscall(465, u64(dir) | (u64(1) << 32), c'file', u64(1) << 32, nil, 0), 0)
		check(20, C.syscall(464, dir, c'file', 0, name, nil, u64(C.getpagesize())), -C.EFAULT)
		check(21, C.syscall(464, dir, c'file', 0, name, nil, u64(C.getpagesize()) + 1), -C.E2BIG)
		C.puts(c'LINUX XATTRAT PASS')
		C.fflush(nil)
		for { C.pause() }
	}
	return 0
}
