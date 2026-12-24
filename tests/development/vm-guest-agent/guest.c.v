// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov

module main

import os
import time

#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

fn C._exit(int)
fn C.fork() int
fn C.setgroups(uint, voidptr) int
fn C.setgid(u32) int
fn C.setuid(u32) int
fn C.waitpid(int, &int, int) int

const agent_device = '/dev/vinix-qga'

fn verify_access() ! {
	deadline := time.sys_mono_now() + u64(20 * time.second)
	for !os.exists(agent_device) && time.sys_mono_now() < deadline {
		time.sleep(50 * time.millisecond)
	}
	info := os.lstat(agent_device)!
	if info.get_filetype() != .character_device || info.uid != 0 || info.gid != 0
		|| info.mode & 0o777 != 0o600 {
		return error('guest agent device must be a root-owned character device with mode 0600')
	}
	child := C.fork()
	if child < 0 { return os.error_posix() }
	if child == 0 {
		if C.setgroups(0, unsafe { nil }) != 0 || C.setgid(1000) != 0 || C.setuid(1000) != 0 {
			C._exit(2)
		}
		fd := C.open(agent_device.str, C.O_RDWR | C.O_CLOEXEC)
		if fd >= 0 {
			C.close(fd)
			C._exit(3)
		}
		C._exit(if C.errno == C.EACCES { 0 } else { 4 })
	}
	mut status := 0
	for C.waitpid(child, &status, 0) < 0 {
		if C.errno != C.EINTR { return os.error_posix() }
	}
	if status != 0 { return error('ordinary account access check returned wait status ${status}') }
}

fn exercise() ! {
	$if amd64 {
		fd := C.open(c'/dev/com1', C.O_WRONLY)
		if fd < 0 { return os.error_posix() }
		if C.dup2(fd, 1) != 1 || C.dup2(fd, 2) != 2 {
			C.close(fd)
			return os.error_posix()
		}
		if fd > 2 { C.close(fd) }
	}
	if os.uname().sysname != 'Vinix' { return error('expected a Vinix guest') }
	verify_access()!
	child := C.fork()
	if child < 0 { return os.error_posix() }
	if child == 0 {
		os.execvp('/sbin/vinix-guest-agent', []) or { C._exit(1) }
		C._exit(2)
	}
	deadline := time.sys_mono_now() + u64(20 * time.second)
	for time.sys_mono_now() < deadline {
		status := os.read_file('/proc/${child}/status')!
		if status.contains('Uid:\t65534\t65534\t65534\t65534\n')
			&& status.contains('Gid:\t65534\t65534\t65534\t65534\n')
			&& status.contains('NoNewPrivs:\t1\n')
			&& ['CapInh', 'CapPrm', 'CapEff', 'CapAmb'].all(status.contains('\n${it}:\t0000000000000000\n')) {
			println('HWTEST CASE guest agent dropped privileges after access check')
			mut result := 0
			for C.waitpid(child, &result, 0) < 0 {
				if C.errno != C.EINTR { return os.error_posix() }
			}
			return error('agent exited with wait status ${result}')
		}
		time.sleep(50 * time.millisecond)
	}
	return error('guest agent did not drop privileges')
}

fn main() {
	exercise() or { eprintln('HWTEST FAIL vinix guest agent: ${err}') }
	for { time.sleep(time.second) }
}
