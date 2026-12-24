// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module dart

import memory

struct DisplayHandoff {
mut:
	active         bool
	private_root   bool
	changed_enable bool
	enabled        bool
	tcr            u32
	ttbr           u32
	edits          &DisplayTableEdit = unsafe { nil }
}

// Firmware can leave two streams sharing a table. Remember precisely which
// leaf descriptors this stream installed, and which parent it published.
struct DisplayTableEdit {
mut:
	next           &DisplayTableEdit = unsafe { nil }
	index          u64
	table          u64
	parent_before  u64
	parent_live    u64
	leaves_retired bool
	leaves         [dart_l2_entries]u64
}

fn (d &DART) stream_mask() u32 {
	return u32(1) << d.stream_id
}

fn (d &DART) stream_tcr() u32 {
	return dart_tcr + u32(d.stream_id) * 4
}

fn (d &DART) stream_ttbr() u32 {
	return dart_ttbr_base + u32(d.stream_id) * dart_ttbrs_per_stream * 4
}

fn (d &DART) encoded_root() u32 {
	return u32(u64(d.l1_table) >> dart_ttbr_shift) | dart_ttbr_valid
}

@[unsafe]
fn (d &DART) display_edit(index u64) &DisplayTableEdit {
	mut edit := d.display.edits
	for edit != unsafe { nil } {
		if edit.index == index { return edit }
		edit = edit.next
	}
	return unsafe { nil }
}

fn (mut d DART) record_display_edit(index u64, slot u64, parent u64, table u64,
	existing u64, leaf u64) bool {
	// Adopt blank slots only. An invalid descriptor can still contain state
	// that belongs to the previous firmware owner.
	if existing != 0 { return false }
	mut edit := unsafe { d.display_edit(index) }
	if edit == unsafe { nil } {
		edit = unsafe { &DisplayTableEdit(memory.malloc_packed_fallible(sizeof(DisplayTableEdit))) }
		if edit == unsafe { nil } { return false }
		unsafe { C.memset(edit, 0, sizeof(DisplayTableEdit)) }
		edit.next = d.display.edits
		edit.index = index
		edit.table = table
		edit.parent_before = parent
		edit.parent_live = if parent & dart_pte_valid != 0 {
			parent
		} else {
			table | dart_pte_valid
		}
		d.display.edits = edit
	}
	if edit.table != table { return false }
	edit.leaves[slot] = leaf
	return true
}

fn (d &DART) forget_display_leaf(index u64, slot u64) {
	mut edit := unsafe { d.display_edit(index) }
	if edit != unsafe { nil } { edit.leaves[slot] = 0 }
}

// The firmware owner must be quiesced and every AP caller excluded before
// entering here. Clear both streams' leaves before removing either stream's
// tables, since a table installed by one stream may serve both.
pub fn (mut d DART) retire_display_leaves() bool {
	d.lock.acquire()
	defer { d.lock.release() }
	root := unsafe { &u64(u64(d.l1_table) + higher_half) }
	mut cursor := d.display.edits
	for cursor != unsafe { nil } {
		mut edit := cursor
		cursor = edit.next
		if edit.leaves_retired { continue }
		if unsafe { root[edit.index] } != edit.parent_live { return false }
		mut table := unsafe { &u64(edit.table + higher_half) }
		for i, leaf in edit.leaves {
			if leaf == 0 { continue }
			if unsafe { table[i] } != leaf { return false }
			unsafe { table[i] = 0 }
			edit.leaves[i] = 0
		}
		edit.leaves_retired = true
	}
	return true
}

pub fn (mut d DART) restore_display_tables() bool {
	d.lock.acquire()
	defer { d.lock.release() }
	if !d.display.active { return true }
	if !d.display.private_root && (d.read_reg(d.stream_ttbr()) != d.display.ttbr
		|| d.read_reg(d.stream_tcr()) != d.display.tcr) {
		return false
	}
	mut root := unsafe { &u64(u64(d.l1_table) + higher_half) }
	mut cursor := d.display.edits
	for cursor != unsafe { nil } {
		edit := cursor
		cursor = edit.next
		if !edit.leaves_retired { return false }
		if edit.parent_before == edit.parent_live { continue }
		current := unsafe { root[edit.index] }
		if current == edit.parent_before { continue }
		if current != edit.parent_live { return false }
		table := unsafe { &u64(edit.table + higher_half) }
		for i in 0 .. dart_l2_entries {
			if unsafe { table[i] } != 0 { return false }
		}
		unsafe { root[edit.index] = edit.parent_before }
	}
	if d.display.private_root && !d.restore_display_root() { return false }
	if d.display.changed_enable {
		d.write_reg(dart_enabled_streams, d.read_reg(dart_enabled_streams) & ~d.stream_mask())
		if d.read_reg(dart_enabled_streams) & d.stream_mask() != 0 { return false }
	}
	return true
}

fn (mut d DART) restore_display_root() bool {
	ttbr := d.stream_ttbr()
	tcr := d.stream_tcr()
	current := d.read_reg(ttbr)
	if current == d.display.ttbr && d.read_reg(tcr) == d.display.tcr {
		return true
	}
	if current != d.encoded_root() && current != d.display.ttbr { return false }
	d.write_reg(tcr, 0)
	if d.read_reg(tcr) != 0 { return false }
	d.write_reg(ttbr, d.display.ttbr)
	if d.read_reg(ttbr) != d.display.ttbr { return false }
	d.write_reg(tcr, d.display.tcr)
	return d.read_reg(tcr) == d.display.tcr
}

// Invalidate every SID on this T8020 DART. A firmware stream may have cached
// walks through a table shared with PIODMA. No table or backing is returned
// to the allocator before all invalidations finish and the old kernel exits.
pub fn (mut d DART) invalidate_display_tables() bool {
	if !d.display.active { return true }
	d.lock.acquire()
	defer { d.lock.release() }
	return d.invalidate_streams(0xffff)
}
