// SPDX-License-Identifier: GPL-2.0-or-later
@[has_globals]
module kbudget

import klock
import cgcontrol

// Metadata and buffers created on behalf of users must not consume the
// reserve needed to finish exit, close and unmap. These are reservations,
// including allocator rounding and capacity growth, rather than slab RSS.
pub enum Kind {
	file
	descriptor
	socket
	ipc
	mapping
	process
	thread
	scratch
}

pub const kinds = 8
pub const max_accounts = 4096

const large_kind_limit = 65536
const common_kind_limit = 4096
const scratch_limit = 512
// A closed creator with outstanding charges needs its original identity and
// cgroup until the last charged object goes away. Every such account owns at
// least one object, so the object ceilings bound this table independently of
// the limit on open accounts.
const account_slots = max_accounts + 3 * large_kind_limit + 4 * common_kind_limit + scratch_limit
const accounts_per_page = $if arm64 { 256 } $else { 64 }
const pages_per_directory = 256
const account_page_count = (account_slots + accounts_per_page - 1) / accounts_per_page
const account_directory_count = (account_page_count + pages_per_directory - 1) / pages_per_directory

fn C.vinix_kbudget_alloc_page(u64) voidptr
fn C.vinix_kbudget_free_page(voidptr)

pub struct Owner {
pub:
	slot       u32
	generation u64
}

pub struct Charge {
pub mut:
	owner Owner
	bytes u64
	kind  Kind
	group_retired bool
}

struct Account {
mut:
	group      &cgcontrol.Group = unsafe { nil }
	generation u64
	open       bool
	next_free  u32
	bytes      u64
	group_bytes u64
	refs       u64
}

struct AccountPage {
mut:
	accounts    [accounts_per_page]Account
	live        u32
	next_unused u32
	free_slot   u32
}

struct AccountDirectory {
mut:
	pages [pages_per_directory]&AccountPage
	live  u32
}

pub enum DenialReason {
	invalid
	accounts
	objects
	global
	owner
	group
}

pub const denial_reasons = 6

pub struct Snapshot {
pub mut:
	limit       u64
	owner_limit u64
	bytes       u64
	denials     u64
	denied_by_reason [denial_reasons]u64
	last_reason int = -1
	last_owner Owner
	last_kind Kind
	last_requested u64
	last_global_bytes u64
	last_owner_bytes u64
	accounts    u64
	account_pages u64
	objects     [kinds]u64
	charged     [kinds]u64
}

__global (
	resource_budget_lock       klock.Lock
	account_directories        [account_directory_count]&AccountDirectory
	first_available_page       u32
	resource_budget_stats      Snapshot
	resource_budget_generation u64
	resource_budget_open       int
)

fn budget_limit(total u64) u64 {
	mut limit := total / 8
	if limit < 2 * 1024 * 1024 { limit = 2 * 1024 * 1024 }
	// Retain the RAM fraction on development machines above 4 GiB. A fixed
	// 512 MiB ceiling left an 8 GiB machine's compiler with only 256 MiB of
	// mapping metadata even while most physical memory remained available.
	maximum := u64(2) * 1024 * 1024 * 1024
	if limit > maximum { limit = maximum }
	return limit
}

// Called before publishing the first user process. Subsequent calls preserve
// live reservations.
pub fn configure(total u64) {
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	if resource_budget_stats.limit != 0 { return }
	limit := budget_limit(total)
	resource_budget_stats.limit = limit
	resource_budget_stats.owner_limit = limit / 2
	if resource_budget_stats.denials == 0 { resource_budget_stats.last_reason = -1 }
}

// Account and directory pages are accessed only under resource_budget_lock.
// On the kernel, allocation must never invoke filesystem reclaim from here.
fn allocate_account_page(size u64) voidptr {
	page := $if vinix { C.vinix_kbudget_alloc_page(size) } $else { unsafe { C.calloc(1, size) } }
	if page != unsafe { nil } { resource_budget_stats.account_pages++ }
	return page
}

fn free_account_page(page voidptr) {
	resource_budget_stats.account_pages--
	$if vinix {
		C.vinix_kbudget_free_page(page)
	} $else {
		unsafe { C.free(page) }
	}
}

@[unsafe]
fn page_at(index u32) &AccountPage {
	directory := account_directories[index / pages_per_directory]
	if directory == unsafe { nil } { return unsafe { nil } }
	return directory.pages[index % pages_per_directory]
}

fn create_account_page(index u32) ?&AccountPage {
	directory_index := index / pages_per_directory
	mut directory := account_directories[directory_index]
	new_directory := directory == unsafe { nil }
	if new_directory {
		directory = unsafe { &AccountDirectory(allocate_account_page(sizeof(AccountDirectory))) } @[freed]
		if directory == unsafe { nil } { return none }
	}
	page := unsafe { &AccountPage(allocate_account_page(sizeof(AccountPage))) } @[freed]
	if page == unsafe { nil } {
		if new_directory { free_account_page(directory) }
		return none
	}
	directory.pages[index % pages_per_directory] = unsafe { page }
	directory.live++
	account_directories[directory_index] = unsafe { directory }
	return page
}

fn available_account_slot() ?u32 {
	for first_available_page < account_page_count {
		mut page := unsafe { page_at(first_available_page) }
		if page == unsafe { nil } { page = create_account_page(first_available_page)? }
		if page.live == accounts_per_page {
			first_available_page++
			continue
		}
		mut entry := page.free_slot
		if entry != 0 {
			page.free_slot = page.accounts[entry - 1].next_free
		} else {
			page.next_unused++
			entry = page.next_unused
		}
		page.live++
		return first_available_page * accounts_per_page + entry
	}
	return none
}

pub fn open_owner() ?Owner {
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	if resource_budget_open == max_accounts {
		note_denial(.accounts, Owner{}, .process, 0)
		return none
	}
	slot := available_account_slot() or {
		note_denial(.accounts, Owner{}, .process, 0)
		return none
	}
	mut page := unsafe { page_at((slot - 1) / accounts_per_page) }
	resource_budget_generation++
	if resource_budget_generation == 0 { resource_budget_generation++ }
	page.accounts[(slot - 1) % accounts_per_page] = Account{ generation: resource_budget_generation, open: true }
	resource_budget_open++
	resource_budget_stats.accounts++
	return Owner{ slot: slot, generation: resource_budget_generation }
}

@[unsafe]
fn lookup_owner(owner Owner) &Account {
	if owner.slot == 0 || owner.slot > account_slots { return unsafe { nil } }
	page := page_at((owner.slot - 1) / accounts_per_page)
	if page == unsafe { nil } { return unsafe { nil } }
	entry := (owner.slot - 1) % accounts_per_page
	account := unsafe { &page.accounts[entry] }
	if account.generation != owner.generation || (!account.open && account.refs == 0) { return unsafe { nil } }
	return account
}

// Caller holds resource_budget_lock. Only a closed account with no charges
// can be recycled. The next owner receives a new generation.
fn recycle_account(slot u32) {
	resource_budget_stats.accounts--
	index := (slot - 1) / accounts_per_page
	if index < first_available_page { first_available_page = index }
	directory_index := index / pages_per_directory
	mut directory := account_directories[directory_index]
	page_index := index % pages_per_directory
	mut page := directory.pages[page_index]
	page.live--
	if page.live != 0 {
		entry := (slot - 1) % accounts_per_page
		page.accounts[entry].next_free = page.free_slot
		page.free_slot = entry + 1
		return
	}
	directory.pages[page_index] = unsafe { nil }
	free_account_page(page)
	directory.live--
	if directory.live == 0 {
		account_directories[directory_index] = unsafe { nil }
		free_account_page(directory)
	}
}

pub fn close_owner(owner Owner) {
	if owner.slot == 0 { return }
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	mut account := unsafe { lookup_owner(owner) }
	if account == unsafe { nil } || !account.open { return }
	account.open = false
	resource_budget_open--
	if account.refs == 0 { recycle_account(owner.slot) }
}

// Caller serializes process membership and task publication with pid_lock.
// Creator-owned objects stay charged here after their process has exited.
pub fn bind_group(owner Owner, group &cgcontrol.Group, tasks u64) bool {
	return bind_group_memory(owner, group, tasks, 0)
}

pub fn bind_group_memory(owner Owner, group &cgcontrol.Group, tasks u64, anonymous u64) bool {
	if owner.slot == 0 { return tasks == 0 }
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	mut account := unsafe { lookup_owner(owner) }
	if account == unsafe { nil } { return false }
	if !cgcontrol.move_workload(account.group, group, account.group_bytes, tasks, anonymous) { return false }
	account.group = unsafe { group }
	return true
}

// Called under resource_budget_lock. Capture the rejected reservation before
// its caller rolls back earlier work; scalar evidence survives that rollback.
fn note_denial(reason DenialReason, owner Owner, kind Kind, bytes u64) {
	resource_budget_stats.denials++
	resource_budget_stats.denied_by_reason[int(reason)]++
	resource_budget_stats.last_reason = int(reason)
	resource_budget_stats.last_owner = owner
	resource_budget_stats.last_kind = kind
	resource_budget_stats.last_requested = bytes
	resource_budget_stats.last_global_bytes = resource_budget_stats.bytes
	account := unsafe { lookup_owner(owner) }
	resource_budget_stats.last_owner_bytes = if account != unsafe { nil } { account.bytes } else { u64(0) }
}

fn capacity_allowed(owner Owner, account &Account, kind Kind, bytes u64, check_objects bool) bool {
	if bytes == 0 || account == unsafe { nil } {
		note_denial(.invalid, owner, kind, bytes)
		return false
	}
	if check_objects && resource_budget_stats.objects[int(kind)] >= object_limit(kind) {
		note_denial(.objects, owner, kind, bytes)
		return false
	}
	if bytes > resource_budget_stats.limit - resource_budget_stats.bytes {
		note_denial(.global, owner, kind, bytes)
		return false
	}
	if bytes > resource_budget_stats.owner_limit - account.bytes {
		note_denial(.owner, owner, kind, bytes)
		return false
	}
	return true
}

pub fn reserve(owner Owner, kind Kind, bytes u64) ?Charge {
	// Boot-time objects and internal kernel tasks have no user account.
	if owner.slot == 0 { return Charge{} }
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	mut account := unsafe { lookup_owner(owner) }
	if !capacity_allowed(owner, account, kind, bytes, true) {
		return none
	}
	if !cgcontrol.reserve(account.group, bytes, 0) {
		note_denial(.group, owner, kind, bytes)
		return none
	}
	account.refs++
	account.bytes += bytes
	account.group_bytes += bytes
	resource_budget_stats.bytes += bytes
	resource_budget_stats.objects[int(kind)]++
	resource_budget_stats.charged[int(kind)] += bytes
	return Charge{ owner: owner, bytes: bytes, kind: kind }
}

// Grow before allocating replacement storage; shrink only after freeing the
// old allocation. The reservation therefore covers both at the peak.
pub fn grow(mut charge Charge, bytes u64) bool {
	if charge.owner.slot == 0 || bytes == 0 { return true }
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	mut account := unsafe { lookup_owner(charge.owner) }
	if !capacity_allowed(charge.owner, account, charge.kind, bytes, false) {
		return false
	}
	if !charge.group_retired && !cgcontrol.reserve(account.group, bytes, 0) {
		note_denial(.group, charge.owner, charge.kind, bytes)
		return false
	}
	account.bytes += bytes
	if !charge.group_retired { account.group_bytes += bytes }
	resource_budget_stats.bytes += bytes
	resource_budget_stats.charged[int(charge.kind)] += bytes
	charge.bytes += bytes
	return true
}

pub fn shrink(mut charge Charge, bytes u64) {
	if charge.owner.slot == 0 || bytes == 0 { return }
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	mut account := unsafe { lookup_owner(charge.owner) }
	assert account != unsafe { nil } && bytes < charge.bytes
	if !charge.group_retired {
		cgcontrol.release(account.group, bytes, 0)
		account.group_bytes -= bytes
	}
	charge.bytes -= bytes
	account.bytes -= bytes
	resource_budget_stats.bytes -= bytes
	resource_budget_stats.charged[int(charge.kind)] -= bytes
}

// A charge belongs to one object and is released exactly once. Its owner can
// have exited: scalar slot/generation identity never borrows a Process pointer.
pub fn release(charge Charge) {
	if charge.owner.slot == 0 { return }
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	mut account := unsafe { lookup_owner(charge.owner) }
	assert account != unsafe { nil } && charge.bytes != 0
	if !charge.group_retired {
		cgcontrol.release(account.group, charge.bytes, 0)
		account.group_bytes -= charge.bytes
	}
	account.bytes -= charge.bytes
	account.refs--
	resource_budget_stats.bytes -= charge.bytes
	resource_budget_stats.objects[int(charge.kind)]--
	resource_budget_stats.charged[int(charge.kind)] -= charge.bytes
	if !account.open && account.refs == 0 { recycle_account(charge.owner.slot) }
}

// One dead stack per CPU may wait for a later scheduler death before being
// physically freed. Keep its global/creator reservation, but retire its task
// workload charge when its TID disappears so it cannot block group recovery.
pub fn retire_thread_group(mut charge Charge) {
	if charge.owner.slot == 0 || charge.group_retired { return }
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	mut account := unsafe { lookup_owner(charge.owner) }
	assert account != unsafe { nil } && charge.kind == .thread
	cgcontrol.release(account.group, charge.bytes, 0)
	account.group_bytes -= charge.bytes
	charge.group_retired = true
}

pub fn owned_bytes(owner Owner) u64 {
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	account := unsafe { lookup_owner(owner) }
	return if account != unsafe { nil } { account.bytes } else { u64(0) }
}

@[unsafe]
pub fn group_of(owner Owner) &cgcontrol.Group {
	if owner.slot == 0 { return unsafe { nil } }
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	account := lookup_owner(owner)
	return if account != unsafe { nil } { account.group } else { unsafe { nil } }
}

pub fn snapshot() Snapshot {
	resource_budget_lock.acquire()
	defer { resource_budget_lock.release() }
	return resource_budget_stats
}

fn object_limit(kind Kind) u64 {
	return match kind {
		.file, .descriptor, .mapping { u64(large_kind_limit) }
		.socket, .ipc, .process, .thread { u64(common_kind_limit) }
		.scratch { u64(scratch_limit) }
	}
}
