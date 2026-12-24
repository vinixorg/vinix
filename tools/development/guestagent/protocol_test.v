// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov

module main

import json2
import os
import time
import tools.accounts.networkinterfaces

fn fixture_inventory() !networkinterfaces.Inventory {
	return networkinterfaces.Inventory{
		interfaces: [
			networkinterfaces.Interface{
				name:             'lo'
				hardware_address: '00:00:00:00:00:00'
				addresses:        [
					networkinterfaces.Address{ family: 'ipv4', address: '127.0.0.1', prefix: 8 },
					networkinterfaces.Address{ family: 'ipv6', address: '::1', prefix: 128 },
				]
			},
			networkinterfaces.Interface{ name: 'eth0' },
		]
	}
}

fn capture_frames(mut input Input, bytes []u8) []string {
	mut captured := []string{}
	for byte in bytes {
		if input.push(byte) {
			captured << input.data[..input.used].bytestr()
			input.clear()
		}
	}
	return captured
}

fn test_guest_agent_frames_resynchronize_and_ignore_oversized_records() {
	mut input := Input{}
	assert capture_frames(mut input, 'stale{'.bytes()).len == 0
	assert capture_frames(mut input, '\xff{"execute":'.bytes()).len == 0
	assert capture_frames(mut input, '"guest-ping"}\r\nX\n'.bytes()) == [
		'{"execute":"guest-ping"}\r',
		'X',
	]
	assert capture_frames(mut input, []u8{len: max_request_bytes + 20, init: u8(`a`)}).len == 0
	assert capture_frames(mut input, 'discarded\nnext\n'.bytes()) == ['next']
	assert capture_frames(mut input, []u8{len: max_request_bytes + 1, init: u8(`a`)}).len == 0
	assert capture_frames(mut input, '\xffreset\n'.bytes()) == ['reset']
}

fn test_exact_transactions_and_signed_64_bit_nonce() {
	assert reply('{"execute":"guest-ping","id":"req-1"}', fixture_inventory) == '{"return":{},"id":"req-1"}\n'
	assert reply('{"execute":"guest-ping","arguments":{},"id":{"key":9223372036854775807}}',
		fixture_inventory) == '{"return":{},"id":{"key":9223372036854775807}}\n'
	assert reply('{"execute":"guest-ping","id":null}', fixture_inventory) == '{"return":{},"id":null}\n'
	assert reply('{"execute":"guest-ping"}', fixture_inventory) == '{"return":{}}\n'
	for nonce in ['9223372036854775807', '-9223372036854775808'] {
		assert reply('{"execute":"guest-sync-delimited","arguments":{"id":' + nonce + '},"id":"sync"}',
			fixture_inventory) == '\xff{"return":' + nonce + ',"id":"sync"}\n'
	}
}

fn test_guest_time_returns_unquoted_unix_nanoseconds() ! {
	before := time.utc().unix_nano()
	response := reply('{"execute":"guest-get-time","id":17}', fixture_inventory)
	after := time.utc().unix_nano()
	stamp := json2.decode[i64](response.all_after('{"return":').all_before(','), strict: true)!
	assert response == '{"return":${stamp},"id":17}\n'
	assert stamp >= before && stamp <= after
	assert reply('{"execute":"guest-get-time","arguments":{"time":1}}', fixture_inventory).contains('"class":"GenericError"')
}

fn test_guest_agent_rejects_mutations_malformed_framing_and_command_arguments() {
	for command in ['guest-exec', 'guest-file-write', 'guest-shutdown', 'guest-fsfreeze-freeze', 'guest-set-time'] {
		response := reply('{"execute":"' + command + '","id":1}', fixture_inventory)
		assert response.contains('"class":"CommandNotFound"') && response.ends_with(',"id":1}\n')
	}
	for args in ['null', '[]', '{"id":null}', '{"id":"12"}', '{"id":1.2}', '{"id":9223372036854775808}',
		'{"id":1,"other":0}'] {
		response := reply('{"execute":"guest-sync-delimited","arguments":' + args + ',"id":"bad"}',
			fixture_inventory)
		assert response.contains('"class":"GenericError"') && response.ends_with(',"id":"bad"}\n'), response
	}
	for args in ['null', '[]', '{"mode":"poweroff"}'] {
		response := reply('{"execute":"guest-ping","arguments":' + args + '}', fixture_inventory)
		assert response.contains('"class":"GenericError"'), response
	}
	for malformed in ['{"execute":}', '{"execute":"guest-ping"}\x80', '[]',
		'{"execute":"guest-ping","id":' + '['.repeat(17) + '0' + ']'.repeat(17) + '}'] {
		assert reply(malformed, fixture_inventory).contains('"class":"GenericError"')
	}
}

fn test_guest_agent_advertises_only_the_enabled_read_only_commands() ! {
	mut response := json2.decode[map[string]json2.Any](reply('{"execute":"guest-info"}', fixture_inventory))!
	info := json2.decode[AgentInfo](response['return']!.str())!
	assert info.version == 'vinix-guest-agent/1'
	assert info.supported_commands.map(it.name) == agent_commands
	assert info.supported_commands.all(it.enabled && it.success_response)
	assert response['return']!.str().contains('"success-response":true')

	response = json2.decode[map[string]json2.Any](reply('{"execute":"guest-get-osinfo"}', fixture_inventory))!
	system := json2.decode[map[string]string](response['return']!.str())!
	assert system['name']! == os.uname().sysname
	assert system['id']! == os.uname().sysname.to_lower()
	assert system['machine']! == os.uname().machine

	response = json2.decode[map[string]json2.Any](reply('{"execute":"guest-network-get-interfaces"}', fixture_inventory))!
	interfaces := json2.decode[[]GuestInterface](response['return']!.str())!
	assert interfaces.len == 2 && interfaces[0].name == 'lo' && interfaces[1].name == 'eth0'
	assert interfaces[0].hardware_address == '00:00:00:00:00:00'
	assert interfaces[0].addresses == [GuestAddress{'127.0.0.1', 'ipv4', 8},
		GuestAddress{'::1', 'ipv6', 128}]
	assert response['return']!.str().contains('"ip-addresses"')
}
