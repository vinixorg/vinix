// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov

module partition

fn test_gpt_last_sector_is_inclusive_and_invalid_ranges_are_rejected() {
	assert gpt_sector_count(2048, 133119, 135168)? == 131072
	assert gpt_sector_count(17, 17, 18)? == 1
	assert gpt_sector_count(0, 0, 1)? == 1
	if _ := gpt_sector_count(18, 17, 20) {
		assert false
	}
	if _ := gpt_sector_count(0, 20, 20) {
		assert false
	}
	if _ := gpt_sector_count(0, u64(-1), u64(-1)) {
		assert false
	}
	if _ := gpt_sector_count(0, 0, 0) {
		assert false
	}
}

fn test_gpt_table_sector_rounding_and_entry_stride() {
	standard := gpt_table(512, 512 * 100, 2, 34, 128, 128)?
	assert standard.bytes == 16384
	assert standard.entry_offset(127) == 16256
	wide := gpt_table(4096, 4096 * 20, 2, 4, 17, 256)?
	assert wide.bytes == 8192
	assert wide.entry_offset(16) == 4096
	maximum := gpt_table(512, 512 * 4096, 2, 2050, 8192, 128)?
	assert maximum.bytes == 1024 * 1024
}

fn test_gpt_table_rejects_invalid_geometry_before_allocation() {
	for sector in [u64(0), 256, 768, 131072] {
		assert !valid_sector_size(sector)
	}
	for stride in [u32(0), 64, 192] {
		if _ := gpt_table(512, 512 * 100, 2, 34, 1, stride) {
			assert false
		}
	}
	for count in [u32(0), 8193, u32(-1)] {
		if _ := gpt_table(512, u64(-1), 2, u64(1) << 31, count, 128) {
			assert false
		}
	}
	for start in [u64(0), 1, 3, 34, u64(-1)] {
		if _ := gpt_table(512, 512 * 100, start, 34, 128, 128) {
			assert false
		}
	}
	if _ := gpt_table(512, 512 * 34 - 1, 2, 34, 128, 128) {
		assert false
	}
}
