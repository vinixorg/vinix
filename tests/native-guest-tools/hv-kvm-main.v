// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import guesthost
import os

fn run() !int {
	if os.args.len != 2 {
		return error('usage: hv-kvm-main.v /path/to/kernel')
	}
	kernel := os.real_path(os.args[1])
	if !os.is_file(kernel + '/bin/vinix') {
		return error('missing kernel binary')
	}
	state := os.join_path(os.home_dir(), '.cache', 'vinix-kvm-' + os.getpid().str())
	os.mkdir(state)!
	defer { os.rmdir_all(state) or { eprintln(err) } }
	init := guesthost.compile_init(guesthost.root() + '/tests/hypervisor/kvmguest/core.v', state,
		'x86_64', false)!
	archive := guesthost.image(init, state)!
	launch := guesthost.launch(init, archive, state, kernel, 'x86_64', true)!
	return guesthost.boot(launch.command, launch.env, state, [
		'hypervisor: memory fixture; VM entry disabled',
		'VINIX KVM DESCRIPTOR ABI: PASS',
	], ['KVM API FAIL', 'KERNEL PANIC'], 180, true)!
}

fn main() {
	exit(run() or {
		eprintln(err)
		1
	})
}
