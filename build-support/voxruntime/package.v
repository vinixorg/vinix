// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module voxruntime

import os

pub fn copy_file(source string, destination string) ! {
	os.mkdir_all(os.dir(destination))!
	os.cp(os.real_path(source), destination)!
	os.chmod(destination, int(os.stat(source)!.mode & 0o777))!
}

pub fn copy_icu_data(sysroot string, guest string) ! {
	data_dir := sysroot + '/usr/share/icu'
	data := os.walk_ext(data_dir, '.dat').filter(os.file_name(it).starts_with('icudt'))
	if data.len != 1 || os.file_size(data[0]) == 0 {
		return error('expected one ICU data archive in ${data_dir}. Prepare the Vox sysroot first.')
	}
	copy_file(data[0], guest + '/usr/share/icu/' + os.file_name(data[0]))!
}

fn library(name string, roots []string) !string {
	for root in roots {
		for directory in ['usr/lib', 'lib'] {
			path := '${root}/${directory}/${name}'
			if os.is_file(path) {
				return path
			}
		}
	}
	return error('missing Vox runtime library: ${name}')
}

pub fn closure(source string, destination string, guest string, roots []string, mut copied map[string]bool) ! {
	if destination in copied {
		return
	}
	copy_file(source, destination)!
	copied[destination] = true
	llvm := os.getenv_opt('VINIX_VOX_LLVM_BIN') or { '/opt/homebrew/opt/llvm/bin' }
	info := os.exec([llvm + '/llvm-readelf', '-d', source])
	if info.exit_code != 0 {
		return error(info.output)
	}
	for line in info.output.split_into_lines() {
		if !line.contains('(NEEDED)') {
			continue
		}
		name := line.all_after('[').all_before(']')
		if name.starts_with('libX') || name.contains('xcb') || name.contains('wayland')
			|| name.starts_with('libgtk') || name.contains('sokol') {
			return error('unexpected display-server dependency: ${name}')
		}
		closure(library(name, roots)!, guest + '/usr/lib/' + name, guest, roots, mut copied)!
	}
}

pub fn package(repo string, vox string, work string, sdk string, arch string, staging string) ! {
	private := staging + '/usr/libexec/vinix-vox/root'
	if os.exists(private) {
		os.rmdir_all(private)!
	}
	roots := [work + '/glvnd', work + '/sysroot', sdk]
	mut copied := map[string]bool{}
	closure(work + '/vox', private + '/usr/bin/vox', private, roots, mut copied)!
	copy_icu_data(work + '/sysroot', private)!
	loader := '/lib/ld-musl-${arch}.so.1'
	copy_file(sdk + loader, private + loader)!
	copy_file(work + '/launcher', staging + '/usr/bin/vox')!
	copy_file(work + '/sysroot/etc/fonts/fonts.conf', private + '/etc/fonts/fonts.conf')!
	certificates := '/etc/ssl/certs/ca-certificates.crt'
	copy_file(sdk + certificates, private + certificates)!
	fonts := private + '/usr/share/fonts/vinix'
	for name in ['Roboto-Regular.ttf', 'Roboto-Bold.ttf', 'Roboto-Italic.ttf', 'Roboto-BoldItalic.ttf',
		'RobotoMono-Regular.ttf', 'RobotoMono-Bold.ttf', 'Roboto-OFL.txt', 'RobotoMono-OFL.txt'] {
		copy_file(repo + '/third_party/ui/assets/fonts/' + name, fonts + '/' + name)!
	}
	copy_file(repo + '/build-support/vox/fonts.conf', private + '/etc/fonts/vox.conf')!
	resources := {
		'adblock/engine.snapshot.bin':        'adblock.snapshot.bin'
		'adblock/engine.snapshot.json.gz':    'adblock.engine.snapshot.json.gz'
		'adblock/engine.js.gz':               'adblock.engine.js.gz'
		'libjs/intl_data/locales.dat':        'intl/locales.dat'
		'libjs/intl_collation_data/root.dat': 'intl/collation-root.dat'
	}
	for source, target in resources {
		copy_file(vox + '/' + source, private + '/usr/Resources/' + target)!
	}
	for name in ['LICENSE', 'THIRD_PARTY_NOTICES.md'] {
		copy_file(vox + '/' + name, private + '/usr/share/licenses/vox/' + name)!
	}
}
