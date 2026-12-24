// SPDX-License-Identifier: GPL-2.0-or-later
module fs

import lib

// Linux sysfs(2) numbers filesystem types in /proc/filesystems order.
// Keep the optional block driver last so the other indices stay stable.
const nodev_types = ['tmpfs', 'proc', 'sysfs', 'devtmpfs', 'cgroup2', 'devpts', 'overlay']!
const block_types = ['ext2', 'ext4', 'btrfs']!

fn filesystem_type_count() int {
	return nodev_types.len + block_types.len - int(btrfs_mount == unsafe { nil })
}

fn filesystem_type_name(index int) string {
	if index < nodev_types.len {
		return nodev_types[index]
	}
	return block_types[index - nodev_types.len]
}

fn filesystem_types_text() string {
	mut text := unsafe { &lib.Text(C.vinix_stack_alloc(sizeof(lib.Text))) }
	unsafe { *text = lib.new_text(128) }
	for index in 0 .. filesystem_type_count() {
		if index < nodev_types.len {
			text.add('nodev')
		}
		text.add('\t')
		text.add(filesystem_type_name(index))
		text.add('\n')
	}
	return lib.finish_text(*text)
}
