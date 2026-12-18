// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov

module inet

import errno
import file
import memory
import proc
import resource
import security
import socket.public as sock_pub
import stat

const ipproto_udp = 17
const udp_ipv4_payload_max = u64(65507)
const udp_ipv6_payload_max = u64(65527)
const udp_queue_max = u64(65536)
const udp_queue_budget = 2 * udp_queue_max
const udp_ephemeral_first = u16(49152)

struct UdpPacket {
mut:
	next   &UdpPacket = unsafe { nil }
	source LoopbackAddress
	length u32
}

// The transport lock serializes binding, delivery and retirement. A private
// socket belongs to its creation namespace for the life of the descriptor.
struct PrivateUdp {
mut:
	network       &proc.Namespace
	socket        &InetSocket
	next_binding  &PrivateUdp = unsafe { nil }
	local         LoopbackAddress
	peer          LoopbackAddress
	head          &UdpPacket = unsafe { nil }
	tail          &UdpPacket = unsafe { nil }
	queued_bytes  u64
	queued_charge u64
	pending_error int
	dual_stack    bool
	no_read       bool
	no_write      bool
}

pub fn create_user_socket(@type int, protocol int, family int) ?&InetSocket {
	proc.lock_table()
	mut network := unsafe { current_network_namespace() }
	if proc.is_initial_namespace(network) {
		proc.unlock_table()
		return create_family(@type, protocol, family)
	}
	if family in [sock_pub.af_inet, sock_pub.af_inet6]! && @type & sock_pub.sock_type_mask == sock_pub.sock_stream
		&& (protocol == 0 || protocol == ipproto_tcp) {
		proc.get_namespace(mut network)
		proc.unlock_table()
		return new_private_tcp(mut network, family)
	}
	if family !in [sock_pub.af_inet, sock_pub.af_inet6]! || @type & sock_pub.sock_type_mask != sock_pub.sock_dgram
		|| (protocol != 0 && protocol != ipproto_udp) {
		proc.unlock_table()
		errno.set(errno.eafnosupport)
		return none
	}
	proc.get_namespace(mut network)
	proc.unlock_table()

	// Cover the socket and its receive queue, including slab rounding.
	charge := proc.reserve_kernel(.socket, udp_queue_budget + 8192) or {
		proc.put_namespace(mut network)
		return none
	}
	mut socket := &InetSocket{
		kernel_charge: charge
		family:        family
		socktype:      sock_pub.sock_dgram
		protocol:      ipproto_udp
		status:        file.pollout
	} @[freed]
	socket.private_udp = &PrivateUdp{
		network: network
		socket:  socket
	} @[freed]
	sockets_lock.acquire()
	socket.stat.ino = socket_inode_counter
	socket_inode_counter++
	sockets_lock.release()
	socket.stat.mode = stat.ifsock | 0o777
	socket.box = &resource.Resource(socket) @[freed]
	return socket
}

fn udp_net_port(port u16) u16 {
	return (port >> 8) | (port << 8)
}

fn (udp &PrivateUdp) loopback_route(destination LoopbackAddress) bool {
	state := loopback_state(udp.network)
	if destination.family == sock_pub.af_inet6 {
		return destination.address == ipv6_loopback_word && state & iff_up != 0
	}
	return destination.address & 0xff == 127 && state & (iff_up | loopback_ipv4_configured) ==
		(iff_up | loopback_ipv4_configured)
}

// A wildcard dual-stack bind reserves both families. Packet lookup passes
// false for the destination because every packet already has a route family.
@[unsafe]
fn (udp &PrivateUdp) matching_binding(address LoopbackAddress, dual_stack bool) &PrivateUdp {
	mut candidate := unsafe { &PrivateUdp(udp.network.net_udp_bindings) }
	for candidate != unsafe { nil } {
		local := candidate.local
		if local.matches(address)
			&& (local.covers(address.family, candidate.dual_stack) || address.covers(local.family, dual_stack)) {
			return candidate
		}
		candidate = candidate.next_binding
	}
	return unsafe { nil }
}

fn (mut udp PrivateUdp) bind_address(address LoopbackAddress) int {
	if udp.local.port != 0 { return -int(errno.einval) }
	if address.address != 0 && !address.can_bind(loopback_state(udp.network)) {
		return -int(errno.eaddrnotavail)
	}
	mut local := address
	if local.port != 0 {
		if unsafe { udp.matching_binding(local, udp.dual_stack) } != unsafe { nil } {
			return -int(errno.eaddrinuse)
		}
	} else {
		for _ in 0 .. (65536 - int(udp_ephemeral_first)) {
			mut next := udp.network.net_udp_next_port
			if next < udp_ephemeral_first { next = udp_ephemeral_first }
			udp.network.net_udp_next_port = next + 1
			local = LoopbackAddress{ address: address.address, port: udp_net_port(next), family: address.family }
			if unsafe { udp.matching_binding(local, udp.dual_stack) } == unsafe { nil } {
				break
			}
			local = address
		}
		if local.port == 0 { return -int(errno.eaddrinuse) }
	}
	udp.local = local
	if local.family == sock_pub.af_inet6 && local.address != 0 { udp.dual_stack = false }
	udp.next_binding = unsafe { &PrivateUdp(udp.network.net_udp_bindings) }
	udp.network.net_udp_bindings = voidptr(udp)
	return 0
}

fn authorize_private_bind(network &proc.Namespace, network_port u16) ? {
	port := udp_net_port(network_port)
	if port != 0 && port < 1024 {
		proc.lock_table()
		allowed := proc.has_namespace_capability(proc.current_thread().process,
			proc.cap_net_bind_service, network.owner_user)
		proc.unlock_table()
		if !allowed {
			security.event(security.event_network, true, u64(port), 'bind')
			errno.set(errno.eacces)
			return none
		}
	}
}

fn (mut udp PrivateUdp) bind_socket(endpoint &C.vinix_net_endpoint) ? {
	authorize_private_bind(udp.network, endpoint.port)?
	net_lock.acquire()
	address := parse_loopback_address(endpoint, udp.dual_stack) or {
		net_lock.release()
		errno.set(if ipv4_mapped(endpoint) { errno.einval } else { errno.eaddrnotavail })
		return none
	}
	ret := udp.bind_address(address)
	net_lock.release()
	if ret != 0 {
		set_error(ret)
		return none
	}
}

fn (udp &PrivateUdp) destination_address(endpoint &C.vinix_net_endpoint) ?LoopbackAddress {
	address := parse_loopback_address(endpoint, udp.dual_stack)?
	if address.address != 0 { return address }
	return LoopbackAddress{ address: loopback_address(address.family), port: address.port, family: address.family }
}

fn (udp &PrivateUdp) can_route(destination LoopbackAddress) bool {
	return (udp.local.port == 0 || udp.local.covers(destination.family, udp.dual_stack))
		&& udp.loopback_route(destination)
}

fn (mut udp PrivateUdp) connect_socket(endpoint &C.vinix_net_endpoint) int {
	if endpoint.family == sock_pub.af_unspec {
		udp.peer = LoopbackAddress{}
		udp.pending_error = 0
		return 0
	}
	if endpoint.port == 0 { return -int(errno.einval) }
	destination := udp.destination_address(endpoint) or { return -int(errno.enetunreach) }
	if !udp.can_route(destination) { return -int(errno.enetunreach) }
	if udp.local.port == 0 {
		ret := udp.bind_address(LoopbackAddress{ family: u16(udp.socket.family) })
		if ret != 0 { return ret }
	}
	udp.peer = destination
	udp.pending_error = 0
	return 0
}

fn (udp &PrivateUdp) source_address(family u16) LoopbackAddress {
	if udp.local.address != 0 { return udp.local }
	return LoopbackAddress{ address: loopback_address(family), port: udp.local.port, family: family }
}

fn (udp &PrivateUdp) socket_name(peer bool, mut endpoint C.vinix_net_endpoint) int {
	mut address := udp.local
	if peer {
		if udp.peer.port == 0 { return -int(errno.enotconn) }
		address = udp.peer
	} else if udp.peer.port != 0 {
		address = udp.source_address(udp.peer.family)
	}
	address.write_endpoint(udp.socket.family, mut endpoint)
	return 0
}

fn (mut udp PrivateUdp) take_error() int {
	value := udp.pending_error
	udp.pending_error = 0
	return value
}

fn (mut udp PrivateUdp) send(buffer voidptr, count u64, endpoint &C.vinix_net_endpoint) int {
	maximum := if udp.socket.family == sock_pub.af_inet6 { udp_ipv6_payload_max } else { udp_ipv4_payload_max }
	if count > maximum { return -int(errno.emsgsize) }
	if udp.no_write { return -int(errno.epipe) }
	pending := udp.take_error()
	if pending != 0 { return -pending }
	mut destination := udp.peer
	if endpoint != unsafe { nil } {
		if endpoint.port == 0 { return -int(errno.einval) }
		destination = udp.destination_address(endpoint) or { return -int(errno.enetunreach) }
	}
	if destination.port == 0 { return -int(errno.edestaddrreq) }
	if destination.family == sock_pub.af_inet && count > udp_ipv4_payload_max { return -int(errno.emsgsize) }
	if !udp.can_route(destination) { return -int(errno.enetunreach) }
	if udp.local.port == 0 {
		ret := udp.bind_address(LoopbackAddress{ family: u16(udp.socket.family) })
		if ret != 0 { return -int(errno.enobufs) }
	}
	source := udp.source_address(destination.family)
	mut receiver := unsafe { udp.matching_binding(destination, false) }
	if receiver != unsafe { nil } && (receiver.peer.port == 0 || receiver.peer == source) {
		receiver.enqueue(buffer, count, source)
	} else if udp.peer == destination {
		udp.pending_error = int(errno.econnrefused)
	}
	return int(count)
}

fn (mut udp PrivateUdp) enqueue(buffer voidptr, count u64, source LoopbackAddress) {
	// Store the payload immediately after the header in one allocation.
	size := sizeof(UdpPacket) + count
	if udp.queued_bytes + size > udp_queue_max + sizeof(UdpPacket) { return }
	charge := memory.packed_allocation_charge(size)
	if udp.queued_charge + charge > udp_queue_budget { return }
	mut packet := unsafe { &UdpPacket(memory.malloc_packed_fallible(size)) }
	if packet == unsafe { nil } { return }
	unsafe {
		*packet = UdpPacket{ source: source, length: u32(count) }
		if count != 0 {
			C.memcpy(voidptr(u64(packet) + sizeof(UdpPacket)), buffer, count)
		}
	}
	if udp.tail == unsafe { nil } {
		udp.head = packet
	} else {
		udp.tail.next = packet
	}
	udp.tail = packet
	udp.queued_bytes += size
	udp.queued_charge += charge
	udp.socket.refresh_status()
}

fn (mut udp PrivateUdp) discard_head() {
	packet := udp.head
	udp.head = packet.next
	if udp.head == unsafe { nil } { udp.tail = unsafe { nil } }
	size := sizeof(UdpPacket) + packet.length
	udp.queued_bytes -= size
	udp.queued_charge -= memory.packed_allocation_charge(size)
	unsafe { free(packet) }
}

fn (mut udp PrivateUdp) receive(buffer voidptr, count u64, mut endpoint C.vinix_net_endpoint, flags int) int {
	pending := udp.take_error()
	if pending != 0 { return -pending }
	packet := udp.head
	if packet == unsafe { nil } {
		if endpoint != unsafe { nil } {
			empty := LoopbackAddress{}
			empty.write_endpoint(udp.socket.family, mut endpoint)
		}
		return if udp.no_read { 0 } else { -int(errno.eagain) }
	}
	length := u64(packet.length)
	copied := if count < length { count } else { length }
	unsafe {
		if copied != 0 {
			C.memcpy(buffer, voidptr(u64(packet) + sizeof(UdpPacket)), copied)
		}
	}
	if endpoint != unsafe { nil } {
		packet.source.write_endpoint(udp.socket.family, mut endpoint)
	}
	if flags & 2 == 0 { udp.discard_head() }
	return int(if flags & 0x20 != 0 { length } else { copied })
}

fn (udp &PrivateUdp) available() int {
	return if udp.head == unsafe { nil } { 0 } else { int(udp.head.length) }
}

fn (udp &PrivateUdp) readiness() int {
	mut ready := ready_write
	if udp.head != unsafe { nil } || udp.no_read { ready |= ready_read }
	if udp.pending_error != 0 { ready |= ready_error }
	return ready
}

fn (mut udp PrivateUdp) shutdown(how int) int {
	if how < 0 || how > 2 { return -int(errno.einval) }
	if udp.peer.port == 0 { return -int(errno.enotconn) }
	if how != 1 { udp.no_read = true }
	if how != 0 { udp.no_write = true }
	return 0
}

fn (mut udp PrivateUdp) close() {
	net_lock.acquire()
	if udp.local.port != 0 {
		mut previous := unsafe { &PrivateUdp(nil) }
		mut candidate := unsafe { &PrivateUdp(udp.network.net_udp_bindings) }
		for voidptr(candidate) != voidptr(udp) {
			previous = candidate
			candidate = candidate.next_binding
		}
		if previous == unsafe { nil } {
			udp.network.net_udp_bindings = voidptr(udp.next_binding)
		} else {
			previous.next_binding = udp.next_binding
		}
	}
	for udp.head != unsafe { nil } {
		udp.discard_head()
	}
	net_lock.release()
	proc.put_namespace(mut udp.network)
	unsafe { free(udp) }
}
