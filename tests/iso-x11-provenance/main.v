// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import apkprovenance
import crypto.sha256
import json2
import os
import tarcore

const xauth_path = '/usr/bin/xauth'
const xclock_path = '/usr/bin/xclock'
const gl_path = '/usr/lib/libGL.so.1.2.0'
const x11_source_path = '/usr/share/vinix/provenance/x11-sources.json'
const x11_source_notices = ['/usr/share/licenses/xorg-server/COPYING',
	'/usr/share/licenses/xf86-video-fbdev/COPYING']!

struct Member {
	path   string
	type   string
	sha256 string
}

struct X11Source {
	license_path   string
	license_sha256 string
}

struct X11Sources {
	format  int
	sources []X11Source
}

struct ProvenanceImage {
	alpine_x11            apkprovenance.Layer
	alpine_x11_legacy_glx apkprovenance.Layer
	license_notices      []string
	members              []Member
}

struct ProvenanceManifest {
	image ProvenanceImage
}

fn command(executable string, args []string) !string {
	mut child := os.new_process(executable)
	defer { child.close() }
	child.set_args(args)
	child.set_redirect_stdio_merged()
	child.run()
	output := child.stdout_slurp()
	child.wait()
	if child.code != 0 { return error('${os.file_name(executable)} failed: ${output}') }
	return output
}

fn fixture_archive(path string, staging string, include_sources bool) ! {
	mut archive := tarcore.create_gzip(path)!
	defer { archive.close() }
	mut members := [xauth_path, gl_path, apkprovenance.x11_receipt_path,
		apkprovenance.x11_legacy_glx_receipt_path]
	if include_sources {
		members << x11_source_path
		for notice in x11_source_notices { members << notice }
	}
	for name in members {
		bytes := os.read_bytes(staging + name)!
		archive.add(tarcore.Member{ name: name[1..], size: bytes.len }, bytes)!
	}
	replacement := 'fixture replacement for xclock'.bytes()
	archive.add(tarcore.Member{ name: xclock_path[1..], size: replacement.len }, replacement)!
	archive.finish()!
	archive.close_checked()!
}

fn verify_source_inventory(staging string, image ProvenanceImage) ! {
	text := os.read_file(staging + x11_source_path)!
	sources := json2.decode[X11Sources](text)!
	if sources.format != 1 || sources.sources.len != x11_source_notices.len {
		return error('invalid X11 source receipt')
	}
	mut expected := {x11_source_path: sha256.hexhash(text)}
	for i, notice in x11_source_notices {
		license := sha256.sum(os.read_bytes(staging + notice)!).hex()
		if sources.sources[i].license_path != notice || sources.sources[i].license_sha256 != license
			|| notice !in image.license_notices {
			return error('X11 source and ISO inventory must both identify the staged COPYING file: ${notice}')
		}
		expected[notice] = license
	}
	for member in image.members {
		if digest := expected[member.path] {
			if member.type != 'file' || member.sha256 != digest {
				return error('wrong X11 source provenance file digest: ${member.path}')
			}
			expected.delete(member.path)
		}
	}
	if expected.len != 0 { return error('missing X11 source provenance files: ${expected.keys()}') }
	println('ISO inventory binds the source receipt and both COPYING notices')
}

fn verify_layer(layer apkprovenance.Layer, receipt string, mirror string, matches map[string][]string) ! {
	if layer.receipt_sha256 != sha256.hexhash(receipt) || layer.mirror != mirror {
		return error('wrong receipt bytes or mirror for ${mirror}')
	}
	mut seen := 0
	for item in layer.packages {
		if wanted := matches[item.package.name] {
			if item.matching_files != wanted || item.package.license == '' {
				return error('unexpected package matches or license for ${item.package.name}')
			}
			seen++
		}
	}
	if seen != matches.len { return error('missing package in ${mirror} provenance') }
}

fn qualify(manifest_tool string, architecture string, staging string, state string, require_sources bool) ! {
	if architecture !in ['aarch64', 'x86_64'] || os.exists(state) {
		return error('expected a supported architecture and a new state directory')
	}
	xorriso := os.find_abs_path_of_executable('xorriso')!
	git := os.find_abs_path_of_executable('git')!
	compiler := os.find_abs_path_of_executable('v')!
	root := command(git, ['rev-parse', '--show-toplevel'])!.trim_space()
	commit := command(git, ['rev-parse', 'HEAD'])!.trim_space()
	iso_root := os.join_path(state, 'iso-root')
	os.mkdir_all(os.join_path(iso_root, 'boot'))!
	include_sources := require_sources || os.exists(staging + x11_source_path)
	fixture_archive(os.join_path(iso_root, 'boot', 'initramfs.tar.gz'), staging, include_sources)!
	iso := os.join_path(state, 'x11-provenance.iso')
	assembly_log := command(xorriso, ['-as', 'mkisofs', '-o', iso, iso_root])!
	os.write_file(os.join_path(state, 'assembly.log'), assembly_log)!
	args := ['record', iso, architecture, 'iso-preview-2026-12-01', 'preview',
		'https://github.com/vinixorg/vinix', root, commit, root + '/third_party/ui', compiler]
	text := command(manifest_tool, args)!
	if text != command(manifest_tool, args)! {
		return error('image manifest changed on repeat capture')
	}
	manifest_path := os.join_path(state, 'manifest.json')
	os.write_file(manifest_path, text)!
	compiled := json2.decode[ProvenanceManifest](text)!.image
	verify_layer(compiled.alpine_x11, os.read_file(staging + apkprovenance.x11_receipt_path)!,
		'https://dl-cdn.alpinelinux.org/alpine/v3.21', {
			'xauth':   [xauth_path]
			'xclock':  []string{}
			'mesa-gl': []string{}
		})!
	verify_layer(compiled.alpine_x11_legacy_glx,
		os.read_file(staging + apkprovenance.x11_legacy_glx_receipt_path)!,
		'https://dl-cdn.alpinelinux.org/alpine/v3.20', {
			'mesa-gl': [gl_path]
		})!
	if include_sources { verify_source_inventory(staging, compiled)! }
	print(command(manifest_tool, ['verify', iso, manifest_path])!)
	println('${architecture}: ${compiled.alpine_x11.packages.len} X11 APKs and ${compiled.alpine_x11_legacy_glx.packages.len} legacy GLX APKs')
}

fn main() {
	require_sources := os.args.len == 6 && os.args[5] == '--require-source-provenance'
	if os.args.len != 5 && !require_sources {
		eprintln('Usage: iso-x11-provenance IMAGE_MANIFEST ARCH X11_STAGING NEW_STATE_DIR [--require-source-provenance]')
		exit(2)
	}
	qualify(os.args[1], os.args[2], os.args[3], os.args[4], require_sources) or {
		eprintln(err)
		exit(1)
	}
}
