// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL v2 license
// that can be found in the LICENSE file.

// SPDX-License-Identifier: GPL-2.0-or-later
module main

import os
import ui

fn test_wallpaper_previews_render_through_the_app_protocol_and_keep_catalogue_indices() {
	temp := os.join_path(os.temp_dir(), 'vinix-wallpaper-picker-${os.getpid()}')
	os.mkdir(temp)!
	red := os.join_path(temp, 'red.vwp')
	green := os.join_path(temp, 'green.vwp')
	missing := os.join_path(temp, 'missing.vwp')
	defer {
		os.rmdir_all(temp) or {}
		unsafe {
			temp.free()
			red.free()
			green.free()
			missing.free()
		}
	}
	os.write_file(red, 'VWP1\x01\x00\x01\x00\x00\x96\x2e\x17')!
	os.write_file(green, 'VWP1\x01\x00\x01\x00\x00\x22\x83\x49')!
	width := 696
	height := 376
	mut desktop := Desktop{
		canvas: new_canvas(width, height)
		fonts: load_fonts()
	}
	defer { unsafe { free(desktop.canvas.pixels) } }
	mut images := []WallpaperImage{cap: 10}
	images << WallpaperImage{ name: 'Red', file: red.clone() }
	for _ in 1 .. 9 {
		images << WallpaperImage{ name: 'Missing', file: missing.clone() }
	}
	images << WallpaperImage{ name: 'Green', file: green.clone() }
	mut app := SettingsApp{
		desktop: &desktop
		category: .wallpaper
		images: images
	}
	begin_frame_elements()
	tree := app.build(ui.rect(0, 0, width, height))!
	mut encoded := []u8{}
	encode_app_element(tree, mut encoded)!
	decoded := decode_app_tree(encoded)!
	defer {
		desktop.clear_hit_targets()
		free_tree(decoded)
		free_tree(tree)
		unsafe { encoded.free() }
	}
	desktop.render_element(&decoded, 0, 0, 0)
	pane := decoded.children[2]
	photos := pane.children[pane.children.len - images.len..]
	assert photos[0].children[0].kind == .image
	assert photos[1].children[0].text == 'Missing'
	assert photos[9].children[0].kind == .image
	assert photos[9].frame.y + photos[9].frame.height < height
	for index in [0, 9]! {
		tile := photos[index]
		x := int(pane.frame.x + tile.frame.x) + int(tile.frame.width) / 2
		y := int(tile.frame.y) + int(tile.frame.height) / 2
		assert desktop.canvas.pixel_at(y * desktop.canvas.stride + x) == if index == 0 {
			u32(0x962e17)
		} else {
			u32(0x228349)
		}
		action := desktop.hit_action(x, y)
		assert action == '${settings_action_image}${index}'
		app.handle(action)!
		assert desktop.settings.wallpaper_image == index
	}

	preview := app.wallpaper_previews[9].clone()
	path := preview[vinix_surface_image_prefix.len..]
	defer {
		unsafe {
			preview.free()
			path.free()
		}
	}
	assert os.is_file(path)
	assert app.wallpaper_pane(int(pane.frame.width)).last().box.bg == app_accent
	app.prepare_wallpaper_previews()
	assert app.wallpaper_previews[9] == preview
	app.close_app()
	assert !os.exists(path)
}

// Exercise the actual Settings actions and compositor scale application, not
// only the serializer. This file is staged with the full desktop/UI suite.
fn test_settings_actions_save_and_restore_one_complete_snapshot() {
	home := os.join_path(os.temp_dir(), 'vinix-settings-actions-${os.getpid()}')
	os.mkdir(home)!
	defer { os.rmdir_all(home) or {} }
	mut preferences := desktop_load_preferences(home)
	preferences.configure_scale(1920, 1080)
	mut desktop := Desktop{
		settings: preferences.settings
		canvas: new_canvas(1920, 1080)
	}
	defer { unsafe { free(voidptr(desktop.canvas.pixels)) } }
	mut app := SettingsApp{
		desktop: &desktop
		images: [WallpaperImage{ name: 'Test wallpaper', file: '/not-loaded.vwp' }]
	}
	app.handle('${settings_action_side}1')!
	app.choose_category(.taskbar)
	app.handle('${settings_action_taskbar}1')!
	app.handle(settings_action_taskbar_overview)!
	app.handle(settings_action_taskbar_workspaces)!
	app.category = .theme
	app.handle('${settings_action_theme}1')!
	app.category = .wallpaper
	app.handle('${settings_action_color}4')!
	app.handle('${settings_action_image}0')!
	// These changes are saved even without any scale request.
	assert preferences.save_changes(desktop.settings, desktop_current_scale(), home)
	appearance := desktop_load_preferences(home)
	assert appearance.settings.button_side == .left
	assert appearance.settings.taskbar_mode == .combined
	assert appearance.settings.taskbar_show_overview
	assert appearance.settings.taskbar_show_workspaces
	assert appearance.settings.theme == .macos
	assert appearance.settings.wallpaper_color == 4
	assert appearance.settings.wallpaper_image == 0
	assert appearance.scale == 0

	app.category = .display
	previous := desktop_current_scale()
	app.handle(settings_scale_200_action)!
	assert desktop_requested_scale() == desktop_scale_200
	assert desktop_current_scale() == previous
	assert preferences.save_changes(desktop.settings, previous, home)
	assert desktop_load_preferences(home) == appearance
	desktop.apply_requested_scale()
	assert desktop.canvas.width == 960 && desktop.canvas.height == 540
	assert preferences.save_changes(desktop.settings, previous, home)
	restored := desktop_load_preferences(home)
	assert restored.settings == appearance.settings
	assert restored.configure_scale(1920, 1080) == desktop_scale_200
	assert restored.settings == desktop.settings
	assert os.ls(home)! == [desktop_preferences_name]

	// A later wallpaper change must preserve the saved scale and appearance.
	app.category = .wallpaper
	app.handle('${settings_action_color}1')!
	assert preferences.save_changes(desktop.settings, desktop_current_scale(), home)
	final_preferences := desktop_load_preferences(home)
	assert final_preferences.scale == desktop_scale_200
	assert final_preferences.settings.wallpaper_color == 1
	assert final_preferences.settings.wallpaper_image == -1
	assert final_preferences.settings.theme == .macos
	assert final_preferences.settings.button_side == .left
	assert final_preferences.settings.taskbar_mode == .combined
	assert final_preferences.settings.taskbar_show_overview
	assert final_preferences.settings.taskbar_show_workspaces
}
