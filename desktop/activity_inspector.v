// SPDX-License-Identifier: GPL-2.0-or-later
module main

import desktop.activityproc
import ui

const activity_inspect_limit = 65_536
const activity_inspect_fd_limit = 128
const activity_inspect_line_limit = 2048
const activity_inspect_close = 'activity.inspector.close'
const activity_inspect_export = 'activity.inspector.export'
const activity_inspect_export_rates = 'activity.inspector.export_rates'
const activity_history_rates_filename = 'Activity-Monitor-History-Rates.txt'
const activity_inspect_overview = 'activity.inspector.overview'
const activity_inspect_memory = 'activity.inspector.memory'
const activity_inspect_files = 'activity.inspector.files'
const activity_inspect_io = 'activity.inspector.io'
const activity_inspect_diagnostics = 'activity.inspector.diagnostics'
const activity_inspect_scrollbar = 'activity.inspector.scrollbar'
const activity_inspect_io_count = 6

struct ActivityInspectorIoSnapshot {
mut:
	values [activity_inspect_io_count]u64
	valid [activity_inspect_io_count]bool
}

// Fixed storage: sampling and calculating rates allocate no temporary lists.
// Each field has its own validity because older kernels may omit network I/O.
struct ActivityInspectorIo {
mut:
	pid int
	at_ms i64
	totals ActivityInspectorIoSnapshot
	rates [activity_inspect_io_count]f64
	rate_valid [activity_inspect_io_count]bool
}

fn activity_inspector_io_snapshot(data string, available bool) ActivityInspectorIoSnapshot {
	mut snapshot := ActivityInspectorIoSnapshot{}
	if !available { return snapshot }
	keys := ['rchar', 'wchar', 'read_bytes', 'write_bytes', 'net_recv_bytes', 'net_send_bytes']!
	mut start := 0
	for start < data.len {
		mut end := start
		for end < data.len && data[end] != `\n` { end++ }
		for index, key in keys {
			if end - start <= key.len || data[start + key.len] != `:` { continue }
			mut matches := true
			for j := 0; matches && j < key.len; j++ { matches = data[start + j] == key[j] }
			if !matches { continue }
			value, next := activity_resource_number(data, start + key.len + 1) or { continue }
			mut at := next
			for at < end && data[at] in [` `, `\t`, `\r`] { at++ }
			if at != end { continue }
			snapshot.values[index] = value
			snapshot.valid[index] = true
		}
		start = end + 1
	}
	return snapshot
}

fn (mut io ActivityInspectorIo) apply(pid int, now_ms i64, snapshot ActivityInspectorIoSnapshot) {
	elapsed := if now_ms > io.at_ms && io.at_ms >= 0 { u64(now_ms - io.at_ms) } else { u64(0) }
	for index in 0 .. activity_inspect_io_count {
		io.rates[index] = 0
		io.rate_valid[index] = false
		if pid > 0 && pid == io.pid && snapshot.valid[index] && io.totals.valid[index] {
			if rate := activity_resource_rate(snapshot.values[index], io.totals.values[index], elapsed) {
				io.rates[index] = rate
				io.rate_valid[index] = true
			}
		}
	}
	io.pid = pid
	io.at_ms = now_ms
	io.totals = snapshot
}

fn activity_inspector_io_rate_text(rate f64, valid bool) string {
	if !valid { return tr('activity.inspector.io.unknown').clone() }
	return activity_byte_rate_text(rate)
}

fn activity_oom_adjustment(text string) ?int {
	if text.len < 2 || text.len > 6 || text[text.len - 1] != `\n` { return none }
	negative := text[0] == `-`
	start := if negative { 1 } else { 0 }
	end := text.len - 1
	if start == end || (text[start] == `0` && (negative || end - start > 1)) { return none }
	mut value := 0
	for index in start .. end {
		ch := text[index]
		if ch < `0` || ch > `9` { return none }
		value = value * 10 + int(ch - `0`)
	}
	if value > 1000 { return none }
	return if negative { -value } else { value }
}

fn activity_inspector_identity_verified(selected_id u64, first_id u64, last_id u64,
	last_readable bool) bool {
	return last_readable && selected_id != 0 && first_id == selected_id && last_id == selected_id
}

fn activity_inspector_limit_text(limit activityproc.ResourceLimit, unit string) string {
	if limit.unlimited { return tr('activity.inspector.files.unlimited').clone() }
	return if unit == '' { limit.value.str() } else { '${limit.value} ${unit}' }
}

enum ActivityInspectTab {
	overview
	memory
	files
	io
	diagnostics
}

struct ActivityInspector {
mut:
	pid               int
	pid_text          string
	executable        string
	command           string
	status            string
	maps              string
	smaps             string
	statm             string
	files             string
	io_raw            string
	io                ActivityInspectorIo
	accounting_id     u64
	diagnostics       ActivityDiagnostics
	diagnostic_lines  []string
	cgroup            string
	oom_adjustment    ?int
	cpu_affinity      ?u64
	leader_scheduling ?activityproc.LeaderScheduling
	limits            activityproc.ProcessLimits
	locked_bytes      ?u64
	page_faults       ?activityproc.ProcessPageFaults
	security          activityproc.ProcessSecurity
	capabilities      activityproc.ProcessCapabilities
	file_credentials  activityproc.ProcessFilesystemCredentials
	exited            bool
	final_usage       ?ActivityExitRecord
	exit_reads        int
	overview_lines    []string
	memory_lines      []string
	file_lines        []string
	io_lines          []string
	buffer            []u8
	tab               ActivityInspectTab
	scroll            int
	visible_rows      int = 1
	error             string
	export_status     string
	last_sample_ms    i64
	truncated         bool
	files_available   bool
	memory_available  bool
	status_available  bool
	command_available bool
	io_available      bool
	width             int
	language          DesktopLanguage
	dragging          bool
	drag_y            int
	drag_scroll       int
}

fn (mut inspector ActivityInspector) read_proc(entry string) (string, bool) {
	if inspector.buffer.len == 0 { inspector.buffer = []u8{len: activity_inspect_limit + 1} }
	path := '/proc/${inspector.pid_text}/${entry}'
	defer { unsafe { path.free() } }
	fd := desktop_open_ro_nonblock(path)
	if fd < 0 { return '', false }
	defer { desktop_close(fd) }
	mut length := 0
	for length < inspector.buffer.len {
		got := desktop_read(fd, unsafe { &inspector.buffer[length] }, u64(inspector.buffer.len - length))
		if got < 0 { return '', false }
		if got == 0 { break }
		length += int(got)
	}
	if length > activity_inspect_limit {
		inspector.truncated = true
		length = activity_inspect_limit
	}
	return if length > 0 { unsafe { tos(inspector.buffer.data, length).clone() } } else { '' }, true
}

fn (mut inspector ActivityInspector) read_limits() activityproc.ProcessLimits {
	truncated := inspector.truncated
	text, ok := inspector.read_proc('limits')
	// Limit display is independent of the proc files included in reports.
	inspector.truncated = truncated
	defer { unsafe { text.free() } }
	return if ok { activityproc.process_limits(text) } else { activityproc.ProcessLimits{} }
}

fn (inspector &ActivityInspector) read_link(entry string) string {
	path := '/proc/${inspector.pid_text}/${entry}'
	defer { unsafe { path.free() } }
	mut buffer := [4096]u8{}
	length := C.readlink(&char(path.str), &char(&buffer[0]), uint(buffer.len))
	return if length > 0 { unsafe { tos(&buffer[0], int(length)).clone() } } else { '' }
}

// Preserve argument boundaries in the command display. Embedded whitespace
// and shell metacharacters are quoted; this is a diagnostic display only.
fn activity_inspector_command(bytes string) string {
	mut result := []u8{cap: bytes.len * 2 + 1}
	unsafe { result.flags |= .noslices }
	mut start := 0
	mut first := true
	for start < bytes.len {
		mut end := start
		for end < bytes.len && bytes[end] != 0 { end++ }
		if !first { result << ` ` }
		first = false
		mut quote := end == start
		for index := start; index < end; index++ {
			if bytes[index] in [` `, `\t`, `\n`, `\r`, `'`, `"`, `\\`, `$`, `;`, `|`, `&`, `(`,
				`)`, `<`, `>`] {
				quote = true
			}
		}
		if quote { result << `'` }
		for index := start; index < end; index++ {
			byte := bytes[index]
			if byte == `'` && quote {
				result << `'`
				result << `\\`
				result << `'`
				result << `'`
			} else if byte == `\n` || byte == `\r` {
				result << ` `
			} else {
				result << byte
			}
		}
		if quote { result << `'` }
		start = end + 1
	}
	text := if result.len > 0 { unsafe { tos(result.data, result.len).clone() } } else { '' }
	unsafe { result.free() }
	return text
}

fn activity_inspector_free_lines(mut lines []string) {
	for line in lines {
		unsafe { line.free() }
	}
	lines.clear()
}

// Wrap stored lines to the inspector's monospace-sized cells once per sample
// or resize. This lets long commands and memory mappings be read by scrolling.
fn activity_inspector_append_lines(mut lines []string, text string, columns int) {
	activity_inspector_append_bounded_lines(mut lines, text, columns, activity_inspect_line_limit)
}

fn activity_inspector_append_bounded_lines(mut lines []string, text string, columns int, limit int) {
	unsafe { lines.flags |= .noslices }
	mut start := 0
	mut index := 0
	mut cells := 0
	for index < text.len && lines.len < limit {
		byte := text[index]
		if byte == `\n` {
			lines << unsafe { tos(&u8(text.str) + start, index - start).clone() }
			index++
			start = index
			cells = 0
			continue
		}
		if byte & 0xc0 != 0x80 { cells++ }
		if cells > columns && index > start {
			lines << unsafe { tos(&u8(text.str) + start, index - start).clone() }
			start = index
			cells = 1
		}
		index++
	}
	if start < index && lines.len < limit {
		lines << unsafe { tos(&u8(text.str) + start, index - start).clone() }
	}
}

fn (mut inspector ActivityInspector) read_files() string {
	path := '/proc/${inspector.pid_text}/fd'
	defer { unsafe { path.free() } }
	dir := desktop_opendir(path)
	inspector.files_available = dir != unsafe { nil }
	if !inspector.files_available { return '' }
	defer { desktop_closedir(dir) }
	mut name_buffer := [256]u8{}
	mut names := unsafe { (&name_buffer[0]).vbytes(name_buffer.len) }
	mut text := []u8{cap: 2048}
	unsafe { text.flags |= .noslices }
	mut count := 0
	for desktop_readdir(dir, mut names) {
		mut length := 0
		for length < name_buffer.len && name_buffer[length] != 0 { length++ }
		if length == 0 || name_buffer[0] == `.` { continue }
		if count >= activity_inspect_fd_limit {
			inspector.truncated = true
			break
		}
		count++
		name := unsafe { tos(&name_buffer[0], length) }
		entry := 'fd/${name}'
		target := inspector.read_link(entry)
		unsafe { entry.free() }
		for byte in name { text << byte }
		text << `:`
		text << ` `
		if target.len > 0 {
			for byte in target { text << byte }
		} else {
			for byte in tr('activity.inspector.fd_unavailable') { text << byte }
		}
		if target.starts_with('socket:') || target.starts_with('socket[') {
			text << ` `
			text << `(`
			for byte in tr('activity.inspector.socket') { text << byte }
			text << `)`
		}
		text << `\n`
		unsafe { target.free() }
	}
	if count == 0 {
		for byte in tr('activity.inspector.no_files') { text << byte }
	}
	result := if text.len > 0 { unsafe { tos(text.data, text.len).clone() } } else { '' }
	unsafe { text.free() }
	return result
}

fn (mut inspector ActivityInspector) sample(pid int) {
	inspector.sample_details(pid)
	inspector.rebuild_lines()
}

fn (mut inspector ActivityInspector) sample_details(pid int) {
	inspector.oom_adjustment = none
	inspector.cpu_affinity = none
	inspector.leader_scheduling = none
	inspector.limits = activityproc.ProcessLimits{}
	inspector.locked_bytes = none
	inspector.page_faults = none
	inspector.security = activityproc.ProcessSecurity{}
	inspector.capabilities = activityproc.ProcessCapabilities{}
	inspector.file_credentials = activityproc.ProcessFilesystemCredentials{}
	if pid <= 0 { return }
	if inspector.pid != pid {
		inspector.pid = pid
		inspector.pid_text = replace_activity_text(inspector.pid_text, pid.str())
		inspector.scroll = 0
		inspector.export_status = replace_activity_text(inspector.export_status, '')
	}
	inspector.truncated = false
	status, status_ok := inspector.read_proc('status')
	inspector.status_available = status_ok
	inspector.status = replace_activity_text(inspector.status, status)
	command, command_ok := inspector.read_proc('cmdline')
	inspector.command_available = command_ok
	inspector.command = replace_activity_text(inspector.command, activity_inspector_command(command))
	unsafe { command.free() }
	inspector.executable = replace_activity_text(inspector.executable, inspector.read_link('exe'))
	maps, maps_ok := inspector.read_proc('maps')
	inspector.maps = replace_activity_text(inspector.maps, maps)
	smaps, smaps_ok := inspector.read_proc('smaps')
	inspector.smaps = replace_activity_text(inspector.smaps, smaps)
	statm, _ := inspector.read_proc('statm')
	inspector.statm = replace_activity_text(inspector.statm, statm)
	inspector.memory_available = maps_ok || smaps_ok
	inspector.files = replace_activity_text(inspector.files, inspector.read_files())
	io_text, io_ok := inspector.read_proc('io')
	inspector.io_raw = replace_activity_text(inspector.io_raw, io_text)
	inspector.io_available = io_ok && inspector.io_raw.len < activity_inspect_limit
	inspector.error = replace_activity_text(inspector.error, if !status_ok && !command_ok && !maps_ok {
		tr('activity.inspector.unavailable').clone()
	} else {
		''
	})
	inspector.last_sample_ms = monotonic_millis()
	inspector.io.apply(pid, inspector.last_sample_ms, activity_inspector_io_snapshot(inspector.io_raw, inspector.io_available))
}

fn (mut inspector ActivityInspector) sample_process(row &ActivityRow, sampled_ns u64) {
	if row.pid != inspector.pid || row.accounting_id != inspector.accounting_id {
		inspector.accounting_id = row.accounting_id
		inspector.diagnostics = ActivityDiagnostics{}
		inspector.exited = false
		inspector.final_usage = none
		inspector.exit_reads = 0
		inspector.io = ActivityInspectorIo{}
		inspector.cgroup = replace_activity_text(inspector.cgroup, '')
		inspector.scroll = 0
		inspector.export_status = replace_activity_text(inspector.export_status, '')
	}
	inspector.sample_details(row.pid)
	group, _ := inspector.read_proc('cgroup')
	path := activity_cgroup_path(group)
	unsafe { group.free() }
	status := activityproc.process_status(inspector.status)
	first_accounting_id := status.accounting_id or { u64(0) }
	mut oom_adjustment := ?int(none)
	mut cpu_affinity := ?u64(none)
	mut leader_scheduling := ?activityproc.LeaderScheduling(none)
	mut inspected := activityproc.ProcessStatus{}
	mut limits := activityproc.ProcessLimits{}
	mut accounting := ?activityproc.ProcessAccounting(none)
	if row.state != `Z` && first_accounting_id != 0 && first_accounting_id == row.accounting_id {
		adjustment, adjustment_ok := inspector.read_proc('oom_score_adj')
		if adjustment_ok { oom_adjustment = activity_oom_adjustment(adjustment) }
		unsafe { adjustment.free() }
		limits = inspector.read_limits()
		inspected = status.inspected_details(row.pid)
		accounting = activityproc.process_accounting(row.pid)
		if inspector.memory_available {
			cpu_affinity = activityproc.process_cpu_affinity(row.pid)
			leader_scheduling = activityproc.process_leader_scheduling(row.pid)
		}
	}
	// A second read detects a PID handoff during the inspector's file reads.
	// Older kernels keep the group view and ordinary I/O tab available.
	identity, identity_ok := inspector.read_proc('status')
	accounting_id := activityproc.process_status(identity).accounting_id or { u64(0) }
	unsafe { identity.free() }
	reused := (accounting_id != 0 && accounting_id != row.accounting_id)
		|| (first_accounting_id != 0 && first_accounting_id != row.accounting_id)
	if reused || first_accounting_id != accounting_id {
		unsafe { path.free() }
		inspector.diagnostics.break_rate_interval()
		inspector.clear_details()
		if reused { inspector.mark_exited() }
		inspector.rebuild_lines()
		return
	}
	inspector.cgroup = replace_activity_text(inspector.cgroup, path)
	verified := activity_inspector_identity_verified(row.accounting_id, first_accounting_id,
		accounting_id, identity_ok)
	inspector.oom_adjustment = if verified { oom_adjustment } else { none }
	if verified && row.state != `Z` {
		inspector.cpu_affinity = cpu_affinity
		inspector.leader_scheduling = leader_scheduling
		inspector.limits = limits
		inspector.locked_bytes = activityproc.locked_memory_bytes(inspector.status)
		inspector.page_faults = if sample := accounting { sample.page_faults } else { none }
		inspector.security = status.security
		inspector.capabilities = inspected.capabilities
		inspector.file_credentials = inspected.filesystem_credentials
	}
	counter_source := if verified && inspector.io_available {
		inspector.io_raw
	} else {
		''
	}
	inspector.diagnostics.apply(row, sampled_ns, inspector.io.totals, verified,
		activity_resource_field(counter_source, 'event_wakeups'),
		activity_resource_field(counter_source, 'idle_dispatches'), accounting)
	if row.state == `Z` {
		inspector.mark_exited()
	}
	inspector.rebuild_lines()
}

fn (mut inspector ActivityInspector) mark_exited() {
	inspector.exited = true
	inspector.diagnostics.break_rate_interval()
	inspector.oom_adjustment = none
	inspector.cpu_affinity = none
	inspector.leader_scheduling = none
	inspector.limits = activityproc.ProcessLimits{}
	inspector.locked_bytes = none
	inspector.page_faults = none
	inspector.security = activityproc.ProcessSecurity{}
	inspector.capabilities = activityproc.ProcessCapabilities{}
	inspector.file_credentials = activityproc.ProcessFilesystemCredentials{}
	inspector.final_usage = activity_exit_record(inspector.accounting_id)
	inspector.exit_reads = 1
	inspector.rebuild_overview_lines(inspector.detail_columns())
	inspector.rebuild_file_lines(inspector.detail_columns())
	inspector.rebuild_memory_lines(inspector.detail_columns())
	inspector.rebuild_diagnostics()
	inspector.clamp_scroll()
}

fn (mut inspector ActivityInspector) refresh_exit() {
	if inspector.final_usage != none || inspector.exit_reads >= 3 { return }
	inspector.exit_reads++
	if final := activity_exit_record(inspector.accounting_id) {
		inspector.final_usage = final
		inspector.rebuild_diagnostics()
	}
}

fn (mut inspector ActivityInspector) clear_details() {
	inspector.executable = replace_activity_text(inspector.executable, '')
	inspector.command = replace_activity_text(inspector.command, '')
	inspector.status = replace_activity_text(inspector.status, '')
	inspector.maps = replace_activity_text(inspector.maps, '')
	inspector.smaps = replace_activity_text(inspector.smaps, '')
	inspector.statm = replace_activity_text(inspector.statm, '')
	inspector.files = replace_activity_text(inspector.files, '')
	inspector.io_raw = replace_activity_text(inspector.io_raw, '')
	inspector.io = ActivityInspectorIo{}
	inspector.status_available = false
	inspector.command_available = false
	inspector.memory_available = false
	inspector.files_available = false
	inspector.io_available = false
	inspector.oom_adjustment = none
	inspector.cpu_affinity = none
	inspector.leader_scheduling = none
	inspector.limits = activityproc.ProcessLimits{}
	inspector.locked_bytes = none
	inspector.page_faults = none
	inspector.security = activityproc.ProcessSecurity{}
	inspector.capabilities = activityproc.ProcessCapabilities{}
	inspector.file_credentials = activityproc.ProcessFilesystemCredentials{}
}

fn (inspector &ActivityInspector) detail_columns() int {
	return if inspector.width > 160 { (inspector.width - 36) / 7 } else { 20 }
}

fn activity_inspector_append_limit_pair(mut lines []string, limits ?activityproc.ResourceLimits,
	soft_key string, hard_key string, unit string, columns int) {
	soft := if values := limits { activity_inspector_limit_text(values.soft, unit) } else {
		tr('activity.inspector.not_available').clone()
	}
	hard := if values := limits { activity_inspector_limit_text(values.hard, unit) } else {
		tr('activity.inspector.not_available').clone()
	}
	soft_line := tr_fill(soft_key, soft)
	hard_line := tr_fill(hard_key, hard)
	activity_inspector_append_lines(mut lines, soft_line, columns)
	activity_inspector_append_lines(mut lines, hard_line, columns)
	unsafe { soft.free() hard.free() soft_line.free() hard_line.free() }
}

fn (mut inspector ActivityInspector) rebuild_file_lines(columns int) {
	activity_inspector_free_lines(mut inspector.file_lines)
	if !inspector.exited {
		activity_inspector_append_limit_pair(mut inspector.file_lines, inspector.limits.open_files,
			'activity.inspector.files.soft_limit', 'activity.inspector.files.hard_limit', '', columns)
		inspector.append_filesystem_credential_lines(columns)
	}
	// Keep the descriptor listing's budget independent of the headers.
	limit := inspector.file_lines.len + activity_inspect_line_limit
	activity_inspector_append_bounded_lines(mut inspector.file_lines, if inspector.files_available {
		inspector.files
	} else {
		tr('activity.inspector.files_unavailable')
	}, columns, limit)
	if inspector.file_lines.len >= limit { inspector.truncated = true }
}

fn (mut inspector ActivityInspector) append_filesystem_credential_lines(columns int) {
	credentials := inspector.file_credentials
	keys := ['activity.inspector.files.filesystem_uid', 'activity.inspector.files.filesystem_gid',
		'activity.inspector.files.umask']!
	values := [credentials.uid, credentials.gid, credentials.umask]!
	for index, value in values {
		shown := if number := value {
			if index == 2 { activity_inspector_umask_text(number) } else { number.str() }
		} else {
			tr('activity.inspector.not_available').clone()
		}
		line := tr_fill(keys[index], shown)
		activity_inspector_append_lines(mut inspector.file_lines, line, columns)
		unsafe { shown.free() line.free() }
	}
}

fn activity_inspector_umask_text(mask u64) string {
	mut digits := [4]u8{}
	for index in 0 .. digits.len {
		digits[index] = `0` + u8((mask >> ((digits.len - index - 1) * 3)) & 0o7)
	}
	return unsafe { tos(&digits[0], digits.len).clone() }
}

fn (mut inspector ActivityInspector) rebuild_memory_lines(columns int) {
	activity_inspector_free_lines(mut inspector.memory_lines)
	if !inspector.exited {
		locked := if value := inspector.locked_bytes { '${value} B' } else {
			tr('activity.inspector.not_available').clone()
		}
		line := tr_fill('activity.inspector.memory.locked', locked)
		activity_inspector_append_lines(mut inspector.memory_lines, line, columns)
		unsafe { locked.free() line.free() }
		activity_inspector_append_limit_pair(mut inspector.memory_lines, inspector.limits.locked_memory,
			'activity.inspector.memory.locked_soft', 'activity.inspector.memory.locked_hard', 'B', columns)
		activity_inspector_append_limit_pair(mut inspector.memory_lines, inspector.limits.address_space,
			'activity.inspector.memory.address_soft', 'activity.inspector.memory.address_hard', 'B', columns)
		unavailable := tr('activity.inspector.not_available')
		minor, major := if faults := inspector.page_faults {
			faults.minor.str(), faults.major.str()
		} else {
			unavailable.clone(), unavailable.clone()
		}
		minor_line := tr_fill('activity.inspector.memory.minor_faults', minor)
		major_line := tr_fill('activity.inspector.memory.major_faults', major)
		activity_inspector_append_lines(mut inspector.memory_lines, minor_line, columns)
		activity_inspector_append_lines(mut inspector.memory_lines, major_line, columns)
		unsafe { minor.free() major.free() minor_line.free() major_line.free() }
	}
	// The raw map sections retain their existing line budget and truncation flag.
	limit := inspector.memory_lines.len + activity_inspect_line_limit
	if inspector.memory_available {
		activity_inspector_append_bounded_lines(mut inspector.memory_lines, tr('activity.inspector.maps'), columns, limit)
		activity_inspector_append_bounded_lines(mut inspector.memory_lines, inspector.maps, columns, limit)
		activity_inspector_append_bounded_lines(mut inspector.memory_lines, tr('activity.inspector.smaps'), columns, limit)
		activity_inspector_append_bounded_lines(mut inspector.memory_lines, inspector.smaps, columns, limit)
	} else {
		activity_inspector_append_bounded_lines(mut inspector.memory_lines,
			tr('activity.inspector.memory_unavailable'), columns, limit)
	}
	if inspector.memory_lines.len >= limit { inspector.truncated = true }
}

fn (mut inspector ActivityInspector) append_security_lines(columns int) {
	unavailable := tr('activity.inspector.not_available')
	no_new := if enabled := inspector.security.no_new_privileges {
		if enabled { tr('activity.inspector.security.on') } else { tr('activity.inspector.security.off') }
	} else { unavailable }
	mode := if seccomp := inspector.security.seccomp_mode {
		match seccomp {
			.disabled { tr('activity.inspector.security.off') }
			.strict { tr('activity.inspector.security.strict') }
			.filter { tr('activity.inspector.security.filter') }
		}
	} else { unavailable }
	filters := if count := inspector.security.filter_count { count.str() } else { unavailable.clone() }
	privileges_line := tr_fill('activity.inspector.security.no_new_privs', no_new)
	mode_line := tr_fill('activity.inspector.security.seccomp', mode)
	filters_line := tr_fill('activity.inspector.security.filters', filters)
	activity_inspector_append_lines(mut inspector.overview_lines, privileges_line, columns)
	activity_inspector_append_lines(mut inspector.overview_lines, mode_line, columns)
	activity_inspector_append_lines(mut inspector.overview_lines, filters_line, columns)
	unsafe { privileges_line.free() mode_line.free() filters_line.free() filters.free() }
}

fn (mut inspector ActivityInspector) append_scheduling_lines(columns int) {
	unavailable := tr('activity.inspector.not_available')
	policy, nice, priority := if scheduling := inspector.leader_scheduling {
		scheduling.policy.linux_name(), scheduling.nice.str(), scheduling.realtime_priority.str()
	} else {
		unavailable, unavailable.clone(), unavailable.clone()
	}
	policy_line := tr_fill('activity.inspector.scheduling.policy', policy)
	nice_line := tr_fill('activity.inspector.scheduling.nice', nice)
	priority_line := tr_fill('activity.inspector.scheduling.realtime_priority', priority)
	activity_inspector_append_lines(mut inspector.overview_lines, policy_line, columns)
	activity_inspector_append_lines(mut inspector.overview_lines, nice_line, columns)
	activity_inspector_append_lines(mut inspector.overview_lines, priority_line, columns)
	unsafe { nice.free() priority.free() policy_line.free() nice_line.free() priority_line.free() }
}

fn activity_capability_mask_text(bits u64) string {
	digits := '0123456789abcdef'
	mut text := [16]u8{}
	for index in 0 .. text.len {
		text[index] = digits[int((bits >> ((text.len - 1 - index) * 4)) & 0xf)]
	}
	return unsafe { tos(&text[0], text.len).clone() }
}

fn (mut inspector ActivityInspector) append_capability_lines(columns int) {
	keys := ['activity.inspector.capabilities.inheritable', 'activity.inspector.capabilities.permitted',
		'activity.inspector.capabilities.effective', 'activity.inspector.capabilities.bounding',
		'activity.inspector.capabilities.ambient']!
	capabilities := inspector.capabilities
	masks := [capabilities.inheritable, capabilities.permitted, capabilities.effective,
		capabilities.bounding, capabilities.ambient]!
	for index, mask in masks {
		value := if bits := mask { activity_capability_mask_text(bits) } else {
			tr('activity.inspector.not_available').clone()
		}
		line := tr_fill(keys[index], value)
		activity_inspector_append_lines(mut inspector.overview_lines, line, columns)
		unsafe { line.free() value.free() }
	}
}

fn (mut inspector ActivityInspector) rebuild_overview_lines(columns int) {
	activity_inspector_free_lines(mut inspector.overview_lines)
	if !inspector.exited {
		inspector.append_security_lines(columns)
		inspector.append_capability_lines(columns)
		affinity := if mask := inspector.cpu_affinity { activityproc.cpu_affinity_text(mask) } else {
			tr('activity.inspector.not_available').clone()
		}
		line := tr_fill('activity.inspector.cpu_affinity', affinity)
		activity_inspector_append_lines(mut inspector.overview_lines, line, columns)
		unsafe { affinity.free() line.free() }
		inspector.append_scheduling_lines(columns)
	}
	// Preserve the existing line budget for the raw status and other details.
	limit := inspector.overview_lines.len + activity_inspect_line_limit
	activity_inspector_append_bounded_lines(mut inspector.overview_lines, tr('activity.inspector.executable'), columns, limit)
	activity_inspector_append_bounded_lines(mut inspector.overview_lines, if inspector.executable != '' {
		inspector.executable
	} else {
		tr('activity.inspector.not_available')
	}, columns, limit)
	activity_inspector_append_bounded_lines(mut inspector.overview_lines, tr('activity.inspector.command'), columns, limit)
	activity_inspector_append_bounded_lines(mut inspector.overview_lines, if inspector.command_available {
		inspector.command
	} else {
		tr('activity.inspector.not_available')
	}, columns, limit)
	activity_inspector_append_bounded_lines(mut inspector.overview_lines, '', columns, limit)
	activity_inspector_append_bounded_lines(mut inspector.overview_lines, if inspector.status_available {
		inspector.status
	} else {
		tr('activity.inspector.status_unavailable')
	}, columns, limit)
	if inspector.overview_lines.len >= limit { inspector.truncated = true }
}

fn (mut inspector ActivityInspector) rebuild_lines() {
	columns := inspector.detail_columns()
	activity_inspector_free_lines(mut inspector.io_lines)
	inspector.rebuild_overview_lines(columns)
	inspector.rebuild_memory_lines(columns)
	inspector.rebuild_file_lines(columns)
	if !inspector.io_available {
		activity_inspector_append_lines(mut inspector.io_lines, tr('activity.inspector.io.unavailable'), columns)
	}
	labels := ['activity.inspector.io.logical_read', 'activity.inspector.io.logical_write',
		'activity.inspector.io.disk_read', 'activity.inspector.io.disk_write',
		'activity.inspector.io.net_recv', 'activity.inspector.io.net_send']!
	for index, key in labels {
		total := if inspector.io.totals.valid[index] {
			inspector.io.totals.values[index].str()
		} else { tr('activity.inspector.io.unknown').clone() }
		rate := activity_inspector_io_rate_text(inspector.io.rates[index], inspector.io.rate_valid[index])
		line := tr_fill3('activity.inspector.io.counter', tr(key), total, rate)
		activity_inspector_append_lines(mut inspector.io_lines, line, columns)
		unsafe { total.free() rate.free() line.free() }
	}
	activity_inspector_append_lines(mut inspector.io_lines, tr('activity.inspector.io.scope'), columns)
	inspector.clamp_scroll()
	inspector.rebuild_diagnostics()
}

fn (inspector &ActivityInspector) line_count() int {
	return match inspector.tab {
		.overview { inspector.overview_lines.len }
		.memory { inspector.memory_lines.len }
		.files { inspector.file_lines.len }
		.io { inspector.io_lines.len }
		.diagnostics { inspector.diagnostic_lines.len }
	}
}

fn (inspector &ActivityInspector) line_at(index int) string {
	return match inspector.tab {
		.overview { inspector.overview_lines[index] }
		.memory { inspector.memory_lines[index] }
		.files { inspector.file_lines[index] }
		.io { inspector.io_lines[index] }
		.diagnostics { inspector.diagnostic_lines[index] }
	}
}

fn (mut inspector ActivityInspector) clamp_scroll() {
	maximum := inspector.line_count() - inspector.visible_rows
	if inspector.scroll > maximum { inspector.scroll = maximum }
	if inspector.scroll < 0 { inspector.scroll = 0 }
}

fn (mut inspector ActivityInspector) export_report(home string) bool {
	if inspector.pid <= 0 { return false }
	filename := 'Activity-Monitor-${inspector.pid_text}.txt'
	status_note := if inspector.status_available {
		''
	} else {
		tr('activity.inspector.status_unavailable')
	}
	memory_note := if inspector.memory_available {
		''
	} else {
		tr('activity.inspector.memory_unavailable')
	}
	files_note := if inspector.files_available {
		''
	} else {
		tr('activity.inspector.files_unavailable')
	}
	limit_note := if inspector.truncated { tr('activity.inspector.truncated') } else { '' }
	io_note := if inspector.io_available { '' } else { tr('activity.inspector.io.unavailable') }
	history := inspector.diagnostics.report_history(true)
	report := 'Activity Monitor process report\nPID: ${inspector.pid_text}\nExecutable: ${inspector.executable}\nCommand: ${inspector.command}\n${limit_note}\n\nSTATUS\n${status_note}\n${inspector.status}\nMEMORY MAPS\n${memory_note}\n${inspector.maps}\nMEMORY DETAILS (kB)\n${inspector.smaps}\nSTATM (pages)\n${inspector.statm}\nOPEN FILES AND SOCKETS\n${files_note}\n${inspector.files}\nPROCESS I/O (bytes)\n${io_note}\n${inspector.io_raw}\n${history}'
	defer {
		unsafe {
			history.free()
			report.free()
			filename.free()
		}
	}
	return inspector.save_report(home, filename, report)
}

fn (mut inspector ActivityInspector) export_history_rates(home string) bool {
	if inspector.diagnostics.count == 0 { return false }
	report := inspector.diagnostics.report_history(false)
	defer { unsafe { report.free() } }
	return inspector.save_report(home, activity_history_rates_filename, report)
}

fn (mut inspector ActivityInspector) save_report(home string, filename string, contents string) bool {
	ok := activity_write_record(home, filename, contents)
	message := if ok {
		path := '${home}/${filename}'
		defer { unsafe { path.free() } }
		tr_fill('activity.inspector.exported', path)
	} else {
		tr('activity.inspector.export_failed').clone()
	}
	inspector.export_status = replace_activity_text(inspector.export_status, message)
	return ok
}

fn (mut inspector ActivityInspector) handle(action string) bool {
	match action {
		activity_inspect_overview {
			inspector.tab = .overview
			inspector.scroll = 0
		}
		activity_inspect_memory {
			inspector.tab = .memory
			inspector.scroll = 0
		}
		activity_inspect_files {
			inspector.tab = .files
			inspector.scroll = 0
		}
		activity_inspect_io {
			inspector.tab = .io
			inspector.scroll = 0
		}
		activity_inspect_diagnostics {
			inspector.tab = .diagnostics
			inspector.scroll = 0
		}
		activity_inspect_export, activity_inspect_export_rates {
			home := if desktop_user_home != '' {
				desktop_user_home
			} else {
				desktop_home
			}
			if action == activity_inspect_export {
				inspector.export_report(home)
			} else if inspector.tab == .diagnostics {
				inspector.export_history_rates(home)
			}
		}
		activity_inspect_scrollbar {}
		else { return false }
	}
	return true
}

fn (inspector &ActivityInspector) report_footer_extra(width int) int {
	if inspector.tab != .diagnostics || width >= 480 { return 0 }
	return if width < 290 { 56 } else { 28 }
}

fn (mut inspector ActivityInspector) build(width int, height int) ui.Element {
	if inspector.width != width || inspector.language != desktop_language {
		inspector.language = desktop_language
		inspector.width = width
		inspector.rebuild_lines()
	}
	footer_extra := inspector.report_footer_extra(width)
	list_height := height - 108 - footer_extra
	inspector.visible_rows = if list_height >= activity_row_height { list_height / activity_row_height } else { 1 }
	inspector.clamp_scroll()
	mut children := frame_elements(inspector.visible_rows + 12)
	children << ui.label('', tr('activity.inspector.title'), ui.rect(12, 4, f64(width - 80), 26), ui.TextStyle{ color: body_heading, size: 13, bold: true })
	children << ui.Element{
		...ui.button_with_image(activity_inspect_close, '', 'builtin:close', ui.rect(f64(width - 38), 4, 26, 26), ui.BoxStyle{ bg: app_surface, radius: 4 }, ui.TextStyle{ color: body_text })
		tooltip:             tr('activity.inspector.close')
		accessibility_label: tr('activity.inspector.close')
	}
	tab_width := (width - 48) / 5
	children << activity_toolbar_button(activity_inspect_overview, tr('activity.inspector.overview'), 12, 36, tab_width, inspector.tab == .overview)
	children << activity_toolbar_button(activity_inspect_memory, tr('activity.inspector.memory'), 18 + tab_width, 36, tab_width, inspector.tab == .memory)
	children << activity_toolbar_button(activity_inspect_files, tr('activity.inspector.files'), 24 + tab_width * 2, 36, tab_width, inspector.tab == .files)
	children << activity_toolbar_button(activity_inspect_io, tr('activity.inspector.io'), 30 + tab_width * 3, 36, tab_width, inspector.tab == .io)
	children << activity_toolbar_button(activity_inspect_diagnostics, tr(activity_inspect_diagnostics), 36 + tab_width * 4, 36, tab_width, inspector.tab == .diagnostics)
	for index := inspector.scroll; index < inspector.line_count() && index < inspector.scroll + inspector.visible_rows; index++ {
		children << ui.label('', inspector.line_at(index), ui.rect(12, f64(72 + (index - inspector.scroll) * activity_row_height), f64(width - 36), f64(activity_row_height)),
			ui.TextStyle{ color: body_text, size: 11 })
	}
	if inspector.line_count() > inspector.visible_rows {
		position, thumb := activity_scroll_thumb(list_height, inspector.visible_rows, inspector.line_count(), inspector.scroll)
		mut marks := frame_elements(1)
		marks << ui.view('', ui.rect(1, f64(position), 6, f64(thumb)), ui.BoxStyle{ bg: body_muted, radius: 3 }, [])
		children << ui.clickable_view(activity_inspect_scrollbar, ui.rect(f64(width - 10), 72, 8, f64(list_height)), ui.BoxStyle{ bg: body_rule, radius: 4 }, marks)
	}
	children << activity_toolbar_button(activity_inspect_export, tr('activity.inspector.export'), 12, height - 32, 116, false)
	mut status_x := 136
	if inspector.tab == .diagnostics {
		stack_buttons := width < 290
		rates_x := if stack_buttons { 12 } else { 134 }
		rates_y := if stack_buttons { height - 60 } else { height - 32 }
		children << activity_control_button(activity_inspect_export_rates, activity_inspect_export_rates,
			rates_x, rates_y, 144, inspector.diagnostics.count > 0)
		status_x = if footer_extra > 0 { 12 } else { 286 }
	}
	children << ui.label('', if inspector.export_status != '' {
		inspector.export_status
	} else if inspector.exited {
		tr('activity.inspector.exited')
	} else if inspector.error != '' {
		inspector.error
	} else if inspector.truncated {
		tr('activity.inspector.truncated')
	} else {
		''
	}, ui.rect(f64(status_x), f64(height - 30 - footer_extra), f64(width - status_x - 12), 26), ui.TextStyle{ color: body_muted, size: 10 })
	return ui.view('activity.inspector', ui.rect(0, 0, f64(width), f64(height)), ui.BoxStyle{ bg: body_panel }, children)
}

fn (mut inspector ActivityInspector) key_input(input string) {
	match input {
		'\x1b[A' { inspector.scroll-- }
		'\x1b[B' { inspector.scroll++ }
		'\x1b[5~' { inspector.scroll -= inspector.visible_rows }
		'\x1b[6~' { inspector.scroll += inspector.visible_rows }
		'\x1b[H', '\x1b[1~' { inspector.scroll = 0 }
		'\x1b[F', '\x1b[4~' { inspector.scroll = inspector.line_count() }
		else {}
	}
	inspector.clamp_scroll()
}

fn (mut inspector ActivityInspector) pointer_event(phase AppPointerPhase, button AppPointerButton, scroll int,
	x int, y int, width int, height int) {
	list_height := height - 108 - inspector.report_footer_extra(width)
	if phase == .scroll && y >= 72 && y < 72 + list_height {
		inspector.scroll -= scroll * 3
		inspector.clamp_scroll()
		return
	}
	if phase == .up {
		inspector.dragging = false
		return
	}
	if phase == .move && inspector.dragging {
		_, thumb := activity_scroll_thumb(list_height, inspector.visible_rows, inspector.line_count(), inspector.drag_scroll)
		travel := list_height - thumb
		maximum := inspector.line_count() - inspector.visible_rows
		if travel > 0 {
			inspector.scroll = inspector.drag_scroll + (y - inspector.drag_y) * maximum / travel
			inspector.clamp_scroll()
		}
		return
	}
	if phase != .down || button != .left || x < width - 12 || y < 72 || y >= 72 + list_height
		|| inspector.line_count() <= inspector.visible_rows {
		return
	}
	position, thumb := activity_scroll_thumb(list_height, inspector.visible_rows, inspector.line_count(), inspector.scroll)
	if y - 72 < position || y - 72 >= position + thumb {
		inspector.scroll += if y - 72 < position {
			-inspector.visible_rows
		} else {
			inspector.visible_rows
		}
		inspector.clamp_scroll()
	}
	inspector.dragging = true
	inspector.drag_y = y
	inspector.drag_scroll = inspector.scroll
}

fn (mut inspector ActivityInspector) close() {
	activity_inspector_free_lines(mut inspector.overview_lines)
	activity_inspector_free_lines(mut inspector.memory_lines)
	activity_inspector_free_lines(mut inspector.file_lines)
	activity_inspector_free_lines(mut inspector.io_lines)
	activity_inspector_free_lines(mut inspector.diagnostic_lines)
	unsafe {
		inspector.overview_lines.free()
		inspector.memory_lines.free()
		inspector.file_lines.free()
		inspector.io_lines.free()
		inspector.diagnostic_lines.free()
		inspector.buffer.free()
		inspector.pid_text.free()
		inspector.executable.free()
		inspector.command.free()
		inspector.status.free()
		inspector.maps.free()
		inspector.smaps.free()
		inspector.statm.free()
		inspector.files.free()
		inspector.io_raw.free()
		inspector.cgroup.free()
		inspector.error.free()
		inspector.export_status.free()
	}
}
