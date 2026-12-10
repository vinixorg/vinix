// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import desktop.diagnosticlog
import desktop.remoteshare
import desktop.sessioncore
import ui

const action_screen_share = 'tray.share.panel'
const action_screen_share_open = 'tray.share.open'
const action_screen_share_invite = 'tray.share.invite'
const action_screen_share_approve = 'tray.share.approve'
const action_screen_share_approve_timed = 'tray.share.approve_timed'
const action_screen_share_limit_view = 'tray.share.limit_view'
const action_screen_share_shorten_view = 'tray.share.shorten_view'
const action_screen_share_control = 'tray.share.control'
const action_screen_share_stop = 'tray.share.stop'
const action_screen_share_pause_video = 'tray.share.video.pause'
const action_screen_share_resume_video = 'tray.share.video.resume'
const action_screen_share_send_text = 'tray.share.text.send'
const action_screen_share_cancel_send = 'tray.share.text.cancel_send'
const action_screen_share_receive_text = 'tray.share.text.receive'
const action_screen_share_copy_text = 'tray.share.text.copy'
const action_screen_share_discard_text = 'tray.share.text.discard'
const action_screen_share_offer_file = 'tray.share.file.offer'
const action_screen_share_cancel_file = 'tray.share.file.cancel'
const action_screen_share_receive_file = 'tray.share.upload.receive'
const action_screen_share_cancel_upload = 'tray.share.upload.cancel'
const action_screen_share_save_upload = 'tray.share.upload.save'
const action_screen_share_allow_audio = 'tray.share.audio.allow'
const action_screen_share_cancel_audio = 'tray.share.audio.cancel'
const action_screen_share_cancel_transfers = 'tray.share.transfers.cancel'
const screen_share_badge_width = 100
const cancellable_file_phases = [remoteshare.FilePhase.offered, .sending]!
const cancellable_upload_phases = [remoteshare.UploadPhase.waiting, .receiving, .acknowledging, .ready]!
const cancellable_audio_phases = [remoteshare.AudioPhase.waiting, .playing]!

enum ScreenShareLogState {
	inactive
	view_only
	control
}

fn (mut d Desktop) report_screen_share_change() {
	d.report_screen_share_expirations()
	state := if d.screen_share.phase() != .sharing {
		ScreenShareLogState.inactive
	} else if d.screen_share.controlling() {
		ScreenShareLogState.control
	} else {
		ScreenShareLogState.view_only
	}
	previous := d.screen_share_log_state
	control_expired := d.screen_share.take_control_expired()
	handshake_completed := d.screen_share.take_handshake_completed()
	stop_reason := d.screen_share.take_stop_reason()
	if previous == state && !handshake_completed { return }
	d.screen_share_log_state = state
	journal := diagnosticlog.session(d.home) or {
		unsafe { err.free() }
		return
	}
	if previous == .inactive && state != .inactive {
		journal.report(diagnosticlog.event(.screen_share_started, 'screen-share', 0, 0))
	}
	if handshake_completed {
		journal.report(diagnosticlog.event(.screen_share_handshake_completed, 'screen-share', 0, 0))
	}
	if previous == state { return }
	if state == .control {
		journal.report(diagnosticlog.event(.screen_share_control_granted, 'screen-share', 0, 0))
	} else if previous == .control {
		journal.report(diagnosticlog.event(.screen_share_control_revoked, 'screen-share', 0, 0))
		if control_expired {
			journal.report(diagnosticlog.event(.screen_share_control_expired, 'screen-share', 0, 0))
		}
	}
	if state == .inactive {
		journal.report(diagnosticlog.event(.screen_share_stopped, 'screen-share', 0, 0))
		kind := match stop_reason {
			.local_request { diagnosticlog.Kind.screen_share_stopped_locally }
			.viewer_disconnected { diagnosticlog.Kind.screen_share_viewer_disconnected }
			.session_switch { diagnosticlog.Kind.screen_share_stopped_session_switch }
			.display_privacy { diagnosticlog.Kind.screen_share_stopped_display_privacy }
			.framebuffer_resized { diagnosticlog.Kind.screen_share_stopped_display_resize }
			.handshake_timed_out { diagnosticlog.Kind.screen_share_handshake_timed_out }
			.write_stalled { diagnosticlog.Kind.screen_share_write_stalled }
			.protocol_rejected { diagnosticlog.Kind.screen_share_protocol_rejected }
			.session_end { diagnosticlog.Kind.screen_share_stopped_session_end }
			.display_handoff { diagnosticlog.Kind.screen_share_stopped_display_handoff }
			.view_expired { diagnosticlog.Kind.screen_share_view_expired }
			.unspecified { return }
		}
		journal.report(diagnosticlog.event(kind, 'screen-share', 0, 0))
	}
}

fn (mut d Desktop) report_screen_share_expirations() {
	expired := d.screen_share.take_transfer_expirations()
	if expired.clipboard_send { d.report_screen_share_transfer(.screen_share_clipboard_send_expired) }
	if expired.clipboard_receive { d.report_screen_share_transfer(.screen_share_clipboard_receive_expired) }
	if expired.file_send { d.report_screen_share_transfer(.screen_share_file_send_expired) }
	if expired.file_receive { d.report_screen_share_transfer(.screen_share_file_receive_expired) }
	if expired.audio_receive { d.report_screen_share_transfer(.screen_share_audio_receive_expired) }
}

fn (d &Desktop) report_screen_share_transfer(kind diagnosticlog.Kind) {
	journal := diagnosticlog.session(d.home) or {
		unsafe { err.free() }
		return
	}
	journal.report(diagnosticlog.event(kind, 'screen-share', 0, 0))
}

fn screen_share_available() bool {
	return desktop_managed_session && desktop_identity.uid != 0
}

fn (d &Desktop) screen_share_frame() remoteshare.Frame {
	return remoteshare.Frame{
		pixels:   d.canvas.pixels
		width:    d.canvas.physical_width
		height:   d.canvas.physical_height
		stride:   d.canvas.stride
		withheld: d.screen_share_private_frame || d.canvas.scanout_10bit
	}
}

fn (mut d Desktop) stop_screen_share() {
	d.stop_screen_share_for(.session_end)
}

fn (mut d Desktop) stop_screen_share_for(reason remoteshare.StopReason) {
	defer { d.report_screen_share_change() }
	if d.screen_share.phase() == .off {
		if d.hub.dialog.transfer != .none_ { d.finish_shell_dialog('') }
		return
	}
	d.screen_share.stop_for(reason)
	d.close_screen_share_ui()
}

fn (mut d Desktop) close_screen_share_ui() {
	if d.hub.dialog.transfer != .none_ { d.finish_shell_dialog('') }
	d.release_screen_share_input()
	if d.tray.flyout == .share { d.close_tray_flyout() }
	d.dirty = true
}

fn (mut d Desktop) expire_screen_share_view(now i64) bool {
	if !d.screen_share.expire_view(now) { return false }
	d.close_screen_share_ui()
	d.report_screen_share_change()
	return true
}

fn (mut d Desktop) tick_screen_share(presented bool) {
	d.tick_screen_share_at(presented, monotonic_millis())
}

fn (mut d Desktop) tick_screen_share_at(presented bool, now i64) {
	defer { d.report_screen_share_change() }
	before := d.screen_share.phase()
	clipboard_before := d.screen_share.clipboard_phase()
	clipboard_available_before := d.screen_share.clipboard_available()
	clipboard_send_before := d.screen_share.clipboard_send_pending()
	file_before := d.screen_share.file_phase()
	upload_before := d.screen_share.upload_phase()
	audio_before := d.screen_share.audio_phase()
	d.screen_share.reap_canceled_audio()
	if before == .off { return }
	if !d.running {
		d.stop_screen_share()
		return
	}
	if d.idle.display_off || d.idle.sleep_requested {
		d.stop_screen_share_for(.display_privacy)
		return
	}
	if d.screen_share.expire_view(now) {
		d.close_screen_share_ui()
		return
	}
	if d.screen_share.controlling() && d.screen_share_input_blocked() {
		d.revoke_screen_share_control()
	}
	control_before := d.screen_share.controlling()
	if d.tray.flyout != .share || !d.hub.policy.clipboard_apps {
		d.screen_share.revoke_clipboard()
	}
	if d.tray.flyout != .share { d.screen_share.cancel_audio() }
	d.screen_share.tick(d.screen_share_frame(), presented, now)
	if control_before && d.screen_share.control_revoked() {
		d.release_screen_share_input()
		d.dirty = true
	}
	file_after := d.screen_share.file_phase()
	if file_before != .complete && file_after == .complete {
		d.report_screen_share_transfer(.screen_share_file_send_completed)
	}
	if d.screen_share.take_clipboard_send_completed() {
		d.report_screen_share_transfer(.screen_share_clipboard_send_completed)
	}
	if d.screen_share.take_audio_playback_completed() {
		d.report_screen_share_transfer(.screen_share_audio_playback_completed)
	}
	if d.screen_share.take_audio_playback_failed() {
		d.report_screen_share_transfer(.screen_share_audio_playback_failed)
	}
	if d.hub.dialog.transfer == .receive && d.screen_share.upload_phase() != .ready {
		d.finish_shell_dialog('')
	}
	after := d.screen_share.phase()
	if event := d.screen_share.take_input() {
		if !d.screen_share_input.wait_for_local_release {
			match event.kind {
				.key { d.screen_share_key(event.key, event.down) }
				.pointer { d.screen_share_pointer(event) }
			}
		}
	}
	if after == before {
		if d.tray.flyout == .share && (clipboard_before != d.screen_share.clipboard_phase()
			|| clipboard_available_before != d.screen_share.clipboard_available()
			|| clipboard_send_before != d.screen_share.clipboard_send_pending()
			|| file_before != file_after || upload_before != d.screen_share.upload_phase()
			|| audio_before != d.screen_share.audio_phase()) {
			d.dirty = true
		}
		return
	}
	if after == .consent {
		d.open_tray_flyout(.share, action_screen_share)
	} else if after == .off {
		d.close_screen_share_ui()
	}
	d.dirty = true
}

fn (mut d Desktop) handle_screen_share_action(action string) {
	d.handle_screen_share_action_at(action, monotonic_millis())
}

fn (mut d Desktop) handle_screen_share_action_at(action string, now i64) {
	if !screen_share_available() { return }
	if d.expire_screen_share_view(now) { return }
	state := d.screen_share.phase()
	if action == action_screen_share || action == action_screen_share_open {
		if d.tray.flyout == .share {
			d.close_tray_flyout()
		} else {
			anchor := if state == .off { d.tray.flyout_anchor } else { action_screen_share }
			d.screen_share_failed = false
			d.open_tray_flyout(.share, anchor)
		}
		return
	}
	// Only the compositor's local panel has these consent controls.
	if d.tray.flyout != .share { return }
	match action {
		action_screen_share_invite {
			if state != .off { return }
			d.screen_share_failed = false
			d.screen_share.invite(now) or {
				d.screen_share_failed = true
				unsafe { err.free() }
			}
		}
		action_screen_share_approve, action_screen_share_approve_timed, action_screen_share_control {
			if state != .consent { return }
			access := match action {
				action_screen_share_control { remoteshare.Access.control }
				action_screen_share_approve_timed { remoteshare.Access.timed_view_only }
				else { remoteshare.Access.view_only }
			}
			if d.screen_share.approve_with_access(d.screen_share_frame(), now, access) {
				if access == .control {
					d.screen_share_input.wait_for_local_release = d.buttons != 0
					d.hub.gesture_pid = 0
					d.hub.gesture_at = 0
				}
				d.close_tray_flyout()
			} else {
				d.screen_share_failed = true
			}
		}
		action_screen_share_stop { d.stop_screen_share_for(.local_request) }
		action_screen_share_limit_view, action_screen_share_shorten_view {
			limited := if action == action_screen_share_limit_view { d.screen_share.limit_view(now) }
			else { d.screen_share.shorten_view(now) }
			if limited {
				d.update_screen_share_countdown(now)
				d.report_screen_share_transfer(.screen_share_view_limited)
			} else if state == .sharing && d.screen_share.phase() == .off {
				d.close_screen_share_ui()
			}
		}
		action_screen_share_pause_video, action_screen_share_resume_video {
			if state != .sharing { return }
			paused := action == action_screen_share_pause_video
			if d.screen_share.set_video_paused(paused, now) {
				kind := if paused { diagnosticlog.Kind.screen_share_video_paused }
				else { diagnosticlog.Kind.screen_share_video_resumed }
				d.report_screen_share_transfer(kind)
			} else if d.screen_share.phase() == .off {
				d.close_screen_share_ui()
			}
		}
		action_screen_share_offer_file { d.open_screen_share_file_dialog(.offer) }
		action_screen_share_cancel_file {
			pending := d.screen_share_file_allowed() && d.screen_share.file_phase() in cancellable_file_phases
			d.screen_share.cancel_file()
			if pending { d.report_screen_share_transfer(.screen_share_file_send_cancelled) }
		}
		action_screen_share_receive_file, action_screen_share_cancel_upload, action_screen_share_save_upload {
			d.screen_share_upload_action(action, now)
		}
		action_screen_share_allow_audio {
			if d.screen_share_file_allowed() && d.screen_share.arm_audio(now) {
				d.report_screen_share_transfer(.screen_share_audio_receive_approved)
			}
		}
		action_screen_share_cancel_audio {
			pending := d.screen_share_file_allowed() && d.screen_share.audio_phase() in cancellable_audio_phases
			d.screen_share.cancel_audio()
			if pending { d.report_screen_share_transfer(.screen_share_audio_receive_cancelled) }
		}
		action_screen_share_cancel_transfers {
			if !d.screen_share_file_allowed() { return }
			if d.screen_share.cancel_transfers(now) {
				d.report_screen_share_transfer(.screen_share_transfers_cancelled)
			}
			if d.screen_share.phase() == .off { d.close_screen_share_ui() }
		}
		action_screen_share_send_text, action_screen_share_cancel_send, action_screen_share_receive_text,
			action_screen_share_copy_text, action_screen_share_discard_text {
			d.screen_share_failed = !d.screen_share_clipboard_action(action, now)
		}
		else { return }
	}
	d.report_screen_share_change()
	d.dirty = true
}

fn (d &Desktop) screen_share_file_allowed() bool {
	return d.running && !d.idle.display_off && !d.idle.sleep_requested && d.screen_share.file_available()
}

fn (mut d Desktop) screen_share_upload_action(action string, now i64) {
	if d.tray.flyout != .share || !d.screen_share_file_allowed() { return }
	match action {
		action_screen_share_receive_file {
			if d.screen_share.arm_upload(now) {
				d.report_screen_share_transfer(.screen_share_file_receive_approved)
			}
		}
		action_screen_share_cancel_upload {
			pending := d.screen_share.upload_phase() in cancellable_upload_phases
			d.screen_share.cancel_upload()
			if pending { d.report_screen_share_transfer(.screen_share_file_receive_cancelled) }
		}
		action_screen_share_save_upload { d.open_screen_share_file_dialog(.receive) }
		else { return }
	}
}

fn (mut d Desktop) open_screen_share_file_dialog(transfer ShareFileDialog) {
	if d.tray.flyout != .share || d.hub.dialog.pid > 0 || !d.screen_share_file_allowed() { return }
	receiving := transfer == .receive
	if receiving && d.screen_share.upload_phase() != .ready { return }
	if !receiving && d.screen_share.file_phase() in [.offered, .sending]! { return }
	directory := sessioncore.text(d.home) or {
		unsafe { err.free() }
		return
	}
	d.close_tray_flyout()
	if !d.screen_share_file_allowed() { return }
	d.show_shell_dialog(ShellDialog{
		pid: C.getpid()
		kind: if receiving { 2 } else { 0 }
		edit: receiving
		transfer: transfer
		directory: directory
	})
}

fn (d &Desktop) screen_share_clipboard_allowed() bool {
	return d.running && !d.idle.display_off && !d.idle.sleep_requested && d.tray.flyout == .share
		&& d.hub.policy.clipboard_apps && d.screen_share.clipboard_available()
}

fn (d &Desktop) screen_share_has_sendable_text() bool {
	if d.hub.clipboard == unsafe { nil } { return false }
	clip := &d.hub.clipboard.current
	return clip.len > 0 && clip.kind == .text && !clip.sensitive
}

fn (mut d Desktop) screen_share_clipboard_action(action string, now i64) bool {
	if !d.screen_share_clipboard_allowed() { return false }
	match action {
		action_screen_share_send_text {
			if !d.screen_share_has_sendable_text() { return false }
			if !d.screen_share.send_clipboard(d.hub.clipboard.current.data(), now) { return false }
			d.report_screen_share_transfer(.screen_share_clipboard_send_approved)
		}
		action_screen_share_cancel_send {
			pending := d.screen_share.clipboard_send_pending()
			d.screen_share.cancel_clipboard_send()
			if pending { d.report_screen_share_transfer(.screen_share_clipboard_send_cancelled) }
		}
		action_screen_share_receive_text {
			if !d.screen_share.arm_clipboard(now) { return false }
			d.report_screen_share_transfer(.screen_share_clipboard_receive_approved)
		}
		action_screen_share_discard_text {
			if d.screen_share.cancel_clipboard_receive(now) {
				d.report_screen_share_transfer(.screen_share_clipboard_receive_cancelled)
			}
		}
		action_screen_share_copy_text {
			text := d.screen_share.take_clipboard(now) or { return false }
			defer { unsafe { text.free() } }
			d.clipboard.close_request()
			if !d.clipboard.set_local_text(text) { return false }
			// Install the explicitly accepted text for local paste. Its sensitive
			// classification keeps it out of history and out of later sends.
			if !d.record_session_copy(text, C.getpid(), true) { return false }
			d.report_screen_share_transfer(.screen_share_clipboard_receive_copied)
		}
		else { return false }
	}
	return true
}

fn (d &Desktop) visible_screen_share_time(now i64) i64 {
	// Taking the local input needed to open the panel returns control, so
	// the current control grant is visible directly on the taskbar badge.
	if d.screen_share.controlling() || d.tray.flyout == .share {
		return d.screen_share.remaining_ms(now)
	}
	return 0
}

fn (mut d Desktop) update_screen_share_countdown(now i64) {
	remaining := d.visible_screen_share_time(now)
	seconds := int((remaining + 999) / 1000)
	if seconds == d.screen_share_seconds { return }
	d.screen_share_seconds = seconds
	if d.tray.flyout == .share {
		d.dirty = true
	} else {
		d.damage_taskbar()
	}
}

fn (d &Desktop) screen_share_countdown_wait(wait i64, now i64) i64 {
	remaining := d.visible_screen_share_time(now)
	if remaining == 0 { return wait }
	until_next_second := (remaining - 1) % 1000 + 1
	return if until_next_second < wait { until_next_second } else { wait }
}

fn screen_share_duration(seconds int) string {
	return '${seconds / 60}:${(seconds % 60):02}'
}

fn (d &Desktop) screen_share_countdown_line(label string, timed_label string, pad int, y int,
	width int, muted bool) ui.Element {
	if d.screen_share_seconds <= 0 {
		return tray_flyout_line(tr(label), pad, y, width, muted)
	}
	duration := screen_share_duration(d.screen_share_seconds)
	text := tr_fill(timed_label, duration)
	unsafe { duration.free() }
	return ui.Element{
		...tray_flyout_line(text, pad, y, width, muted)
		id: frame_owned_text_id
	}
}

fn (d &Desktop) screen_share_badge(x int, y int, height int) ui.Element {
	sharing := d.screen_share.phase() == .sharing
	controlling := d.screen_share.controlling()
	mut title := if controlling { tr('tray.share.control_short') }
	else if d.screen_share.video_paused() { tr('tray.share.video.paused') }
	else if sharing { tr('tray.share.active_short') } else { tr('tray.share.title') }
	timed := controlling && d.screen_share_seconds > 0
	if timed {
		duration := screen_share_duration(d.screen_share_seconds)
		title = '${title} ${duration}'
		unsafe { duration.free() }
	}
	return ui.Element{
		...ui.button(action_screen_share, title,
			ui.rect(f64(x + 1), f64(y + 2), f64(screen_share_badge_width - 2), f64(height - 4)),
			ui.BoxStyle{ bg: if sharing { u32(0xa62636) } else { u32(0x254978) }, radius: 4 },
			ui.TextStyle{ color: 0xffffff, size: 11, bold: true, align: .center })
		key: if timed { workflow_owned_text_key } else { '' }
	}
}

fn (d &Desktop) screen_share_controls(mut children []ui.Element, pad int, width int) int {
	children << tray_flyout_heading(tr('tray.share.title'), pad, 12, width)
	match d.screen_share.phase() {
		.off {
			children << tray_flyout_line(if d.screen_share_failed {
				tr('tray.share.failed')
			} else {
				tr('tray.share.description')
			}, pad, 40, width, true)
			children << d.tray_flyout_button(action_screen_share_invite, tr('tray.share.invite'), pad,
				66, width)
			return 108
		}
		.waiting {
			children << d.screen_share_countdown_line('tray.share.waiting', 'tray.share.waiting_remaining',
				pad, 40, width, true)
			children << d.tray_flyout_button(action_screen_share_stop, tr('tray.share.cancel'), pad,
				66, width)
			return 108
		}
		.consent {
			children << tray_flyout_line(tr('tray.share.viewer'), pad, 40, width, false)
			children << d.screen_share_countdown_line('tray.share.confirm', 'tray.share.confirm_remaining',
				pad, 58, width, true)
			children << d.tray_flyout_button(action_screen_share_approve, tr('tray.share.approve'), pad,
				84, width)
			children << d.tray_flyout_button(action_screen_share_approve_timed, tr(action_screen_share_approve_timed), pad,
				120, width)
			children << d.tray_flyout_button(action_screen_share_control, tr('tray.share.control'), pad,
				156, width)
			children << d.tray_flyout_button(action_screen_share_stop, tr('tray.share.deny'), pad,
				192, width)
			return 234
		}
		.sharing {
			paused := d.screen_share.video_paused()
			if d.screen_share.timed_viewing() {
				label := if paused { 'tray.share.video.paused' } else { 'tray.share.timed_active' }
				remaining := if paused { 'tray.share.video.paused_remaining' } else { 'tray.share.timed_remaining' }
				children << d.screen_share_countdown_line(label, remaining, pad, 40, width, false)
			} else {
				status := if d.screen_share.controlling() { tr('tray.share.control_active') }
				else if paused { tr('tray.share.video.paused') }
				else if d.screen_share.control_revoked() { tr('tray.share.control_revoked') }
				else { tr('tray.share.active') }
				children << tray_flyout_line(status, pad, 40, width, false)
			}
			mut y := 66
			if d.screen_share.can_limit_view() || (d.screen_share.timed_viewing()
				&& d.screen_share_seconds > remoteshare.short_view_seconds) {
				children << d.tray_flyout_button(action_screen_share_shorten_view,
					tr(action_screen_share_shorten_view), pad, y, width)
				y += 36
			}
			if d.screen_share_clipboard_allowed() {
				y = d.screen_share_clipboard_controls(mut children, pad, width, y)
			}
			if d.screen_share_file_allowed() {
				y = d.screen_share_file_controls(mut children, pad, width, y)
				y = d.screen_share_upload_controls(mut children, pad, width, y)
				y = d.screen_share_audio_controls(mut children, pad, width, y)
			}
			if d.screen_share.can_limit_view() {
				children << d.tray_flyout_button(action_screen_share_limit_view,
					tr(action_screen_share_limit_view), pad, y, width)
				y += 36
			}
			if d.screen_share_file_allowed() && d.screen_share.transfers_pending() {
				children << d.tray_flyout_button(action_screen_share_cancel_transfers,
					tr(action_screen_share_cancel_transfers), pad, y, width)
				y += 36
			}
			if d.screen_share.controlling() {
				children << d.tray_flyout_button(action_screen_share_stop, tr('tray.share.stop'), pad,
					y, width)
			} else {
				gap := 8
				half := (width - gap) / 2
				video_action := if paused { action_screen_share_resume_video } else { action_screen_share_pause_video }
				children << d.tray_flyout_button(video_action, tr(video_action), pad, y, half)
				children << d.tray_flyout_button(action_screen_share_stop, tr('tray.share.stop'),
					pad + half + gap, y, width - half - gap)
			}
			return y + 42
		}
	}
}

fn (d &Desktop) screen_share_clipboard_controls(mut children []ui.Element, pad int, width int, y int) int {
	if d.screen_share.clipboard_send_pending() {
		children << d.tray_flyout_button(action_screen_share_cancel_send, tr(action_screen_share_cancel_send),
			pad, y, width)
	} else if d.screen_share_has_sendable_text() {
		children << d.tray_flyout_button(action_screen_share_send_text, tr('tray.share.text.send'), pad,
			y, width)
	}
	phase := d.screen_share.clipboard_phase()
	if phase == .idle {
		children << d.tray_flyout_button(action_screen_share_receive_text, tr('tray.share.text.receive'), pad,
			y + 36, width)
	} else {
		label := if phase == .waiting { 'tray.share.text.cancel_receive' } else { 'tray.share.text.discard' }
		children << d.tray_flyout_button(action_screen_share_discard_text, tr(label), pad,
			y + 36, width)
		if phase == .received {
			children << d.tray_flyout_button(action_screen_share_copy_text, tr('tray.share.text.copy'), pad,
				y + 72, width)
		} else {
			children << tray_flyout_line(tr('tray.share.text.waiting'), pad, y + 78, width, true)
		}
	}
	if d.screen_share_failed {
		children << tray_flyout_line(tr('tray.share.text.failed'), pad, y + 108, width, true)
	}
	return y + 136
}

fn (d &Desktop) screen_share_file_controls(mut children []ui.Element, pad int, width int, y int) int {
	phase := d.screen_share.file_phase()
	if phase in cancellable_file_phases {
		children << d.tray_flyout_button(action_screen_share_cancel_file, tr('tray.share.file.cancel'), pad, y, width)
	} else {
		children << d.tray_flyout_button(action_screen_share_offer_file, tr('tray.share.file.offer'), pad, y, width)
	}
	if phase == .idle { return y + 36 }
	message := match phase {
		.offered { tr('tray.share.file.waiting') }
		.sending { tr('tray.share.file.sending') }
		.complete { tr('tray.share.file.complete') }
		.failed { tr('tray.share.file.failed') }
		else { '' }
	}
	children << tray_flyout_line(message, pad, y + 42, width, phase == .failed)
	return y + 66
}

fn (d &Desktop) screen_share_upload_controls(mut children []ui.Element, pad int, width int, y int) int {
	phase := d.screen_share.upload_phase()
	if phase == .ready {
		children << d.tray_flyout_button(action_screen_share_save_upload, tr('tray.share.upload.save'), pad, y, width)
	}
	mut next := if phase == .ready { y + 36 } else { y }
	if phase in cancellable_upload_phases {
		children << d.tray_flyout_button(action_screen_share_cancel_upload, tr('tray.share.upload.cancel'), pad, next, width)
	} else {
		children << d.tray_flyout_button(action_screen_share_receive_file, tr('tray.share.upload.receive'), pad, next, width)
	}
	next += 36
	if phase == .idle { return next }
	label := match phase {
		.waiting, .receiving, .acknowledging { tr('tray.share.upload.waiting') }
		.ready { tr('tray.share.upload.ready') }
		.failed { tr('tray.share.upload.failed') }
		.saved { tr('tray.share.upload.saved') }
		else { '' }
	}
	children << tray_flyout_line(label, pad, next + 6, width, phase == .failed)
	return next + 30
}

fn (d &Desktop) screen_share_audio_controls(mut children []ui.Element, pad int, width int, y int) int {
	phase := d.screen_share.audio_phase()
	if phase in cancellable_audio_phases {
		children << d.tray_flyout_button(action_screen_share_cancel_audio,
			tr(action_screen_share_cancel_audio), pad, y, width)
	} else {
		children << d.tray_flyout_button(action_screen_share_allow_audio,
			tr(action_screen_share_allow_audio), pad, y, width)
	}
	if phase == .idle { return y + 36 }
	message := match phase {
		.waiting { tr('tray.share.audio.waiting') }
		.playing { tr('tray.share.audio.playing') }
		.complete { tr('tray.share.audio.complete') }
		.failed { tr('tray.share.audio.failed') }
		.idle { '' }
	}
	children << tray_flyout_line(message, pad, y + 42, width, phase == .failed)
	return y + 66
}
