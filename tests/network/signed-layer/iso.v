// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import apkprovenance
import crypto.sha256
import json2
import os

struct NetworkManifest {
	image NetworkImage
}

struct NetworkImage {
	alpine_network ?apkprovenance.Layer
}

fn command(args []string) !string {
	result := os.exec(args)
	if result.exit_code != 0 {
		return error('${args[0]} failed: ${result.output}')
	}
	return result.output
}

fn qualify_iso(args []string) ! {
	if args.len != 5 || args[1] !in ['aarch64', 'x86_64'] {
		return error('usage: signed-layer --iso IMAGE_MANIFEST aarch64|x86_64 BUILD NEW_STATE SOURCE_REVISION')
	}
	manifest_tool := os.abs_path(args[0])
	arch := args[1]
	build := os.abs_path(args[2])
	state := os.abs_path(args[3])
	os.mkdir(state)!
	staging := build + '/staging'
	root := state + '/tree'
	os.mkdir_all(root + '/boot')!
	command(['env', 'COPYFILE_DISABLE=1', 'tar', '--format=ustar', '-czf',
		root + '/boot/initramfs.tar.gz', '-C', staging, '.'])!
	iso := state + '/network-layer.iso'
	os.write_file(state + '/assembly.log', command(['xorriso', '-as', 'mkisofs', '-o', iso, root])!)!
	checkout := command(['git', 'rev-parse', '--show-toplevel'])!.trim_space()
	commit := command(['git', 'rev-parse', '--verify', args[4] + '^{commit}'])!.trim_space()
	compiler := os.find_abs_path_of_executable('v')!
	record := [manifest_tool, 'record', iso, arch, 'iso-preview-2026-12-03', 'preview',
		'https://github.com/vinixorg/vinix', checkout, commit, checkout + '/third_party/ui', compiler]
	content := command(record)!
	if content != command(record)! {
		return error('network image inventory changed on repeat capture')
	}
	manifest := state + '/manifest.json'
	os.write_file(manifest, content)!
	print(command([manifest_tool, 'verify', iso, manifest])!)
	layer := json2.decode[NetworkManifest](content)!.image.alpine_network or {
		return error('missing Alpine network provenance in ${arch} image')
	}
	receipt := os.read_file(staging + apkprovenance.network_receipt_path)!
	selection := os.read_file(build + '/packages')!
	if layer.receipt_sha256 != sha256.hexhash(receipt) || layer.packages.len != selection.split_into_lines().len {
		return error('ISO provenance differs from the staged ${arch} package receipt')
	}
	mut total_matches := 0
	for entry in layer.packages {
		data := os.read_bytes(build + '/downloads/' + entry.package.archive)!
		if sha256.sum(data).hex() != entry.package.archive_sha256 {
			return error('ISO provenance differs from the verified input ${entry.package.archive}')
		}
		total_matches += entry.matching_files.len
	}
	for name, path in {
		'openssh-server-pam': '/usr/sbin/sshd.pam'
		'git':                '/usr/bin/git'
		'curl':               '/usr/bin/curl'
		'iputils-ping':       '/bin/ping'
	} {
		if !layer.packages.any(it.package.name == name && it.package.license != ''
			&& it.package.aports_commit.len == 40 && path in it.matching_files) {
			return error('ISO did not match ${path} to its licensed APK')
		}
	}
	println('PASS ${arch} unbooted ISO matched ${total_matches} files to ${layer.packages.len} authenticated APKs')
}
