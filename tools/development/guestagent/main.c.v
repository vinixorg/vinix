// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov

module main

import os
import time
import tools.accounts.networkinterfaces

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

fn C.fork() int
fn C.poll(&C.pollfd, u64, int) int
fn C.waitpid(int, &int, int) int
fn C._exit(int)

struct C.pollfd {
pub mut:
	fd      int
	events  i16
	revents i16
}

const device_path = '/dev/vinix-qga'

fn open_device() !int {
	if os.geteuid() != 0 {
		return error('the guest agent needs permission to open ${device_path}')
	}
	fd := unsafe { C.open(device_path.str, C.O_RDWR | C.O_NONBLOCK | C.O_CLOEXEC | C.O_NOFOLLOW) }
	if fd < 0 { return error('cannot open ${device_path}. ${os.last_error()}') }
	mut info := C.stat{}
	if C.fstat(fd, &info) != 0 || info.st_uid != 0 || info.st_gid != 0
		|| u32(info.st_mode) & 0o177777 != (u32(C.S_IFCHR) | 0o600) {
		C.close(fd)
		return error('the guest agent requires a root-owned character device with mode 0600')
	}
	return fd
}

fn wait_events(fd int, events int, millis int) !i16 {
	mut waiting := C.pollfd{ fd: fd, events: i16(events) }
	if C.poll(&waiting, 1, millis) < 0 {
		if C.errno == C.EINTR { return 0 }
		return os.error_posix()
	}
	if waiting.revents & (C.POLLERR | C.POLLNVAL) != 0 {
		return error('guest agent transport is unavailable')
	}
	return waiting.revents
}

fn write_reply(fd int, text string) ! {
	deadline := time.ticks() + 2000
	mut at := 0
	for at < text.len && time.ticks() < deadline {
		count := unsafe { C.write(fd, text.str + at, uint(text.len - at)) }
		if count > 0 {
			at += int(count)
			continue
		}
		if count == 0 || C.errno == C.ENOTCONN || C.errno == C.EPIPE {
			return
		}
		if C.errno == C.EAGAIN {
			if wait_events(fd, C.POLLOUT, 100)! & C.POLLHUP != 0 { return }
		} else if C.errno != C.EINTR {
			return os.error_posix()
		}
	}
	// The next client resynchronizes if its predecessor left a partial reply.
}

fn respond(fd int, input &Input) ! {
	// The static guest build uses -gc none. Keep the transport loop on fixed
	// buffers and reclaim the JSON and kernel-inventory allocations on exit.
	worker := C.fork()
	if worker < 0 { return os.error_posix() }
	if worker == 0 {
		text := unsafe { tos(&input.data[0], input.used) }
		write_reply(fd, reply(text, networkinterfaces.read)) or { C._exit(1) }
		C._exit(0)
	}
	mut status := 0
	for C.waitpid(worker, &status, 0) < 0 {
		if C.errno != C.EINTR { return os.error_posix() }
	}
	if status != 0 { return error('guest agent reply worker failed') }
}

fn serve(fd int) ! {
	mut input := Input{}
	mut bytes := [4096]u8{}
	for {
		count := C.read(fd, &bytes[0], u64(bytes.len))
		if count < 0 {
			if C.errno == C.EINTR { continue }
			if C.errno == C.EAGAIN {
				wait_events(fd, C.POLLIN, -1)!
				continue
			}
			return os.error_posix()
		}
		if count == 0 {
			input.clear()
			// A disconnected host leaves the open port at EOF until another
			// client attaches. Keep the exclusive descriptor while waiting.
			wait_events(fd, C.POLLIN, 0)!
			time.sleep(50 * time.millisecond)
			continue
		}
		for i in 0 .. int(count) {
			if input.push(bytes[i]) {
				respond(fd, &input)!
				input.clear()
			}
		}
	}
}

fn run() ! {
	if os.args.len != 1 {
		return error('Usage: vinix-guest-agent')
	}
	fd := open_device()!
	defer { C.close(fd) }
	$if linux {
		drop_privileges()!
		os.signal_ignore(.pipe)
		serve(fd)!
	} $else {
		return error('the guest agent requires Vinix')
	}
}

fn main() {
	run() or {
		eprintln(err)
		exit(1)
	}
}
