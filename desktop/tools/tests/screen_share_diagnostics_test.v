// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import desktop.diagnosticlog
import desktop.sessionipc
import desktop.windowfb
import json2
import os
import ui

$if track_heap ? {
	#include "@VMODROOT/heap_tracker.h"
	fn C.vinix_heap_begin()
	fn C.vinix_heap_end() u64
}

fn C.setsockopt(int, int, int, voidptr, u32) int

fn invite_screen_share_test_peer(mut desktop Desktop) !&windowfb.Connection {
	desktop.tray.flyout = .share
	desktop.handle_screen_share_action(action_screen_share_invite)
	assert desktop.screen_share.phase() == .waiting
	peer := windowfb.connect(sessionipc.session_runtime_directory() + '/screen-share')!
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .consent
	return peer
}

struct ScreenShareTestEvents {
mut:
	kinds []diagnosticlog.Kind
}

struct ScreenShareCloseGuard {
mut:
	allowed bool
}

fn (mut _ ScreenShareCloseGuard) build(_ ui.Rect) !ui.Element { return ui.Element{} }

fn (mut _ ScreenShareCloseGuard) handle(_ string) ! {}

fn (mut g ScreenShareCloseGuard) prepare_close() bool { return g.allowed }

fn assert_screen_share_peer_closed(fd int) {
	mut byte := u8(0)
	sessionipc.session_read_exact(fd, &byte, 1, 100) or {
		assert err.msg() == 'session connection closed'
		unsafe { err.free() }
		return
	}
	assert false
}

fn finish_screen_share_test_handshake(mut desktop Desktop, fd int, now i64) ! {
	mut response := [44]u8{}
	desktop.tick_screen_share_at(false, now)
	sessionipc.session_read_exact(fd, &response[0], 12, 100)!
	assert unsafe { tos(&response[0], 12) } == 'RFB 003.008\n'
	assert desktop_write_all(fd, &response[0], 12)
	choice := u8(1)
	for size in [2, 4, response.len] {
		desktop.tick_screen_share_at(false, now)
		desktop.tick_screen_share_at(false, now)
		sessionipc.session_read_exact(fd, &response[0], size, 100)!
		if size < response.len { assert desktop_write_all(fd, &choice, 1) }
	}
}

fn check_screen_share_countdown_frames(desktop &Desktop) {
	$if track_heap ? {
		begin_frame_elements()
		free_tree(desktop.tray_element_fragment_for_share_test())
		C.vinix_heap_begin()
		for _ in 0 .. 100 {
			begin_frame_elements()
			free_tree(desktop.tray_element_fragment_for_share_test())
		}
		assert C.vinix_heap_end() == 0
	}
}

fn (d &Desktop) tray_element_fragment_for_share_test() ui.Element {
	mut children := frame_elements(13)
	children << d.screen_share_badge(306, 228, 30)
	_ = d.screen_share_controls(mut children, 14, 236)
	return ui.screen(0, children)
}

fn test_screen_share_journal_records_only_approved_lifecycle_changes() ! {
	base := os.getenv_opt('VINIX_SCREEN_SHARE_TEST_ROOT') or { os.temp_dir() }
	home := os.join_path(os.real_path(base), 'vix-log-${os.getpid()}')
	os.mkdir(home, mode: 0o700)!
	was_managed := desktop_managed_session
	previous_runtime := os.getenv_opt('VINIX_SESSION_RUNTIME')
	previous_manager := os.getenv_opt('VINIX_SESSION_FD')
	desktop_managed_session = true
	os.setenv('VINIX_SESSION_RUNTIME', home, true)
	os.unsetenv('VINIX_SESSION_FD')
	defer {
		desktop_managed_session = was_managed
		if runtime := previous_runtime { os.setenv('VINIX_SESSION_RUNTIME', runtime, true) }
		else { os.unsetenv('VINIX_SESSION_RUNTIME') }
		if manager := previous_manager { os.setenv('VINIX_SESSION_FD', manager, true) }
		os.rmdir_all(home) or { panic(err) }
	}
	pixels := [u32(0x123456), 0, 0, 0]!
	mut desktop := Desktop{
		home:    home
		running: true
		next_id: 1
		canvas:  Canvas{ width: 640, height: 480, physical_width: 2, physical_height: 2, stride: 2,
			pixels: unsafe { &pixels[0] } }
	}
	defer { desktop.stop_screen_share() }
	journal := diagnosticlog.session(home)!

	invited := i64(1000)
	desktop.tray.flyout = .share
	desktop.handle_screen_share_action_at(action_screen_share_invite, invited)
	desktop.handle_screen_share_action_at(action_screen_share_pause_video, invited)
	desktop.update_screen_share_countdown(invited)
	assert desktop.screen_share.phase() == .waiting && desktop.screen_share_seconds == 120
	begin_frame_elements()
	waiting := desktop.tray_element_fragment_for_share_test()
	assert waiting.children.any(it.id == frame_owned_text_id && it.text.contains('2:00'))
	free_tree(waiting)
	check_screen_share_countdown_frames(&desktop)
	desktop.dirty = false
	desktop.update_screen_share_countdown(invited + 1)
	assert !desktop.dirty && desktop.screen_share_countdown_wait(5000, invited + 1) == 999
	desktop.update_screen_share_countdown(invited + 1000)
	assert desktop.dirty && desktop.screen_share_seconds == 119
	desktop.handle_screen_share_action_at(action_screen_share, invited + 1100)
	desktop.update_screen_share_countdown(invited + 1100)
	assert desktop.tray.flyout == .none_ && desktop.screen_share_seconds == 0
	desktop.dirty = false
	desktop.update_screen_share_countdown(invited + 2000)
	assert !desktop.dirty && desktop.screen_share_countdown_wait(5000, invited + 2000) == 5000
	invitation_deadline := invited + 120_000
	desktop.handle_screen_share_action_at(action_screen_share, invitation_deadline - 1)
	desktop.tick_screen_share_at(false, invitation_deadline - 1)
	desktop.update_screen_share_countdown(invitation_deadline - 1)
	assert desktop.screen_share.phase() == .waiting && desktop.screen_share_seconds == 1
	assert desktop.screen_share_countdown_wait(5000, invitation_deadline - 1) == 1
	desktop.tick_screen_share_at(false, invitation_deadline)
	desktop.update_screen_share_countdown(invitation_deadline)
	assert desktop.screen_share.phase() == .off && desktop.screen_share_seconds == 0
	assert desktop.tray.flyout == .none_ && !os.exists(home + '/.vinix-diagnostics')

	// A viewer arriving before the invitation expires gets a fresh approval window.
	fresh := invitation_deadline + 1
	desktop.tray.flyout = .share
	desktop.handle_screen_share_action_at(action_screen_share_invite, fresh)
	desktop.handle_screen_share_action_at(action_screen_share, fresh + 1)
	assert desktop.tray.flyout == .none_
	connected := fresh + 119_999
	mut pending_approval := windowfb.connect(sessionipc.session_runtime_directory() + '/screen-share')!
	defer { pending_approval.close() }
	desktop.tick_screen_share_at(false, connected)
	desktop.handle_screen_share_action_at(action_screen_share_resume_video, connected)
	desktop.update_screen_share_countdown(connected)
	assert desktop.tray.flyout == .share && desktop.screen_share.phase() == .consent
	assert desktop.screen_share_seconds == 30
	begin_frame_elements()
	approval := desktop.tray_element_fragment_for_share_test()
	assert approval.children.any(it.text == tr('tray.share.viewer'))
	assert approval.children.any(it.id == frame_owned_text_id && it.text.contains('0:30'))
	free_tree(approval)
	check_screen_share_countdown_frames(&desktop)
	desktop.update_screen_share_countdown(connected + 29_999)
	assert desktop.screen_share_seconds == 1
	assert desktop.screen_share_countdown_wait(5000, connected + 29_999) == 1
	desktop.tick_screen_share_at(false, connected + 30_000)
	desktop.update_screen_share_countdown(connected + 30_000)
	assert desktop.screen_share.phase() == .off && desktop.screen_share_seconds == 0
	assert desktop.tray.flyout == .none_
	assert_screen_share_peer_closed(pending_approval.fd)
	assert !os.exists(home + '/.vinix-diagnostics')

	mut departed := invite_screen_share_test_peer(mut desktop)!
	assert desktop.tray.flyout == .share
	departed.close()
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off && desktop.tray.flyout == .none_
	assert !os.exists(home + '/.vinix-diagnostics')

	// A click can be processed before the next sharing tick after the viewer leaves.
	mut stale := invite_screen_share_test_peer(mut desktop)!
	stale.close()
	desktop.handle_screen_share_action(action_screen_share_control)
	assert desktop.screen_share.phase() == .off
	assert !os.exists(home + '/.vinix-diagnostics')

	mut pending := invite_screen_share_test_peer(mut desktop)!
	defer { pending.close() }
	// Early data from a same-account viewer expires the request without consent.
	assert desktop_write_all(pending.fd, c'RFB 003.007\n', 12)
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off
	assert !os.exists(home + '/.vinix-diagnostics')

	mut denied := invite_screen_share_test_peer(mut desktop)!
	defer { denied.close() }
	desktop.handle_screen_share_action(action_screen_share_stop)
	assert desktop.screen_share.phase() == .off
	assert !os.exists(home + '/.vinix-diagnostics')

	mut pending_resize := invite_screen_share_test_peer(mut desktop)!
	defer { pending_resize.close() }
	desktop.canvas.physical_width = 1
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .consent
	desktop.handle_screen_share_action(action_screen_share_stop)
	assert desktop.screen_share.phase() == .off
	assert !os.exists(home + '/.vinix-diagnostics')
	desktop.canvas.physical_width = 2

	desktop.tray.flyout = .share
	desktop.handle_screen_share_action(action_screen_share_invite)
	assert desktop.screen_share.phase() == .waiting
	desktop.tick_screen_share_at(false, monotonic_millis() + 121_000)
	assert desktop.screen_share.phase() == .off
	mut unapproved := invite_screen_share_test_peer(mut desktop)!
	defer { unapproved.close() }
	desktop.tick_screen_share_at(false, monotonic_millis() + 31_000)
	assert desktop.screen_share.phase() == .off
	assert !os.exists(home + '/.vinix-diagnostics')

	mut unapproved_exit := invite_screen_share_test_peer(mut desktop)!
	defer { unapproved_exit.close() }
	desktop.request_power_off()
	assert !desktop.running && desktop.screen_share.phase() == .off
	assert_screen_share_peer_closed(unapproved_exit.fd)
	assert !os.exists(home + '/.vinix-diagnostics')
	desktop.running = true
	desktop.power = .keep_running

	mut controller := invite_screen_share_test_peer(mut desktop)!
	defer { controller.close() }
	controller_now := monotonic_millis()
	desktop.handle_screen_share_action_at(action_screen_share_control, controller_now)
	assert desktop.screen_share.controlling()
	desktop.tray.flyout = .share
	desktop.handle_screen_share_action_at(action_screen_share_pause_video, controller_now)
	assert desktop.screen_share.controlling() && !desktop.screen_share.video_paused()
	desktop.close_tray_flyout()
	assert journal.summary(component: 'screen-share')!.events == [
		diagnosticlog.Count{.screen_share_started, 1},
		diagnosticlog.Count{.screen_share_control_granted, 1},
	]
	mut response := [44]u8{}
	desktop.tick_screen_share(false)
	sessionipc.session_read_exact(controller.fd, &response[0], 12, 100)!
	assert unsafe { tos(&response[0], 12) } == 'RFB 003.008\n'
	assert desktop_write_all(controller.fd, c'RFB 003.008\n', 12)
	desktop.tick_screen_share(false)
	desktop.tick_screen_share(false)
	sessionipc.session_read_exact(controller.fd, &response[0], 2, 100)!
	assert response[0] == 1 && response[1] == 1
	choice := u8(1)
	assert desktop_write_all(controller.fd, &choice, 1)
	desktop.tick_screen_share(false)
	desktop.tick_screen_share(false)
	sessionipc.session_read_exact(controller.fd, &response[0], 4, 100)!
	assert response[0] == 0 && response[1] == 0 && response[2] == 0 && response[3] == 0
	assert desktop_write_all(controller.fd, &choice, 1)
	desktop.tick_screen_share(false)
	assert journal.summary(kind: .screen_share_handshake_completed)!.events.len == 0
	desktop.tick_screen_share(false)
	sessionipc.session_read_exact(controller.fd, &response[0], response.len, 100)!
	assert unsafe { tos(&response[24], 20) } == 'Vinix Screen Sharing'
	desktop.tick_screen_share(false)
	assert journal.summary(kind: .screen_share_handshake_completed)!.events == [
		diagnosticlog.Count{.screen_share_handshake_completed, 1},
	]
	// The viewer's pointer lands on the real sharing badge but does not
	// dispatch its local action, even while the viewer controls app windows.
	desktop.update_screen_share_countdown(controller_now)
	badge := desktop.screen_share_badge(306, 228, 30)
	defer { free_tree(badge) }
	assert badge.text.ends_with(' 5:00')
	check_screen_share_countdown_frames(&desktop)
	desktop.record_target(&badge, int(badge.frame.x), int(badge.frame.y), int(badge.frame.width),
		int(badge.frame.height))
	assert desktop.hit_action(320, 240) == action_screen_share
	viewer_click := [u8(5), 1, 0, 1, 0, 1]!
	assert desktop_write_all(controller.fd, &viewer_click[0], u64(viewer_click.len))
	desktop.tick_screen_share(false)
	assert desktop.tray.flyout == .none_ && desktop.screen_share.controlling()
	assert desktop.screen_share_input.buttons == 1
	queued_key := [u8(4), 1, 0, 0, 0, 0, 0, `a`]!
	assert desktop_write_all(controller.fd, &queued_key[0], u64(queued_key.len))
	desktop.screen_share.tick(desktop.screen_share_frame(), false, monotonic_millis())
	assert desktop.screen_share.input_pending()

	mut descriptors := [2]i32{}
	assert C.pipe(&descriptors[0]) == 0
	defer {
		C.close(descriptors[0])
		C.close(descriptors[1])
	}
	// Bytes read from the local keyboard revoke control without closing RFB.
	mut keyboard := Keyboard{ fd: descriptors[0] }
	assert desktop_write_all(descriptors[1], c'private-input', 13)
	desktop.pump_keyboard(mut keyboard)
	assert desktop.screen_share.phase() == .sharing && !desktop.screen_share.controlling()
	assert desktop.screen_share.control_revoked() && !desktop.screen_share.input_pending()
	assert desktop.screen_share_input.buttons == 0 && desktop.buttons == 0
	desktop.update_screen_share_countdown(controller_now + 2000)
	assert desktop.screen_share_seconds == 0
	desktop.on_pointer_down(320, 240)
	assert desktop.tray.flyout == .share
	assert desktop.screen_share.control_revoked()
	desktop.handle_screen_share_action(action_screen_share_control)
	assert desktop.screen_share.control_revoked() && !desktop.screen_share.controlling()
	assert journal.summary(kind: .screen_share_control_revoked)!.events == [
		diagnosticlog.Count{.screen_share_control_revoked, 1},
	]
	assert journal.summary(kind: .screen_share_stopped)!.events.len == 0

	desktop.handle_screen_share_action(action_screen_share_allow_audio)
	assert desktop.screen_share.audio_phase() == .waiting
	mut controls := []ui.Element{}
	_ = desktop.screen_share_controls(mut controls, 14, 236)
	assert controls.any(it.text == tr('tray.share.control_revoked'))
	assert controls.any(it.text == tr('tray.share.audio.waiting'))
	assert controls.all(it.id != action_screen_share_control)

	// A fresh request gets a frame on the existing connection after takeover.
	update := [u8(3), 0, 0, 0, 0, 0, 0, 2, 0, 2]!
	assert desktop_write_all(controller.fd, &update[0], u64(update.len))
	desktop.tick_screen_share(true)
	desktop.tick_screen_share(true)
	sessionipc.session_read_exact(controller.fd, &response[0], 32, 100)!
	assert response[..20] == [u8(0), 0, 0, 1, 0, 0, 0, 0, 0, 2, 0, 2,
		0, 0, 0, 0, 0x56, 0x34, 0x12, 0]
	assert journal.summary(kind: .screen_share_control_revoked)!.events == [
		diagnosticlog.Count{.screen_share_control_revoked, 1},
	]
	desktop.handle_tray_action(action_screen_share_pause_video)
	assert desktop.screen_share.video_paused()
	desktop.switch_login_user()
	assert desktop.screen_share.phase() == .off
	desktop.handle_tray_action(action_screen_share_resume_video)
	desktop.stop_screen_share()
	assert journal.summary(kind: .screen_share_stopped)!.events == [
		diagnosticlog.Count{.screen_share_stopped, 1},
	]

	mut viewer := invite_screen_share_test_peer(mut desktop)!
	desktop.handle_screen_share_action(action_screen_share_approve)
	assert desktop.screen_share.phase() == .sharing && !desktop.screen_share.controlling()
	assert !desktop.screen_share.control_revoked()
	desktop.update_screen_share_countdown(monotonic_millis())
	assert desktop.screen_share_seconds == 0
	viewer.close()
	desktop.tick_screen_share(false)
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off

	mut local_stop := invite_screen_share_test_peer(mut desktop)!
	defer { local_stop.close() }
	desktop.handle_screen_share_action(action_screen_share_approve)
	desktop.handle_screen_share_action(action_screen_share_open)
	assert desktop.tray.flyout == .share
	desktop.handle_screen_share_action(action_screen_share_stop)
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off

	mut expiring := invite_screen_share_test_peer(mut desktop)!
	defer { expiring.close() }
	grant_now := monotonic_millis()
	desktop.handle_screen_share_action_at(action_screen_share_control, grant_now)
	finish_screen_share_test_handshake(mut desktop, expiring.fd, grant_now)!
	control_key := [u8(4), 1, 0, 0, 0, 0, 0xff, 0xe3]!
	assert desktop_write_all(expiring.fd, &control_key[0], u64(control_key.len))
	assert desktop_write_all(expiring.fd, &viewer_click[0], u64(viewer_click.len))
	desktop.tick_screen_share_at(false, grant_now + 1)
	desktop.tick_screen_share_at(false, grant_now + 2)
	assert desktop.screen_share_input.modifiers != 0 && desktop.screen_share_input.buttons == 1
	desktop.dirty = false
	desktop.frame_damage = FrameDamage{}
	desktop.update_screen_share_countdown(grant_now + 299_999)
	assert desktop.screen_share_seconds == 1
	assert !desktop.dirty && desktop.frame_damage.valid()
	assert desktop.screen_share_countdown_wait(5000, grant_now + 299_999) == 1
	assert desktop_write_all(expiring.fd, &queued_key[0], u64(queued_key.len))
	assert desktop_write_all(expiring.fd, &update[0], u64(update.len))
	desktop.tick_screen_share_at(true, grant_now + 300_000)
	assert desktop.running && desktop.screen_share.control_revoked()
	desktop.update_screen_share_countdown(grant_now + 300_000)
	assert desktop.screen_share_seconds == 0
	assert desktop.screen_share_input.modifiers == 0 && desktop.screen_share_input.buttons == 0
	assert desktop.buttons == 0 && !desktop.screen_share.input_pending()
	sessionipc.session_read_exact(expiring.fd, &response[0], 32, 100)!
	assert response[..20] == [u8(0), 0, 0, 1, 0, 0, 0, 0, 0, 2, 0, 2,
		0, 0, 0, 0, 0x56, 0x34, 0x12, 0]
	desktop.tick_screen_share_at(false, grant_now + 300_001)
	assert journal.summary(kind: .screen_share_control_expired)!.events == [
		diagnosticlog.Count{.screen_share_control_expired, 1},
	]
	desktop.stop_screen_share_for(.local_request)
	assert_screen_share_peer_closed(expiring.fd)

	mut display_blank := invite_screen_share_test_peer(mut desktop)!
	defer { display_blank.close() }
	desktop.handle_screen_share_action(action_screen_share_approve)
	desktop.display_turn_off()
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off
	desktop.display_turn_on()

	mut sleep := invite_screen_share_test_peer(mut desktop)!
	defer { sleep.close() }
	desktop.handle_screen_share_action(action_screen_share_approve)
	desktop.idle.sleep_requested = true
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off
	desktop.idle.sleep_requested = false

	mut resize := invite_screen_share_test_peer(mut desktop)!
	defer { resize.close() }
	desktop.handle_screen_share_action(action_screen_share_approve)
	desktop.canvas.physical_width = 1
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off
	desktop.tick_screen_share(false)
	desktop.stop_screen_share()
	assert journal.summary(kind: .screen_share_stopped_display_resize)!.events == [
		diagnosticlog.Count{.screen_share_stopped_display_resize, 1},
	]

	mut invalid_frame := invite_screen_share_test_peer(mut desktop)!
	defer { invalid_frame.close() }
	desktop.handle_screen_share_action(action_screen_share_approve)
	assert desktop.screen_share.phase() == .sharing
	desktop.canvas.physical_width = 2
	desktop.canvas.stride = 0
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off

	desktop.canvas.stride = 2
	mut handshake_waiter := invite_screen_share_test_peer(mut desktop)!
	defer { handshake_waiter.close() }
	desktop.handle_screen_share_action(action_screen_share_approve)
	assert desktop.screen_share.phase() == .sharing
	desktop.tick_screen_share_at(false, monotonic_millis() + 11_000)
	assert desktop.screen_share.phase() == .off
	desktop.stop_screen_share()

	mut incompatible := invite_screen_share_test_peer(mut desktop)!
	defer { incompatible.close() }
	desktop.handle_screen_share_action(action_screen_share_approve)
	desktop.tick_screen_share(false)
	sessionipc.session_read_exact(incompatible.fd, &response[0], 12, 100)!
	assert unsafe { tos(&response[0], 12) } == 'RFB 003.008\n'
	assert desktop_write_all(incompatible.fd, c'RFB 003.007\n', 12)
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off
	desktop.tick_screen_share(false)
	desktop.stop_screen_share()
	assert journal.summary(kind: .screen_share_protocol_rejected)!.events == [
		diagnosticlog.Count{.screen_share_protocol_rejected, 1},
	]

	frame_pixels := []u32{len: 640 * 480}
	defer { unsafe { frame_pixels.free() } }
	desktop.canvas.physical_width = 640
	desktop.canvas.physical_height = 480
	desktop.canvas.stride = 640
	desktop.canvas.pixels = frame_pixels.data
	mut stalled := invite_screen_share_test_peer(mut desktop)!
	defer { stalled.close() }
	desktop.handle_screen_share_action(action_screen_share_approve)
	assert desktop.screen_share.phase() == .sharing
	now := monotonic_millis()
	finish_screen_share_test_handshake(mut desktop, stalled.fd, now)!
	buffer_size := 4096
	assert C.setsockopt(desktop.screen_share.input_fd(), C.SOL_SOCKET, C.SO_SNDBUF,
		&buffer_size, u32(sizeof(int))) == 0
	large_update := [u8(3), 0, 0, 0, 0, 0, 2, 128, 1, 224]!
	assert desktop_write_all(stalled.fd, &large_update[0], u64(large_update.len))
	desktop.tick_screen_share_at(true, now + 1)
	assert desktop.screen_share.phase() == .sharing
	desktop.tick_screen_share_at(false, now + 10_001)
	assert desktop.screen_share.phase() == .off
	desktop.stop_screen_share()

	mut partial_frame := invite_screen_share_test_peer(mut desktop)!
	defer { partial_frame.close() }
	partial_now := monotonic_millis()
	desktop.handle_screen_share_action_at(action_screen_share_approve, partial_now)
	finish_screen_share_test_handshake(mut desktop, partial_frame.fd, partial_now)!
	assert C.setsockopt(desktop.screen_share.input_fd(), C.SOL_SOCKET, C.SO_SNDBUF,
		&buffer_size, u32(sizeof(int))) == 0
	assert desktop_write_all(partial_frame.fd, &large_update[0], u64(large_update.len))
	desktop.tick_screen_share_at(true, partial_now + 1)
	sessionipc.session_read_exact(partial_frame.fd, &response[0], 16, 100)!
	assert response[..4] == [u8(0), 0, 0, 1]
	desktop.tray.flyout = .share
	desktop.handle_screen_share_action_at(action_screen_share_pause_video, partial_now + 1)
	assert desktop.screen_share.phase() == .off && desktop.tray.flyout == .none_
	desktop.handle_screen_share_action_at(action_screen_share_resume_video, partial_now + 2)

	mut guarded_viewer := invite_screen_share_test_peer(mut desktop)!
	defer { guarded_viewer.close() }
	desktop.handle_screen_share_action(action_screen_share_control)
	mut guard := &ScreenShareCloseGuard{}
	defer { unsafe { free(guard) } }
	desktop.apps << NativeApp(guard)
	desktop.end_session(.reload_desktop)
	assert desktop.running && desktop.power == .keep_running && desktop.screen_share.controlling()
	assert journal.summary(kind: .screen_share_stopped_session_end)!.events.len == 0
	guard.allowed = true
	desktop.end_session(.reload_desktop)
	assert !desktop.running && desktop.power == .reload_desktop && desktop.screen_share.phase() == .off
	assert_screen_share_peer_closed(guarded_viewer.fd)
	desktop.tick_screen_share(false)
	desktop.stop_screen_share()
	desktop.running = true
	desktop.power = .keep_running
	unsafe { desktop.apps.free() }
	desktop.apps = []NativeApp{}

	mut display_viewer := invite_screen_share_test_peer(mut desktop)!
	defer { display_viewer.close() }
	desktop.handle_screen_share_action(action_screen_share_approve)
	external := AppFactory{ title: 'private program title', exclusive_command: '/private/exclusive-program' }
	desktop.launch(external)
	assert desktop.screen_share.phase() == .sharing
	command := desktop.take_external_command() or { panic('missing external display command') }
	assert command == external.exclusive_command
	assert desktop.running && desktop.screen_share.phase() == .off
	assert_screen_share_peer_closed(display_viewer.fd)
	assert desktop.take_external_command() == none
	desktop.stop_screen_share()

	mut exit_viewer := invite_screen_share_test_peer(mut desktop)!
	defer { exit_viewer.close() }
	desktop.handle_screen_share_action(action_screen_share_approve)
	// The local console shortcut can stop the main loop without end_session.
	desktop.running = false
	desktop.launch(external)
	assert desktop.take_external_command() == none
	desktop.tick_screen_share(false)
	assert desktop.screen_share.phase() == .off
	assert_screen_share_peer_closed(exit_viewer.fd)
	desktop.stop_screen_share()
	desktop.running = true

	mut timed := invite_screen_share_test_peer(mut desktop)!
	defer { timed.close() }
	mut consent_controls := []ui.Element{}
	_ = desktop.screen_share_controls(mut consent_controls, 14, 236)
	assert consent_controls.any(it.id == action_screen_share_approve_timed)
	assert consent_controls.any(it.id == action_screen_share_approve)
	assert consent_controls.any(it.id == action_screen_share_control)
	timed_now := monotonic_millis()
	desktop.handle_screen_share_action_at(action_screen_share_approve_timed, timed_now)
	assert desktop.screen_share.timed_viewing() && !desktop.screen_share.controlling()
	finish_screen_share_test_handshake(mut desktop, timed.fd, timed_now)!
	desktop.update_screen_share_countdown(timed_now)
	assert desktop.screen_share_seconds == 0
	assert desktop.screen_share_countdown_wait(5000, timed_now) == 5000
	desktop.tray.flyout = .share
	desktop.dirty = false
	desktop.update_screen_share_countdown(timed_now)
	assert desktop.dirty && desktop.screen_share_seconds == 900
	mut timed_controls := []ui.Element{}
	_ = desktop.screen_share_controls(mut timed_controls, 14, 236)
	assert timed_controls.any(it.id == frame_owned_text_id && it.text.contains('15:00'))
	assert timed_controls.any(it.id == action_screen_share_pause_video)
	free_tree(ui.screen(0, timed_controls))
	check_screen_share_countdown_frames(&desktop)
	desktop.dirty = false
	desktop.update_screen_share_countdown(timed_now + 1)
	assert !desktop.dirty && desktop.screen_share_seconds == 900
	assert desktop.screen_share_countdown_wait(5000, timed_now + 1) == 999
	desktop.update_screen_share_countdown(timed_now + 1000)
	assert desktop.dirty && desktop.screen_share_seconds == 899
	desktop.handle_tray_action(action_screen_share_pause_video)
	assert desktop.screen_share.video_paused()
	desktop.handle_tray_action(action_screen_share_pause_video)
	begin_frame_elements()
	paused_controls := desktop.tray_element_fragment_for_share_test()
	assert paused_controls.children.any(it.id == action_screen_share_resume_video)
	assert paused_controls.children.all(it.id != action_screen_share_pause_video)
	assert paused_controls.children.any(it.id == action_screen_share && it.text == tr('tray.share.video.paused'))
	assert paused_controls.children.any(it.id == frame_owned_text_id && it.text.contains('14:59'))
	free_tree(paused_controls)
	check_screen_share_countdown_frames(&desktop)
	desktop.handle_tray_action(action_screen_share)
	desktop.handle_tray_action(action_screen_share_resume_video)
	assert desktop.screen_share.video_paused() && desktop.tray.flyout != .share
	desktop.handle_tray_action(action_screen_share)
	desktop.handle_tray_action(action_screen_share_resume_video)
	assert !desktop.screen_share.video_paused() && desktop.tray.flyout == .share
	desktop.handle_tray_action(action_screen_share_resume_video)
	desktop.handle_tray_action(action_screen_share_pause_video)
	assert desktop.screen_share.video_paused()
	desktop.update_screen_share_countdown(timed_now + 899_999)
	assert desktop.screen_share_seconds == 1
	desktop.tick_screen_share_at(false, timed_now + 899_999)
	assert desktop.screen_share.phase() == .sharing
	// A late local transfer action can be dispatched before the next server tick.
	desktop.handle_screen_share_action_at(action_screen_share_allow_audio, timed_now + 900_000)
	assert desktop.screen_share.phase() == .off && desktop.tray.flyout == .none_
	desktop.handle_screen_share_action_at(action_screen_share_resume_video, timed_now + 900_000)
	desktop.update_screen_share_countdown(timed_now + 900_000)
	assert desktop.screen_share_seconds == 0
	assert desktop.screen_share.audio_phase() == .idle
	assert_screen_share_peer_closed(timed.fd)
	desktop.tick_screen_share_at(false, timed_now + 900_001)
	desktop.stop_screen_share()
	mut timed_picker := invite_screen_share_test_peer(mut desktop)!
	defer { timed_picker.close() }
	picker_now := monotonic_millis()
	desktop.handle_screen_share_action_at(action_screen_share_approve_timed, picker_now)
	finish_screen_share_test_handshake(mut desktop, timed_picker.fd, picker_now)!
	desktop.tray.flyout = .share
	desktop.handle_screen_share_action_at(action_screen_share_receive_file, picker_now + 899_998)
	mut upload := windowfb.connect(sessionipc.session_runtime_directory() + '/screen-share-upload')!
	defer { upload.close() }
	packet := 'POST /file HTTP/1.0\r\nContent-Length: 13\r\n\r\nsecret-upload'
	assert desktop_write_all(upload.fd, packet.str, u64(packet.len))
	desktop.tick_screen_share_at(false, picker_now + 899_999)
	desktop.tick_screen_share_at(false, picker_now + 899_999)
	assert desktop.screen_share.upload_phase() == .ready
	desktop.handle_screen_share_action_at(action_screen_share_save_upload, picker_now + 899_999)
	assert desktop.hub.dialog.transfer == .receive
	assert desktop.hub.dialog.window > 0
	desktop.hub.dialog.filename.set('timed-upload.bin')!
	assert desktop.handle_shell_dialog_at('dialog.accept', picker_now + 900_000)
	assert desktop.screen_share.phase() == .off && desktop.screen_share.upload_phase() == .idle
	assert desktop.hub.dialog.transfer == .none_ && desktop.windows.len == 0
	assert !os.exists(home + '/timed-upload.bin')
	assert_screen_share_peer_closed(timed_picker.fd)
	desktop.tick_screen_share_at(false, picker_now + 900_001)

	mut limited := invite_screen_share_test_peer(mut desktop)!
	defer { limited.close() }
	approved := monotonic_millis()
	desktop.handle_screen_share_action_at(action_screen_share_approve, approved)
	finish_screen_share_test_handshake(mut desktop, limited.fd, approved)!
	desktop.handle_tray_action(action_screen_share_limit_view)
	assert desktop.screen_share.can_limit_view() && desktop.tray.flyout != .share
	desktop.handle_tray_action(action_screen_share)
	begin_frame_elements()
	untimed_panel := desktop.tray_element_fragment_for_share_test()
	assert untimed_panel.children.any(it.id == action_screen_share_limit_view)
	assert untimed_panel.children.any(it.id == action_screen_share_shorten_view)
	free_tree(untimed_panel)
	desktop.handle_tray_action(action_screen_share_pause_video)
	assert desktop.screen_share.video_paused()
	desktop.handle_tray_action(action_screen_share_limit_view)
	assert desktop.screen_share.timed_viewing() && desktop.screen_share.video_paused()
	assert desktop.screen_share_seconds == 900
	begin_frame_elements()
	limited_panel := desktop.tray_element_fragment_for_share_test()
	assert limited_panel.children.all(it.id != action_screen_share_limit_view)
	assert limited_panel.children.any(it.id == action_screen_share_shorten_view)
	assert limited_panel.children.any(it.id == frame_owned_text_id && it.text.contains('15:00'))
	free_tree(limited_panel)
	check_screen_share_countdown_frames(&desktop)
	sampled := monotonic_millis()
	deadline := sampled + desktop.screen_share.remaining_ms(sampled)
	desktop.handle_screen_share_action_at(action_screen_share_limit_view, deadline - 1)
	desktop.handle_screen_share_action_at(action_screen_share_shorten_view, deadline - 1)
	assert desktop.screen_share.remaining_ms(deadline - 1) == 1
	desktop.handle_screen_share_action_at(action_screen_share_limit_view, deadline)
	assert desktop.screen_share.phase() == .off && desktop.tray.flyout == .none_
	assert_screen_share_peer_closed(limited.fd)

	mut shortened := invite_screen_share_test_peer(mut desktop)!
	defer { shortened.close() }
	short_now := monotonic_millis()
	desktop.handle_screen_share_action_at(action_screen_share_approve_timed, short_now)
	finish_screen_share_test_handshake(mut desktop, shortened.fd, short_now)!
	desktop.handle_tray_action(action_screen_share_shorten_view)
	assert desktop.screen_share.remaining_ms(short_now) == 900_000
	desktop.handle_tray_action(action_screen_share)
	desktop.handle_tray_action(action_screen_share_pause_video)
	desktop.handle_tray_action(action_screen_share_shorten_view)
	assert desktop.screen_share.timed_viewing() && desktop.screen_share.video_paused()
	assert desktop.screen_share_seconds == 300
	begin_frame_elements()
	shortened_panel := desktop.tray_element_fragment_for_share_test()
	assert shortened_panel.children.all(it.id != action_screen_share_shorten_view)
	assert shortened_panel.children.any(it.id == frame_owned_text_id && it.text.contains('5:00'))
	free_tree(shortened_panel)
	short_sampled := monotonic_millis()
	short_deadline := short_sampled + desktop.screen_share.remaining_ms(short_sampled)
	desktop.handle_screen_share_action_at(action_screen_share_shorten_view, short_deadline - 1)
	assert desktop.screen_share.remaining_ms(short_deadline - 1) == 1
	desktop.tick_screen_share_at(false, short_deadline)
	assert desktop.screen_share.phase() == .off && desktop.tray.flyout == .none_
	assert_screen_share_peer_closed(shortened.fd)

	mut seen := &ScreenShareTestEvents{}
	journal.scan(fn [mut seen] (event diagnosticlog.Event) {
		assert event.component == 'screen-share'
		assert event.pid == 0 && event.value == 0
		seen.kinds << event.kind
	})!
	assert seen.kinds == [diagnosticlog.Kind.screen_share_started, .screen_share_control_granted,
		.screen_share_handshake_completed, .screen_share_control_revoked, .screen_share_audio_receive_approved,
		.screen_share_video_paused, .screen_share_stopped,
		.screen_share_stopped_session_switch, .screen_share_started, .screen_share_stopped,
		.screen_share_viewer_disconnected, .screen_share_started, .screen_share_stopped,
		.screen_share_stopped_locally, .screen_share_started, .screen_share_control_granted,
		.screen_share_handshake_completed, .screen_share_control_revoked, .screen_share_control_expired,
		.screen_share_stopped, .screen_share_stopped_locally, .screen_share_started, .screen_share_stopped,
		.screen_share_stopped_display_privacy, .screen_share_started, .screen_share_stopped,
		.screen_share_stopped_display_privacy, .screen_share_started, .screen_share_stopped,
		.screen_share_stopped_display_resize, .screen_share_started, .screen_share_stopped,
		.screen_share_started, .screen_share_stopped, .screen_share_handshake_timed_out,
		.screen_share_started, .screen_share_stopped, .screen_share_protocol_rejected,
		.screen_share_started, .screen_share_handshake_completed, .screen_share_stopped,
		.screen_share_write_stalled, .screen_share_started, .screen_share_handshake_completed,
		.screen_share_stopped, .screen_share_stopped_locally, .screen_share_started, .screen_share_control_granted,
		.screen_share_control_revoked, .screen_share_stopped, .screen_share_stopped_session_end,
		.screen_share_started, .screen_share_stopped, .screen_share_stopped_display_handoff,
		.screen_share_started, .screen_share_stopped, .screen_share_stopped_session_end,
		.screen_share_started, .screen_share_handshake_completed, .screen_share_video_paused,
		.screen_share_video_resumed, .screen_share_video_paused, .screen_share_stopped,
		.screen_share_view_expired, .screen_share_started, .screen_share_handshake_completed,
		.screen_share_file_receive_approved, .screen_share_stopped,
		.screen_share_view_expired, .screen_share_started, .screen_share_handshake_completed,
		.screen_share_video_paused, .screen_share_view_limited, .screen_share_stopped,
		.screen_share_view_expired, .screen_share_started, .screen_share_handshake_completed,
		.screen_share_video_paused, .screen_share_view_limited, .screen_share_stopped,
		.screen_share_view_expired]
	pauses := journal.summary(kind: .screen_share_video_paused, component: 'screen-share')!
	resumes := journal.summary(kind: .screen_share_video_resumed, component: 'screen-share')!
	limits := journal.summary(kind: .screen_share_view_limited, component: 'screen-share')!
	assert json2.encode(pauses) == '{"version":1,"events":[{"kind":"screen_share_video_paused","count":5}]}'
	assert json2.encode(resumes) == '{"version":1,"events":[{"kind":"screen_share_video_resumed","count":1}]}'
	assert json2.encode(limits) == '{"version":1,"events":[{"kind":"screen_share_view_limited","count":2}]}'
	path := home + '/.vinix-diagnostics/events.jsonl'
	assert os.lstat(path)!.mode & 0o777 == 0o600
	contents := os.read_file(path)!
	assert !contents.contains('private-input') && !contents.contains('RFB 003.007')
	assert !contents.contains('private program title') && !contents.contains('/private/exclusive-program')
	assert !contents.contains('timed-upload.bin') && !contents.contains('secret-upload')
}
