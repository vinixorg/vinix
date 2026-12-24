// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov

module main

import encoding.utf8
import json2
import os
import time
import tools.accounts.networkinterfaces

const max_request_bytes = 8192
const max_reply_bytes = 256 * 1024
const sentinel = u8(0xff)
const agent_commands = ['guest-sync-delimited', 'guest-ping', 'guest-info', 'guest-get-osinfo',
	'guest-network-get-interfaces', 'guest-get-time']

struct Input {
mut:
	data       [max_request_bytes]u8
	used       int
	discarding bool
}

fn (mut input Input) clear() {
	input.used = 0
	input.discarding = false
}

// A new host connection can interrupt any frame that preceded its sentinel.
fn (mut input Input) push(byte u8) bool {
	if byte == sentinel {
		input.clear()
		return false
	}
	if byte == `\n` {
		if !input.discarding && input.used != 0 { return true }
		input.clear()
		return false
	}
	if input.used == input.data.len {
		input.discarding = true
	} else {
		input.data[input.used] = byte
		input.used++
	}
	return false
}

struct Request {
	execute   string @[required]
	arguments string @[raw]
	id        string @[raw]
}

struct CommandInfo {
	name             string
	enabled          bool = true
	success_response bool = true @[json: 'success-response']
}

struct AgentInfo {
	version            string = 'vinix-guest-agent/1'
	supported_commands []CommandInfo
}

struct GuestAddress {
	value  string @[json: 'ip-address']
	family string @[json: 'ip-address-type']
	prefix u8
}

struct GuestInterface {
	name             string
	hardware_address string         @[json: 'hardware-address'; omitempty]
	addresses        []GuestAddress @[json: 'ip-addresses'; omitempty]
}

fn return_id(id string) string {
	return if id == '' { '' } else { ',"id":' + id }
}

fn command_error(kind string, message string, id string) string {
	return '{"error":{"class":' + json2.encode(kind) + ',"desc":' + json2.encode(message) +
		'}' + return_id(id) + '}\n'
}

fn answer(value string, id string) string {
	return '{"return":' + value + return_id(id) + '}\n'
}

// Keep parser depth bounded as well as frame size. The JSON decoder checks
// individual tokens and matching closing delimiters.
fn bounded_json(text string) bool {
	if !utf8.validate_str(text) { return false }
	mut depth := 0
	mut quoted := false
	mut escaped := false
	for byte in text {
		if quoted {
			if escaped {
				escaped = false
			} else if byte == `\\` {
				escaped = true
			} else if byte == `"` {
				quoted = false
			}
		} else if byte == `"` {
			quoted = true
		} else if byte == `{` || byte == `[` {
			depth++
			if depth > 16 { return false }
		} else if byte == `}` || byte == `]` {
			depth--
			if depth < 0 { return false }
		}
	}
	return depth == 0 && !quoted
}

fn os_info() string {
	system := os.uname()
	return json2.encode({
		'id':             system.sysname.to_lower()
		'name':           system.sysname
		'kernel-release': system.release
		'kernel-version': system.version
		'machine':        system.machine
	})
}

fn interface_info(inventory networkinterfaces.Inventory) string {
	mut adapters := []GuestInterface{cap: inventory.interfaces.len}
	for adapter in inventory.interfaces {
		adapters << GuestInterface{
			name:             adapter.name
			hardware_address: adapter.hardware_address
			addresses:        adapter.addresses.map(GuestAddress{it.address, it.family, it.prefix})
		}
	}
	return json2.encode(adapters)
}

fn reply(text string, read_inventory fn () !networkinterfaces.Inventory) string {
	if !bounded_json(text) {
		return command_error('GenericError', 'Invalid guest agent request', '')
	}
	request := json2.decode[Request](text, strict: true) or {
		return command_error('GenericError', 'Invalid guest agent request', '')
	}
	if request.execute !in agent_commands {
		return command_error('CommandNotFound', 'Command is unavailable', request.id)
	}
	if request.execute == 'guest-sync-delimited' {
		nonce := json2.decode[map[string]i64](request.arguments, strict: true) or {
			return command_error('GenericError', 'Expected a 64-bit integer nonce', request.id)
		}
		if nonce.len != 1 || 'id' !in nonce {
			return command_error('GenericError', 'Expected a 64-bit integer nonce', request.id)
		}
		return '\xff' + answer(nonce['id'].str(), request.id)
	}
	if request.arguments != '' {
		provided := json2.decode[map[string]string](request.arguments, strict: true) or {
			return command_error('GenericError', 'Command takes no arguments', request.id)
		}
		if provided.len != 0 {
			return command_error('GenericError', 'Command takes no arguments', request.id)
		}
	}
	value := match request.execute {
		'guest-info' {
			json2.encode(AgentInfo{ supported_commands: agent_commands.map(CommandInfo{ name: it }) })
		}
		'guest-get-osinfo' { os_info() }
		'guest-get-time' { time.utc().unix_nano().str() }
		'guest-network-get-interfaces' {
			inventory := read_inventory() or {
				return command_error('GenericError', 'Cannot read network interfaces', request.id)
			}
			interface_info(inventory)
		}
		else { '{}' }
	}
	if value.len + request.id.len + 32 > max_reply_bytes {
		return command_error('GenericError', 'Guest reply is too large', request.id)
	}
	return answer(value, request.id)
}
