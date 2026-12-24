// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module bpffixture

#include <errno.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/syscall.h>

fn C.__errno_location() &i32
fn C.syscall(i64, ...) i64
fn C.printf(&char, ...) i32
fn C.puts(&char) i32
fn C.fflush(voidptr) i32
fn C.pause() i32

fn C.close(i32) i32
fn C.dup(i32) i32
fn C.getpagesize() i32

fn bpf(cmd i32, attr voidptr, size u64) i32 {
	result := C.syscall(i64(C.SYS_bpf), i64(cmd), attr, size)
	return if result == -1 { unsafe { -*C.__errno_location() } } else { i32(result) }
}

fn check(step i32, ok bool) {
	if ok { return }
	C.printf(c'LINUX BPF FAIL case=%d errno=%d\n', step, unsafe { *C.__errno_location() })
	unsafe { C.fflush(nil) }
	for { C.pause() }
}

fn load_program() i32 {
	// BPF_MOV64_IMM R0, 1 followed by BPF_EXIT.
	unsafe {
		insns := [u64(0x1000000b7), u64(0x95)]!
		attr := [u64(15) | (u64(2) << 32), u64(&insns[0]), u64(c'GPL')]!
		return bpf(5, &attr[0], sizeof(attr))
	}
}

fn check_array() {
	unsafe {
		mut create := [u32(2), u32(4), u32(8), u32(3), u32(0)]!
		fd := bpf(0, &create[0], sizeof(create))
		check(17, fd >= 0)
		mut info := [8]u32{}
		info[6] = 123
		mut query := [u64(fd) | (u64(32) << 32), u64(&info[0])]!
		check(18, bpf(15, &query[0], sizeof(query)) == 0 && query[0] >> 32 == 24
			&& info[0] == 2 && info[1] != 0 && info[2] == 4 && info[3] == 8 && info[4] == 3
			&& info[5] == 0 && info[6] == 123)
		mut key := u32(1)
		mut value := u64(123)
		mut elem := [u64(fd), u64(&key), u64(&value), u64(0)]!
		check(19, bpf(1, &elem[0], 32) == 0 && value == 0)
		value = 0xfeed1234
		elem[3] = 1
		check(20, bpf(2, &elem[0], 32) == -C.EEXIST)
		elem[3] = 2
		check(21, bpf(2, &elem[0], 32) == 0)
		elem[2] = 1
		check(22, bpf(2, &elem[0], 32) == -C.EFAULT)
		elem[2] = u64(&value)
		elem[3] = 0
		value = 0
		check(23, bpf(1, &elem[0], 24) == 0 && value == 0xfeed1234)
		check(24, bpf(3, &elem[0], 16) == -C.EINVAL)
		key = 3
		check(25, bpf(1, &elem[0], 32) == -C.ENOENT)
		check(26, bpf(2, &elem[0], 32) == -C.E2BIG)
		mut next := u32(99)
		elem[2] = u64(&next)
		check(27, bpf(4, &elem[0], 24) == 0 && next == 0)
		key = 1
		check(28, bpf(4, &elem[0], 24) == 0 && next == 2)
		key = 2
		check(29, bpf(4, &elem[0], 24) == -C.ENOENT)
		elem[1] = 0
		check(30, bpf(4, &elem[0], 24) == 0 && next == 0)
		alias := C.dup(fd)
		check(31, alias >= 0 && bpf(22, &elem[0], 4) == 0 && C.close(fd) == 0)
		key = 1
		elem = [u64(alias), u64(&key), u64(&value), u64(0)]!
		value = 1
		check(32, bpf(2, &elem[0], 32) == -C.EPERM)
		check(33, bpf(1, &elem[0], 32) == 0 && value == 0xfeed1234)
		check(34, C.close(alias) == 0 && bpf(1, &elem[0], 32) == -C.EBADF)
		create[1] = 8
		check(35, bpf(0, &create[0], 20) == -C.EINVAL)
		create[1] = 4
		create[3] = 0xffffffff
		check(36, bpf(0, &create[0], 20) == -C.E2BIG)
	}
}

fn check_map_ids() {
	unsafe {
		mut ids := [u32(0), u32(123), u32(0)]!
		check(40, bpf(12, &ids[0], 12) == -C.ENOENT && ids[1] == 123)
		mut create := [u32(2), u32(4), u32(8), u32(1), u32(8)]!
		readonly := bpf(0, &create[0], sizeof(create))
		create[4] = 0
		middle := bpf(0, &create[0], sizeof(create))
		create[4] = 16
		writeonly := bpf(0, &create[0], sizeof(create))
		check(41, readonly >= 0 && middle >= 0 && writeonly >= 0)
		check(42, bpf(12, &ids[0], 8) == 0 && ids[1] > 0)
		first := ids[1]
		ids[0] = first
		check(43, bpf(12, &ids[0], 8) == 0 && ids[1] > first)
		deleted := ids[1]
		check(44, C.close(middle) == 0 && bpf(12, &ids[0], 8) == 0 && ids[1] > deleted)
		ids[0] = deleted
		check(45, bpf(14, &ids[0], 4) == -C.ENOENT)
		ids[0] = ids[1]
		check(46, bpf(12, &ids[0], 12) == -C.ENOENT && ids[0] == ids[1])
		mut key := u32(0)
		mut value := u64(17)
		mut elem := [u64(writeonly), u64(&key), u64(&value), u64(0)]!
		check(47, bpf(1, &elem[0], 32) == -C.EPERM && bpf(4, &elem[0], 24) == -C.EPERM)
		check(48, bpf(2, &elem[0], 32) == 0 && C.close(writeonly) == 0)
		ids = [first, u32(0), u32(16)]!
		writer := bpf(14, &ids[0], sizeof(ids))
		ids[2] = 8
		reader := bpf(14, &ids[0], sizeof(ids))
		check(49, writer >= 0 && reader >= 0)
		ids[2] = 24
		check(50, bpf(14, &ids[0], sizeof(ids)) == -C.EINVAL)
		elem[0] = u64(readonly)
		check(51, bpf(2, &elem[0], 32) == -C.EPERM && bpf(22, &elem[0], 4) == -C.EPERM)
		check(52, C.close(readonly) == 0)
		elem[0] = u64(writer)
		check(53, bpf(1, &elem[0], 32) == -C.EPERM && bpf(2, &elem[0], 32) == 0)
		value = 0
		elem[0] = u64(reader)
		check(54, bpf(1, &elem[0], 32) == 0 && value == 17 && bpf(2, &elem[0], 32) == -C.EPERM)
		rw := bpf(14, &ids[0], 4)
		elem[0] = u64(rw)
		check(55, rw >= 0 && bpf(22, &elem[0], 4) == 0 && C.close(rw) == 0)
		elem[0] = u64(writer)
		check(56, bpf(2, &elem[0], 32) == -C.EPERM)
		check(57, C.close(reader) == 0 && C.close(writer) == 0)
		check(58, bpf(14, &ids[0], 4) == -C.ENOENT)
		ids[0] = 0
		check(59, bpf(12, &ids[0], 8) == -C.ENOENT)
	}
}

@[export: 'main']
pub fn run() i32 {
	unsafe {
		mut ids := [u32(0), u32(123), u32(0)]!
		check(1, bpf(0x7fffffff, &ids[0], sizeof(ids)) == -C.ENOSYS)
		check(2, bpf(11, voidptr(1), u64(C.getpagesize())) == -C.EFAULT)
		check(3, bpf(11, nil, u64(C.getpagesize()) + 1) == -C.E2BIG)
		check(4, bpf(11, &ids[0], sizeof(ids)) == -C.ENOENT && ids[1] == 123)
		first := load_program()
		middle := load_program()
		last := load_program()
		check(5, first >= 0 && middle >= 0 && last >= 0)
		mut program := [6]u32{}
		mut query := [u64(first) | (u64(24) << 32), u64(&program[0])]!
		check(37, bpf(15, &query[0], 16) == 0 && query[0] >> 32 == 8 && program[0] == 15)
		check(38, bpf(22, &query[0], 4) == -C.EINVAL)
		check(6, bpf(11, &ids[0], sizeof(ids)) == 0 && ids[0] == 0 && ids[1] != 0)
		check(39, ids[1] == program[1])
		ids[0] = ids[1]
		check(7, bpf(11, &ids[0], 8) == 0 && ids[1] > ids[0])
		deleted := ids[1]
		check(8, C.close(middle) == 0)
		check(9, bpf(11, &ids[0], 8) == 0 && ids[1] > deleted)
		ids[0] = deleted
		check(10, bpf(13, &ids[0], 4) == -C.ENOENT)
		ids[0] = ids[1]
		reopened := bpf(13, &ids[0], 4)
		check(11, reopened >= 0 && C.close(last) == 0 && C.close(first) == 0)
		check(12, bpf(11, &ids[0], 8) == -C.ENOENT && ids[1] == ids[0])
		ids[0] = 0
		check(13, bpf(11, &ids[0], 8) == 0 && ids[1] > deleted)
		check(14, C.close(reopened) == 0 && bpf(11, &ids[0], 8) == -C.ENOENT)
		ids[0] = 0x7fffffff
		check(15, bpf(11, &ids[0], 8) == -C.EINVAL)
		ids[0] = 0
		ids[2] = 1
		check(16, bpf(11, &ids[0], sizeof(ids)) == -C.EINVAL)
		check_array()
		check_map_ids()
		C.puts(c'LINUX BPF: PASS')
		C.fflush(nil)
		for { C.pause() }
	}
	return 0
}
