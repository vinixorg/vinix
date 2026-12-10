// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import crypto.sha256
import json2
import ohmyzshprovenance
import os
import sourcecommand
import tarcore

const pinned_commit = 'c6e66edee824d83e84473ec666917b58323630df'
const pinned_archive = '200d79c1fa0784107cd897db96c7823ecae4cec332026a7f4471568fc59db519'
const package_paths = [ohmyzshprovenance.entrypoint_path, ohmyzshprovenance.source_notice_path,
	ohmyzshprovenance.notice_path, ohmyzshprovenance.receipt_path]!

struct Manifest {
	image Image
}

struct Image {
	oh_my_zsh       ?ohmyzshprovenance.Layer
	license_notices []string
}

fn invoke(argv []string, env map[string]string, log string, expected_status int) !string {
	result := sourcecommand.capture(argv, env, 90, 1024 * 1024, unsafe { nil })!
	os.write_file(log, result.stdout + result.stderr)!
	if result.status != expected_status {
		return error('${os.file_name(argv[0])} returned ${result.status} instead of ${expected_status}; see ${log}')
	}
	return result.stdout + result.stderr
}

fn digest(path string) !string {
	return sha256.sum(os.read_bytes(path)!).hex()
}

fn verify_stage(stage string, entrypoint string, notice string) !string {
	text := os.read_file(stage + ohmyzshprovenance.receipt_path)!
	matched := ohmyzshprovenance.match_image(text, {
		ohmyzshprovenance.entrypoint_path:    digest(stage + ohmyzshprovenance.entrypoint_path)!
		ohmyzshprovenance.notice_path:        digest(stage + ohmyzshprovenance.notice_path)!
		ohmyzshprovenance.source_notice_path: digest(stage + ohmyzshprovenance.source_notice_path)!
	})!
	if matched.source.commit != pinned_commit || matched.source.archive_sha256 != pinned_archive
		|| matched.source.entrypoint_sha256 != entrypoint || matched.source.license_sha256 != notice {
		return error('the packaged receipt differs from the independent upstream archive inspection')
	}
	return text
}

fn verify_install(stager string, upstream string, state string, entrypoint string, notice string) ! {
	stage := os.join_path(state, 'independent staged root')
	cache := os.join_path(state, 'download cache')
	os.mkdir_all(stage + '/bin')!
	os.mkdir_all(stage + '/etc/zsh')!
	os.symlink('/bin/sh', stage + '/bin/zsh')!
	os.write_file(stage + '/etc/zsh/zprofile', '# shell presence fixture\n')!
	env := {
		...os.environ()
		'OH_MY_ZSH_REF':    pinned_commit
		'OH_MY_ZSH_SHA256': pinned_archive
		'OH_MY_ZSH_URL':    'file://${upstream}'
	}
	invoke([stager, stage, cache], env, state + '/cold.log', 0)!
	before := verify_stage(stage, entrypoint, notice)!
	if before.contains('file://') {
		return error('private acquisition URL leaked into the receipt')
	}
	archive := cache + '/oh-my-zsh-${pinned_commit}.tar.gz'
	if digest(archive)! != pinned_archive {
		return error('cold cache file did not match the archive pin')
	}
	mut offline := env.clone()
	offline['OH_MY_ZSH_URL'] = 'file:///no-network-fixture'
	invoke([stager, stage, cache], offline, state + '/warm.log', 0)!
	if verify_stage(stage, entrypoint, notice)! != before {
		return error('cold and warm receipts differ')
	}
	mut modified := os.read_bytes(archive)!
	modified[modified.len / 2] ^= 1
	os.write_file_array(archive, modified)!
	rejected := invoke([stager, stage, cache], offline, state + '/damaged.log', 1)!
	if !rejected.contains('archive checksum mismatch') || verify_stage(stage, entrypoint, notice)! != before
		|| digest(archive)! != sha256.sum(modified).hex() || os.ls(stage + '/root')!.any(it.starts_with('.oh-my-zsh.')) {
		return error('damaged cache was not refused with the previous stage and cache intact')
	}
}

fn assemble(stage string, directory string, mode string, env map[string]string) !string {
	iso_root := directory + '/image'
	os.mkdir_all(iso_root + '/boot')!
	mut archive := tarcore.create_gzip(iso_root + '/boot/initramfs.tar.gz')!
	defer { archive.close() }
	for path in package_paths {
		if mode == 'historic' && path in [ohmyzshprovenance.receipt_path,
			ohmyzshprovenance.notice_path]! {
			continue
		}
		mut data := os.read_bytes(stage + path)!
		if mode == 'changed-notice' && path == ohmyzshprovenance.notice_path { data << u8(0) }
		archive.add(tarcore.Member{ name: path[1..], size: data.len }, data)!
	}
	archive.finish()!
	archive.close_checked()!
	iso := directory + '/fixture.iso'
	invoke(['xorriso', '-as', 'mkisofs', '-o', iso, iso_root], env, directory + '/assembly.log', 0)!
	return iso
}

fn verify_iso(manifest_tool string, arch string, stage string, directory string, mode string, receipt string) ! {
	env := os.environ()
	iso := assemble(stage, directory, mode, env)!
	root := os.real_path(os.join_path(os.dir(@FILE), '..', '..'))
	git := os.find_abs_path_of_executable('git')!
	commit := invoke([git, '-C', root, 'rev-parse', 'HEAD'], env, directory + '/revision.log', 0)!.trim_space()
	compiler := os.find_abs_path_of_executable(os.getenv_opt('V') or { 'v' })!
	args := [manifest_tool, 'record', iso, arch, 'iso-preview-2026-12-03', 'preview',
		'https://github.com/vinixorg/vinix', root, commit, root + '/third_party/ui', compiler]
	if mode == 'changed-notice' {
		output := invoke(args, env, directory + '/rejected.log', 1)!
		if !output.contains('Oh My Zsh license differs from its source receipt') {
			return error('the changed license was not rejected by provenance verification')
		}
		return
	}
	path := directory + '/manifest.json'
	text := invoke(args, env, path, 0)!
	manifest := json2.decode[Manifest](text)!
	if mode == 'historic' {
		if manifest.image.oh_my_zsh != none {
			return error('historical image unexpectedly acquired source provenance')
		}
	} else {
		layer := manifest.image.oh_my_zsh or { return error('source provenance missing from manifest') }
		if layer.receipt_sha256 != sha256.hexhash(receipt) || layer.source.commit != pinned_commit
			|| ohmyzshprovenance.notice_path !in manifest.image.license_notices {
			return error('source provenance or public notice missing from manifest')
		}
	}
	invoke([manifest_tool, 'verify', iso, path], env, directory + '/verify.log', 0)!
}

fn qualify(stager string, manifest_tool string, upstream string, arm string, x86 string, state string) ! {
	os.mkdir(state)!
	if digest(upstream)! != pinned_archive { return error('wrong upstream archive') }
	prefix := 'ohmyzsh-${pinned_commit}'
	env := os.environ()
	license := invoke(['tar', '-xOzf', upstream, '${prefix}/LICENSE.txt'], env, state + '/upstream-license.txt', 0)!
	startup := invoke(['tar', '-xOzf', upstream, '${prefix}/oh-my-zsh.sh'], env, state + '/upstream-startup.sh', 0)!
	entrypoint := sha256.hexhash(startup)
	notice := sha256.hexhash(license)
	verify_install(stager, upstream, state, entrypoint, notice)!
	arm_receipt := verify_stage(arm, entrypoint, notice)!
	x86_receipt := verify_stage(x86, entrypoint, notice)!
	if arm_receipt != x86_receipt {
		return error('the two production stages produced different receipts')
	}
	verify_iso(manifest_tool, 'aarch64', arm, state + '/aarch64', 'current', arm_receipt)!
	verify_iso(manifest_tool, 'x86_64', x86, state + '/x86_64', 'current', x86_receipt)!
	verify_iso(manifest_tool, 'aarch64', arm, state + '/historical', 'historic', '')!
	verify_iso(manifest_tool, 'x86_64', x86, state + '/changed-notice', 'changed-notice', x86_receipt)!
	println('Oh My Zsh provenance passed cold and warm staging, damaged cache refusal, both ISO architectures, historical media, and changed notice refusal')
}

fn main() {
	if os.args.len != 7 {
		eprintln('usage: iso-oh-my-zsh-provenance STAGER MANIFEST_TOOL PINNED_TAR ARM_STAGE X86_STAGE NEW_STATE')
		exit(2)
	}
	qualify(os.args[1], os.args[2], os.args[3], os.args[4], os.args[5], os.args[6]) or {
		eprintln(err)
		exit(1)
	}
}
