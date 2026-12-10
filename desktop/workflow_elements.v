// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import ui

const workflow_owned_id_key = '__vinix.workflow.id'
const workflow_owned_id_text_key = '__vinix.workflow.id_text'
const workflow_owned_text_key = '__vinix.workflow.text'
const workflow_owned_image_key = '__vinix.workflow.image'

// workflow_button is one row of a Files list (Open With, the index's roots and
// results): left-aligned text that tints under the pointer (controls.v).
fn workflow_button(id string, text string, frame ui.Rect, own_text bool) ui.Element {
	return ui.Element{
		...control_sidebar_row(id, text, frame, false)
		key: if own_text { workflow_owned_id_text_key } else { workflow_owned_id_key }
	}
}

fn workflow_free_strings(values []string) {
	unsafe { values.free() }
}
