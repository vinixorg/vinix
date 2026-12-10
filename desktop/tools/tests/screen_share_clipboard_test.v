// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import compress.zlib
import desktop.diagnosticlog
import desktop.remoteshare
import desktop.sessioncore
import desktop.sessionipc
import desktop.windowfb
import encoding.binary
import json2
import os
import time
import ui

fn screen_share_test_root() string {
	return os.getenv_opt('VINIX_SCREEN_SHARE_TEST_ROOT') or { os.temp_dir() }
}

fn require_screen_share_records(home string, kind diagnosticlog.Kind, count int, private_values []string) ! {
	journal := diagnosticlog.session(home)!
	summary := journal.summary(kind: kind)!
	if count == 0 {
		assert summary.events.len == 0
		return
	}
	assert summary.events == [diagnosticlog.Count{kind, count}]
	journal.scan(fn (event diagnosticlog.Event) {
		assert event.component == 'screen-share'
		assert event.pid == 0 && event.value == 0
	}, kind: kind)!
	path := home + '/.vinix-diagnostics/events.jsonl'
	assert os.lstat(path)!.mode & 0o777 == 0o600
	log := os.read_file(path)!
	exported := json2.encode(summary)
	for value in private_values {
		assert !log.contains(value) && !exported.contains(value)
	}
	for key in ['component', 'time_unix', 'uptime_ms', 'pid', 'value', 'boot_id']! {
		assert !exported.contains('"'+ key + '"')
	}
}

fn share_clipboard_test_peer(mut desktop Desktop, now i64) !&windowfb.Connection {
	peer := share_test_peer_with_access(mut desktop, now, .view_only)!
	assert desktop.screen_share.clipboard_available()
	return peer
}

fn share_test_peer_with_access(mut desktop Desktop, now i64, access remoteshare.Access) !&windowfb.Connection {
	base := os.join_path(screen_share_test_root(), 'vinix-clip-${os.getpid()}')
	previous := os.getenv_opt('VINIX_SESSION_RUNTIME')
	os.mkdir(base)!
	os.setenv('VINIX_SESSION_RUNTIME', base, true)
	defer {
		if value := previous {
			os.setenv('VINIX_SESSION_RUNTIME', value, true)
		} else {
			os.unsetenv('VINIX_SESSION_RUNTIME')
		}
		os.rmdir_all(base) or { panic(err) }
	}
	desktop.screen_share.invite(now)!
	peer := windowfb.connect(sessionipc.session_runtime_directory() + '/screen-share')!
	frame := desktop.screen_share_frame()
	desktop.screen_share.tick(frame, false, now)
	assert desktop.screen_share.approve_with_access(frame, now, access)
	desktop.screen_share.tick(frame, false, now)
	mut data := [64]u8{}
	sessionipc.session_read_exact(peer.fd, &data[0], 12, 100)!
	assert desktop_write_all(peer.fd, &data[0], 12)
	for response_size in [2, 4, 24 + 'Vinix Screen Sharing'.len] {
		desktop.screen_share.tick(frame, false, now)
		desktop.screen_share.tick(frame, false, now)
		sessionipc.session_read_exact(peer.fd, &data[0], response_size, 100)!
		if response_size < 24 {
			one := u8(1)
			assert desktop_write_all(peer.fd, &one, 1)
		}
	}
	return peer
}

fn test_screen_share_clipboard_changes_only_on_local_panel_actions() ! {
	pixels := [u32(0), 0, 0, 0]!
	base := os.join_path(screen_share_test_root(), 'vix-cliplog-${os.getpid()}')
	os.mkdir(base, mode: 0o700)!
	defer { os.rmdir_all(base) or { panic(err) } }
	mut desktop := Desktop{
		running: true
		home: os.real_path(base)
		canvas:  Canvas{
			width:           2
			height:          2
			physical_width:  2
			physical_height: 2
			stride:          2
			pixels:          unsafe { &pixels[0] }
		}
	}
	desktop.hub.initialized = true
	desktop.hub.clipboard = &sessioncore.Exchange{}
	now := monotonic_millis()
	mut peer := share_clipboard_test_peer(mut desktop, now)!
	defer {
		desktop.stop_screen_share()
		peer.close()
	}
	assert !desktop.screen_share_clipboard_action(action_screen_share_receive_text, now)
	desktop.tray.flyout = .share
	assert desktop.clipboard.set_local_text('original')
	desktop.record_session_copy('original', C.getpid(), false)
	assert desktop.hub.clipboard.count == 1

	// The remote pointer cannot activate the compositor's clipboard controls.
	desktop.targets << HitTarget{
		action_id: action_screen_share_receive_text
		world:     .desktop
		width:     2
		height:    2
	}
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer, buttons: 1 })
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer })
	assert desktop.screen_share.clipboard_phase() == .idle

	offer := [u8(6), 0, 0, 0, 0, 0, 0, 1, 0xe9]!
	assert desktop_write_all(peer.fd, &offer[0], u64(offer.len))
	desktop.tick_screen_share(false)
	assert desktop.screen_share.clipboard_phase() == .idle
	assert desktop.hub.clipboard.current.data() == 'original'
	require_screen_share_records(desktop.home, .screen_share_clipboard_receive_approved, 0, [])!
	assert desktop.screen_share_clipboard_action(action_screen_share_receive_text, now)
	assert !desktop.screen_share_clipboard_action(action_screen_share_receive_text, now)
	assert desktop_write_all(peer.fd, &offer[0], u64(offer.len))
	desktop.tick_screen_share(false)
	assert desktop.screen_share.clipboard_phase() == .received
	assert desktop.hub.clipboard.current.data() == 'original'
	assert desktop.hub.clipboard.count == 1
	require_screen_share_records(desktop.home, .screen_share_clipboard_receive_copied, 0, [])!

	desktop.close_tray_flyout()
	assert desktop.screen_share.clipboard_phase() == .idle
	desktop.tray.flyout = .share
	assert !desktop.screen_share_clipboard_action(action_screen_share_copy_text, now)

	assert desktop.screen_share_clipboard_action(action_screen_share_receive_text, now)
	assert desktop_write_all(peer.fd, &offer[0], u64(offer.len))
	desktop.tick_screen_share(false)
	assert desktop.screen_share_clipboard_action(action_screen_share_copy_text, now)
	assert !desktop.screen_share_clipboard_action(action_screen_share_copy_text, now)
	assert desktop.hub.clipboard.current.data() == 'é'
	assert desktop.hub.clipboard.current.sensitive
	assert desktop.clipboard.local_available && desktop.clipboard.local_length == 2
	assert desktop.hub.clipboard.count == 1
	assert desktop.hub.clipboard.history[0].data() == 'original'
	assert !desktop.screen_share_clipboard_action(action_screen_share_send_text, now)

	desktop.record_session_copy('local', C.getpid(), false)
	assert desktop.screen_share_clipboard_action(action_screen_share_send_text, now)
	assert !desktop.screen_share_clipboard_action(action_screen_share_send_text, now)
	require_screen_share_records(desktop.home, .screen_share_clipboard_send_completed, 0, [])!
	desktop.tick_screen_share(false)
	mut wire := [13]u8{}
	sessionipc.session_read_exact(peer.fd, &wire[0], 13, 100)!
	assert wire == [u8(3), 0, 0, 0, 0, 0, 0, 5, `l`, `o`, `c`, `a`, `l`]!

	assert desktop.screen_share_clipboard_action(action_screen_share_receive_text, now)
	desktop.hub.policy.clipboard_apps = false
	assert desktop_write_all(peer.fd, &offer[0], u64(offer.len))
	desktop.tick_screen_share(false)
	assert desktop.screen_share.clipboard_phase() == .idle
	assert !desktop.screen_share_clipboard_action(action_screen_share_receive_text, now)
	assert !desktop.screen_share_clipboard_action(action_screen_share_send_text, now)

	desktop.hub.policy.clipboard_apps = true
	assert desktop.screen_share_clipboard_action(action_screen_share_send_text, now)
	desktop.idle.display_off = true
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off
	assert desktop.tray.flyout == .none_
	mut byte := u8(0)
	assert desktop_read(peer.fd, &byte, 1) == 0
	require_screen_share_records(desktop.home, .screen_share_clipboard_receive_approved, 3, ['original', 'local', 'é'])!
	require_screen_share_records(desktop.home, .screen_share_clipboard_send_approved, 2, ['original', 'local', 'é'])!
	require_screen_share_records(desktop.home, .screen_share_clipboard_send_cancelled, 0, [])!
	require_screen_share_records(desktop.home, .screen_share_clipboard_send_completed, 1, ['original', 'local', 'é'])!
	require_screen_share_records(desktop.home, .screen_share_clipboard_receive_copied, 1, ['original', 'local', 'é'])!
	require_screen_share_records(desktop.home, .screen_share_clipboard_receive_cancelled, 0, [])!
}

fn test_incoming_clipboard_cancellation_requires_local_action_and_reports_once() ! {
	was_managed := desktop_managed_session
	desktop_managed_session = true
	defer { desktop_managed_session = was_managed }
	pixels := [u32(0), 0, 0, 0]!
	base := os.join_path(screen_share_test_root(), 'vix-clipcancel-${os.getpid()}')
	os.mkdir(base, mode: 0o700)!
	defer { os.rmdir_all(base) or { panic(err) } }
	mut desktop := Desktop{
		running: true
		home: os.real_path(base)
		canvas: Canvas{ width: 2, height: 2, physical_width: 2, physical_height: 2, stride: 2,
			pixels: unsafe { &pixels[0] } }
	}
	desktop.hub.initialized = true
	desktop.hub.clipboard = &sessioncore.Exchange{}
	now := monotonic_millis()
	mut peer := share_clipboard_test_peer(mut desktop, now)!
	defer {
		desktop.stop_screen_share()
		peer.close()
	}
	desktop.tray.flyout = .share
	desktop.record_session_copy('local-original', C.getpid(), false)
	desktop.handle_tray_action(action_screen_share_receive_text)
	assert desktop.screen_share.clipboard_phase() == .waiting
	mut controls := []ui.Element{}
	_ = desktop.screen_share_clipboard_controls(mut controls, 12, 240, 66)
	assert controls.any(it.id == action_screen_share_discard_text
		&& it.text == tr('tray.share.text.cancel_receive'))
	assert !controls.any(it.id == action_screen_share_copy_text)

	desktop.targets << HitTarget{ action_id: action_screen_share_discard_text, world: .desktop,
		width: 2, height: 2 }
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer, buttons: 1 })
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer })
	assert desktop.screen_share.clipboard_phase() == .waiting
	cancelled := diagnosticlog.Kind.screen_share_clipboard_receive_cancelled
	require_screen_share_records(desktop.home, cancelled, 0, [])!
	desktop.handle_tray_action(action_screen_share_discard_text)
	desktop.handle_tray_action(action_screen_share_discard_text)
	assert desktop.screen_share.clipboard_phase() == .idle && desktop.screen_share.phase() == .sharing
	private_values := ['local-original', 'secret']
	require_screen_share_records(desktop.home, cancelled, 1, private_values)!

	offer := [u8(6), 0, 0, 0, 0, 0, 0, 6, `s`, `e`, `c`, `r`, `e`, `t`]!
	assert desktop_write_all(peer.fd, &offer[0], u64(offer.len))
	desktop.tick_screen_share(false)
	assert desktop.screen_share.clipboard_phase() == .idle
	desktop.handle_tray_action(action_screen_share_receive_text)
	assert desktop_write_all(peer.fd, &offer[0], u64(offer.len))
	desktop.tick_screen_share(false)
	assert desktop.screen_share.clipboard_phase() == .received
	controls.clear()
	_ = desktop.screen_share_clipboard_controls(mut controls, 12, 240, 66)
	assert controls.any(it.id == action_screen_share_discard_text
		&& it.text == tr('tray.share.text.discard'))
	assert controls.any(it.id == action_screen_share_copy_text)
	desktop.handle_tray_action(action_screen_share_discard_text)
	desktop.handle_tray_action(action_screen_share_discard_text)
	assert !desktop.screen_share_clipboard_action(action_screen_share_copy_text, now)
	assert desktop.hub.clipboard.current.data() == 'local-original'
	require_screen_share_records(desktop.home, cancelled, 2, private_values)!
	require_screen_share_records(desktop.home, .screen_share_clipboard_receive_copied, 0, [])!

	assert desktop.screen_share_clipboard_action(action_screen_share_receive_text, now)
	assert desktop.screen_share_clipboard_action(action_screen_share_discard_text, now + 30_000)
	assert desktop.screen_share.clipboard_phase() == .idle
	desktop.handle_tray_action(action_screen_share_receive_text)
	desktop.close_tray_flyout()
	desktop.handle_tray_action(action_screen_share_discard_text)
	require_screen_share_records(desktop.home, cancelled, 2, private_values)!
}

fn test_screen_share_extended_text_uses_local_sensitive_paste() ! {
	was_managed := desktop_managed_session
	desktop_managed_session = true
	defer { desktop_managed_session = was_managed }
	pixels := [u32(0), 0, 0, 0]!
	base := os.join_path(screen_share_test_root(), 'vix-extclip-${os.getpid()}')
	os.mkdir(base, mode: 0o700)!
	defer { os.rmdir_all(base) or { panic(err) } }
	mut desktop := Desktop{
		running: true
		home: os.real_path(base)
		canvas: Canvas{ width: 2, height: 2, physical_width: 2, physical_height: 2, stride: 2,
			pixels: unsafe { &pixels[0] } }
	}
	desktop.hub.initialized = true
	desktop.hub.clipboard = &sessioncore.Exchange{}
	now := monotonic_millis()
	mut peer := share_clipboard_test_peer(mut desktop, now)!
	defer {
		desktop.stop_screen_share()
		peer.close()
	}
	desktop.tray.flyout = .share
	desktop.record_session_copy('original', C.getpid(), false)
	encodings := [u8(2), 0, 0, 1, 0xc0, 0xa1, 0xe5, 0xce]!
	assert desktop_write_all(peer.fd, &encodings[0], u64(encodings.len))
	desktop.tick_screen_share(false)
	mut ack := [16]u8{}
	sessionipc.session_read_exact(peer.fd, &ack[0], ack.len, 100)!
	assert ack == [u8(3), 0, 0, 0, 0xff, 0xff, 0xff, 0xf8, 0x1b, 0, 0, 1, 0, 0, 0, 0]!
	capabilities := [u8(6), 0, 0, 0, 0xff, 0xff, 0xff, 0xf8, 0x1b, 0, 0, 1, 0, 0, 0, 0]!
	assert desktop_write_all(peer.fd, &capabilities[0], u64(capabilities.len))
	desktop.tick_screen_share(false)
	desktop.handle_tray_action(action_screen_share_send_text)
	desktop.tick_screen_share(false)
	mut announced := [12]u8{}
	sessionipc.session_read_exact(peer.fd, &announced[0], announced.len, 100)!
	assert announced == [u8(3), 0, 0, 0, 0xff, 0xff, 0xff, 0xfc, 0x08, 0, 0, 1]!
	assert desktop.screen_share.clipboard_send_pending()
	require_screen_share_records(desktop.home, .screen_share_clipboard_send_completed, 0, [])!
	mut controls := []ui.Element{}
	_ = desktop.screen_share_clipboard_controls(mut controls, 12, 240, 66)
	assert controls.any(it.id == action_screen_share_cancel_send)
	assert !controls.any(it.id == action_screen_share_send_text)
	desktop.targets << HitTarget{ action_id: action_screen_share_cancel_send, world: .desktop,
		width: 2, height: 2 }
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer, buttons: 1 })
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer })
	assert desktop.screen_share.clipboard_send_pending()
	require_screen_share_records(desktop.home, .screen_share_clipboard_send_cancelled, 0, [])!
	assert desktop.screen_share_clipboard_action(action_screen_share_receive_text, now)
	desktop.handle_tray_action(action_screen_share_cancel_send)
	desktop.handle_tray_action(action_screen_share_cancel_send)
	assert !desktop.screen_share.clipboard_send_pending()
	assert desktop.screen_share.clipboard_phase() == .waiting
	assert desktop.screen_share.phase() == .sharing
	controls.clear()
	_ = desktop.screen_share_clipboard_controls(mut controls, 12, 240, 66)
	assert controls.any(it.id == action_screen_share_send_text)
	request := [u8(6), 0, 0, 0, 0xff, 0xff, 0xff, 0xfc, 0x02, 0, 0, 1]!
	frame_request := [u8(3), 0, 0, 0, 0, 0, 0, 2, 0, 2]!
	assert desktop_write_all(peer.fd, &request[0], u64(request.len))
	assert desktop_write_all(peer.fd, &frame_request[0], u64(frame_request.len))
	desktop.tick_screen_share(false)
	mut picture := [32]u8{}
	sessionipc.session_read_exact(peer.fd, &picture[0], picture.len, 100)!
	assert picture[0] == 0 && picture[3] == 1
	require_screen_share_records(desktop.home, .screen_share_clipboard_send_completed, 0, [])!

	assert desktop.screen_share_clipboard_action(action_screen_share_send_text, now)
	desktop.tick_screen_share(false)
	mut second_announcement := [12]u8{}
	sessionipc.session_read_exact(peer.fd, &second_announcement[0], second_announcement.len, 100)!
	assert second_announcement == announced
	require_screen_share_records(desktop.home, .screen_share_clipboard_send_completed, 0, [])!
	assert desktop_write_all(peer.fd, &request[0], u64(request.len))
	assert desktop_write_all(peer.fd, &request[0], u64(request.len))
	desktop.tick_screen_share(false)
	mut header := []u8{len: 8}
	sessionipc.session_read_exact(peer.fd, header.data, header.len, 100)!
	length := -int(i32(binary.big_endian_u32_at(header, 4)))
	assert header[0] == 3 && length > 4 && length <= 10 * 1024
	mut message := []u8{len: length}
	sessionipc.session_read_exact(peer.fd, message.data, message.len, 100)!
	assert binary.big_endian_u32_at(message, 0) == u32(0x10000001)
	assert zlib.decompress(message[4..])! == [u8(0), 0, 0, 9, `o`, `r`, `i`, `g`, `i`, `n`, `a`, `l`, 0]
	desktop.tick_screen_share(false)
	require_screen_share_records(desktop.home, .screen_share_clipboard_send_completed, 1, ['original'])!

	text := '世界 مرحبا 🌍'
	mut plain := []u8{len: 5 + text.len}
	binary.big_endian_put_u32(mut plain, u32(text.len + 1))
	unsafe { vmemcpy(&plain[4], text.str, text.len) }
	payload := zlib.compress(plain)!
	mut offer := []u8{len: 12, cap: 12 + payload.len}
	offer[0] = 6
	binary.big_endian_put_u32_at(mut offer, u32(-(payload.len + 4)), 4)
	binary.big_endian_put_u32_at(mut offer, u32(0x10000001), 8)
	offer << payload
	assert desktop_write_all(peer.fd, offer.data, u64(offer.len))
	desktop.tick_screen_share(false)
	assert desktop.hub.clipboard.current.data() == 'original'
	assert desktop.screen_share.clipboard_phase() == .received
	require_screen_share_records(desktop.home, .screen_share_clipboard_receive_copied, 0, [])!
	assert desktop.screen_share_clipboard_action(action_screen_share_copy_text, now)
	assert desktop.hub.clipboard.current.data() == text
	assert desktop.hub.clipboard.current.sensitive
	assert desktop.clipboard.local_available && desktop.clipboard.local_length == text.len
	assert desktop.hub.clipboard.count == 1
	assert desktop.hub.clipboard.history[0].data() == 'original'
	assert !desktop.screen_share_clipboard_action(action_screen_share_send_text, now)

	assert desktop.screen_share_clipboard_action(action_screen_share_receive_text, now)
	assert desktop_write_all(peer.fd, offer.data, u64(offer.len))
	desktop.tick_screen_share(false)
	assert desktop.screen_share.clipboard_phase() == .received
	peer.close()
	assert !desktop.screen_share_clipboard_action(action_screen_share_copy_text, now)
	assert desktop.screen_share.phase() == .off
	require_screen_share_records(desktop.home, .screen_share_clipboard_send_cancelled, 1, ['original', text])!
	require_screen_share_records(desktop.home, .screen_share_clipboard_send_completed, 1, ['original', text])!
	require_screen_share_records(desktop.home, .screen_share_clipboard_receive_copied, 1, ['original', text])!
}

fn test_file_offer_requires_local_selection_and_stops_with_the_share() ! {
	was_managed := desktop_managed_session
	desktop_managed_session = true
	defer { desktop_managed_session = was_managed }
	pixels := [u32(0), 0, 0, 0]!
	base := os.join_path(screen_share_test_root(), 'vinix-offer-${os.getpid()}')
	os.mkdir(base, mode: 0o700)!
	outgoing := base + '/outgoing.bin'
	os.write_file(outgoing, 'selected file')!
	mut desktop := Desktop{
		running: true
		next_id: 1
		home: base
		canvas: Canvas{ width: 2, height: 2, physical_width: 2, physical_height: 2, stride: 2,
			pixels: unsafe { &pixels[0] } }
	}
	mut peer := share_clipboard_test_peer(mut desktop, monotonic_millis())!
	previous := os.getenv_opt('VINIX_SESSION_RUNTIME')
	os.setenv('VINIX_SESSION_RUNTIME', base, true)
	defer {
		desktop.stop_screen_share()
		peer.close()
		if value := previous { os.setenv('VINIX_SESSION_RUNTIME', value, true) }
		else { os.unsetenv('VINIX_SESSION_RUNTIME') }
		os.rmdir_all(base) or { panic(err) }
	}
	desktop.open_screen_share_file_dialog(.offer)
	assert desktop.hub.dialog.transfer == .none_
	desktop.tray.flyout = .share
	desktop.targets << HitTarget{
		action_id: action_screen_share_offer_file
		world: .desktop
		width: 2
		height: 2
	}
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer, buttons: 1 })
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer })
	assert desktop.hub.dialog.transfer == .none_
	endpoint := sessionipc.session_runtime_directory() + '/screen-share-file'
	desktop.open_screen_share_file_dialog(.offer)
	assert desktop.hub.dialog.transfer == .offer
	assert desktop.windows.len == 1
	assert !os.exists(endpoint)
	for row in 0 .. desktop.hub.dialog.count {
		if desktop.hub.dialog.entries[row].str() == 'outgoing.bin' {
			assert desktop.handle_shell_dialog(desktop.hub.dialog.actions[row])
			break
		}
	}
	assert desktop.hub.dialog.selected >= 0
	assert !os.exists(endpoint)
	require_screen_share_records(desktop.home, .screen_share_file_send_approved, 0, [])!
	assert desktop.handle_shell_dialog('dialog.accept')
	assert desktop.hub.dialog.transfer == .none_
	assert desktop.windows.len == 0
	assert desktop.screen_share.file_phase() == .offered
	assert os.exists(endpoint)
	mut download := windowfb.connect(endpoint)!
	defer { download.close() }
	request := 'GET /file HTTP/1.0\r\n\r\n'
	assert desktop_write_all(download.fd, request.str, u64(request.len))
	desktop.tick_screen_share(false)
	assert desktop.screen_share.file_phase() == .sending
	desktop.handle_tray_action(action_screen_share_cancel_file)
	desktop.handle_tray_action(action_screen_share_cancel_file)
	assert desktop.screen_share.file_phase() == .idle
	assert desktop.screen_share.phase() == .sharing && !os.exists(endpoint)

	assert desktop.screen_share.offer_file(outgoing, monotonic_millis())
	mut refused := windowfb.connect(endpoint)!
	defer { refused.close() }
	invalid_request := 'GET /missing HTTP/1.0\r\n\r\n'
	assert desktop_write_all(refused.fd, invalid_request.str, u64(invalid_request.len))
	desktop.tick_screen_share(false)
	assert desktop.screen_share.file_phase() == .failed
	require_screen_share_records(desktop.home, .screen_share_file_send_completed, 0, [])!

	assert desktop.screen_share.offer_file(outgoing, monotonic_millis())
	mut receiver := windowfb.connect(endpoint)!
	defer { receiver.close() }
	assert desktop_write_all(receiver.fd, request.str, u64(request.len))
	desktop.tick_screen_share(false)
	assert desktop.screen_share.file_phase() == .sending
	require_screen_share_records(desktop.home, .screen_share_file_send_completed, 0, [])!
	desktop.tick_screen_share(false)
	assert desktop.screen_share.file_phase() == .complete
	expected := 'HTTP/1.0 200 OK\r\nConnection: close\r\nContent-Type: application/octet-stream\r\nCache-Control: no-store\r\nContent-Length: 13\r\n\r\nselected file'
	mut response := []u8{len: expected.len}
	sessionipc.session_read_exact(receiver.fd, response.data, response.len, 100)!
	assert response.bytestr() == expected
	mut byte := u8(0)
	assert desktop_read(receiver.fd, &byte, 1) == 0
	desktop.tick_screen_share(false)
	desktop.handle_tray_action(action_screen_share_cancel_file)

	assert desktop.screen_share.offer_file(outgoing, monotonic_millis())
	desktop.idle.display_off = true
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off
	assert !os.exists(endpoint)
	private_values := [outgoing, 'outgoing.bin', 'selected file']
	require_screen_share_records(desktop.home, .screen_share_file_send_approved, 1, private_values)!
	require_screen_share_records(desktop.home, .screen_share_file_send_cancelled, 1, private_values)!
	require_screen_share_records(desktop.home, .screen_share_file_send_completed, 1, private_values)!
	require_screen_share_records(desktop.home, .screen_share_file_send_expired, 0, private_values)!
}

fn assert_screen_share_video_waiting(fd int) {
	mut byte := u8(0)
	sessionipc.session_read_exact(fd, &byte, 1, 20) or {
		assert err.msg() == 'session request timed out'
		unsafe { err.free() }
		return
	}
	assert false, 'viewer received a withheld framebuffer'
}

fn test_screen_share_file_picker_stays_private_until_a_complete_redraw() ! {
	was_managed := desktop_managed_session
	desktop_managed_session = true
	defer { desktop_managed_session = was_managed }
	base := os.join_path(screen_share_test_root(), 'vix-private-picker-${os.getpid()}')
	os.mkdir(base, mode: 0o700)!
	mut desktop := Desktop{
		running: true
		next_id: 1
		home: base
		canvas: new_canvas(80, 60)
		pointer_x: 30
		pointer_y: 20
	}
	desktop.settings.wallpaper_image = -1
	desktop.settings.theme = .windows7
	public_window := desktop.spawn('Thumbnail fixture', .dialog, 3, 3, 10, 10)
	now := monotonic_millis()
	mut peer := share_clipboard_test_peer(mut desktop, now)!
	defer {
		desktop.stop_screen_share()
		desktop.close_window(public_window)
		peer.close()
		desktop.free_wallpaper()
		desktop.glass_release()
		unsafe {
			free(desktop.canvas.pixels)
			desktop.cursor_backing.pixels.free()
		}
		os.rmdir_all(base) or { panic(err) }
	}
	private_scene := ui.screen(0xabcdef, []ui.Element{})
	clean_scene := ui.screen(0x123456, []ui.Element{})
	defer { free_tree(private_scene) free_tree(clean_scene) }
	desktop.render_desktop_frame(clean_scene, desktop.canvas_damage())
	assert desktop.windows[0].thumbnail.len > 0
	assert desktop.windows[0].thumbnail.all(it == u32(0x123456))
	request := [u8(3), 0, 0, 0, 0, 0, 0, 1, 0, 1]!
	for i, manually_paused in [false, true] {
		tick := now + i64(i) * 4000
		desktop.tray.flyout = .share
		if manually_paused {
			desktop.handle_screen_share_action_at(action_screen_share_pause_video, tick)
			assert desktop.screen_share.video_paused()
		}
		desktop.open_screen_share_file_dialog(.offer)
		assert desktop.hub.dialog.transfer == .offer && desktop.screen_share_frame().withheld
		desktop.taskbar_preview.last_capture = 0
		desktop.render_desktop_frame(private_scene, desktop.canvas_damage())
		assert unsafe { desktop.canvas.pixels[0] } == 0xabcdef
		assert desktop.windows[0].thumbnail.all(it == u32(0x123456))
		_ = desktop.glass_backdrop(1, 0, 0, 16, 16, 0, 0, 0, 0)
		assert desktop.glass.allocated
		assert desktop_write_all(peer.fd, &request[0], u64(request.len))
		desktop.tick_screen_share_at(true, tick + 300)
		assert_screen_share_video_waiting(peer.fd)
		assert desktop.handle_shell_dialog_at('dialog.cancel', tick + 400)
		assert desktop.hub.dialog.transfer == .none_ && desktop.screen_share_frame().withheld
		desktop.tick_screen_share_at(false, tick + 500)
		assert_screen_share_video_waiting(peer.fd)
		desktop.pointer_x = 37
		_, _ = desktop.move_cursor()
		desktop.tick_screen_share_at(true, tick + 600)
		assert_screen_share_video_waiting(peer.fd)
		desktop.render_desktop_frame(clean_scene, DamageRect{x: 20, y: 0, w: 10, h: 10, valid: true})
		assert unsafe { desktop.canvas.pixels[0] } == 0xabcdef
		assert desktop.glass.allocated
		desktop.tick_screen_share_at(true, tick + 700)
		assert_screen_share_video_waiting(peer.fd)
		desktop.render_desktop_frame(clean_scene, desktop.canvas_damage())
		assert !desktop.screen_share_frame().withheld
		assert !desktop.glass.allocated
		assert desktop.windows[0].thumbnail.all(it == u32(0x123456))
		desktop.tick_screen_share_at(true, tick + 800)
		if manually_paused {
			assert desktop.screen_share.video_paused()
			assert_screen_share_video_waiting(peer.fd)
			desktop.tray.flyout = .share
			desktop.handle_screen_share_action_at(action_screen_share_resume_video, tick + 900)
			desktop.tick_screen_share_at(false, tick + 900)
		}
		mut response := [20]u8{}
		sessionipc.session_read_exact(peer.fd, &response[0], response.len, 100)!
		assert response[..4] == [u8(0), 0, 0, 1]
		assert response[16..] == [u8(0x56), 0x34, 0x12, 0]
	}
}

fn test_application_file_pickers_withhold_video_across_replacement_and_partial_redraw() ! {
	was_managed := desktop_managed_session
	desktop_managed_session = true
	defer { desktop_managed_session = was_managed }
	base := os.join_path(screen_share_test_root(), 'vix-app-picker-${os.getpid()}')
	os.mkdir(base, mode: 0o700)!
	private_name := 'unrelated-private-file.txt'
	os.write_file(os.join_path(base, private_name), '')!
	mut desktop := Desktop{
		running: true
		next_id: 1
		home: base
		canvas: new_canvas(80, 60)
		pointer_x: 30
		pointer_y: 20
	}
	desktop.settings.wallpaper_image = -1
	now := monotonic_millis()
	mut peer := share_test_peer_with_access(mut desktop, now, .control)!
	previous := os.getenv_opt('VINIX_SESSION_RUNTIME')
	os.setenv('VINIX_SESSION_RUNTIME', base, true)
	defer {
		desktop.stop_screen_share()
		peer.close()
		desktop.free_wallpaper()
		unsafe {
			free(desktop.canvas.pixels)
			desktop.cursor_backing.pixels.free()
		}
		if value := previous { os.setenv('VINIX_SESSION_RUNTIME', value, true) }
		else { os.unsetenv('VINIX_SESSION_RUNTIME') }
		os.rmdir_all(base) or { panic(err) }
	}
	assert desktop.screen_share.controlling()
	private_scene := ui.screen(0xabcdef, []ui.Element{})
	public_scene := ui.screen(0x123456, []ui.Element{})
	defer { free_tree(private_scene) free_tree(public_scene) }
	request := [u8(3), 0, 0, 0, 0, 0, 0, 1, 0, 1]!
	mut portal := SessionMessage{pid: C.getpid(), count: 7}
	portal.fields[1].set('app-file')!
	portal.fields[4].set(base)!
	for i, manually_paused in [false, true] {
		tick := now + i64(i) * 4_000
		if manually_paused {
			desktop.tray.flyout = .share
			desktop.handle_screen_share_action_at(action_screen_share_pause_video, tick)
			desktop.close_tray_flyout()
			assert desktop.screen_share.video_paused()
		}
		portal.fields[2].set('0')!
		desktop.open_shell_dialog(portal)
		assert desktop.hub.dialog.transfer == .none_ && desktop.hub.dialog.pid == portal.pid
		assert desktop.hub.dialog.entries[..desktop.hub.dialog.count].any(it.str() == private_name)
		assert desktop.screen_share_frame().withheld
		first_window := desktop.hub.dialog.window
		desktop.render_desktop_frame(private_scene, desktop.canvas_damage())
		assert desktop_write_all(peer.fd, &request[0], u64(request.len))
		desktop.tick_screen_share_at(true, tick + 300)
		assert desktop.screen_share.phase() == .sharing && !desktop.screen_share.controlling()
		assert_screen_share_video_waiting(peer.fd)
		portal.fields[2].set('2')!
		portal.fields[5].set('draft.txt')!
		desktop.open_shell_dialog(portal)
		assert desktop.hub.dialog.kind == 2 && desktop.hub.dialog.window != first_window
		desktop.render_desktop_frame(private_scene, desktop.canvas_damage())
		desktop.tick_screen_share_at(true, tick + 400)
		assert_screen_share_video_waiting(peer.fd)
		assert desktop.handle_shell_dialog_at('dialog.cancel', tick + 500)
		assert desktop.hub.dialog.pid == 0 && desktop.screen_share_frame().withheld
		desktop.render_desktop_frame(public_scene, DamageRect{x: 20, y: 0, w: 10, h: 10, valid: true})
		assert unsafe { desktop.canvas.pixels[0] } == 0xabcdef
		desktop.tick_screen_share_at(true, tick + 600)
		assert_screen_share_video_waiting(peer.fd)
		desktop.render_desktop_frame(public_scene, desktop.canvas_damage())
		assert !desktop.screen_share_frame().withheld
		desktop.tick_screen_share_at(true, tick + 700)
		if manually_paused {
			assert desktop.screen_share.video_paused()
			assert_screen_share_video_waiting(peer.fd)
			desktop.tray.flyout = .share
			desktop.handle_screen_share_action_at(action_screen_share_resume_video, tick + 800)
			desktop.tick_screen_share_at(false, tick + 800)
		}
		mut response := [20]u8{}
		sessionipc.session_read_exact(peer.fd, &response[0], response.len, 100)!
		assert response[..4] == [u8(0), 0, 0, 1]
		assert response[16..] == [u8(0x56), 0x34, 0x12, 0]
	}
}

fn test_screen_share_records_transfer_deadline_expiry_once() ! {
	was_managed := desktop_managed_session
	desktop_managed_session = true
	defer { desktop_managed_session = was_managed }
	pixels := [u32(0), 0, 0, 0]!
	base := os.join_path(screen_share_test_root(), 'vexp-${os.getpid()}')
	os.mkdir(base, mode: 0o700)!
	local_file := base + '/selected-expiry.bin'
	os.write_file(local_file, 'expiring file body')!
	mut desktop := Desktop{
		running: true
		next_id: 1
		home: os.real_path(base)
		canvas: Canvas{ width: 2, height: 2, physical_width: 2, physical_height: 2, stride: 2,
			pixels: unsafe { &pixels[0] } }
	}
	desktop.hub.initialized = true
	desktop.hub.clipboard = &sessioncore.Exchange{}
	mut peer := share_clipboard_test_peer(mut desktop, monotonic_millis())!
	previous := os.getenv_opt('VINIX_SESSION_RUNTIME')
	os.setenv('VINIX_SESSION_RUNTIME', base, true)
	defer {
		desktop.stop_screen_share()
		peer.close()
		if value := previous { os.setenv('VINIX_SESSION_RUNTIME', value, true) }
		else { os.unsetenv('VINIX_SESSION_RUNTIME') }
		os.rmdir_all(base) or { panic(err) }
	}
	desktop.report_screen_share_change()
	desktop.tray.flyout = .share
	desktop.open_screen_share_file_dialog(.offer)
	for row in 0 .. desktop.hub.dialog.count {
		if desktop.hub.dialog.entries[row].str() == 'selected-expiry.bin' {
			assert desktop.handle_shell_dialog(desktop.hub.dialog.actions[row])
			break
		}
	}
	assert desktop.hub.dialog.selected >= 0
	assert desktop.handle_shell_dialog('dialog.accept')
	assert desktop.screen_share.file_phase() == .offered
	now := monotonic_millis()
	desktop.screen_share_upload_action(action_screen_share_receive_file, now)
	assert desktop.screen_share.upload_phase() == .waiting
	assert desktop.record_session_copy('expiring clipboard text', C.getpid(), false)
	assert desktop.screen_share_clipboard_action(action_screen_share_receive_text, now)
	assert desktop.screen_share_clipboard_action(action_screen_share_send_text, now)
	private_values := [local_file, 'selected-expiry.bin', 'expiring file body', 'expiring clipboard text']
	for kind in [diagnosticlog.Kind.screen_share_clipboard_send_expired, .screen_share_clipboard_receive_expired,
		.screen_share_file_send_expired, .screen_share_file_receive_expired] {
		require_screen_share_records(desktop.home, kind, 0, private_values)!
	}
	desktop.tick_screen_share_at(false, now + 60_000)
	desktop.tick_screen_share_at(false, now + 60_001)
	assert desktop.screen_share.phase() == .sharing
	assert desktop.screen_share.clipboard_phase() == .idle && !desktop.screen_share.clipboard_send_pending()
	assert desktop.screen_share.file_phase() == .failed && desktop.screen_share.upload_phase() == .failed
	for kind in [diagnosticlog.Kind.screen_share_clipboard_send_expired, .screen_share_clipboard_receive_expired,
		.screen_share_file_send_expired, .screen_share_file_receive_expired] {
		require_screen_share_records(desktop.home, kind, 1, private_values)!
	}
	for kind in [diagnosticlog.Kind.screen_share_clipboard_send_cancelled, .screen_share_clipboard_receive_cancelled,
		.screen_share_file_send_cancelled, .screen_share_file_receive_cancelled] {
		require_screen_share_records(desktop.home, kind, 0, private_values)!
	}
}

fn test_screen_share_cancels_all_transfers_once_from_the_local_panel() ! {
	was_managed := desktop_managed_session
	desktop_managed_session = true
	defer { desktop_managed_session = was_managed }
	base := os.join_path(screen_share_test_root(), 'vcan-${os.getpid()}')
	os.mkdir(base, mode: 0o700)!
	path := base + '/private-cancel.bin'
	os.write_file(path, 'unused file payload')!
	pixels := [u32(0x123456), 0, 0, 0]!
	mut desktop := Desktop{
		running: true
		home: os.real_path(base)
		canvas: Canvas{width: 2, height: 2, physical_width: 2, physical_height: 2, stride: 2,
			pixels: unsafe { &pixels[0] }}
	}
	now := monotonic_millis()
	mut viewer := share_clipboard_test_peer(mut desktop, now)!
	previous := os.getenv_opt('VINIX_SESSION_RUNTIME')
	os.setenv('VINIX_SESSION_RUNTIME', base, true)
	defer {
		desktop.stop_screen_share()
		viewer.close()
		if value := previous { os.setenv('VINIX_SESSION_RUNTIME', value, true) }
		else { os.unsetenv('VINIX_SESSION_RUNTIME') }
		os.rmdir_all(base) or { panic(err) }
	}
	desktop.report_screen_share_change()
	assert desktop.screen_share.arm_clipboard(now + 1)
	assert desktop.screen_share.send_clipboard('unused clipboard payload', now + 1)
	assert desktop.screen_share.offer_file(path, now + 1)
	assert desktop.screen_share.arm_upload(now + 1)
	assert desktop.screen_share.arm_audio(now + 1)
	// The tray dispatcher cannot invoke the control with the local panel closed.
	desktop.handle_tray_action(action_screen_share_cancel_transfers)
	assert desktop.screen_share.transfers_pending()
	desktop.tray.flyout = .share
	begin_frame_elements()
	mut offered := frame_elements(20)
	_ = desktop.screen_share_controls(mut offered, 14, 236)
	assert offered.any(it.id == action_screen_share_cancel_transfers)
	free_tree(ui.screen(0, offered))

	fd := desktop.screen_share.input_fd()
	desktop.handle_tray_action(action_screen_share_cancel_transfers)
	desktop.handle_tray_action(action_screen_share_cancel_transfers)
	assert desktop.screen_share.input_fd() == fd && desktop.screen_share.phase() == .sharing
	assert !desktop.screen_share.transfers_pending() && desktop.tray.flyout == .share
	begin_frame_elements()
	mut cancelled := frame_elements(20)
	_ = desktop.screen_share_controls(mut cancelled, 14, 236)
	assert cancelled.all(it.id != action_screen_share_cancel_transfers)
	free_tree(ui.screen(0, cancelled))
	mut reply := [20]u8{}
	update := [u8(3), 0, 0, 0, 0, 0, 0, 1, 0, 1]!
	assert desktop_write_all(viewer.fd, &update[0], u64(update.len))
	desktop.tick_screen_share_at(true, now + 5)
	sessionipc.session_read_exact(viewer.fd, &reply[0], reply.len, 100)!
	assert reply[16..] == [u8(0x56), 0x34, 0x12, 0]
	private_values := [path, 'private-cancel.bin', 'unused file payload', 'unused clipboard payload']
	require_screen_share_records(desktop.home, .screen_share_transfers_cancelled, 1, private_values)!
	require_screen_share_records(desktop.home, .screen_share_stopped, 0, private_values)!
}

fn test_file_offer_labels_are_translated_and_renderable() {
	fonts := load_fonts()
	for language in desktop_languages {
		for key in ['tray.share.file.offer', 'tray.share.file.cancel', 'tray.share.file.waiting',
			'tray.share.file.sending', 'tray.share.file.complete', 'tray.share.file.failed',
			'tray.share.file.invalid', action_screen_share_cancel_transfers]! {
			text := desktop_translation(language, key)
			assert text.len > 0, '${language.code()} ${key} lacks a label'
			for point in text.runes() {
				if point == ` ` { continue }
				for font in fonts {
					glyph := font.glyph_for(u32(point))
					assert glyph.width > 0 && glyph.height > 0, '${language.code()} ${key} cannot render ${point}'
				}
			}
		}
	}
}

fn test_incoming_file_needs_local_receive_and_save_actions() ! {
	was_managed := desktop_managed_session
	desktop_managed_session = true
	defer { desktop_managed_session = was_managed }
	assert screen_share_available()
	pixels := [u32(0), 0, 0, 0]!
	base := os.join_path(screen_share_test_root(), 'vix-up-${os.getpid()}')
	os.mkdir(base, mode: 0o700)!
	mut desktop := Desktop{
		running: true
		next_id: 1
		home: os.real_path(base)
		canvas: Canvas{ width: 2, height: 2, physical_width: 2, physical_height: 2, stride: 2,
			pixels: unsafe { &pixels[0] } }
	}
	mut rfb := share_clipboard_test_peer(mut desktop, monotonic_millis())!
	previous := os.getenv_opt('VINIX_SESSION_RUNTIME')
	os.setenv('VINIX_SESSION_RUNTIME', base, true)
	defer {
		desktop.stop_screen_share()
		rfb.close()
		if value := previous { os.setenv('VINIX_SESSION_RUNTIME', value, true) }
		else { os.unsetenv('VINIX_SESSION_RUNTIME') }
		os.rmdir_all(base) or { panic(err) }
	}
	endpoint := sessionipc.session_runtime_directory() + '/screen-share-upload'
	desktop.handle_tray_action(action_screen_share_receive_file)
	assert !os.exists(endpoint)
	desktop.tray.flyout = .share
	desktop.open_screen_share_file_dialog(.receive)
	assert desktop.hub.dialog.transfer == .none_
	desktop.targets << HitTarget{
		action_id: action_screen_share_receive_file
		world: .desktop
		width: 2
		height: 2
	}
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer, buttons: 1 })
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer })
	assert desktop.screen_share.upload_phase() == .idle
	require_screen_share_records(desktop.home, .screen_share_file_receive_approved, 0, [])!

	desktop.handle_tray_action(action_screen_share_receive_file)
	assert desktop.screen_share.upload_phase() == .waiting
	desktop.handle_tray_action(action_screen_share_receive_file)
	mut upload := windowfb.connect(endpoint)!
	payload := 'x\x00private-upload-content'
	packet := 'POST /file HTTP/1.0\r\nContent-Disposition: attachment; filename=remote.bin\r\nContent-Length: ${payload.len}\r\n\r\n${payload}'
	assert desktop_write_all(upload.fd, packet.str, u64(packet.len))
	desktop.tick_screen_share(false)
	desktop.tick_screen_share(false)
	upload.close()
	assert desktop.screen_share.upload_phase() == .ready
	assert !os.exists(endpoint)
	assert !os.exists(base + '/remote.bin')
	assert desktop.windows.len == 0
	desktop.screen_share_upload_action(action_screen_share_save_upload, monotonic_millis())
	assert desktop.hub.dialog.transfer == .receive
	assert desktop.screen_share_frame().withheld
	assert desktop.hub.dialog.filename.len == 0
	assert desktop.windows.len == 1
	assert desktop.shell_dialog_keys('local.bin')
	assert !os.exists(base + '/local.bin')
	os.write_file(base + '/local.bin', 'existing file')!
	assert desktop.handle_shell_dialog('dialog.accept')
	assert os.read_file(base + '/local.bin')! == 'existing file'
	assert desktop.hub.dialog.transfer == .receive
	assert desktop.screen_share.upload_phase() == .ready
	require_screen_share_records(desktop.home, .screen_share_file_receive_saved, 0, [])!
	desktop.hub.dialog.filename.set('saved.bin')!
	assert desktop.shell_dialog_keys('\n')
	assert os.read_file(base + '/saved.bin')! == payload
	assert desktop.screen_share.upload_phase() == .saved
	assert desktop.hub.dialog.transfer == .none_
	assert desktop.screen_share_frame().withheld
	desktop.tick_screen_share(false)
	assert desktop.handle_shell_dialog('dialog.accept')
	desktop.handle_tray_action(action_screen_share_cancel_upload)
	require_screen_share_records(desktop.home, .screen_share_file_receive_cancelled, 0, [])!

	desktop.screen_share_upload_action(action_screen_share_receive_file, monotonic_millis())
	mut second := windowfb.connect(endpoint)!
	assert desktop_write_all(second.fd, packet.str, u64(packet.len))
	desktop.tick_screen_share(false)
	desktop.tick_screen_share(false)
	second.close()
	assert desktop.screen_share.upload_phase() == .ready
	desktop.handle_tray_action(action_screen_share_cancel_upload)
	desktop.handle_tray_action(action_screen_share_cancel_upload)
	assert desktop.screen_share.upload_phase() == .idle
	assert desktop.screen_share.phase() == .sharing && !os.exists(base + '/remote.bin')

	desktop.screen_share_upload_action(action_screen_share_receive_file, monotonic_millis())
	mut third := windowfb.connect(endpoint)!
	assert desktop_write_all(third.fd, packet.str, u64(packet.len))
	desktop.tick_screen_share(false)
	desktop.tick_screen_share(false)
	third.close()
	assert desktop.screen_share.upload_phase() == .ready
	desktop.screen_share_upload_action(action_screen_share_save_upload, monotonic_millis())
	assert desktop.hub.dialog.transfer == .receive
	desktop.idle.display_off = true
	desktop.tick_screen_share(false)
	assert desktop.hub.dialog.transfer == .none_
	assert desktop.screen_share.phase() == .off
	assert desktop.screen_share.upload_phase() == .idle
	private_values := ['remote.bin', 'local.bin', 'saved.bin', 'existing file', 'private-upload-content']
	require_screen_share_records(desktop.home, .screen_share_file_receive_approved, 3, private_values)!
	require_screen_share_records(desktop.home, .screen_share_file_receive_cancelled, 1, private_values)!
	require_screen_share_records(desktop.home, .screen_share_file_receive_saved, 1, private_values)!
	require_screen_share_records(desktop.home, .screen_share_file_receive_expired, 0, private_values)!
}

fn test_incoming_file_labels_are_translated_and_renderable() {
	fonts := load_fonts()
	mut missing := []string{}
	for language in desktop_languages {
		for key in ['tray.share.upload.receive', 'tray.share.upload.cancel', 'tray.share.upload.waiting',
			'tray.share.upload.ready', 'tray.share.upload.save', 'tray.share.upload.invalid',
			'tray.share.upload.failed', 'tray.share.upload.saved', action_screen_share_allow_audio,
			action_screen_share_cancel_audio, action_screen_share_cancel_send,
			'tray.share.text.cancel_receive', 'tray.share.audio.waiting',
			'tray.share.audio.playing', 'tray.share.control', 'tray.share.control_revoked',
			action_screen_share_approve_timed, action_screen_share_limit_view,
			action_screen_share_shorten_view, 'tray.share.timed_active',
			'tray.share.control_short', 'tray.share.timed_remaining',
			'tray.share.waiting_remaining', 'tray.share.confirm_remaining',
			action_screen_share_pause_video, action_screen_share_resume_video, action_screen_share_stop,
			'tray.share.video.paused', 'tray.share.video.paused_remaining',
			'tray.share.audio.complete', 'tray.share.audio.failed']! {
			text := desktop_translation(language, key)
			assert text.len > 0, '${language.code()} ${key} lacks a label'
			if key in ['tray.share.control', 'tray.share.control_revoked', action_screen_share_approve_timed,
				action_screen_share_limit_view, action_screen_share_shorten_view, 'tray.share.timed_active']! {
				for scale in [1, 2]! {
					desktop := Desktop{fonts: fonts, canvas: Canvas{scale: scale}}
					width := desktop.face_for(ui.TextStyle{size: 12}).text_width(text)
					assert width <= tray_flyout_width - 28, '${language.code()} ${key} does not fit the panel'
				}
			}
			for point in text.runes() {
				if point == ` ` { continue }
				for font in fonts {
					glyph := font.glyph_for(u32(point))
					if glyph.width <= 0 || glyph.height <= 0 {
						missing << '${language.code()} ${key} cannot render ${point}'
						break
					}
				}
			}
		}
		for index, key in ['tray.share.timed_remaining', 'tray.share.waiting_remaining',
			'tray.share.confirm_remaining', 'tray.share.video.paused_remaining']! {
			text := desktop_translation(language, key)
			assert text.contains('{0}')
			timed := tr_substitute(text, ['15:00', '2:00', '0:30', '15:00']![index], '', '')
			for scale in [1, 2]! {
				desktop := Desktop{fonts: fonts, canvas: Canvas{scale: scale}}
				assert desktop.face_for(ui.TextStyle{size: 12}).text_width(timed) <= tray_flyout_width - 28, '${language.code()} ${key} does not fit the panel'
			}
			unsafe { timed.free() }
		}
		badge := '${desktop_translation(language, 'tray.share.control_short')} 5:00'
		for scale in [1, 2]! {
			desktop := Desktop{fonts: fonts, canvas: Canvas{scale: scale}}
			assert desktop.face_for(ui.TextStyle{size: 11, bold: true}).text_width(badge) <= screen_share_badge_width - 8, '${language.code()} countdown does not fit the badge'
			assert desktop.face_for(ui.TextStyle{size: 11, bold: true}).text_width(desktop_translation(language, 'tray.share.video.paused')) <= screen_share_badge_width - 8, '${language.code()} paused status does not fit the badge'
			for key in [action_screen_share_pause_video, action_screen_share_resume_video, action_screen_share_stop]! {
				assert desktop.face_for(ui.TextStyle{size: 12}).text_width(desktop_translation(language, key)) <= (tray_flyout_width - 36) / 2, '${language.code()} ${key} does not fit its sharing button'
			}
		}
		unsafe { badge.free() }
	}
	assert missing.len == 0, missing.join(', ')
}

fn test_audio_clip_needs_local_panel_action_and_revokes_on_close() ! {
	was_managed := desktop_managed_session
	desktop_managed_session = true
	defer { desktop_managed_session = was_managed }
	assert screen_share_available()
	pixels := [u32(0), 0, 0, 0]!
	base := os.join_path(screen_share_test_root(), 'vix-audio-${os.getpid()}')
	os.mkdir(base, mode: 0o700)!
	mut desktop := Desktop{
		running: true
		home: os.real_path(base)
		canvas: Canvas{ width: 2, height: 2, physical_width: 2, physical_height: 2, stride: 2,
			pixels: unsafe { &pixels[0] } }
	}
	mut rfb := share_clipboard_test_peer(mut desktop, monotonic_millis())!
	previous := os.getenv_opt('VINIX_SESSION_RUNTIME')
	os.setenv('VINIX_SESSION_RUNTIME', base, true)
	defer {
		desktop.stop_screen_share()
		rfb.close()
		if value := previous { os.setenv('VINIX_SESSION_RUNTIME', value, true) }
		else { os.unsetenv('VINIX_SESSION_RUNTIME') }
		os.rmdir_all(base) or { panic(err) }
	}
	endpoint := sessionipc.session_runtime_directory() + '/screen-share-audio'
	desktop.handle_tray_action(action_screen_share_allow_audio)
	assert !os.exists(endpoint)
	desktop.tray.flyout = .share
	desktop.targets << HitTarget{
		action_id: action_screen_share_allow_audio
		world: .desktop
		width: 2
		height: 2
	}
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer, buttons: 1 })
	desktop.screen_share_pointer(remoteshare.InputEvent{ kind: .pointer })
	assert desktop.screen_share.audio_phase() == .idle
	require_screen_share_records(desktop.home, .screen_share_audio_receive_approved, 0, [])!
	desktop.handle_tray_action(action_screen_share_allow_audio)
	assert desktop.screen_share.audio_phase() == .waiting
	desktop.handle_tray_action(action_screen_share_allow_audio)
	assert os.exists(endpoint)
	desktop.handle_tray_action(action_screen_share_cancel_audio)
	desktop.handle_tray_action(action_screen_share_cancel_audio)
	assert desktop.screen_share.audio_phase() == .idle
	assert !os.exists(endpoint)
	desktop.handle_tray_action(action_screen_share_allow_audio)
	desktop.close_tray_flyout()
	assert desktop.screen_share.audio_phase() == .idle
	assert !os.exists(endpoint)
	require_screen_share_records(desktop.home, .screen_share_audio_receive_expired, 0, [])!

	desktop.tray.flyout = .share
	desktop.handle_tray_action(action_screen_share_allow_audio)
	now := monotonic_millis()
	mut incomplete := windowfb.connect(endpoint)!
	defer { incomplete.close() }
	request := 'POST /audio HTTP/1.0\r\nContent-Length: 32\r\n\r\nprivate audio bytes!'
	assert desktop_write_all(incomplete.fd, request.str, u64(request.len))
	desktop.tick_screen_share_at(false, now)
	assert desktop.screen_share.audio_phase() == .waiting && !os.exists(endpoint)
	desktop.tick_screen_share_at(false, now + 30_000)
	desktop.tick_screen_share_at(false, now + 30_001)
	assert desktop.screen_share.audio_phase() == .failed && desktop.screen_share.phase() == .sharing
	mut byte := u8(0)
	assert desktop_read(incomplete.fd, &byte, 1) == 0
	require_screen_share_records(desktop.home, .screen_share_audio_receive_expired, 1,
		[endpoint, 'screen-share-audio', 'private audio bytes!'])!
	require_screen_share_records(desktop.home, .screen_share_audio_playback_failed, 0, [])!

	mut approvals := 4
	mut failures := 0
	// The macOS host has no Vinix audio output, so a valid clip reaches a real failing worker.
	$if macos {
		desktop.handle_tray_action(action_screen_share_allow_audio)
		mut clip := windowfb.connect(endpoint)!
		defer { clip.close() }
		body := 'test-private-pcm'
		upload := 'POST /audio HTTP/1.0\r\nContent-Length: ${body.len}\r\n\r\n${body}'
		assert desktop_write_all(clip.fd, upload.str, u64(upload.len))
		desktop.tick_screen_share(false)
		assert desktop.screen_share.audio_phase() == .playing
		deadline := monotonic_millis() + 1000
		for desktop.screen_share.audio_phase() == .playing && monotonic_millis() < deadline {
			time.sleep(time.millisecond)
			desktop.tick_screen_share(false)
		}
		assert desktop.screen_share.audio_phase() == .failed && desktop.screen_share.phase() == .sharing
		assert desktop_read(clip.fd, &byte, 1) == 0
		desktop.tick_screen_share(false)
		approvals++
		failures++
		require_screen_share_records(desktop.home, .screen_share_audio_playback_failed, failures,
			[endpoint, 'screen-share-audio', body])!
	}

	desktop.tray.flyout = .share
	desktop.handle_tray_action(action_screen_share_allow_audio)
	$if macos {
		mut revoked := windowfb.connect(endpoint)!
		defer { revoked.close() }
		upload := 'POST /audio HTTP/1.0\r\nContent-Length: 4\r\n\r\n0000'
		assert desktop_write_all(revoked.fd, upload.str, u64(upload.len))
		desktop.tick_screen_share(false)
		assert desktop.screen_share.audio_phase() == .playing
	}
	desktop.idle.display_off = true
	desktop.tick_screen_share(false)
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off
	assert desktop.screen_share.audio_phase() == .idle
	assert !os.exists(endpoint)
	require_screen_share_records(desktop.home, .screen_share_audio_receive_approved, approvals, ['screen-share-audio'])!
	require_screen_share_records(desktop.home, .screen_share_audio_receive_cancelled, 1, ['screen-share-audio'])!
	require_screen_share_records(desktop.home, .screen_share_audio_receive_expired, 1, ['screen-share-audio'])!
	require_screen_share_records(desktop.home, .screen_share_audio_playback_completed, 0, [])!
	require_screen_share_records(desktop.home, .screen_share_audio_playback_failed, failures, ['screen-share-audio'])!
}
