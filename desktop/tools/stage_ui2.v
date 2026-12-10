// SPDX-License-Identifier: GPL-2.0-only
// Copyright (c) 2026 Alexander Medvednikov
module main
import os
import stagehost
fn main() {
	if os.args.len == 3 && os.args[1] == '--install-controller' { os.cp(os.executable(), os.args[2]) or { eprintln(err); exit(1) }; os.chmod(os.args[2], 0o700) or { eprintln(err); exit(1) }; return }
	if os.args[1..] == ['--help'] { println('stage_ui2 <output-ui-dir> <source-ui-dir> <bridge.v>'); return }
	stagehost.ui_main(os.args[1..]) or { eprintln(err); exit(1) }
}
