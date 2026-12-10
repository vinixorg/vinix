// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import math
import ui

struct SettingsThemeOption {
	kind  ThemeKind
	id    string
	label string
}

const settings_theme_options = [
	SettingsThemeOption{.default_, 'settings.theme.0', 'settings.theme.default'},
	SettingsThemeOption{.macos, 'settings.theme.1', 'settings.theme.macos'},
	SettingsThemeOption{.windows7, 'settings.theme.2', 'settings.theme.windows7'},
	SettingsThemeOption{.windows_xp, 'settings.theme.3', 'settings.theme.windowsxp'},
]!

fn (a &SettingsApp) theme_choices(mut out []ui.Element, width int, top int) int {
	// A standalone Settings update can only offer themes its compositor supports.
	glass := settings_glass_offered()
	luna := settings_luna_offered()
	count := 2 + int(glass) + int(luna)
	columns := if width >= count * 90 + (count - 1) * settings_row_gap { count } else { 2 }
	card_width := int_min(136, (width - (columns - 1) * settings_row_gap) / columns)
	if card_width <= 0 {
		return top
	}
	preview_width := card_width - 8
	preview_height := if preview_width >= 40 { int_min(66, preview_width * 5 / 8) } else { 0 }
	card_height := control_height + preview_height
	mut slot := 0
	for option in settings_theme_options {
		if (option.kind == .windows7 && !glass) || (option.kind == .windows_xp && !luna) {
			continue
		}
		x := settings_padding + (slot % columns) * (card_width + settings_row_gap)
		y := top + (slot / columns) * (card_height + settings_row_gap)
		label := tr(option.label)
		selected := a.desktop.settings.theme == option.kind
		if preview_height == 0 {
			out << settings_choice(option.id, label, x, y, card_width, selected)
		} else {
			mut contents := frame_elements(3)
			contents << preview_box(2, 2, card_width - 4, card_height - 4, 6,
				if selected { control_chosen_face } else { control_face }, [])
			tint := if option.kind == .windows7 { a.desktop.glass_tint(true) } else { GlassTint{} }
			contents << settings_theme_preview(option.kind, preview_width, preview_height, tint)
			contents << ui.label('', label, ui.rect(3, f64(preview_height + 4), f64(card_width - 6),
				f64(control_height - 4)), ui.TextStyle{
				color: if selected { control_chosen_ink } else { control_ink }
				size:  12
				align: .center
				bold:  selected
			})
			out << ui.Element{
				...ui.clickable_view(option.id, ui.rect(f64(x), f64(y), f64(card_width), f64(card_height)),
					ui.BoxStyle{ bg: if selected { app_accent } else { control_edge }, radius: 8 }, contents)
				checked:             selected
				accessibility_role:  'radio'
				accessibility_label: label
				accessibility_value: if selected {
					tr('settings.choice.selected')
				} else {
					tr('settings.choice.not_selected')
				}
			}
		}
		slot++
	}
	rows := (slot + columns - 1) / columns
	return top + rows * card_height + (rows - 1) * settings_row_gap
}

fn preview_box(x int, y int, width int, height int, radius int, color u32, children []ui.Element) ui.Element {
	return ui.view('', ui.rect(f64(x), f64(y), f64(width), f64(height)), ui.BoxStyle{
		bg:     color
		radius: f64(radius)
	}, children)
}

fn preview_glyph(path string, x int, y int, size int, color u32) ui.Element {
	return ui.Element{
		...ui.image('', path, ui.rect(f64(x), f64(y), f64(size), f64(size)))
		text_style: ui.TextStyle{ color: color }
	}
}

// The miniature uses ordinary app elements so it can be painted by a running
// compositor even when Settings is updated on its own.
fn settings_theme_preview(kind ThemeKind, width int, height int, tint GlassTint) ui.Element {
	theme := theme_for_kind(kind)
	wallpaper := wallpaper_colors[wallpaper_midnight]
	wallpaper_bands := 12
	mut scene := frame_elements(wallpaper_bands + 2)
	for band in 0 .. wallpaper_bands {
		top := height * band / wallpaper_bands
		bottom := height * (band + 1) / wallpaper_bands
		scene << preview_box(0, top, width, bottom - top, 0,
			mix(wallpaper.top, wallpaper.bottom, u32(band * 255 / (wallpaper_bands - 1))), [])
	}

	bar_height := math.max(7, height / 6)
	window_x := width / 9
	window_y := height / 8
	mini_width := width - 2 * window_x
	mini_height := height - window_y * 2 - bar_height
	title_height := math.max(8, height / 5)
	frame := if theme.frame_border > 0 { 2 } else { 1 }
	title_color := match kind {
		.windows7 { mix(glass_tinted(wallpaper.bottom, tint), 0xffffff, 104) }
		.windows_xp { luna_gradient(luna_title_active, 3, 10) }
		else { theme.title_active_bg2 }
	}
	mut window := frame_elements(8)
	mut caption := frame_elements(5)
	highlight := match kind {
		.windows7 { mix(title_color, 0xffffff, 112) }
		.windows_xp { luna_gradient(luna_title_active, 1, 11) }
		else { theme.title_active_bg }
	}
	caption << preview_box(0, 0, mini_width, 2, 0, highlight, [])
	control_size := math.max(5, title_height - 4)
	control_y := if theme.glass { 1 } else { (title_height - control_size) / 2 }
	if kind == .macos {
		lights := [theme.traffic_close, theme.traffic_minimize, theme.traffic_zoom]!
		light_size := if width >= 70 { 4 } else { 3 }
		for i, color in lights {
			caption << preview_box(4 + i * (light_size + 1), (title_height - light_size) / 2,
				light_size, light_size, 2, color, [])
		}
	} else {
		glyphs := ['builtin:minimize', 'builtin:maximize', 'builtin:close']!
		close_extra := if theme.glass { control_size / 2 } else { 0 }
		button_face := if theme.glass {
			mix(theme.button_face, title_color, 155)
		} else {
			theme.button_face
		}
		for i, glyph in glyphs {
			x := mini_width - (3 - i) * (control_size + 1) - 2 - close_extra
			caption << if theme.chrome == .flat {
				preview_glyph(glyph, x, control_y, control_size, theme.glyph_color)
			} else {
				extra := if i == 2 { close_extra } else { 0 }
				preview_box(x, control_y, control_size + extra, control_size, 1,
					if i == 2 { theme.button_close_hover } else { button_face },
					frame_child(preview_glyph(glyph, extra / 2, 0, control_size, theme.glyph_color)))
			}
		}
	}
	title_width := mini_width / 5
	caption << preview_box(if theme.title_centered { (mini_width - title_width) / 2 } else { 5 },
		title_height / 2, title_width, 1, 0, mix(title_color, theme.title_text_active, 180), [])
	window << preview_box(0, 0, mini_width, title_height, 0, title_color, caption)
	body_height := mini_height - title_height - frame
	sidebar := mini_width / 4
	window << preview_box(frame, title_height, mini_width - 2 * frame, body_height, 0,
		theme.window_body, [])
	window << preview_box(frame, title_height, sidebar, body_height, 0,
		mix(theme.window_body, theme.window_edge, 40), [])
	if body_height >= 6 {
		for i in 0 .. 3 {
			window << preview_box(frame + sidebar + 3, title_height + 2 + i * (body_height - 3) / 3,
				mini_width / 3 - i * 2, 1, 0, if i == 1 { theme.accent } else { theme.window_edge }, [])
		}
	}
	scene << preview_box(window_x, window_y, mini_width, mini_height, 3,
		if theme.glass { title_color } else { theme.window_edge }, window)
	scene << settings_theme_preview_taskbar(kind, width, height - bar_height, bar_height, tint)
	return preview_box(4, 4, width, height, 4, wallpaper.top, scene)
}

fn settings_theme_preview_taskbar(kind ThemeKind, width int, y int, height int, tint GlassTint) ui.Element {
	theme := if kind == .macos { theme_default } else { theme_for_kind(kind) }
	color := match kind {
		.windows7 { glass_tinted(wallpaper_colors[wallpaper_midnight].bottom, tint) }
		.windows_xp { luna_gradient(luna_bar, 4, 10) }
		else { theme.taskbar_bg }
	}
	mut bar := frame_elements(5)
	bar << preview_box(0, 0, width, 1, 0, mix(color, 0xffffff, 50), [])
	start_width := if kind == .windows_xp { height * 2 } else { height + 2 }
	start_color := match kind {
		.windows7 { theme.accent }
		.windows_xp { luna_gradient(luna_start, 3, 10) }
		else { theme.taskbar_item_bg }
	}
	bar << preview_box(1, 1, start_width, height - 1, if theme.glass { height / 2 } else { 2 },
		start_color, frame_child(preview_glyph('builtin:vinix', 1, 0, height - 1, theme.taskbar_text_active)))
	bar << preview_glyph('asset:files', start_width + 4, 1, height - 1, 0)
	bar << preview_glyph('asset:terminal', start_width + height + 5, 1, height - 1, 0)
	bar << preview_box(width - height / 2 - 4, height / 2, height / 2, 1, 0, theme.taskbar_text, [])
	return preview_box(0, y, width, height, 0, color, bar)
}
