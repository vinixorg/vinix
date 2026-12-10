// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module main

import desktop.activitygroupio
import ui

const activity_group_top = 38
const activity_group_empty_height = 22
const activity_group_control_row_height = 40
const activity_group_detail_top = 60
const activity_group_status_top = activity_group_detail_top + 7 * activity_group_control_row_height
const activity_group_control_top = activity_group_status_top + 4 * activity_group_control_row_height
const activity_group_freeze_top = activity_group_control_top + 9 * activity_group_control_row_height
const activity_group_population_top = activity_group_freeze_top + activity_group_control_row_height
const activity_group_memory_breakdown_top = activity_group_control_top + 11 * activity_group_control_row_height
const activity_group_available_controllers_top = activity_group_memory_breakdown_top + activity_group_control_row_height
const activity_group_enabled_controllers_top = activity_group_available_controllers_top + activity_group_control_row_height
const activity_group_configured_cpus_top = activity_group_enabled_controllers_top + activity_group_control_row_height
const activity_group_configured_memory_nodes_top = activity_group_configured_cpus_top + activity_group_control_row_height
const activity_group_effective_cpus_top = activity_group_configured_memory_nodes_top + activity_group_control_row_height
const activity_group_effective_memory_nodes_top = activity_group_effective_cpus_top + activity_group_control_row_height
const activity_group_height = activity_group_effective_memory_nodes_top + 52
const activity_group_field_height = 38
// A supported surface is at most 8,192 pixels high, with at most ten
// memory-breakdown rows visible at this card spacing.
const activity_group_memory_slots = 10
const activity_group_read_limit = 4096
const activity_group_mount_limit = 32768
const activity_group_count_file = 'cgroup.vinix.processes'

struct ActivityGroupIdentity {
	device u64
	inode  u64
}

fn (identity ActivityGroupIdentity) compare(other ActivityGroupIdentity) int {
	if identity.device != other.device { return if identity.device < other.device { -1 } else { 1 } }
	return if identity.inode < other.inode { -1 } else if identity.inode > other.inode { 1 } else { 0 }
}

struct ActivityGroupCounts {
	direct  u64
	subtree u64
}

struct ActivityGroupMemorySample {
	identity  ActivityGroupIdentity
	breakdown activitygroupio.MemoryBreakdown
}

struct ActivityGroupRateSample {
	identity ActivityGroupIdentity
	cpu_ns ?u64
	cpu_sampled_ms i64
	disk_io ?activitygroupio.DiskIo
	disk_sampled_ms i64
}

struct ActivityGroupAccounting {
	identity     ActivityGroupIdentity
	counts       ActivityGroupCounts
	descendants  ?u64
	topology     activitygroupio.TopologyLimits
	local_freeze ?bool
	effective_freeze ?bool
	populated ?bool
	available_controllers ?string
	enabled_controllers ?string
	configured_cpus ?string
	configured_memory_nodes ?string
	effective_cpus ?string
	effective_memory_nodes ?string
	cpu_ns       ?u64
	cpu_sampled_ms i64
	cpu_user_ns  ?u64
	cpu_system_ns ?u64
	cpu_throttled_ns ?u64
	cpu_periods_elapsed ?u64
	cpu_limit    ?activitygroupio.CpuLimit
	memory_bytes ?u64
	memory_peak_bytes ?u64
	memory_breakdown activitygroupio.MemoryBreakdown
	memory       activitygroupio.MemoryControls
	memory_oom   activitygroupio.MemoryOomEvents
	oom_policy   ?activitygroupio.MemoryOomPolicy
	swap         activitygroupio.SwapSnapshot
	swap_limit_events ?u64
	disk         ?activitygroupio.DiskSnapshot
	disk_sampled_ms i64
	disk_limits  ?activitygroupio.DiskLimits
	pressure     ?activitygroupio.PressureSummary
	tasks        activitygroupio.TaskSnapshot
}

struct ActivityGroupRow {
mut:
	path            string
	count           int
	member          int
	live            ?ActivityGroupAccounting
	cpu_ns          ?u64 = u64(0)
	gpu_ns          ?u64 = u64(0)
	rss_bytes       ?u64 = u64(0)
	count_text      string
	descendants_text string = '—'
	descendant_limit_text string = '—'
	depth_limit_text string = '—'
	cpu_text        string
	cpu_utilization_text string = '—'
	cpu_user_text   string = '—'
	cpu_system_text string = '—'
	gpu_text        string
	memory_text     string
	memory_peak_text        string = '—'
	memory_anonymous_text   string = '—'
	memory_kernel_text      string = '—'
	memory_high_text        string = '—'
	memory_limit_text       string = '—'
	memory_high_events_text string = '—'
	memory_limit_events_text string = '—'
	memory_oom_events_text string = '—'
	memory_oom_targets_text string = '—'
	swap_text       string = '—'
	swap_limit_text string = '—'
	swap_limit_events_text string = '—'
	disk_read_text  string = '—'
	disk_write_text string = '—'
	disk_read_ops_text  string = '—'
	disk_write_ops_text string = '—'
	disk_read_rate_text string = '—'
	disk_write_rate_text string = '—'
	disk_read_ops_rate_text string = '—'
	disk_write_ops_rate_text string = '—'
	disk_read_device_text string = '—'
	disk_write_device_text string = '—'
	disk_limit_devices_text string = '—'
	cpu_throttles_text string = '—'
	cpu_throttle_time_text string = '—'
	cpu_periods_elapsed_text string = '—'
	cpu_quota_text     string = '—'
	cpu_period_text    string = '—'
	io_throttles_text  string = '—'
	tasks_text         string = '—'
	task_limit_text    string = '—'
	task_peak_text     string = '—'
	task_denials_text  string = '—'
}

struct ActivityGroups {
mut:
	rows    []ActivityGroupRow
	skipped int
	buffer  []u8
	memory_viewport ActivityGroupViewport
	memory_next int
	memory_samples [activity_group_memory_slots]ActivityGroupMemorySample
	rate_samples []ActivityGroupRateSample
}

@[params]
struct ActivityGroupViewport {
	scroll int
	height int = activity_group_height
}

fn activity_group_read(path string, data &u8, capacity int) int {
	fd := desktop_open_ro_nonblock(path)
	if fd < 0 { return 0 }
	defer { desktop_close(fd) }
	read := desktop_read(fd, data, u64(capacity))
	return if read > 0 && read < capacity { int(read) } else { 0 }
}

fn activity_group_accounting_id(status string, buffer &u8, capacity int) u64 {
	length := activity_group_read(status, buffer, capacity)
	data := unsafe { tos(buffer, length) }
	return activity_resource_field(data, 'VinixAccountingId') or { u64(0) }
}

fn activity_group_membership(proc_root string, row &ActivityRow, data &u8, capacity int) string {
	if row.accounting_id == 0 || row.pid <= 0 { return '' }
	status := '${proc_root}/${row.pid_text}/status'
	defer { unsafe { status.free() } }
	if activity_group_accounting_id(status, data, capacity) != row.accounting_id { return '' }
	membership := '${proc_root}/${row.pid_text}/cgroup'
	defer { unsafe { membership.free() } }
	length := activity_group_read(membership, data, capacity)
	path := activity_cgroup_path(unsafe { tos(data, length) })
	// A live PID match on both sides associates the group with the sampled
	// counters even if the original process exited while these files were read.
	if path != '' && activity_group_accounting_id(status, data, capacity) != row.accounting_id {
		unsafe { path.free() }
		return ''
	}
	return path
}

fn activity_group_slice(data string, start int, end int) string {
	return unsafe { tos(data.str + start, end - start) }
}

fn activity_group_absolute(path string) bool {
	if path == '/' { return true }
	if path.len < 2 || path[0] != `/` || path[path.len - 1] == `/` { return false }
	mut start := 1
	for i := 1; i <= path.len; i++ {
		if i < path.len && path[i] != `/` {
			if path[i] < 0x20 || path[i] == 0x7f { return false }
			continue
		}
		component := activity_group_slice(path, start, i)
		if component == '' || component == '.' || component == '..' { return false }
		start = i + 1
	}
	return true
}

// A mountpoint is only a candidate. Mountinfo can show a different cgroup
// namespace root at the same apparent path.
fn activity_group_mountpoint(line string) string {
	marker := line.index(' - cgroup2 ') or { return '' }
	mut start := 0
	for _ in 0 .. 4 {
		for start < marker && line[start] != ` ` { start++ }
		start++
	}
	mut end := start
	for end < marker && line[end] != ` ` { end++ }
	if end == start || end >= marker { return '' }
	mount := disk_utility_mount_field(activity_group_slice(line, start, end)) or { return '' }
	if activity_group_absolute(mount) { return mount }
	unsafe { mount.free() }
	return ''
}

fn activity_group_mounts(data string) [16]string {
	mut mounts := [16]string{}
	mut start := 0
	mut index := 0
	for i in 0 .. data.len {
		if data[i] != `\n` { continue }
		mount := activity_group_mountpoint(activity_group_slice(data, start, i))
		if mount != '' {
			mounts[index] = mount
			index++
			if index == mounts.len { break }
		}
		start = i + 1
	}
	return mounts
}

fn activity_group_identity(data string, path string, accounting_id u64) ?ActivityGroupIdentity {
	line_end := data.index('\n')?
	id, device_start := activity_resource_number(data, 0)?
	device, inode_start := activity_resource_number(data, device_start)?
	inode, end := activity_resource_number(data, inode_start)?
	if id == 0 || id != accounting_id || device == 0 || inode == 0 || end != line_end
		|| data.len - line_end != path.len + 5
		|| activity_group_slice(data, line_end + 1, line_end + 4) != '0::'
		|| data[data.len - 1] != `\n`
		|| activity_group_slice(data, line_end + 4, data.len - 1) != path { return none }
	return ActivityGroupIdentity{device, inode}
}

fn activity_group_counts(data string) ?ActivityGroupCounts {
	if !data.starts_with('direct ') { return none }
	direct, next := activity_resource_number(data, 7)?
	if next + 10 >= data.len || activity_group_slice(data, next, next + 9) != '\nsubtree ' { return none }
	subtree, end := activity_resource_number(data, next + 9)?
	if subtree < direct || end != data.len - 1 || data[end] != `\n` { return none }
	return ActivityGroupCounts{direct, subtree}
}

fn activity_group_read_counts(fd int, identity ActivityGroupIdentity, buffer &u8) ?ActivityGroupCounts {
	mut stat := C.stat{}
	if C.fstat(fd, unsafe { &stat }) != 0 || u64(stat.st_dev) != identity.device || u64(stat.st_ino) != identity.inode
		|| stat.st_mode & 0o170000 != 0o100000 { return none }
	length := desktop_read(fd, buffer, 64)
	if length <= 0 || length >= 64 { return none }
	return activity_group_counts(unsafe { tos(buffer, int(length)) })
}

@[params]
struct ActivityGroupReadOptions {
	read_events bool
	read_available_controllers bool
	read_enabled_controllers bool
	read_configured_cpus bool
	read_configured_memory_nodes bool
	read_effective_cpus bool
	read_effective_memory_nodes bool
	read_memory_breakdown bool
	previous_memory ActivityGroupMemorySample
}

fn activity_group_read_accounting(path string, identity ActivityGroupIdentity, root_path bool,
	buffer &u8, options ActivityGroupReadOptions) ?ActivityGroupAccounting {
	directory := activitygroupio.open_directory(path)
	if directory < 0 { return none }
	defer { desktop_close(directory) }
	mut fd := activitygroupio.open_control(directory, &char(activity_group_count_file.str))
	siblings_verified := fd >= 0
	if !siblings_verified {
		// A mounted count file can still prove its own identity. It cannot
		// establish that other files in the directory belong to its group.
		fd = C.openat(directory, &char(activity_group_count_file.str), C.O_RDONLY | C.O_NONBLOCK | C.O_NOFOLLOW | C.O_CLOEXEC, 0)
	}
	if fd < 0 { return none }
	defer { desktop_close(fd) }
	counts := activity_group_read_counts(fd, identity, buffer)?
	events := if siblings_verified && options.read_events {
		activitygroupio.group_events(directory, identity.device, buffer)
	} else {
		activitygroupio.GroupEvents{}
	}
	pressure := if siblings_verified {
		activitygroupio.pressure_snapshot(directory, identity.device, buffer)
	} else {
		none
	} or { activitygroupio.PressureSnapshot{} }
	cpu := if siblings_verified {
		activitygroupio.cpu_times(directory, identity.device, root_path, buffer)
	} else {
		activitygroupio.CpuTimes{}
	}
	cpu_sampled_ms := if cpu.usage_ns != none { monotonic_millis() } else { i64(0) }
	// A global root would resample every process map on the machine.
	// A real group exposed as a namespace root still has its pressure snapshot.
	memory_breakdown := if !siblings_verified || (root_path && pressure.memory_bytes == none) {
		activitygroupio.MemoryBreakdown{}
	} else if options.read_memory_breakdown {
		activitygroupio.memory_breakdown(directory, identity.device, buffer)
	} else if options.previous_memory.identity == identity
		&& options.previous_memory.breakdown != activitygroupio.MemoryBreakdown{}
		&& activitygroupio.memory_breakdown_available(directory, identity.device) {
		options.previous_memory.breakdown
	} else {
		activitygroupio.MemoryBreakdown{}
	}
	disk := if siblings_verified {
		activitygroupio.disk_snapshot(directory, identity.device, root_path, buffer, activity_group_read_limit)
	} else {
		none
	}
	disk_sampled_ms := if disk != none { monotonic_millis() } else { i64(0) }
	return ActivityGroupAccounting{
		identity: identity
		counts: counts
		descendants: if siblings_verified { activitygroupio.descendant_groups(directory, identity.device, buffer) } else { none }
		topology: if siblings_verified { activitygroupio.topology_limits(directory, identity.device, buffer) } else { activitygroupio.TopologyLimits{} }
		local_freeze: if siblings_verified { activitygroupio.local_freeze(directory, identity.device, buffer) } else { none }
		effective_freeze: events.frozen
		populated: events.populated
		available_controllers: if siblings_verified && options.read_available_controllers {
			activitygroupio.available_controllers(directory, identity.device, buffer)
		} else {
			none
		}
		enabled_controllers: if siblings_verified && options.read_enabled_controllers {
			activitygroupio.enabled_controllers(directory, identity.device, buffer)
		} else {
			none
		}
		configured_cpus: if siblings_verified && options.read_configured_cpus {
			activitygroupio.configured_cpus(directory, identity.device, buffer, activity_group_read_limit)
		} else {
			none
		}
		configured_memory_nodes: if siblings_verified && options.read_configured_memory_nodes {
			activitygroupio.configured_memory_nodes(directory, identity.device, buffer, activity_group_read_limit)
		} else {
			none
		}
		effective_cpus: if siblings_verified && options.read_effective_cpus {
			activitygroupio.effective_cpus(directory, identity.device, buffer, activity_group_read_limit)
		} else {
			none
		}
		effective_memory_nodes: if siblings_verified && options.read_effective_memory_nodes {
			activitygroupio.effective_memory_nodes(directory, identity.device, buffer, activity_group_read_limit)
		} else {
			none
		}
		cpu_ns: cpu.usage_ns
		cpu_sampled_ms: cpu_sampled_ms
		cpu_user_ns: cpu.user_ns
		cpu_system_ns: cpu.system_ns
		cpu_throttled_ns: cpu.throttled_ns
		cpu_periods_elapsed: cpu.periods_elapsed
		cpu_limit: if siblings_verified { activitygroupio.cpu_limit(directory, identity.device, buffer) } else { none }
		memory_bytes: pressure.memory_bytes
		memory_peak_bytes: pressure.memory_peak_bytes
		memory_breakdown: memory_breakdown
		memory: pressure.memory
		memory_oom: if siblings_verified { activitygroupio.memory_oom_events(directory, identity.device, buffer) } else { activitygroupio.MemoryOomEvents{} }
		oom_policy: if siblings_verified { activitygroupio.memory_oom_policy(directory, identity.device, buffer) } else { none }
		swap: if siblings_verified { activitygroupio.swap_snapshot(directory, identity.device, root_path, buffer) } else { activitygroupio.SwapSnapshot{} }
		swap_limit_events: pressure.swap_limit_events
		disk: disk
		disk_sampled_ms: disk_sampled_ms
		disk_limits: if siblings_verified { activitygroupio.disk_limits(directory, identity.device, buffer, activity_group_read_limit) } else { none }
		pressure: pressure.summary
		tasks: if siblings_verified { activitygroupio.task_snapshot(directory, identity.device, root_path, buffer) } else { activitygroupio.TaskSnapshot{} }
	}
}

fn activity_group_live_accounting(proc_root string, process &ActivityRow, group string,
	mounts [16]string, buffer &u8, capacity int, options ActivityGroupReadOptions) ?ActivityGroupAccounting {
	if mounts[0] == '' || !activity_group_absolute(group) { return none }
	source := '${proc_root}/${process.pid_text}/cgroup_identity'
	defer { unsafe { source.free() } }
	length := activity_group_read(source, buffer, capacity)
	identity := activity_group_identity(unsafe { tos(buffer, length) }, group, process.accounting_id)?
	for mount in mounts {
		if mount == '' { break }
		path := if group == '/' { mount.clone() } else if mount == '/' { group.clone() } else { mount + group }
		result := activity_group_read_accounting(path, identity, group == '/', buffer, options)
		unsafe { path.free() }
		if live := result { return live }
	}
	return none
}

fn activity_group_sum(previous ?u64, value u64) ?u64 {
	total := previous?
	if total > max_u64 - value { return none }
	return total + value
}

// Takes ownership of the validated path. A complete path distinguishes groups
// that have the same name under different parents.
fn (mut groups ActivityGroups) add(path string, process &ActivityRow, member int) {
	mut index := 0
	for index < groups.rows.len && groups.rows[index].path != path { index++ }
	if index == groups.rows.len {
		groups.rows << ActivityGroupRow{ path: path, member: member }
	} else {
		unsafe { path.free() }
	}
	mut row := &groups.rows[index]
	row.count++
	row.cpu_ns = activity_group_sum(row.cpu_ns, process.cpu_time_ns)
	row.rss_bytes = activity_group_sum(row.rss_bytes, process.memory_bytes)
	row.gpu_ns = if process.gpu_time_ns == activity_gpu_unavailable {
		none
	} else {
		activity_group_sum(row.gpu_ns, process.gpu_time_ns)
	}
}

fn activity_group_time(value ?u64) string {
	time := activity_cpu_time_text(value or { return '—' })
	defer { unsafe { time.free() } }
	return '${time} s'
}

fn activity_group_precise_time(value ?u64) string {
	ns := value or { return '—' }
	if ns == 0 || ns >= 10_000_000 { return activity_group_time(value) }
	return activity_group_microseconds(ns / 1000)
}

fn activity_group_microseconds(value u64) string {
	microseconds := value.str()
	defer { unsafe { microseconds.free() } }
	return '${microseconds} µs'
}

fn activity_group_field_visible(top int, scroll int, viewport int) bool {
	return viewport > 0 && top < scroll + viewport && top + activity_group_field_height > scroll
}

fn (mut groups ActivityGroups) sample(monitor &ActivityMonitor, proc_root string,
	viewport ActivityGroupViewport) {
	groups.clear_rows()
	if monitor.error != '' {
		groups.reset_memory_samples(ActivityGroupViewport{})
		groups.rate_samples.clear()
		return
	}
	if groups.buffer.len == 0 && monitor.rows.len > 0 {
		groups.buffer = []u8{len: activity_group_mount_limit}
	}
	// The total includes processes beyond the snapshot capacity. Count those
	// alongside records for which membership cannot be verified.
	groups.skipped = if int(monitor.process_total) > monitor.rows.len {
		int(monitor.process_total) - monitor.rows.len
	} else {
		0
	}
	for index in 0 .. monitor.rows.len {
		process := &monitor.rows[index]
		path := activity_group_membership(proc_root, process, groups.buffer.data, activity_group_read_limit)
		if path == '' {
			groups.skipped++
			continue
		}
		groups.add(path, process, index)
	}
	groups.rows.sort(a.path < b.path)
	mut mounts := [16]string{}
	if groups.rows.len > 0 {
		info := proc_root + '/self/mountinfo'
		length := activity_group_read(info, groups.buffer.data, groups.buffer.len)
		unsafe { info.free() }
		mounts = activity_group_mounts(unsafe { tos(groups.buffer.data, length) })
	}
	defer {
		for mount in mounts {
			unsafe { mount.free() }
		}
	}
	// cgroup.events walks the process table, and memory.stat samples member
	// page maps. Read each only while its fields intersect the viewport.
	overflow := groups.content_height() - viewport.height
	maximum_scroll := if overflow > 0 { overflow } else { 0 }
	scroll := if viewport.scroll < maximum_scroll { viewport.scroll } else { maximum_scroll }
	sampled_viewport := ActivityGroupViewport{scroll: scroll, height: viewport.height}
	if sampled_viewport != groups.memory_viewport { groups.reset_memory_samples(sampled_viewport) }
	mut memory_slot := 0
	for index, mut row in groups.rows {
		top := activity_group_top + index * activity_group_height
		memory_visible := memory_slot < groups.memory_samples.len
			&& activity_group_field_visible(top + activity_group_memory_breakdown_top, scroll, viewport.height)
		row.live = activity_group_live_accounting(proc_root, &monitor.rows[row.member], row.path, mounts,
			groups.buffer.data, activity_group_read_limit,
			read_events: activity_group_field_visible(top + activity_group_freeze_top, scroll, viewport.height)
				|| activity_group_field_visible(top + activity_group_population_top, scroll, viewport.height)
			read_available_controllers: activity_group_field_visible(top + activity_group_available_controllers_top, scroll, viewport.height)
			read_enabled_controllers: activity_group_field_visible(top + activity_group_enabled_controllers_top, scroll, viewport.height)
			read_configured_cpus: activity_group_field_visible(top + activity_group_configured_cpus_top, scroll, viewport.height)
			read_configured_memory_nodes: activity_group_field_visible(top + activity_group_configured_memory_nodes_top, scroll, viewport.height)
			read_effective_cpus: activity_group_field_visible(top + activity_group_effective_cpus_top, scroll, viewport.height)
			read_effective_memory_nodes: activity_group_field_visible(top + activity_group_effective_memory_nodes_top, scroll, viewport.height)
			read_memory_breakdown: memory_visible && memory_slot == groups.memory_next
			previous_memory: if memory_visible { groups.memory_samples[memory_slot] } else { ActivityGroupMemorySample{} })
		if memory_visible {
			groups.memory_samples[memory_slot] = if live := row.live {
				ActivityGroupMemorySample{live.identity, live.memory_breakdown}
			} else {
				ActivityGroupMemorySample{}
			}
			memory_slot++
		}
		mut cpu_time := row.cpu_ns
		mut memory_bytes := row.rss_bytes
		if live := row.live {
			direct := live.counts.direct.str()
			subtree := live.counts.subtree.str()
			row.count_text = '${direct} / ${subtree}'
			if descendants := live.descendants { row.descendants_text = descendants.str() }
			descendant_limit := live.topology.max_descendants or { u64(max_u64) }
			if descendant_limit != max_u64 { row.descendant_limit_text = descendant_limit.str() }
			depth_limit := live.topology.max_depth or { u64(max_u64) }
			if depth_limit != max_u64 { row.depth_limit_text = depth_limit.str() }
			if cpu_ns := live.cpu_ns { cpu_time = cpu_ns }
			row.cpu_user_text = activity_group_precise_time(live.cpu_user_ns)
			row.cpu_system_text = activity_group_precise_time(live.cpu_system_ns)
			row.cpu_throttle_time_text = activity_group_precise_time(live.cpu_throttled_ns)
			if periods := live.cpu_periods_elapsed { row.cpu_periods_elapsed_text = periods.str() }
			if limit := live.cpu_limit {
				if quota := limit.quota_us { row.cpu_quota_text = activity_group_microseconds(quota) }
				row.cpu_period_text = activity_group_microseconds(limit.period_us)
			}
			if charged := live.memory_bytes { memory_bytes = charged }
			if peak := live.memory_peak_bytes { row.memory_peak_text = human_size(peak) }
			if anonymous := live.memory_breakdown.anonymous_bytes { row.memory_anonymous_text = human_size(anonymous) }
			if kernel := live.memory_breakdown.kernel_bytes { row.memory_kernel_text = human_size(kernel) }
			high := live.memory.high_bytes or { u64(max_u64) }
			limit := live.memory.max_bytes or { u64(max_u64) }
			if high != max_u64 { row.memory_high_text = human_size(high) }
			if limit != max_u64 { row.memory_limit_text = human_size(limit) }
			if events := live.memory.high_events { row.memory_high_events_text = events.str() }
			if events := live.memory.max_events { row.memory_limit_events_text = events.str() }
			if events := live.memory_oom.events { row.memory_oom_events_text = events.str() }
			if targets := live.memory_oom.kill_targets { row.memory_oom_targets_text = targets.str() }
			if bytes := live.swap.bytes { row.swap_text = human_size(bytes) }
			swap_limit := live.swap.max_bytes or { u64(max_u64) }
			if swap_limit != max_u64 { row.swap_limit_text = human_size(swap_limit) }
			if events := live.swap_limit_events { row.swap_limit_events_text = events.str() }
			if disk := live.disk {
				io := disk.totals
				row.disk_read_text = human_size(io.read_bytes)
				row.disk_write_text = human_size(io.write_bytes)
				row.disk_read_ops_text = io.read_ops.str()
				row.disk_write_ops_text = io.write_ops.str()
				row.disk_read_device_text = activity_group_disk_device_text(disk.top_read)
				row.disk_write_device_text = activity_group_disk_device_text(disk.top_write)
			}
			if limits := live.disk_limits { row.disk_limit_devices_text = limits.devices.str() }
			if pressure := live.pressure {
				row.cpu_throttles_text = pressure.cpu_throttles.str()
				row.io_throttles_text = pressure.io_throttles.str()
			}
			if tasks := live.tasks.current { row.tasks_text = tasks.str() }
			task_limit := live.tasks.limit or { activitygroupio.unlimited_tasks }
			if task_limit != activitygroupio.unlimited_tasks { row.task_limit_text = task_limit.str() }
			if peak := live.tasks.peak { row.task_peak_text = peak.str() }
			if denials := live.tasks.denials { row.task_denials_text = denials.str() }
			unsafe {
				direct.free()
				subtree.free()
			}
		} else {
			row.count_text = row.count.str()
		}
		row.cpu_text = activity_group_time(cpu_time)
		row.gpu_text = activity_group_time(row.gpu_ns)
		row.memory_text = if bytes := memory_bytes { human_size(bytes) } else { '—' }
	}
	for index in memory_slot .. groups.memory_samples.len {
		groups.memory_samples[index] = ActivityGroupMemorySample{}
	}
	groups.memory_next = if groups.memory_next + 1 < memory_slot { groups.memory_next + 1 } else { 0 }
}

fn (groups &ActivityGroups) previous_rate_sample(identity ActivityGroupIdentity) ?ActivityGroupRateSample {
	mut first := 0
	mut end := groups.rate_samples.len
	for first < end {
		middle := first + (end - first) / 2
		sample := groups.rate_samples[middle]
		order := sample.identity.compare(identity)
		if order == 0 { return sample }
		if order < 0 {
			first = middle + 1
		} else {
			end = middle
		}
	}
	return none
}

fn (mut row ActivityGroupRow) show_cpu_utilization(live ActivityGroupAccounting, previous ActivityGroupRateSample) {
	current_ns := live.cpu_ns or { return }
	previous_ns := previous.cpu_ns or { return }
	if previous.cpu_sampled_ms <= 0 || live.cpu_sampled_ms <= previous.cpu_sampled_ms { return }
	elapsed_ms := u64(live.cpu_sampled_ms - previous.cpu_sampled_ms)
	percent := activitygroupio.cpu_utilization_percent(current_ns, previous_ns, elapsed_ms) or { return }
	row.cpu_utilization_text = percent_text(percent)
}

fn (mut row ActivityGroupRow) show_disk_rates(live ActivityGroupAccounting, previous ActivityGroupRateSample) {
	disk := live.disk or { return }
	previous_io := previous.disk_io or { return }
	if previous.disk_sampled_ms <= 0 || live.disk_sampled_ms <= previous.disk_sampled_ms { return }
	elapsed_ms := u64(live.disk_sampled_ms - previous.disk_sampled_ms)
	rates := activitygroupio.disk_rates(disk.totals, previous_io, elapsed_ms) or { return }
	row.disk_read_rate_text = activity_byte_rate_text(rates.read_bytes_per_second)
	row.disk_write_rate_text = activity_byte_rate_text(rates.write_bytes_per_second)
	row.disk_read_ops_rate_text = activity_count_rate_text(rates.read_ops_per_second)
	row.disk_write_ops_rate_text = activity_count_rate_text(rates.write_ops_per_second)
}

fn activity_group_disk_device_text(selected ?activitygroupio.DiskDevice) string {
	device := selected or { return human_size(0) }
	major := device.major().str()
	minor := device.minor().str()
	bytes := human_size(device.bytes)
	text := '${major}:${minor} (${bytes})'
	unsafe {
		major.free()
		minor.free()
		bytes.free()
	}
	return text
}

// Only the polling path consumes a baseline. Reuse the existing verified
// snapshots, then retain exactly the groups measured on this refresh.
fn (mut groups ActivityGroups) sample_rates() {
	for mut row in groups.rows {
		live := row.live or { continue }
		previous := groups.previous_rate_sample(live.identity) or { continue }
		row.show_cpu_utilization(live, previous)
		row.show_disk_rates(live, previous)
	}
	groups.rate_samples.clear()
	unsafe { groups.rate_samples.flags |= .noslices }
	for row in groups.rows {
		live := row.live or { continue }
		if live.cpu_sampled_ms <= 0 && live.disk_sampled_ms <= 0 { continue }
		groups.rate_samples << ActivityGroupRateSample{
			identity: live.identity
			cpu_ns: live.cpu_ns
			cpu_sampled_ms: live.cpu_sampled_ms
			disk_io: if disk := live.disk { ?activitygroupio.DiskIo(disk.totals) } else { none }
			disk_sampled_ms: live.disk_sampled_ms
		}
	}
	groups.rate_samples.sort_with_compare(fn (a &ActivityGroupRateSample, b &ActivityGroupRateSample) int {
		return a.identity.compare(b.identity)
	})
}

fn (mut groups ActivityGroups) clear() {
	groups.clear_rows()
	groups.reset_memory_samples(ActivityGroupViewport{})
	groups.rate_samples.clear()
}

fn (mut groups ActivityGroups) reset_memory_samples(viewport ActivityGroupViewport) {
	groups.memory_viewport = viewport
	groups.memory_next = 0
	groups.memory_samples = [activity_group_memory_slots]ActivityGroupMemorySample{}
}

fn (mut groups ActivityGroups) clear_rows() {
	for row in groups.rows {
		if live := row.live {
			if available := live.available_controllers { unsafe { available.free() } }
			if enabled := live.enabled_controllers { unsafe { enabled.free() } }
			if cpus := live.configured_cpus { unsafe { cpus.free() } }
			if nodes := live.configured_memory_nodes { unsafe { nodes.free() } }
			if cpus := live.effective_cpus { unsafe { cpus.free() } }
			if nodes := live.effective_memory_nodes { unsafe { nodes.free() } }
		}
		unsafe {
			row.path.free()
			row.count_text.free()
			row.descendants_text.free()
			row.descendant_limit_text.free()
			row.depth_limit_text.free()
			row.cpu_text.free()
			row.cpu_utilization_text.free()
			row.cpu_user_text.free()
			row.cpu_system_text.free()
			row.gpu_text.free()
			row.memory_text.free()
			row.memory_peak_text.free()
			row.memory_anonymous_text.free()
			row.memory_kernel_text.free()
			row.memory_high_text.free()
			row.memory_limit_text.free()
			row.memory_high_events_text.free()
			row.memory_limit_events_text.free()
			row.memory_oom_events_text.free()
			row.memory_oom_targets_text.free()
			row.swap_text.free()
			row.swap_limit_text.free()
			row.swap_limit_events_text.free()
			row.disk_read_text.free()
			row.disk_write_text.free()
			row.disk_read_ops_text.free()
			row.disk_write_ops_text.free()
			row.disk_read_rate_text.free()
			row.disk_write_rate_text.free()
			row.disk_read_ops_rate_text.free()
			row.disk_write_ops_rate_text.free()
			row.disk_read_device_text.free()
			row.disk_write_device_text.free()
			row.disk_limit_devices_text.free()
			row.cpu_throttles_text.free()
			row.cpu_throttle_time_text.free()
			row.cpu_periods_elapsed_text.free()
			row.cpu_quota_text.free()
			row.cpu_period_text.free()
			row.io_throttles_text.free()
			row.tasks_text.free()
			row.task_limit_text.free()
			row.task_peak_text.free()
			row.task_denials_text.free()
		}
	}
	groups.skipped = 0
	groups.rows.clear()
	unsafe { groups.rows.flags |= .noslices }
}

fn (mut groups ActivityGroups) free() {
	groups.clear()
	unsafe {
		groups.rows.free()
		groups.buffer.free()
		groups.rate_samples.free()
	}
}

fn (groups &ActivityGroups) content_height() int {
	if groups.rows.len == 0 { return activity_group_top + activity_group_empty_height }
	return activity_group_top + activity_group_height * groups.rows.len
}

fn (row &ActivityGroupRow) pressure_text() string {
	live := row.live or { return '—' }
	pressure := live.pressure or { return '—' }
	return match pressure.memory {
		.normal { tr('activity.resources.pressure.normal') }
		.warning { tr('activity.resources.pressure.high') }
		.critical { tr('activity.resources.pressure.critical') }
	}
}

fn (row &ActivityGroupRow) task_limit_label() string {
	live := row.live or { return row.task_limit_text }
	limit := live.tasks.limit or { return row.task_limit_text }
	return if limit == activitygroupio.unlimited_tasks { tr('activity.groups.unlimited') } else { row.task_limit_text }
}

fn (row &ActivityGroupRow) cpu_quota_label() string {
	live := row.live or { return row.cpu_quota_text }
	limit := live.cpu_limit or { return row.cpu_quota_text }
	return if limit.quota_us == none { tr('activity.groups.unlimited') } else { row.cpu_quota_text }
}

fn activity_group_u64_limit_label(value ?u64, formatted string) string {
	limit := value or { return formatted }
	return if limit == max_u64 { tr('activity.groups.unlimited') } else { formatted }
}

fn (row &ActivityGroupRow) local_freeze_label() string {
	live := row.live or { return '—' }
	local_freeze := live.local_freeze or { return '—' }
	return if local_freeze { tr('activity.groups.freeze_on') } else { tr('activity.groups.freeze_off') }
}

fn (row &ActivityGroupRow) effective_freeze_label() string {
	live := row.live or { return '—' }
	frozen := live.effective_freeze or { return '—' }
	return if frozen { tr('activity.groups.freeze_on') } else { tr('activity.groups.freeze_off') }
}

fn (row &ActivityGroupRow) population_label() string {
	live := row.live or { return '—' }
	populated := live.populated or { return '—' }
	return if populated { tr('activity.groups.populated') } else { tr('activity.groups.empty') }
}

fn activity_group_list_label(value ?string, empty_key string) string {
	list := value or { return '—' }
	return if list == '' { tr(empty_key) } else { list }
}

fn (row &ActivityGroupRow) disk_limit_types_label() string {
	live := row.live or { return '—' }
	limits := live.disk_limits or { return '—' }
	key := if limits.byte_rate && limits.operation_rate {
		'activity.groups.disk_limit_both_rates'
	} else if limits.byte_rate {
		'activity.groups.disk_limit_byte_rate'
	} else if limits.operation_rate {
		'activity.groups.disk_limit_operation_rate'
	} else {
		'activity.groups.disk_limit_none'
	}
	return tr(key)
}

fn (row &ActivityGroupRow) memory_oom_policy_label() string {
	live := row.live or { return '—' }
	policy := live.oom_policy or { return '—' }
	return match policy {
		.largest_process { tr('activity.groups.memory_oom_largest_process') }
		.whole_group { tr('activity.groups.memory_oom_whole_group') }
	}
}

fn (groups &ActivityGroups) build(width int, height int, scroll int, viewport int) ui.Element {
	pad := 12
	inner := if width > 2 * pad { width - 2 * pad } else { 1 }
	first := if scroll > activity_group_top {
		(scroll - activity_group_top) / activity_group_height
	} else {
		0
	}
	last := (scroll + viewport - activity_group_top) / activity_group_height + 1
	end := if last < groups.rows.len { last } else { groups.rows.len }
	mut children := frame_elements(2 + if end > first { (end - first) * 110 } else { 0 })
	if scroll < activity_group_top {
		if groups.skipped > 0 {
			count := groups.skipped.str()
			children << activity_resource_label(tr_fill('activity.groups.skipped', count), pad, 8, inner)
			unsafe { count.free() }
		} else {
			children << ui.label('', tr('activity.groups.scope'), ui.rect(f64(pad), 8, f64(inner), 22),
				ui.TextStyle{ color: body_muted, size: 12 })
		}
	}
	if groups.rows.len == 0 {
		children << ui.label('', tr('activity.resources.unavailable'), ui.rect(f64(pad), f64(activity_group_top),
			f64(inner), f64(activity_group_empty_height)), ui.TextStyle{ color: body_muted, size: 12 })
	}
	for index := first; index < end; index++ {
		row := &groups.rows[index]
		y := activity_group_top + index * activity_group_height
		children << ui.Element{
			...ui.label('', row.path, ui.rect(f64(pad), f64(y), f64(inner), 20), ui.TextStyle{
				color: body_heading
				size:  12
				bold:  true
			})
			tooltip: row.path
		}
		values := [row.count_text, row.cpu_text, row.gpu_text, row.memory_text]!
		mut cpu_title := 'activity.groups.sampled_cpu'
		mut memory_title := 'activity.groups.rss'
		if live := row.live {
			if live.cpu_ns != none { cpu_title = 'activity.groups.live_cpu' }
			if live.memory_bytes != none { memory_title = 'activity.groups.live_memory' }
		}
		labels := [if row.live != none { 'activity.groups.live_count' } else { 'activity.groups.sampled_count' },
			cpu_title, 'activity.column.gpu_time', memory_title]!
		for metric, title in labels {
			x := pad + metric * inner / labels.len
			span := inner / labels.len
			children << ui.label('', tr(title), ui.rect(f64(x), f64(y + 20), f64(span), 18),
				ui.TextStyle{ color: body_muted, size: 11 })
			children << ui.label('', values[metric], ui.rect(f64(x), f64(y + 38), f64(span), 20),
				ui.TextStyle{ color: body_text, size: 12 })
		}
		detail_values := [row.cpu_user_text, row.cpu_system_text,
			row.disk_read_text, row.disk_write_text, row.disk_read_ops_text,
			row.disk_write_ops_text, row.disk_read_rate_text, row.disk_write_rate_text,
			row.disk_read_ops_rate_text, row.disk_write_ops_rate_text,
			row.disk_limit_devices_text, row.memory_peak_text, row.disk_read_device_text,
			row.disk_write_device_text]!
		for metric, title in ['activity.groups.cpu_user_time', 'activity.groups.cpu_system_time',
			'activity.inspector.io.disk_read', 'activity.inspector.io.disk_write',
			'activity.groups.disk_read_ops', 'activity.groups.disk_write_ops',
			'activity.groups.disk_read_rate', 'activity.groups.disk_write_rate',
			'activity.groups.disk_read_ops_rate', 'activity.groups.disk_write_ops_rate',
			'activity.groups.disk_limit_devices', 'activity.groups.memory_peak',
			'activity.groups.disk_read_device', 'activity.groups.disk_write_device']! {
			span := inner / 2
			x := pad + (metric % 2) * span
			top := y + activity_group_detail_top + (metric / 2) * activity_group_control_row_height
			children << ui.label('', tr(title), ui.rect(f64(x), f64(top), f64(span), 18),
				ui.TextStyle{ color: body_muted, size: 11 })
			children << ui.label('', detail_values[metric], ui.rect(f64(x), f64(top + 18), f64(span), 20),
				ui.TextStyle{ color: body_text, size: 12 })
		}
		status_values := [row.pressure_text(), row.io_throttles_text, row.cpu_periods_elapsed_text,
			row.cpu_throttles_text, row.cpu_throttle_time_text, row.descendants_text, row.cpu_utilization_text]!
		for metric, title in ['activity.groups.memory_pressure', 'activity.groups.io_throttles',
			'activity.groups.cpu_periods_elapsed', 'activity.groups.cpu_throttles',
			'activity.groups.cpu_throttle_time', 'activity.groups.descendants', 'activity.groups.cpu_utilization']! {
			span := inner / 2
			x := pad + (metric % 2) * span
			top := y + activity_group_status_top + (metric / 2) * activity_group_control_row_height
			children << ui.label('', tr(title), ui.rect(f64(x), f64(top), f64(span), 18),
				ui.TextStyle{ color: body_muted, size: 11 })
			children << ui.label('', status_values[metric], ui.rect(f64(x), f64(top + 18), f64(span), 20),
				ui.TextStyle{ color: body_text, size: 12 })
		}
		memory := if live := row.live { live.memory } else { activitygroupio.MemoryControls{} }
		swap_limit := if live := row.live { live.swap.max_bytes } else { none }
		topology := if live := row.live { live.topology } else { activitygroupio.TopologyLimits{} }
		control_values := [
			row.cpu_quota_label(), row.cpu_period_text,
			activity_group_u64_limit_label(memory.high_bytes, row.memory_high_text),
			activity_group_u64_limit_label(memory.max_bytes, row.memory_limit_text),
			row.memory_high_events_text, row.memory_limit_events_text,
			row.memory_oom_events_text, row.memory_oom_targets_text,
			row.memory_oom_policy_label(), row.swap_text,
			activity_group_u64_limit_label(swap_limit, row.swap_limit_text), row.swap_limit_events_text,
			row.tasks_text, row.task_limit_label(), row.task_peak_text, row.task_denials_text,
			activity_group_u64_limit_label(topology.max_descendants, row.descendant_limit_text),
			activity_group_u64_limit_label(topology.max_depth, row.depth_limit_text),
			row.local_freeze_label(), row.effective_freeze_label(), row.disk_limit_types_label(),
			row.population_label()]!
		for metric, title in ['activity.groups.cpu_quota', 'activity.groups.cpu_period',
			'activity.groups.memory_high', 'activity.groups.memory_limit',
			'activity.groups.memory_high_events', 'activity.groups.memory_limit_events',
			'activity.groups.memory_oom_events', 'activity.groups.memory_oom_targets',
			'activity.groups.memory_oom_policy', 'activity.groups.swap',
			'activity.groups.swap_limit', 'activity.groups.swap_limit_events',
			'activity.groups.tasks', 'activity.groups.task_limit',
			'activity.groups.task_peak', 'activity.groups.task_denials',
			'activity.groups.descendant_limit', 'activity.groups.depth_limit', 'activity.groups.local_freeze',
			'activity.groups.effective_freeze', 'activity.groups.disk_limit_types', 'activity.groups.population']! {
			span := inner / 2
			x := pad + (metric % 2) * span
			top := y + activity_group_control_top + (metric / 2) * activity_group_control_row_height
			children << ui.label('', tr(title), ui.rect(f64(x), f64(top), f64(span), 18),
				ui.TextStyle{ color: body_muted, size: 11 })
			children << ui.label('', control_values[metric], ui.rect(f64(x), f64(top + 18), f64(span), 20),
				ui.TextStyle{ color: body_text, size: 12 })
		}
		memory_breakdown_values := if groups.memory_viewport.scroll == scroll
			&& groups.memory_viewport.height == viewport {
			[row.memory_anonymous_text, row.memory_kernel_text]!
		} else {
			['—', '—']!
		}
		for metric, title in ['activity.groups.memory_anonymous', 'activity.groups.memory_kernel']! {
			span := inner / 2
			x := pad + metric * span
			top := y + activity_group_memory_breakdown_top
			children << ui.label('', tr(title), ui.rect(f64(x), f64(top), f64(span), 18),
				ui.TextStyle{ color: body_muted, size: 11 })
			children << ui.label('', memory_breakdown_values[metric], ui.rect(f64(x), f64(top + 18), f64(span), 20),
				ui.TextStyle{ color: body_text, size: 12 })
		}
		available := if live := row.live { live.available_controllers } else { none }
		enabled := if live := row.live { live.enabled_controllers } else { none }
		configured_cpus := if live := row.live { live.configured_cpus } else { none }
		configured_nodes := if live := row.live { live.configured_memory_nodes } else { none }
		cpus := if live := row.live { live.effective_cpus } else { none }
		nodes := if live := row.live { live.effective_memory_nodes } else { none }
		list_values := [activity_group_list_label(available, 'activity.groups.empty'),
			activity_group_list_label(enabled, 'activity.groups.empty'),
			activity_group_list_label(configured_cpus, 'activity.groups.inherited'),
			activity_group_list_label(configured_nodes, 'activity.groups.inherited'),
			activity_group_list_label(cpus, 'activity.groups.empty'),
			activity_group_list_label(nodes, 'activity.groups.empty')]!
		for field, title in ['activity.groups.available_controllers', 'activity.groups.enabled_controllers',
			'activity.groups.configured_cpus', 'activity.groups.configured_memory_nodes',
			'activity.groups.effective_cpus', 'activity.groups.effective_memory_nodes']! {
			top := y + activity_group_available_controllers_top + field * activity_group_control_row_height
			text := list_values[field]
			children << ui.label('', tr(title), ui.rect(f64(pad), f64(top), f64(inner), 18),
				ui.TextStyle{ color: body_muted, size: 11 })
			children << ui.Element{
				...ui.label('', text, ui.rect(f64(pad), f64(top + 18), f64(inner), 20),
					ui.TextStyle{ color: body_text, size: 12 })
				tooltip: text
			}
		}
		children << ui.view('', ui.rect(f64(pad), f64(y + activity_group_height - 7), f64(inner), 1), ui.BoxStyle{ bg: body_rule }, [])
	}
	return ui.view('activity.groups', ui.rect(0, 0, f64(width), f64(height)), ui.BoxStyle{ bg: app_surface }, children)
}
