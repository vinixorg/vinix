// SPDX-License-Identifier: GPL-2.0-or-later
module main

import guesthost
import os

fn main() {
	if os.args.len != 4 || os.args[1] != 'x86_64' || os.exists(os.args[3]) {
		eprintln('Usage: run-legacyfs.v x86_64 KERNEL-DIR FRESH-STATE-DIR')
		exit(2)
	}
	source := guesthost.root() + '/tests/linux-compat/legacyfsfixture/core.v'
	exit(guesthost.guest(source, '', os.args[3], os.args[2], os.args[1],
		['LINUX LEGACYFS PASS'], ['LINUX LEGACYFS FAIL'], false, true, 300, guesthost.GuestOptions{}) or {
		eprintln(err)
		exit(1)
	})
}
