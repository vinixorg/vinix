# Linux kernel interfaces missing from Vinix

This comparison covers native 64-bit applications on x86-64 and AArch64.
It uses the Linux 6.14 [x86-64 table](https://github.com/torvalds/linux/blob/v6.14/arch/x86/entry/syscalls/syscall_64.tbl)
and [generic table](https://github.com/torvalds/linux/blob/v6.14/scripts/syscall.tbl)
as a fixed baseline. Compare them with the registrations in
[`kernel/syscall/table`](../kernel/syscall/table), including architecture-specific
initializers. The [older dispatch matrix](linux-syscall-coverage.md) covers
a different baseline. A registered handler can implement only part of an API.

## Missing on both architectures

| Feature | Linux calls unavailable to applications |
| --- | --- |
| Asynchronous I/O rings | `io_uring_setup`, `io_uring_enter`, `io_uring_register` |
| Native asynchronous I/O | `io_setup`, `io_destroy`, `io_submit`, `io_cancel`, `io_getevents`, `io_pgetevents` |
| File access monitoring and permission events | `fanotify_init`, `fanotify_mark` |
| Persistent file handles | `name_to_handle_at`, `open_by_handle_at` |
| Filesystem configuration contexts | `fsopen`, `fsconfig`, `fsmount`, `fspick` |
| Disk quotas | `quotactl`, `quotactl_fd` |
| Kernel keyrings | `add_key`, `request_key`, `keyctl` |
| Landlock sandboxing | `landlock_create_ruleset`, `landlock_add_rule`, `landlock_restrict_self` |
| Userspace fault handling and secret memory | `userfaultfd`, `memfd_secret` |
| Memory protection keys | `pkey_alloc`, `pkey_free`, `pkey_mprotect` |
| Page migration and memory reclamation | `migrate_pages`, `process_mrelease` |
| Restartable sequences | `rseq` has an explicit ENOSYS handler on x86-64 and no AArch64 registration |
| Kernel modules and image loading | `init_module`, `finit_module`, `delete_module`, `kexec_load` |
| Terminal revocation and process accounting | `vhangup`, `acct` |

Several calls depend on Linux configuration or hardware. For example,
protection keys need architecture support. On x86-64, additional gaps include
`iopl`, `ioperm`, `kexec_file_load`, `map_shadow_stack` and `uretprobe`.
AArch64 has a separate kernel image loader.

## Partial interfaces

- [BPF](../kernel/syscall/table/linux_bpf.v) supports cgroup device programs.
  Trusted administrators can enumerate live program IDs in ascending order
  with `BPF_PROG_GET_NEXT_ID` and reopen them with `BPF_PROG_GET_FD_BY_ID`.
  [Array maps](../kernel/fs/bpf_array.v) support userspace creation, lookup,
  update, key iteration, freezing and descriptor metadata. Keys are 32-bit
  indices. Values may occupy up to 4096 bytes each and 16 MiB per map.
  Entries start at zero and cannot be deleted. Administrators can list live
  maps with `BPF_MAP_GET_NEXT_ID` and reopen them with `BPF_MAP_GET_FD_BY_ID`.
  Both creation and reopening accept `BPF_F_RDONLY` or `BPF_F_WRONLY` for
  the new descriptor. Freezing affects all descriptors for that map.
  Other map types, map helpers in device
  programs, pinning and batch operations remain unavailable.
- [Mount operations](../kernel/syscall/table/linux_table_amd64.v) include
  `open_tree`, `move_mount` and `mount_setattr`. Programs creating a new
  filesystem context still need the four configuration calls above.

## Security module attributes

The [Linux security module interface](../kernel/syscall/table/lsm.v) exposes
Vinix mandatory access control on both architectures. It uses the Linux
[`lsm_ctx` header](https://github.com/torvalds/linux/blob/v6.14/include/uapi/linux/lsm.h)
with a Vinix-specific payload. The interface does not implement SELinux
or AppArmor policies.

| Call | Vinix behavior |
| --- | --- |
| `lsm_list_modules` (461) | Returns one 64-bit ID, `0x56584d41`, the private Vinix MAC selector. |
| `lsm_get_self_attr` (459) | Reads `LSM_ATTR_CURRENT` (100) or `LSM_ATTR_EXEC` (101). Zero in the exec context means no pending transition. |
| `lsm_set_self_attr` (460) | Stages an exec domain using the [native authorization checks](../kernel/proc/mac.v). The current domain is read-only. |

Each record has four native 64-bit header fields (ID, zero flags, length 40,
payload length 8) followed by a 64-bit domain number. The list and get calls
write the required byte count to a 32-bit size pointer on `E2BIG`.
Only a trusted, single-threaded MAC administrator can stage a nonzero domain
after sealing policy. A successful exec consumes that pending transition.
The [guest fixture](../tests/linux-compat/lsmfixture/core.v) runs with
`build-support/run-v-tool.sh tests/linux-compat/run-lsm.v ARCH KERNEL-DIR FRESH-STATE-DIR`.

## Legacy filesystem queries on x86-64

[`sysfs(2)` and `ustat(2)`](../kernel/fs/legacy_stat_amd64.v) use syscall
numbers 139 and 136 respectively. The former translates between names and
zero-based indices in `/proc/filesystems` order. The latter returns free
block and inode counts for a device visible under the caller's root.
The [guest fixture](../tests/linux-compat/legacyfsfixture/core.v) runs with
`build-support/run-v-tool.sh tests/linux-compat/run-legacyfs.v x86_64 KERNEL-DIR FRESH-STATE-DIR`.

## Directory-relative extended attributes

[The four xattrat calls](../kernel/fs/xattr_at.v) occupy numbers 463 through
466 on both architectures. They share the existing filesystem attribute
backends. Use `AT_SYMLINK_NOFOLLOW` to select the final link or
`AT_EMPTY_PATH` to select an open descriptor, including an `O_PATH` handle.
The [guest fixture](../tests/linux-compat/xattratfixture/core.v) runs with
`build-support/run-v-tool.sh tests/linux-compat/run-xattrat.v ARCH KERNEL-DIR FRESH-STATE-DIR`.
