// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov

module main

import tools.accounts.accountcore

#include <grp.h>
#include <linux/capability.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

fn C.setgroups(uint, &u32) int
fn C.setresgid(u32, u32, u32) int
fn C.setresuid(u32, u32, u32) int
fn C.prctl(int, u64, u64, u64, u64) int
fn C.syscall(i64, ...voidptr) i64

// Only opening the device needs root. Drop privileges before reading even
// the first byte so that the loop and every reply worker share the same limits.
fn drop_privileges() ! {
	id := accountcore.id_nobody
	if C.prctl(C.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0
		|| C.setgroups(0, unsafe { nil }) != 0 || C.setresgid(id, id, id) != 0
		|| C.setresuid(id, id, id) != 0 {
		return error('cannot switch the guest agent to nobody')
	}
	// The v3 capset ABI takes two records of three 32-bit masks each.
	header := [u32(C._LINUX_CAPABILITY_VERSION_3), 0]!
	empty := [6]u32{}
	if C.syscall(C.SYS_capset, &header[0], &empty[0]) != 0 {
		return error('cannot clear guest agent capabilities')
	}
}
