// SPDX-License-Identifier: GPL-2.0-only
// Experimental Linux KVM control/descriptor ABI. Guest execution is not
// enabled until userspace-backed memory slots have a safe lifetime contract.
module hypervisor

import errno
import event.eventstruct
import file
import fs
import katomic
import klock
import memory
import memory.mmap
import proc
import resource
import stat

// Linux x86-64 UAPI (linux/kvm.h and asm/kvm.h). These are not VINIX_HV_*.
const kvm_get_api_version = u64(0xae00)
const kvm_create_vm = u64(0xae01)
const kvm_check_extension = u64(0xae03)
const kvm_get_vcpu_mmap_size = u64(0xae04)
const kvm_create_vcpu = u64(0xae41)
const kvm_set_user_memory_region = u64(0x4020ae46)
const kvm_run = u64(0xae80)
const kvm_get_regs = u64(0x8090ae81)
const kvm_set_regs = u64(0x4090ae82)

enum KvmFdKind {
	control
	vm
	vcpu
}

// struct kvm_regs: 18 consecutive __u64 fields, in Linux wire order.
struct KvmRegs {
mut:
	rax u64
	rbx u64
	rcx u64
	rdx u64
	rsi u64
	rdi u64
	rsp u64
	rbp u64
	r8 u64
	r9 u64
	r10 u64
	r11 u64
	r12 u64
	r13 u64
	r14 u64
	r15 u64
	rip u64
	rflags u64
}

struct KvmResource {
mut:
	stat stat.Stat
	refcount int
	l klock.Lock
	event eventstruct.Event
	status int
	can_mmap bool
	kind KvmFdKind
	// These are identity values, not retained/dereferenced user addresses.
	owner u64
	space u64
	vcpu_created bool
	parent &KvmResource = unsafe { nil }
	box &resource.Resource = unsafe { nil }
	regs KvmRegs
	run_page voidptr
}

fn (mut res KvmResource) read(handle voidptr, buf voidptr, loc u64, count u64) ?i64 {
	return reject_read(handle, buf, loc, count)
}

fn (mut res KvmResource) write(handle voidptr, buf voidptr, loc u64, count u64) ?i64 {
	return reject_write(handle, buf, loc, count)
}

fn (mut res KvmResource) grow(_handle voidptr, _size u64) ? {
	errno.set(errno.eperm)
	return none
}

fn (mut res KvmResource) link(_handle voidptr) ? {
	katomic.inc(mut &res.stat.nlink)
}

fn (mut res KvmResource) unlink(_handle voidptr) ? {
	katomic.dec(mut &res.stat.nlink)
}

fn (mut res KvmResource) unref(_handle voidptr) ? {
	if katomic.dec(mut &res.refcount) || res.kind == .control { return }
	if res.run_page != unsafe { nil } {
		memory.pmm_free(res.run_page, 1)
	}
	// A vCPU holds a VM reference independently of the VM descriptor. Shared
	// mappings also retain the vCPU resource after its descriptor closes.
	mut parent := res.parent
	unsafe {
		memory.free(voidptr(res.box))
		memory.free(voidptr(res))
	}
	if parent != unsafe { nil } {
		parent.unref(unsafe { nil }) or {}
	}
}

fn (mut res KvmResource) mmap(_handle voidptr, page u64, _flags int) voidptr {
	if res.kind != .vcpu || page != 0 { return unsafe { nil } }
	return res.run_page
}

fn (mut res KvmResource) retain_mapping_range(_handle voidptr, offset u64, length u64, flags int) bool {
	if res.kind != .vcpu || offset != 0 || length != page_size
		|| flags & (mmap.map_shared | mmap.map_private) != mmap.map_shared {
		errno.set(errno.einval)
		return false
	}
	return true
}

fn (mut res KvmResource) release_mapping_range(_handle voidptr, _offset u64, _length u64, _flags int) {}

fn (res &KvmResource) owned_by_caller() bool {
	process := proc.current_thread().process
	return res.owner == process.accounting_id && res.space == u64(process.pagemap)
}

// Allocate and publish an anonymous close-on-exec descriptor. Reserve its
// number before allocating resources so EMFILE cannot strand an object.
fn new_kvm_fd(kind KvmFdKind, vm &KvmResource) ?int {
	mut reservation := file.FdReservation{}
	file.reserve_fd(unsafe { nil }, unsafe { &reservation }) or { return none }
	defer { file.cancel_fd_reservation(unsafe { &reservation }) }
	allocation := memory.malloc_packed_fallible(sizeof(KvmResource))
	if allocation == unsafe { nil } { errno.set(errno.enomem); return none }
	mut res := unsafe { &KvmResource(allocation) }
	process := proc.current_thread().process
	unsafe {
		*res = KvmResource{
			kind: kind
			owner: process.accounting_id
			space: u64(process.pagemap)
			parent: vm
			regs: KvmRegs{rip: 0xfff0, rflags: 2}
		}
	}
	res.stat.mode = stat.ifchr | 0o600
	if kind == .vcpu {
		res.run_page = memory.pmm_alloc_guest_page()
		if res.run_page == unsafe { nil } {
			memory.free(allocation)
			errno.set(errno.enomem)
			return none
		}
		res.can_mmap = true
		// Like the native session, expose an anonymous seekable mapping
		// with a known size, not a filesystem-backed or private COW page.
		res.stat.mode = stat.ifblk | 0o600
		res.stat.size = i64(page_size)
		res.stat.blksize = int(page_size)
	}
	box := memory.malloc_packed_fallible(sizeof(resource.Resource))
	if box == unsafe { nil } {
		if res.run_page != unsafe { nil } { memory.pmm_free(res.run_page, 1) }
		memory.free(allocation)
		errno.set(errno.enomem)
		return none
	}
	unsafe {
		*(&voidptr(&res.box)) = box
		*res.box = resource.Resource(res)
	}
	if vm != unsafe { nil } {
		mut parent := unsafe { vm }
		katomic.inc(mut &parent.refcount)
	}
	mut boxed := res.box
	// fd creation/adoption owns cleanup on failure, including the VM ref.
	return file.fdnum_create_from_reserved_resource(unsafe { &reservation }, mut boxed,
		resource.o_rdwr | resource.o_cloexec)
}

fn (mut vm KvmResource) create_vcpu(id u64) ?int {
	if id != 0 { errno.set(errno.einval); return none }
	vm.l.acquire()
	if vm.vcpu_created {
		vm.l.release()
		errno.set(errno.eexist)
		return none
	}
	vm.vcpu_created = true
	vm.l.release()
	return new_kvm_fd(.vcpu, vm) or {
		// The calling VM ioctl still owns a reference to the VM.
		vm.l.acquire()
		vm.vcpu_created = false
		vm.l.release()
		return none
	}
}

fn (mut res KvmResource) ioctl(_handle voidptr, request u64, argp voidptr) ?int {
	arg := u64(argp)
	if res.kind != .control && !res.owned_by_caller() {
		errno.set(errno.eio)
		return none
	}
	match res.kind {
		.control {
			match request {
				kvm_get_api_version {
					if arg != 0 { errno.set(errno.einval); return none }
					return 12
				}
				kvm_check_extension {
					// No execution capability is advertised in this phase.
					return 0
				}
				kvm_get_vcpu_mmap_size {
					if arg != 0 { errno.set(errno.einval); return none }
					return int(page_size)
				}
				kvm_create_vm {
					if arg != 0 { errno.set(errno.einval); return none }
					return new_kvm_fd(.vm, unsafe { nil })
				}
				else {}
			}
		}
		.vm {
			match request {
				kvm_create_vcpu { return res.create_vcpu(arg) }
				kvm_set_user_memory_region {
					// Never retain or translate an unpinned userspace GPA backing.
					errno.set(errno.eopnotsupp)
					return none
				}
				else {}
			}
		}
		.vcpu {
			match request {
				kvm_get_regs {
					res.l.acquire()
					regs := res.regs
					res.l.release()
					if !copy_out(argp, &regs) { errno.set(errno.efault); return none }
					return 0
				}
				kvm_set_regs {
					mut regs := KvmRegs{}
					if !copy_in(argp, mut regs) { errno.set(errno.efault); return none }
					regs.rflags |= 2
					res.l.acquire()
					res.regs = regs
					res.l.release()
					return 0
				}
				kvm_run {
					// Do not enter VMX, report fake exits, or consume run-page
					// data before a real memory-slot/backend contract exists.
					errno.set(errno.eopnotsupp)
					return none
				}
				else {}
			}
		}
	}
	errno.set(errno.enotty)
	return none
}

// Called only after the native hypervisor's availability gate (or the
// explicit non-executing memory fixture). Never installed in default builds.
fn initialise_kvm() {
	mut device := &KvmResource{kind: .control}
	device.stat.mode = stat.ifchr | 0o600
	device.stat.blksize = int(page_size)
	device.stat.rdev = resource.create_dev_id()
	fs.devtmpfs_add_device(device, 'kvm')
	println('kvm: experimental descriptor ABI ready; guest execution disabled')
}
