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

@[export: 'main']
pub fn run() i32 {
	unsafe {
		mut ids := [u32(0), u32(123), u32(0)]!
		check(1, bpf(0, &ids[0], sizeof(ids)) == -C.ENOSYS)
		check(2, bpf(11, voidptr(1), u64(C.getpagesize())) == -C.EFAULT)
		check(3, bpf(11, nil, u64(C.getpagesize()) + 1) == -C.E2BIG)
		check(4, bpf(11, &ids[0], sizeof(ids)) == -C.ENOENT && ids[1] == 123)
		first := load_program()
		middle := load_program()
		last := load_program()
		check(5, first >= 0 && middle >= 0 && last >= 0)
		check(6, bpf(11, &ids[0], sizeof(ids)) == 0 && ids[0] == 0 && ids[1] != 0)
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
		C.puts(c'LINUX BPF: PASS')
		C.fflush(nil)
		for { C.pause() }
	}
	return 0
}
