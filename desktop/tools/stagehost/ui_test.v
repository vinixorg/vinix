// SPDX-License-Identifier: GPL-2.0-only
module stagehost

import json2
import os

fn test_headless_monitor_has_no_x11_dependency() {
	for name in ['monitor_linux.v', 'monitor_nix.v'] {
		result := staged_source(name, '/unused') or { panic(err) }
		assert result !is json2.Null
		text := decode(result.str()) or { panic(err) }
		assert text.contains('fn native_monitor_refresh_rate() f64')
		assert text.contains('return 0')
		assert !text.contains('#include')
	}
}

fn test_headless_manifest_excludes_native_window_backends() {
	manifest := "Module { name: 'ui', subdirs: ['core', 'appkit', 'uikit', 'windows', 'linux'] }"
	staged := filter_manifest_subdirs(manifest)!
	assert module_subdirs(staged)! == ['core', 'uikit', 'windows']
}

fn test_headless_manifest_excludes_native_window_hosts() {
	text := filter_manifest_subdirs("Module { subdirs: ['core', 'appkit', 'uikit', 'windows', 'linux'] }")!
	assert module_subdirs(text)! == ['core', 'uikit', 'windows']
}

fn test_headless_control_state_skips_appkit() {
	path := os.join_path(os.temp_dir(), 'vinix-stagehost-control-state-${os.getpid()}.c.v')
	os.write_file(path, 'module ui\n\$if linux && !ui_headless ? {\n} \$else \$if macos {\n\tst := state()\n} \$else \$if windows {\n}\n')!
	defer { os.rm(path) or {} }
	result := staged_source('control_state.c.v', path)!
	assert result !is json2.Null
	text := decode(result.str())!
	assert text.contains('} \$else \$if macos && !ui_headless ? {')
	assert !text.contains('} \$else \$if macos {')
}
