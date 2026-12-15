// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module partition

// GPT's last LBA is inclusive. Dropping its final sector makes a filesystem
// which fills its partition appear larger than the exposed block device.
fn gpt_sector_count(first u64, last u64, disk_sectors u64) ?u64 {
	if first > last || last >= disk_sectors { return none }
	return last - first + 1
}

// The primary table is read into one buffer. Bound its size to 1 MiB.
const gpt_max_table_bytes = u64(1024 * 1024)

struct GPTTable {
	bytes  u64
	stride u64
}

fn (table GPTTable) entry_offset(index int) u64 {
	return u64(index) * table.stride
}

fn valid_sector_size(bytes u64) bool {
	return bytes >= 512 && bytes <= 65536 && (bytes & (bytes - 1)) == 0
}

fn gpt_table(sector u64, disk_bytes u64, start u64, first_usable u64, count u32, stride u32) ?GPTTable {
	// UEFI entries are 128 * 2^n bytes. Both factors are 32-bit, so
	// the product fits in u64 even before enforcing the buffer limit.
	if !valid_sector_size(sector) || count == 0 || stride < 128 || (stride & (stride - 1)) != 0 {
		return none
	}
	bytes := u64(count) * u64(stride)
	if bytes > gpt_max_table_bytes {
		return none
	}
	sectors := (bytes + sector - 1) / sector
	// The primary table follows the protective MBR and the GPT header.
	if start < 2 || first_usable > disk_bytes / sector || start >= first_usable
		|| sectors > first_usable - start {
		return none
	}
	return GPTTable{
		bytes:  sectors * sector
		stride: stride
	}
}
