// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov

module main

import devcore
import hwhost
import json2
import os
import time
import vmcore

const usage = "Usage: v -path '@vlib|@vmodules|tests/hardware-platform|tools|tools/development' run " +
	'tests/development/vm-guest-agent/run.v aarch64|x86_64 KERNEL STATIC_GUEST_AGENT'
const access_marker = 'HWTEST CASE guest agent dropped privileges after access check'

struct CommandInfo {
	name             string
	enabled          bool
	success_response bool @[json: 'success-response']
}

struct AgentInfo {
	version            string
	supported_commands []CommandInfo
}

struct GuestOs {
	id      string
	name    string
	machine string
}

struct Interface {
	name      string
	addresses []InterfaceAddress @[json: 'ip-addresses']
}

struct InterfaceAddress {
	address string @[json: 'ip-address']
	family  string @[json: 'ip-address-type']
	prefix  int
}

fn input(path string) !devcore.Pin {
	file := os.real_path(path)
	return devcore.Pin{file, devcore.file_hash(file)!}
}

fn boot_image(host hwhost.Host, kernel string, agent string, state string) !string {
	extras := state + '/extras'
	os.mkdir_all(extras + '/sbin')!
	os.cp(agent, extras + '/sbin/vinix-guest-agent')!
	os.chmod(extras + '/sbin/vinix-guest-agent', 0o755)!
	fixture := hwhost.build_program(host, os.join_path(os.dir(@FILE), 'guest.c.v'), state,
		'guest-init', [])!
	archive := hwhost.build_initramfs(fixture, 'vm-guest-agent', state, extras)!
	arch := if host.arch == 'aarch64' { 'aarch64' } else { 'amd64' }
	build := state + '/iso-build'
	os.mkdir(build)!
	limine := hwhost.shared_path(host.root, 'build-${arch}-iso/limine')
	if os.is_dir(limine) { os.symlink(limine, build + '/limine')! }
	iso := state + '/guest.iso'
	prefix := 'VINIX_${arch.to_upper()}_'
	mut env := map[string]string{}
	env[prefix + 'KERNEL'] = kernel
	env[prefix + 'INITRAMFS'] = archive
	env[prefix + 'ISO'] = iso
	env[prefix + 'ISO_BUILD_DIR'] = build
	env['VINIX_CMDLINE'] = ''
	hwhost.run_tool([host.root + '/build-support/build-${arch}-iso.sh'], env, state + '/image.log',
		300)!
	return iso
}

fn wait_for_access(mut owner hwhost.Child, serial string) ! {
	deadline := time.sys_mono_now() + u64(180 * time.second)
	for !owner.poll() && time.sys_mono_now() < deadline && !hwhost.interrupted() {
		log := os.read_file(serial) or { '' }
		for marker in hwhost.always_forbidden {
			if log.contains(marker) { return error('guest startup failed with ${marker}') }
		}
		if log.contains(access_marker) { return }
		time.sleep(100 * time.millisecond)
	}
	return error('guest did not verify device access and agent credentials')
}

fn exercise(state string, architecture string, manager string) ! {
	if vmcore.guest('guest-ping', state)! != '{}' { return error('unexpected guest ping reply') }
	info := json2.decode[AgentInfo](vmcore.guest('guest-info', state)!)!
	commands := info.supported_commands.map(it.name).sorted()
	if info.version == '' || info.supported_commands.any(!it.enabled || !it.success_response)
		|| commands != ['guest-get-osinfo', 'guest-get-time', 'guest-info', 'guest-network-get-interfaces', 'guest-ping',
			'guest-sync-delimited'] {
		return error('unexpected supported guest agent commands: ${commands}')
	}
	system := json2.decode[GuestOs](vmcore.guest('guest-osinfo', state)!)!
	if system.id != 'vinix' || system.name != 'Vinix' || system.machine != architecture {
		return error('unexpected guest OS identity: ${system}')
	}
	stamp := json2.decode[i64](vmcore.guest('guest-time', state)!, strict: true)!
	if stamp <= 0 { return error('expected a positive guest timestamp') }
	interfaces := json2.decode[[]Interface](vmcore.guest('guest-network', state)!)!
	if interfaces.len != 1 || interfaces[0].name != 'lo'
		|| !interfaces[0].addresses.any(it.address == '127.0.0.1' && it.family == 'ipv4'
			&& it.prefix == 8) {
		return error('expected only loopback with its IPv4 address and prefix')
	}
	if vmcore.guest('guest-ping', state)! != '{}' {
		return error('guest ping failed after reconnecting to the agent channel')
	}
	// Read again from a separate CLI process after the intervening queries.
	// Compare guest samples so this also works when host and guest clocks differ.
	time.sleep(50 * time.millisecond)
	output := os.join_path(os.dir(manager), 'guest-time.log')
	hwhost.run_tool([manager, 'guest-time', state], {}, output, 30)!
	text := os.read_file(output)!
	later := json2.decode[i64](text, strict: true)!
	if text != '${later}\n' || later <= stamp {
		return error('expected an advancing integer guest clock, got ${stamp} then ${text.trim_space()}')
	}
}

fn native(arch string, kernel string, agent string, state string) ! {
	repo := hwhost.find_root(@FILE)!
	host := hwhost.find_host(repo, arch, '')!
	iso := boot_image(host, kernel, agent, state)!
	manager := state + '/vinix-vm'
	hwhost.run_tool([host.v, '-enable-globals', '-cc', 'cc', '-path',
		'@vlib|@vmodules|${repo}/tools|${repo}/tools/development', '-o', manager,
		repo + '/tools/development/vm.v'], {}, state + '/manager-build.log', 120)!
	variables := if arch == 'aarch64' { host.firmware_vars } else {
		os.join_path(os.dir(host.firmware), 'edk2-i386-vars.fd')
	}
	vm := state + '/vm'
	config := vmcore.Config{
		architecture:                arch
		accelerator:                 host.accelerator()[1]
		memory_mib:                  1024
		disk_size_mib:               64
		qemu:                        input(host.qemu)!
		qemu_img:                    input(os.find_abs_path_of_executable('qemu-img')!)!
		installer_iso:               input(iso)!
		firmware_code:               input(host.firmware)!
		firmware_vars:               input(variables)!
		guest_agent:                 true
		guest_agent_timeout_seconds: 15
	}
	vmcore.initialise(json2.encode(config), vm)!
	mut owner := hwhost.start_child([manager, 'start-install', vm], {}, state + '/manager.log')!
	defer { owner.stop() }
	wait_for_access(mut owner, vm + '/serial.log')!
	exercise(vm, arch, manager)!
	vmcore.control('stop', vm)!
	deadline := time.sys_mono_now() + u64(15 * time.second)
	for !owner.poll() && time.sys_mono_now() < deadline && !hwhost.interrupted() {
		time.sleep(100 * time.millisecond)
	}
	if owner.exit_code() != 0 { return error('VM manager: ${owner.outcome()}') }
}

fn run() ! {
	if os.args.len != 4 || os.args[1] !in hwhost.architectures { return error(usage) }
	arch := os.args[1]
	kernel := os.real_path(os.args[2])
	agent := os.real_path(os.args[3])
	if !os.is_file(kernel) || !os.is_executable(agent) {
		return error('expected a kernel and a statically linked Vinix guest agent')
	}
	cache := os.join_path(os.home_dir(), '.cache')
	os.mkdir_all(cache)!
	state := os.join_path(cache, 'vinix-qga-${os.getpid()}')
	os.mkdir(state, mode: 0o700)!
	native(arch, kernel, agent, state) or {
		for file in ['vm/serial.log', 'vm/qemu.log', 'manager.log'] {
			tail := hwhost.log_tail(state + '/' + file, 100)
			if tail != '' {
				eprintln(tail.split_into_lines().map(hwhost.clean_line(it)).join('\n'))
			}
		}
		os.rmdir_all(state)!
		return err
	}
	os.rmdir_all(state)!
	println('PASS ${arch} Vinix guest agent permissions, read-only queries, reconnect and advancing CLI clock')
}

fn main() {
	hwhost.watch_interrupts()
	run() or {
		eprintln(err)
		exit(1)
	}
}
