// SPDX-License-Identifier: GPL-2.0-or-later
// Disposable guest init. Policy sealing applies only to this boot.
module lsmfixture

#include <errno.h>
#include <stdio.h>
#include <sys/prctl.h>
#include <unistd.h>

fn C.syscall(i64, ...) i64
fn C.prctl(i32, ...) i32
fn C.__errno_location() &i32
fn C.printf(&char, ...) i32
fn C.puts(&char) i32
fn C.fflush(voidptr) i32
fn C.pause() i32
fn C.getpagesize() i32
fn C.execv(&char, &&char) i32

const vinix = u64(0x56584d41)

fn check(id i32, ok bool) {
	unsafe {
		if !ok {
			C.printf(c'LINUX LSM FAIL case=%d errno=%d\n', id, *C.__errno_location())
			C.fflush(nil)
			for { C.pause() }
		}
	}
}

fn fails(result i64, code i32) bool {
	return result == -1 && unsafe { *C.__errno_location() } == code
}

fn query(attr u32, expected u64) {
	unsafe {
		mut size := u32(48)
		mut words := [6]u64{init: u64(-1)}
		check(1, C.syscall(459, attr, &words[0], &size, 0) == 1)
		check(2, size == 40 && words[0] == vinix && words[1] == 0 && words[2] == 40
			&& words[3] == 8 && words[4] == expected && words[5] == u64(-1))
	}
}

fn probes() {
	unsafe {
		mut size := u32(0)
		mut words := [6]u64{}
		check(3, fails(C.syscall(461, nil, &size, 0), C.E2BIG) && size == 8)
		check(4, fails(C.syscall(461, nil, &size, 1), C.EINVAL))
		check(5, fails(C.syscall(461, nil, &size, 0), C.EFAULT))
		check(6, C.syscall(461, &words[0], &size, 0) == 1 && words[0] == vinix && size == 8)
		check(7, fails(C.syscall(459, 100, nil, &size, 0), C.E2BIG) && size == 40)
		check(8, C.syscall(459, 100, nil, &size, 0) == 1 && size == 40)
		check(9, C.syscall(459, 100, &words[0], &size, 1) == 1 && words[2] == 40)
		check(10, fails(C.syscall(459, 100, nil, &size, 1), C.EINVAL))
		check(11, fails(C.syscall(459, 0, nil, &size, 0), C.EINVAL))
		words[0] = 0
		check(12, fails(C.syscall(459, 100, &words[0], &size, 1), C.EINVAL))
		words[0] = 101
		check(13, C.syscall(459, 100, &words[0], &size, 1) == 0 && size == 0)
		check(14, fails(C.syscall(460, 101, &words[0], 40, 0), C.EOPNOTSUPP))
		words[0] = vinix
		check(15, fails(C.syscall(460, 101, &words[0], 39, 0), C.EINVAL))
		check(16, fails(C.syscall(460, 101, nil, 40, 0), C.EFAULT))
		check(17, fails(C.syscall(460, 101, nil, C.getpagesize() + 1, 0), C.E2BIG))
		check(29, fails(C.syscall(460, 101, nil, C.getpagesize(), 0), C.EFAULT))
		words[3] = u64(-1)
		check(18, fails(C.syscall(460, 101, &words[0], 40, 0), C.EINVAL))
		words[3] = 8
		words[4] = 1
		check(19, fails(C.syscall(460, 100, &words[0], 40, 0), C.EOPNOTSUPP))
		check(20, fails(C.syscall(460, 101, &words[0], 40, 0), C.EPERM))
		query(101, 0)
	}
}

@[export: 'main']
pub fn run(argc i32, _ &&char) i32 {
	unsafe {
		mut context := [vinix, u64(0), u64(40), u64(8), u64(1)]!
		if argc == 2 {
			query(100, 1)
			query(101, 0)
			check(21, C.prctl(i32(vinix), 0, 0, 0, 0) == 1)
			check(22, fails(C.syscall(460, 101, &context[0], 40, 0), C.EPERM))
			C.puts(c'LINUX LSM PASS')
			C.fflush(nil)
			for { C.pause() }
		}
		query(100, 0)
		probes()
		// Allow executable lookup, serial console access and kernel metadata.
		check(23, C.prctl(i32(vinix), 1, 1, 0, 267) == 0)
		check(24, C.prctl(i32(vinix), 1, 1, 30, 135) == 0)
		check(25, C.prctl(i32(vinix), 1, 1, 31, 259) == 0)
		check(26, C.prctl(i32(vinix), 2, 0, 0, 0) == 0)
		check(27, C.syscall(460, 101, &context[0], 40, 0) == 0)
		query(100, 0)
		query(101, 1)
		mut args := [&char(c'/sbin/init'), &char(c'confined'), &char(nil)]!
		C.execv(c'/sbin/init', &args[0])
		check(28, false)
	}
	return 1
}
