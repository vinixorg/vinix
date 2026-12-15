// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module kvmguest

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

fn C.open(&char, i32, ...) i32
fn C.ioctl(i32, uint, ...) i32
fn C.fcntl(i32, i32, ...) i32
fn C.close(i32) i32
fn C.mmap(voidptr, uint, i32, i32, i32, int) voidptr
fn C.munmap(voidptr, uint) i32
fn C.fork() i32
fn C.waitpid(i32, &i32, i32) i32
fn C.setuid(u32) i32
fn C.__errno_location() &i32
fn C._exit(i32)
fn C.pause() i32
fn C.dprintf(i32, &char, ...) i32
fn C.usleep(u32) i32
fn C.read(i32, voidptr, uint) int
fn C.sscanf(&char, &char, ...) i32

// Linux x86-64 ioctl numbers, independent of the Vinix implementation.
const api_version = uint(0xae00)
const create_vm = uint(0xae01)
const extension = uint(0xae03)
const mmap_size = uint(0xae04)
const create_vcpu = uint(0xae41)
const set_region = uint(0x4020ae46)
const kvm_run = uint(0xae80)
const get_regs = uint(0x8090ae81)
const set_regs = uint(0x4090ae82)

fn check(ok bool, operation &char) {
	if !ok {
		unsafe { C.dprintf(2, c'KVM API FAIL: %s errno=%d\n', operation, *C.__errno_location()) }
		C._exit(1)
	}
}

fn rejected(result i32, expected i32, operation &char) {
	check(result == -1 && unsafe { *C.__errno_location() } == expected, operation)
}

fn exercise(iteration int) {
	unsafe {
		control := C.open(c'/dev/kvm', C.O_RDWR)
		check(control >= 0, c'open')
		check(C.ioctl(control, api_version, u64(0)) == 12, c'version')
		rejected(C.ioctl(control, api_version, u64(1)), C.EINVAL, c'version argument')
		check(C.ioctl(control, extension, u64(3)) == 0, c'user memory capability')
		check(C.ioctl(control, mmap_size, u64(0)) == 4096, c'run size')
		rejected(C.ioctl(control, create_vcpu, u64(0)), C.ENOTTY, c'control scope')
		rejected(C.ioctl(control, create_vm, u64(1)), C.EINVAL, c'VM type')
		vm := C.ioctl(control, create_vm, u64(0))
		check(vm >= 0 && C.fcntl(vm, C.F_GETFD) == C.FD_CLOEXEC, c'VM fd')
		check(C.close(control) == 0, c'close control')
		rejected(C.ioctl(vm, api_version, u64(0)), C.ENOTTY, c'VM scope')
		rejected(C.ioctl(vm, set_region, u64(0)), C.EOPNOTSUPP, c'memory slots')
		rejected(C.ioctl(vm, create_vcpu, u64(1)), C.EINVAL, c'vCPU id')
		cpu := C.ioctl(vm, create_vcpu, u64(0))
		check(cpu >= 0 && C.fcntl(cpu, C.F_GETFD) == C.FD_CLOEXEC, c'vCPU fd')
		rejected(C.ioctl(vm, create_vcpu, u64(0)), C.EEXIST, c'duplicate vCPU')
		check(C.close(vm) == 0, c'close VM')

		mut words := [18]u64{}
		check(C.ioctl(cpu, get_regs, &words[0]) == 0 && words[16] == 0xfff0 && words[17] == 2, c'reset state')
		for i in 0 .. 18 {
			words[i] = u64(0x1234567800000000) + u64(i)
		}
		check(C.ioctl(cpu, set_regs, &words[0]) == 0, c'set regs')
		mut got := [18]u64{}
		check(C.ioctl(cpu, get_regs, &got[0]) == 0, c'get regs')
		words[17] |= 2
		for i in 0 .. 18 {
			check(got[i] == words[i], c'register round trip')
		}
		rejected(C.ioctl(cpu, set_regs, u64(0)), C.EFAULT, c'null input')
		rejected(C.ioctl(cpu, get_regs, u64(0)), C.EFAULT, c'null output')
		rejected(C.ioctl(cpu, kvm_run, u64(0)), C.EOPNOTSUPP, c'guest entry')
		prot := C.PROT_READ | C.PROT_WRITE
		check(C.mmap(nil, 8192, prot, C.MAP_SHARED, cpu, 0) == voidptr(C.MAP_FAILED), c'length')
		check(C.mmap(nil, 4096, prot, C.MAP_PRIVATE, cpu, 0) == voidptr(C.MAP_FAILED), c'private mapping')
		check(C.mmap(nil, 4096, prot, C.MAP_SHARED, cpu, 4096) == voidptr(C.MAP_FAILED), c'offset')
		run := &u8(C.mmap(nil, 4096, prot, C.MAP_SHARED, cpu, 0))
		check(voidptr(run) != voidptr(C.MAP_FAILED), c'run page')
		for i in 0 .. 4096 {
			check(run[i] == 0, c'initial run page')
		}
		run[1] = 1
		alias := &u8(C.mmap(nil, 4096, prot, C.MAP_SHARED, cpu, 0))
		check(voidptr(alias) != voidptr(C.MAP_FAILED) && alias[1] == 1, c'alias')
		if iteration == 0 {
			pid := C.fork()
			check(pid >= 0, c'fork')
			if pid == 0 {
				rejected(C.ioctl(cpu, get_regs, &got[0]), C.EIO, c'owner')
				check(C.setuid(1000) == 0, c'setuid')
				rejected(C.open(c'/dev/kvm', C.O_RDWR), C.EACCES, c'permissions')
				C._exit(0)
			}
			mut status := [1]i32{}
			check(C.waitpid(pid, &status[0], 0) == pid && status[0] == 0, c'child')
		}
		check(C.close(cpu) == 0, c'close vCPU')
		alias[4095] = 42
		check(C.munmap(alias, 4096) == 0 && run[4095] == 42 && run[1] == 1, c'final mapping')
		check(C.munmap(run, 4096) == 0, c'unmap')
	}
}

// Sample live objects after the descriptor reaper has passed its grace period.
fn snapshot() [32]u64 {
	unsafe {
		mut buffer := [4096]char{}
		fd := C.open(c'/proc/slabinfo', C.O_RDONLY)
		check(fd >= 0, c'open slabinfo')
		count := C.read(fd, &buffer[0], 4095)
		check(count > 0 && C.close(fd) == 0, c'read slabinfo')
		mut live := [32]u64{}
		mut row := 0
		for i := 0; i < count; i++ {
			if i > 0 && buffer[i - 1] != char(10) { continue }
			mut objects := [1]u64{}
			if C.sscanf(&buffer[i], c'size-%*u %*u %lu', &objects[0]) == 1 {
				check(row < live.len, c'slab classes')
				live[row] = objects[0]
				row++
			}
		}
		check(row > 0, c'parse slabinfo')
		return live
	}
}

@[export: 'main']
pub fn run_test() i32 {
	exercise(0)
	C.usleep(8_000_000)
	before := snapshot()
	for iteration in 1 .. 101 {
		exercise(iteration)
	}
	C.usleep(8_000_000)
	after := snapshot()
	for i in 0 .. before.len {
		// Allow the same background activity as the native hypervisor test.
		check(unsafe { after[i] <= before[i] + 4 }, c'retained slab objects')
	}
	C.dprintf(1, c'VINIX KVM DESCRIPTOR ABI: PASS (100 lifetimes, guest execution disabled)\n')
	for { C.pause() }
	return 0
}
