// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module lib

fn C.dev__serial__panic_out(value u8)

fn stack_guard_byte(value u8) {
	C.dev__serial__panic_out(value)
}
