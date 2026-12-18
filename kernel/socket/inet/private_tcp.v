// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov

module inet

import errno
import file
import kbudget
import lib
import memory
import proc
import resource
import socket.public as sock_pub
import stat

const private_tcp_capacity = u64(16 * 1024)
const private_tcp_backlog = 32

// All links are protected by net_lock. An endpoint is owned either by
// its InetSocket descriptor or by a listener's accept queue. The peer
// link is borrowed and removed from both ends before either end is freed.
struct PrivateTcp {
mut:
	network       &proc.Namespace
	socket        &InetSocket
	bound         LoopbackAddress
	local         LoopbackAddress
	remote        LoopbackAddress
	next_bound    &PrivateTcp = unsafe { nil }
	inventory_prev &PrivateTcp = unsafe { nil }
	inventory_next &PrivateTcp = unsafe { nil }
	peer          &PrivateTcp = unsafe { nil }
	first_pending &PrivateTcp = unsafe { nil }
	last_pending  &PrivateTcp = unsafe { nil }
	next_pending  &PrivateTcp = unsafe { nil }
	backlog       int
	pending       int
	buffer        voidptr = unsafe { nil }
	start         u64
	queued        u64
	error_code    int
	reset_received bool
	dual_stack    bool
	no_read       bool
	no_write      bool
}

// Consumes the caller's namespace reference, including on reservation failure.
fn new_private_tcp(mut network proc.Namespace, family int) ?&InetSocket {
	charge := proc.reserve_kernel(.socket, memory.packed_allocation_charge(private_tcp_capacity)
		+ 8192) or {
		proc.put_namespace(mut network)
		return none
	}
	mut socket := &InetSocket{
		kernel_charge: charge
		family:        family
		socktype:      sock_pub.sock_stream
		protocol:      ipproto_tcp
		status:        file.pollout | file.pollhup
	} @[freed]
	socket.private_tcp = &PrivateTcp{
		network: unsafe { &network }
		socket:  socket
	} @[freed]
	sockets_lock.acquire()
	socket.stat.ino = socket_inode_counter
	socket_inode_counter++
	sockets_lock.release()
	socket.stat.mode = stat.ifsock | 0o777
	owner := proc.current_thread().process
	socket.stat.uid = owner.euid
	socket.stat.gid = owner.egid
	socket.box = &resource.Resource(socket) @[freed]
	return socket
}

// The list borrows only live, reportable endpoints. Socket accounting
// already bounds its storage. All changes are made under net_lock.
fn (mut tcp PrivateTcp) add_inventory() {
	tcp.inventory_next = unsafe { &PrivateTcp(tcp.network.net_tcp_inventory) }
	if tcp.inventory_next != unsafe { nil } {
		tcp.inventory_next.inventory_prev = unsafe { &tcp }
	}
	tcp.network.net_tcp_inventory = unsafe { voidptr(&tcp) }
}

fn (mut tcp PrivateTcp) remove_inventory() {
	if tcp.inventory_prev != unsafe { nil } {
		tcp.inventory_prev.inventory_next = tcp.inventory_next
	} else if tcp.network.net_tcp_inventory == voidptr(&tcp) {
		tcp.network.net_tcp_inventory = voidptr(tcp.inventory_next)
	} else {
		return
	}
	if tcp.inventory_next != unsafe { nil } {
		tcp.inventory_next.inventory_prev = tcp.inventory_prev
	}
}

fn (tcp &PrivateTcp) inventory_state() u8 {
	if tcp.socket.listening { return 0x0a }
	peer_write_closed := tcp.peer == unsafe { nil } || tcp.peer.no_write
	if tcp.reset_received || (tcp.no_write && peer_write_closed) { return 0x07 }
	if peer_write_closed { return 0x08 }
	if tcp.no_write { return 0x05 }
	return 0x01
}

fn append_private_tcp_inventory(mut text lib.Text, network &proc.Namespace, user &proc.Namespace, family int) {
	mut entry := unsafe { &PrivateTcp(network.net_tcp_inventory) }
	mut row := 0
	for entry != unsafe { nil } {
		if entry.socket.family == family {
			uid := proc.visible_id(user, entry.socket.stat.uid, false)
			add_tcp_row(mut text, row, entry.local, entry.remote, family, entry.inventory_state(),
				entry.queued, uid, entry.socket.stat.ino)
			row++
		}
		entry = entry.inventory_next
	}
}

@[unsafe]
fn (tcp &PrivateTcp) find_binding(name LoopbackAddress, listening bool) &PrivateTcp {
	mut candidate := unsafe { &PrivateTcp(tcp.network.net_tcp_bindings) }
	for candidate != unsafe { nil } {
		bound := candidate.bound
		if bound.matches(name) && (bound.covers(name.family, candidate.dual_stack)
			|| (!listening && name.covers(bound.family, tcp.dual_stack)))
			&& (!listening || candidate.socket.listening) {
			return candidate
		}
		candidate = candidate.next_bound
	}
	return unsafe { nil }
}

fn (mut tcp PrivateTcp) bind_name(request LoopbackAddress) int {
	if tcp.bound.port != 0 || tcp.remote.port != 0 { return -int(errno.einval) }
	if !request.can_bind(loopback_state(tcp.network)) {
		return -int(errno.eaddrnotavail)
	}
	mut name := request
	if name.port == 0 {
		for _ in 0 .. 65536 - int(udp_ephemeral_first) {
			mut next := tcp.network.net_tcp_next_port
			if next < udp_ephemeral_first { next = udp_ephemeral_first }
			tcp.network.net_tcp_next_port = next + 1
			candidate := LoopbackAddress{address: request.address, port: udp_net_port(next), family: request.family}
			if unsafe { tcp.find_binding(candidate, false) } == unsafe { nil } {
				name = candidate
				break
			}
		}
		if name.port == 0 { return -int(errno.eaddrinuse) }
	} else if unsafe { tcp.find_binding(name, false) } != unsafe { nil } {
		return -int(errno.eaddrinuse)
	}
	tcp.bound = name
	tcp.local = name
	if name.family == sock_pub.af_inet6 && name.address != 0 { tcp.dual_stack = false }
	tcp.next_bound = unsafe { &PrivateTcp(tcp.network.net_tcp_bindings) }
	tcp.network.net_tcp_bindings = unsafe { voidptr(&tcp) }
	return 0
}

fn (mut tcp PrivateTcp) bind_socket(endpoint &C.vinix_net_endpoint) ? {
	authorize_private_bind(tcp.network, endpoint.port)?
	net_lock.acquire()
	name := parse_loopback_address(endpoint, tcp.dual_stack) or {
		net_lock.release()
		errno.set(if ipv4_mapped(endpoint) { errno.einval } else { errno.eaddrnotavail })
		return none
	}
	result := tcp.bind_name(name)
	net_lock.release()
	if result != 0 {
		set_error(result)
		return none
	}
}

fn (mut tcp PrivateTcp) listen(backlog int) int {
	if tcp.remote.port != 0 { return -int(errno.einval) }
	if tcp.bound.port == 0 {
		result := tcp.bind_name(LoopbackAddress{family: u16(tcp.socket.family)})
		if result != 0 { return result }
	}
	tcp.backlog = if backlog < 0 || backlog >= private_tcp_backlog {
		private_tcp_backlog
	} else {
		backlog + 1
	}
	if !tcp.socket.listening {
		tcp.socket.listening = true
		tcp.add_inventory()
	}
	return 0
}

fn (mut tcp PrivateTcp) connect(endpoint &C.vinix_net_endpoint) int {
	if tcp.remote.port != 0 { return -int(errno.eisconn) }
	if tcp.socket.listening { return -int(errno.eopnotsupp) }
	name := parse_loopback_address(endpoint, tcp.dual_stack) or { return -int(errno.enetunreach) }
	loopback := loopback_address(name.family)
	address := if name.address == 0 { loopback } else { name.address }
	destination := LoopbackAddress{address: address, port: name.port, family: name.family}
	state := loopback_state(tcp.network)
	if state & iff_up == 0 || !destination.can_bind(state)
		|| (tcp.bound.port != 0 && !tcp.bound.covers(name.family, tcp.dual_stack)) {
		return -int(errno.enetunreach)
	}
	mut listener := unsafe { tcp.find_binding(destination, true) }
	if listener == unsafe { nil } || listener.pending >= listener.backlog {
		return -int(errno.econnrefused)
	}
	if tcp.bound.port == 0 {
		result := tcp.bind_name(LoopbackAddress{family: u16(tcp.socket.family)})
		if result != 0 { return result }
	}
	// Reserve from the connecting account. A listener cannot be charged for
	// an unbounded number of pending connections created by other accounts.
	mut network := tcp.network
	proc.get_namespace(mut network)
	child_socket := new_private_tcp(mut network, listener.socket.family) or { return -int(errno.get()) }
	mut child := child_socket.private_tcp
	child.dual_stack = listener.dual_stack
	tcp.local = LoopbackAddress{
		address: if tcp.bound.address == 0 { loopback } else { tcp.bound.address }
		port:    tcp.bound.port
		family:  name.family
	}
	tcp.remote = destination
	tcp.peer = child
	child.local = destination
	child.remote = tcp.local
	child.peer = unsafe { &tcp }
	tcp.add_inventory()
	if listener.last_pending == unsafe { nil } {
		listener.first_pending = child
	} else {
		listener.last_pending.next_pending = child
	}
	listener.last_pending = child
	listener.pending++
	listener.socket.refresh_status()
	child.socket.refresh_status()
	return 0
}

@[unsafe]
fn (mut tcp PrivateTcp) accept() &InetSocket {
	mut child := tcp.first_pending
	if child == unsafe { nil } { return unsafe { nil } }
	tcp.first_pending = child.next_pending
	if tcp.first_pending == unsafe { nil } { tcp.last_pending = unsafe { nil } }
	child.next_pending = unsafe { nil }
	tcp.pending--
	// The queue does not own a published server-side socket. Report the
	// child's inode once it is taken for an accepted open description.
	owner := proc.current_thread().process
	child.socket.stat.uid = owner.euid
	child.socket.stat.gid = owner.egid
	child.add_inventory()
	return child.socket
}

fn (tcp &PrivateTcp) socket_name(peer bool, mut endpoint C.vinix_net_endpoint) int {
	if peer && tcp.remote.port == 0 { return -int(errno.enotconn) }
	address := if peer { tcp.remote } else { tcp.local }
	address.write_endpoint(tcp.socket.family, mut endpoint)
	return 0
}

fn (tcp &PrivateTcp) read_finished() bool {
	return tcp.no_read || tcp.peer == unsafe { nil } || tcp.peer.no_write
}

fn (tcp &PrivateTcp) readiness() int {
	if tcp.socket.listening { return if tcp.pending != 0 { ready_read } else { 0 } }
	if tcp.remote.port == 0 { return ready_write | ready_hangup }
	mut result := 0
	if tcp.error_code != 0 { result |= ready_error }
	if tcp.queued != 0 || tcp.read_finished() { result |= ready_read }
	if tcp.read_finished() { result |= ready_rdhup }
	if tcp.peer == unsafe { nil } || (tcp.no_write && tcp.read_finished()) { result |= ready_hangup }
	if tcp.no_write || tcp.peer == unsafe { nil } || tcp.peer.no_read
		|| tcp.peer.queued < private_tcp_capacity { result |= ready_write }
	return result
}

fn (mut tcp PrivateTcp) send(data voidptr, count u64, has_destination bool) int {
	if tcp.remote.port == 0 { return -int(errno.enotconn) }
	if has_destination { return -int(errno.eisconn) }
	if count == 0 { return 0 }
	if tcp.error_code != 0 { return -tcp.take_error() }
	mut peer := tcp.peer
	if tcp.no_write || peer == unsafe { nil } { return -int(errno.epipe) }
	if peer.no_read { return int(if count < private_tcp_capacity { count } else { private_tcp_capacity }) }
	room := private_tcp_capacity - peer.queued
	if room == 0 { return -int(errno.eagain) }
	if peer.buffer == unsafe { nil } {
		peer.buffer = memory.malloc_packed_fallible(private_tcp_capacity) @[freed]
		if peer.buffer == unsafe { nil } { return -int(errno.enomem) }
	}
	length := if count < room { count } else { room }
	offset := (peer.start + peer.queued) % private_tcp_capacity
	to_end := private_tcp_capacity - offset
	first := if length < to_end { length } else { to_end }
	unsafe {
		C.memcpy(voidptr(u64(peer.buffer) + offset), data, first)
		if first < length {
			C.memcpy(peer.buffer, voidptr(u64(data) + first), length - first)
		}
	}
	peer.queued += length
	peer.socket.refresh_status()
	return int(length)
}

fn (mut tcp PrivateTcp) receive(data voidptr, count u64, mut endpoint C.vinix_net_endpoint, peek bool) int {
	if tcp.remote.port == 0 { return -int(errno.enotconn) }
	tcp.remote.write_endpoint(tcp.socket.family, mut endpoint)
	if count == 0 { return 0 }
	if tcp.queued == 0 {
		if tcp.error_code != 0 { return -tcp.take_error() }
		return if tcp.read_finished() { 0 } else { -int(errno.eagain) }
	}
	length := if count < tcp.queued { count } else { tcp.queued }
	to_end := private_tcp_capacity - tcp.start
	first := if length < to_end { length } else { to_end }
	unsafe {
		C.memcpy(data, voidptr(u64(tcp.buffer) + tcp.start), first)
		if first < length { C.memcpy(voidptr(u64(data) + first), tcp.buffer, length - first) }
	}
	if !peek {
		tcp.start = (tcp.start + length) % private_tcp_capacity
		tcp.queued -= length
		if tcp.peer != unsafe { nil } { tcp.peer.socket.refresh_status() }
	}
	return int(length)
}

fn (mut tcp PrivateTcp) take_error() int {
	result := tcp.error_code
	tcp.error_code = 0
	return result
}

fn (mut tcp PrivateTcp) shutdown(how int) int {
	if how < 0 || how > 2 { return -int(errno.einval) }
	if tcp.remote.port == 0 { return -int(errno.enotconn) }
	if how != 1 { tcp.no_read = true }
	if how != 0 { tcp.no_write = true }
	if tcp.peer != unsafe { nil } { tcp.peer.socket.refresh_status() }
	return 0
}

// Retire one endpoint with net_lock held. The caller owns all pending
// children it detaches and frees them without going through fd teardown.
fn (mut tcp PrivateTcp) retire(reset bool) {
	tcp.remove_inventory()
	if tcp.bound.port != 0 {
		mut previous := unsafe { &PrivateTcp(nil) }
		mut entry := unsafe { &PrivateTcp(tcp.network.net_tcp_bindings) }
		for voidptr(entry) != voidptr(&tcp) {
			previous = entry
			entry = entry.next_bound
		}
		if previous == unsafe { nil } {
			tcp.network.net_tcp_bindings = voidptr(tcp.next_bound)
		} else {
			previous.next_bound = tcp.next_bound
		}
	}
	if tcp.peer != unsafe { nil } {
		tcp.peer.peer = unsafe { nil }
		if reset || tcp.queued != 0 {
			tcp.peer.error_code = int(errno.econnreset)
			tcp.peer.reset_received = true
		}
		tcp.peer.socket.refresh_status()
	}
	if tcp.buffer != unsafe { nil } { unsafe { free(tcp.buffer) } }
	proc.put_namespace(mut tcp.network)
	unsafe { free(&tcp) }
}

fn (mut tcp PrivateTcp) close() {
	net_lock.acquire()
	for tcp.first_pending != unsafe { nil } {
		mut child := tcp.first_pending
		tcp.first_pending = child.next_pending
		socket := child.socket
		child.retire(true)
		kbudget.release(socket.kernel_charge)
		unsafe {
			free(voidptr(socket.box))
			free(socket)
		}
	}
	tcp.retire(false)
	net_lock.release()
}
