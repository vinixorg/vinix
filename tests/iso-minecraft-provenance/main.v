// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import apkprovenance
import crypto.sha256
import json2
import os
import tarcore

const gcompat_path = '/lib/libgcompat.so.0'
const alias_path = '/lib/libc.so.6'
const renderer_path = '/usr/lib/gallium-pipe/pipe_swrast.so'
const replaced_path = '/usr/lib/libfreetype.so.6.20.2'
const java_path = '/usr/lib/jvm/java-25-openjdk/bin/java'

struct Image {
	alpine_minecraft ?apkprovenance.Layer
	alpine_java      ?apkprovenance.Layer
}

struct Manifest {
	image Image
}

fn command(args []string) !string {
	result := os.exec(args)
	if result.exit_code != 0 { return error('${args[0]} failed: ${result.output}') }
	return result.output
}

fn add_file(mut archive tarcore.Writer, path string, data []u8) ! {
	archive.add(tarcore.Member{ name: path[1..], size: data.len, mode: 0o644 }, data)!
}

fn qualify(manifest_tool string, staging string, java_stage string, state string) ! {
	if os.exists(state) || os.is_link(state) { return error('expected a fresh state directory') }
	receipt := os.read_file(staging + apkprovenance.minecraft_receipt_path)!
	java_receipt := os.read_file(java_stage + apkprovenance.java_receipt_path)!
	if os.is_link(staging + alias_path) || os.exists(staging + '/usr/share/minecraft') {
		return error('expected the separate Alpine-only stage with its materialized alias')
	}
	root := os.join_path(state, 'root')
	os.mkdir_all(os.join_path(root, 'boot'))!
	mut archive := tarcore.create_gzip(os.join_path(root, 'boot', 'initramfs.tar.gz'))!
	defer { archive.close() }
	mut digests := map[string]string{}
	for path in [gcompat_path, alias_path, renderer_path, replaced_path, java_path] {
		data := os.read_bytes((if path == java_path { java_stage } else { staging }) + path)!
		if data.len < 20 || data[..6] != [u8(0x7f), `E`, `L`, `F`, 2, 1]
			|| data[18] != 183 || data[19] != 0 {
			return error('staged file is not an AArch64 ELF: ${path}')
		}
		digests[path] = sha256.sum(data).hex()
		if path == replaced_path {
			add_file(mut archive, path, 'a later overlay replaced this library'.bytes())!
		} else {
			add_file(mut archive, path, data)!
		}
	}
	if digests[gcompat_path] != digests[alias_path] {
		return error('the materialized alias differs from gcompat')
	}
	staged := apkprovenance.match_image(receipt, 'aarch64', digests)!
	if !staged.packages.any(it.package.name == 'freetype' && replaced_path in it.matching_files) {
		return error('expected to overwrite a staged regular file from an APK')
	}
	digests[replaced_path] = sha256.hexhash('a later overlay replaced this library')
	expected := apkprovenance.match_image(receipt, 'aarch64', digests)!
	expected_java := apkprovenance.match_image(java_receipt, 'aarch64', digests)!
	if !expected.packages.any(it.package.name == 'gcompat' && it.package.license == 'NCSA'
		&& gcompat_path in it.matching_files) || !expected.packages.any(it.package.name == 'mesa'
		&& it.package.license != '' && renderer_path in it.matching_files)
		|| expected.packages.any(alias_path in it.matching_files || replaced_path in it.matching_files
			|| java_path in it.matching_files) || !expected_java.packages.any(java_path in it.matching_files) {
		return error('expected the licensed support files and separate Java attribution')
	}
	add_file(mut archive, apkprovenance.minecraft_receipt_path, receipt.bytes())!
	add_file(mut archive, apkprovenance.java_receipt_path, java_receipt.bytes())!
	archive.finish()!
	archive.close_checked()!
	checkout := command(['git', 'rev-parse', '--show-toplevel'])!.trim_space()
	commit := command(['git', 'rev-parse', 'HEAD'])!.trim_space()
	compiler := os.find_abs_path_of_executable('v')!
	iso := os.join_path(state, 'minecraft-runtime.iso')
	os.write_file(os.join_path(state, 'assembly.log'), command(['xorriso', '-as', 'mkisofs', '-o',
		iso, root])!)!
	args := [manifest_tool, 'record', iso, 'aarch64', 'iso-preview-2026-12-03', 'preview',
		'https://github.com/vinixorg/vinix', checkout, commit, checkout + '/third_party/ui', compiler]
	content := command(args)!
	if content != command(args)! { return error('image inventory changed on repeat capture') }
	image := json2.decode[Manifest](content)!.image
	minecraft := image.alpine_minecraft or { return error('missing Minecraft support receipt') }
	java := image.alpine_java or { return error('missing OpenJDK receipt') }
	if minecraft != expected || java != expected_java {
		return error('image inventory differs from the separate expected package matches')
	}
	manifest := os.join_path(state, 'image.json')
	os.write_file(manifest, content)!
	print(command([manifest_tool, 'verify', iso, manifest])!)
	println('Matched gcompat and the software renderer to ${minecraft.packages.len} recorded APK inputs, excluded the alias and overwritten library, and matched OpenJDK separately.')
}

fn main() {
	if os.args.len != 5 {
		eprintln('Usage: iso-minecraft-provenance IMAGE_MANIFEST ALPINE_STAGING JAVA_STAGING NEW_STATE_DIR')
		exit(2)
	}
	qualify(os.args[1], os.args[2], os.args[3], os.args[4]) or {
		eprintln(err)
		exit(1)
	}
}
