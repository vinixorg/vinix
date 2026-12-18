// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Alexander Medvednikov
module virtio_serial

import devcore
import dma
import katomic
import pci
import x86.kio

struct Transport {
mut:
	device &devcore.Device = unsafe { nil }
	io u16
}

fn queue_barrier() { asm volatile amd64 { mfence ; ; ; memory } }
fn queue_read16(address u64) u16 { return kio.mmin[u16](unsafe { &u16(address) }) }
fn queue_read32(address u64) u32 { return kio.mmin[u32](unsafe { &u32(address) }) }

fn (transport &Transport) page_bytes() u64 { return 4096 }
fn (mut transport Transport) allocate(bytes u64) ?dma.Buffer {
	return dma.alloc_buffer(mut transport.device, bytes)
}

fn (mut transport Transport) free_dma(buffer dma.Buffer) {
	if buffer.bus != 0 { dma.free_buffer(mut transport.device, buffer) }
}

fn (transport &Transport) status() u8 { return kio.port_in[u8](transport.io + 18) }
fn (transport &Transport) set_status(value u8) { kio.port_out[u8](transport.io + 18, value) }
fn (transport &Transport) features() u32 { return kio.port_in[u32](transport.io) }
fn (transport &Transport) accept(value u32) { kio.port_out[u32](transport.io + 4, value) }
fn (transport &Transport) port_count() u32 { return kio.port_in[u32](transport.io + 24) }
fn (transport &Transport) notify(index u16) { kio.port_out[u16](transport.io + 16, index) }
fn (transport &Transport) acknowledge() { _ = kio.port_in[u8](transport.io + 19) }

fn (transport &Transport) queue_size(index u16) u16 {
	kio.port_out[u16](transport.io + 14, index)
	if kio.port_in[u32](transport.io + 8) != 0 { return 0 }
	return kio.port_in[u16](transport.io + 12)
}

fn (transport &Transport) install(index u16, _size u16, address u64) bool {
	kio.port_out[u16](transport.io + 14, index)
	pfn := u32(address / 4096)
	kio.port_out[u32](transport.io + 8, pfn)
	return kio.port_in[u32](transport.io + 8) == pfn
}

fn (transport &Transport) enable() bool {
	return transport.device.pci.update_command(2, 5 | (1 << 10)) == pci.config_ok
}

fn (transport &Transport) disable() {
	transport.device.pci.update_command(4, 1 << 10)
}

// As with the mounted 9p transport, keep the binding and its DMA domain
// pinned if PCI removal occurs. Runtime faults cannot give those pages to
// someone else while the device might still have a reference.
fn console_inactive(mut _ devcore.Device) bool { return !katomic.load(&serial_published) }

fn mask_message_interrupts(card &pci.PCIDevice, caps pci.CapabilityInfo) bool {
	if caps.msi_offset != 0 {
		offset := u32(caps.msi_offset) + 2
		control := card.read[u16](offset)
		if control == 0xffff || card.config_write(offset, 2, control & ~u16(1)) != pci.config_ok
			|| card.read[u16](offset) & 1 != 0 { return false }
	}
	if caps.msix_offset != 0 {
		offset := u32(caps.msix_offset) + 2
		control := card.read[u16](offset)
		if control == 0xffff || card.config_write(offset, 2, (control & ~u16(0x8000)) | 0x4000) != pci.config_ok
			|| card.read[u16](offset) & 0x8000 != 0 { return false }
	}
	return true
}

fn (mut transport Transport) locate() bool {
	for index := u32(0); index < 32; index++ {
		card := pci.get_device_by_vendor(0x1af4, 0x1003, index) or { break }
		if !card.present() || card.header_type != 0 || card.revision_id != 0 { continue }
		mut dev := unsafe { devcore.of_pci(card) }
		if dev == unsafe { nil } || dev.driver != unsafe { nil } || dev.state == .removed { continue }
		bar := card.get_bar(0)
		if bar.is_mmio || bar.base == 0 || bar.base >= 65536 || bar.size < 28
			|| bar.size > 65536 - bar.base { continue }
		bdf := (u32(card.bus) << 8) | (u32(card.slot) << 3) | card.function
		caps, status := pci.capabilities_read(bdf, card.header_type, pci.native_topology_read)
		if status != pci.topology_ok { continue }
		command := card.read[u16](4)
		if command == 0xffff || card.update_command(6, 1 | (1 << 10)) != pci.config_ok { continue }
		if !mask_message_interrupts(card, caps) {
			card.write[u16](4, command & ~u16(4))
			continue
		}
		mut driver := devcore.register_driver(devcore.Driver{
			name: 'virtio-serial-guest-agent'
			bus: .pci
			suspend: console_inactive
			resume: console_inactive
		}) or {
			card.write[u16](4, command & ~u16(4))
			return false
		}
		if !devcore.claim(mut dev, mut driver) {
			card.write[u16](4, command & ~u16(4))
			return false
		}
		transport.io = u16(bar.base)
		transport.device = dev
		dma.set_address_bits(mut dev, 44)
		return true
	}
	return false
}
