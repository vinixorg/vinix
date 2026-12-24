// SPDX-License-Identifier: GPL-2.0-or-later
module legacyfsfixture

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

struct C.stat {
	st_dev u64
}

fn C.stat(&char, &C.stat) i32
fn C.syscall(i64, ...) i64
fn C.__errno_location() &i32
fn C.printf(&char, ...) i32
fn C.puts(&char) i32
fn C.fflush(voidptr) i32
fn C.pause() i32
fn C.open(&char, i32, ...) i32
fn C.read(i32, voidptr, u64) i64
fn C.close(i32) i32
fn C.strcmp(&char, &char) i32

fn check(id i32, ok bool) {
	if !ok {
		unsafe {
			C.printf(c'LINUX LEGACYFS FAIL case=%d errno=%d\n', id, *C.__errno_location())
			C.fflush(nil)
			for { C.pause() }
		}
	}
}

fn fails(result i64, code i32) bool {
	return result == -1 && unsafe { *C.__errno_location() } == code
}

fn filesystem_names() {
	unsafe {
		fd := C.open(c'/proc/filesystems', C.O_RDONLY)
		check(1, fd >= 0)
		mut listing := [1024]u8{}
		n := C.read(fd, &listing[0], 1024)
		C.close(fd)
		check(2, n > 0 && n < 1024)
		count := C.syscall(139, 3)
		check(3, count > 0)
		mut index := i64(0)
		mut start := 0
		for i in 0 .. int(n) {
			if listing[i] == 9 { start = i + 1 }
			if listing[i] != 10 { continue }
			listing[i] = 0
			mut name := [64]u8{init: 0xff}
			check(4, C.syscall(139, 2, index, &name[0]) == 0)
			check(5, i > start && i - start < 63 && name[i - start] == 0 && name[i - start + 1] == 0xff)
			check(6, C.strcmp(&char(&name[0]), &char(&listing[start])) == 0)
			check(7, C.syscall(139, 1, &name[0]) == index)
			index++
		}
		check(8, index == count)
		check(9, fails(C.syscall(139, 0), C.EINVAL))
		check(10, fails(C.syscall(139, 1, c'no-such-filesystem'), C.EINVAL))
		check(11, fails(C.syscall(139, 1, c''), C.ENOENT))
		check(12, fails(C.syscall(139, 1, nil), C.EFAULT))
		check(13, fails(C.syscall(139, 2, count, nil), C.EINVAL))
		check(14, fails(C.syscall(139, 2, 0, nil), C.EFAULT))
		mut first := [64]u8{}
		check(22, C.syscall(139, (u64(1) << 32) | 2, u64(1) << 32, &first[0]) == 0)
		check(23, C.syscall(139, 1, &first[0]) == 0)
	}
}

fn check_device(path &char) {
	unsafe {
		mut st := C.stat{}
		check(15, C.stat(path, &st) == 0)
		mut stats := [15]u64{}
		check(16, C.syscall(137, path, &stats[0]) == 0)
		mut out := [5]u64{init: u64(-1)}
		check(17, C.syscall(136, st.st_dev, &out[0]) == 0)
		// tmpfs free space can vary between calls.
		check(18, out[0] <= stats[2] && out[0] <= 0xffffffff && out[1] == stats[6])
		check(24, stats[3] == 0 || out[0] > 0)
		check(19, out[2] == 0 && out[3] == 0 && out[4] == u64(-1))
		check(20, fails(C.syscall(136, st.st_dev, nil), C.EFAULT))
		check(25, C.syscall(136, st.st_dev | (u64(1) << 32), &out[0]) == 0)
	}
}

@[export: 'main']
pub fn run() i32 {
	filesystem_names()
	check_device(c'/')
	check_device(c'/proc')
	unsafe {
		check(21, fails(C.syscall(136, u64(0xffffffff), nil), C.EINVAL))
		C.puts(c'LINUX LEGACYFS PASS')
		C.fflush(nil)
		for { C.pause() }
	}
	return 0
}
