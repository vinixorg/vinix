// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import ui

fn (a &SettingsApp) search_field(span int) ui.Element {
	width := span - 2 * settings_sidebar_inset
	mut children := frame_elements(2)
	// The generic renderer does not draw text-field placeholders or borders.
	// Both themes receive explicit borrowed text and a visible focus ring.
	children << ui.view('', ui.rect(1, 1, f64(width - 2), 28),
		ui.BoxStyle{ bg: body_panel, radius: 4 }, [])
	children << ui.label('', if a.search.len > 0 { editor_bytes_text(a.search) }
		else { tr('settings.search.placeholder') }, ui.rect(7, 0, f64(width - 14), 30),
		ui.TextStyle{ color: if a.search.len > 0 { body_text } else { body_muted }, size: 12 })
	return ui.clickable_view('settings.search.field', ui.rect(settings_sidebar_inset, 12, f64(width), 30),
		ui.BoxStyle{
			bg:            if a.search_focused { app_accent } else { body_rule }
			radius:        5
			border_color:  if a.search_focused { app_accent } else { body_rule }
			border_top:    1
			border_bottom: 1
			border_left:   1
			border_right:  1
		}, children)
}

fn (mut a SettingsApp) search_pane(width int, height int) []ui.Element {
	inner := if width > 32 { width - 32 } else { 1 }
	// A result shows its category's icon, where there is room for one.
	icons := settings_icons_offered() && inner >= 120
	text_x := if icons { 42 } else { 10 }
	text_width := if inner > text_x + 10 { inner - text_x - 10 } else { 1 }
	mut rows := (height - 124) / 44
	if rows < 1 { rows = 1 }
	if rows > settings_search_actions.len { rows = settings_search_actions.len }
	if rows != a.search_rows {
		a.search_rows = rows
		a.search_page = (a.search_selected / rows) * rows
	}
	mut out := frame_elements(rows + 6)
	out << settings_heading(tr('settings.search.heading'), 16, width)
	out << settings_note(tr('settings.search.hint'), 40, width)
	if width >= 300 {
		out << console_button('settings.search.clear', 'settings.search.clear', width - 92, 12, 76, false)
	}
	if a.search_count == 0 {
		out << ui.label('settings.search.empty', tr('settings.search.empty'),
			ui.rect(16, 76, f64(inner), 48),
			ui.TextStyle{ color: body_muted, size: 13, lines: 2 })
		return out
	}
	for offset in 0 .. rows {
		index := a.search_page + offset
		if index >= a.search_count { break }
		entry := settings_search_entries[a.search_results[index]]
		mut labels := frame_elements(3)
		if icons {
			labels << ui.image('', entry.category.icon(), ui.rect(11, 10, settings_icon_size,
				settings_icon_size))
		}
		labels << ui.label('', tr(entry.title), ui.rect(f64(text_x), 2, f64(text_width), 20),
			ui.TextStyle{ color: body_text, size: 13, bold: true })
		labels << ui.label('', entry.category.title(), ui.rect(f64(text_x), 22, f64(text_width), 16),
			ui.TextStyle{ color: body_muted, size: 11 })
		out << ui.clickable_view(settings_search_actions[offset],
			ui.rect(16, f64(68 + offset * 44), f64(inner), 40),
			ui.BoxStyle{ bg: if index == a.search_selected {
				settings_category_selected
			} else {
				body_panel
			}, radius: 5 }, labels)
	}
	if a.search_count > rows && inner >= 100 {
		button_width := if inner >= 224 { 108 } else { (inner - 8) / 2 }
		out << console_button('settings.search.previous', 'settings.search.previous', 16, height - 40, button_width, false)
		out << console_button('settings.search.next', 'settings.search.next', 24 + button_width, height - 40, button_width, false)
	}
	return out
}
