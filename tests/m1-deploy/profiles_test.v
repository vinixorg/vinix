// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import os

fn test_kek_desktop_display_profiles() {
	work := os.exec_opt(['mktemp', '-d', os.join_path(os.temp_dir(), 'vinix-m1-profiles.XXXXXX')])!.output.trim_space()
	defer {
		os.rmdir_all(work) or {}
	}
	repo := os.join_path(work, 'vinix')
	os.mkdir_all(os.join_path(repo, 'scripts'))!
	// Capture the deployment arguments before touching the ESP.
	setup := os.join_path(work, 'bash-env')
	os.write_file(setup, 'diskutil() { return 0; }\n')!
	deploy := os.join_path(repo, 'scripts', 'deploy-m1-efi.sh')
	os.write_file(deploy, '#!/usr/bin/env bash\nprintf "%s\\n" "\$@"\nexit 23\n')!
	os.chmod(deploy, 0o700)!
	kek := os.real_path(os.join_path(@DIR, '..', '..', 'scripts', 'kek.sh'))
	for profile in ['', 'desktop', 'desktop-gpu', 'desktop-wifi', 'desktop-brightness', 'studio'] {
		mut args := ['env', 'BASH_ENV=${setup}', 'VINIX_REPO=${repo}', 'bash', kek]
		if profile != '' {
			args << profile
		}
		result := os.exec(args)
		assert result.exit_code == 23, result.output
		flags := result.output.split_into_lines()
		assert '--desktop-initramfs' in flags, profile
		assert '--apple-wifi' in flags, profile
		assert ('--apple-gpu' in flags) == (profile != 'desktop-wifi' && profile != 'studio'), profile
		assert ('--apple-dcp' in flags) == (profile == 'desktop-brightness'), profile
		assert ('--apple-studio-display' in flags) == (profile == 'studio'), profile
	}
}
