# Hypervisor checks

`sh tests/hypervisor/run.sh` checks the public ioctl layout. Run
`tests/hypervisor/check-vmx` for the production V control helpers
and ARM no-op ABI under ASan/UBSan. The host fixture checks 7,680 cases,
including every byte-valued failure status, 64-bit operands and VMREAD output
preservation. Only privileged instructions are adapted in the host control
fixture; production x86 assembly is separately cross-compiled and inspected
for immediate CF/ZF capture, operand order, memory barriers and allocation
imports, including the INVEPT helper. `--original /path/to/pre-port/vmx.c` also
verifies that every VM-entry instruction byte matches the former global assembly block.

After building an isolated kernel, boot it with:

```
tests/hypervisor/run-vm --arch x86_64 --kernel-dir /path/to/kernel
tests/hypervisor/run-vm --arch aarch64 --kernel-dir /path/to/kernel
```

The guest reports whether VT-x was available. An absent `/dev/hypervisor`
checks boot integration and native syscalls, without claiming VM-entry
coverage. When available, it creates five VMs, checks all guest GPRs across
IO/HLT exits and closes each session. `--require-vmx` requires that execution
marker and selects QEMU KVM with host VMX enabled. Use it on an x86 Linux host
with accessible `/dev/kvm` and nested VT-x enabled. The local macOS ARM host's
x86 QEMU TCG setup exercises the unavailability path.

On a host with usable VT-x and interrupt-window controls, add `--require-irq`.
This requires guest execution through an STI shadow, real-mode interrupt
delivery and IRET, plus retry after an EPT violation during delivery. The host
policy checks run with `v -cc cc test kernel/x86/vmxinterrupt` and cover all
256 vector encodings, masking and activity states, failed entries and
interrupted vectoring.

Use `--require-vcpus` on an x86 KVM host with nested VT-x to require the
two-vCPU execution marker. The hardware fixture runs both vCPUs on one
shared EPT. The first writes a byte into guest RAM and halts. The second
reads that byte, emits it on port `0xe9`, and halts. It checks the separate
entry and register state and the legacy commands for vCPU 0.

Use `--require-exit-details` on an x86 KVM host with nested VT-x to require
the detailed exit execution marker. The hardware fixture emulates an
unmapped byte read on direct vCPU 0 and indexed vCPU 1. It checks the EPT
reason, qualification and both guest addresses, supplies a byte to each
guest, and checks that the following I/O and HLT exits clear both addresses.
`v -cc cc test kernel/x86/vmxexit` exercises the VMCS field selection and
read failure paths with synthetic exits.

The maintained guest fixture is `guestfixture/core.v`. Its 15 assertions and
failure line numbers remain those of the original independent C fixture.
`tests/hypervisor/host-test --state-dir /new/isolated/directory`
compares both versions under ASan/UBSan in 19 success/failure cases. The host
model checks the complete public ABI sequence and all 15 register values for
each of five VMs; its Darwin ARM variadic entry uses an instruction-only native
adapter. These model checks complement the native guest checks and do not
claim physical VMX execution.

## Experimental Linux KVM descriptors

Follow the [descriptor ABI test instructions](../../docs/kvm.md#validation)
to boot the V fixture with `experimental_kvm` and `hv_memory_fixture`.
This exercises the Linux ioctl interface with guest entry disabled.

## Guest memory and session lifetime

Build an isolated x86 kernel and run the V controller:

```
make -C /path/to/isolated/kernel ARCH=x86_64 \
  VFLAGS='-d hv_memory_selftest -d hv_memory_fixture'
tests/hypervisor/run-memory /path/to/isolated/kernel /path/to/new/state
```

The opt-in early kernel test uses the real PMM before other CPUs or the
scheduler start. It checks sizes from one byte through 4 GiB, page rounding,
zeroed frames, EPT flags, unaligned copies across 4 KiB, 2 MiB and 1 GiB
boundaries, overflow refusal and idempotent teardown. It injects allocation
failures at root, directory, leaf-table, RAM and FPU allocation boundaries and
measures exact physical free bytes after rollback and 100 eight-vCPU lifetimes.
Every VMCS, FPU, EPT table and frame allocation of a one-page eight-vCPU guest
is individually failed to verify partial ownership cleanup.

The test-only device uses the same allocation path and keeps VM entry disabled.
The V guest creates a 4 GiB VM and checks high-offset I/O and shared mappings
across directory boundaries through the public API. It forces a second VM's
allocation to return `ENOMEM`, retries on the same descriptor and verifies
that the first VM's memory survived. It also checks 100 eight-vCPU sessions,
size limits, independent register banks and pending interrupt slots,
shared mappings after final close and fork, concurrent CREATE_VM, ordinary-user
denial and rejection of private and out-of-bounds mappings. Its test-only
interrupt capability qualifies discovery, invalid requests, pending-slot
protection and retention after failed RUN. The detailed exit ABI checks
capability discovery, direct and indexed errors, and preservation of the
output buffer when guest entry is refused. It warms the workload and waits
eight seconds past deferred retirement before comparing live slab counts.
The controller owns a 5 GiB QEMU TCG guest and retains the ISO, fixture, serial
transcript and SHA-256 receipt in the new state directory. It copies the input
kernel before preparing the ISO. Production kernels enable neither tag;
their device still requires a successful hardware VM-entry self-test.

## External interrupt qualification, 2026-12-01

Isolated builds used `0ecab55c7a6c96f6f7a46b4a1dd733e76ffcc4f3` plus the
external-interrupt change, V `675daad` and QEMU 11.1.3. Production x86-64 TCG
and AArch64 HVF guests passed the unavailable-device boot check. The x86-64
fixture passed capability discovery, queue validation and pending-slot retention
when `RUN` was refused. It also passed the 1 GiB allocator and 100-session
memory checks. The AArch64 guest objects were linked with musl GCC because
the local Clang sysroot lacked GCC startup objects.

The host policy, public ABI, 19-case sanitizer comparison, 7,680-case VMX
control model and assembly checks passed. The hardware-required runner selected
KVM and reported that the local QEMU build lacked that accelerator. Physical
VMX delivery and interrupted-vectoring retry await a nested-VT-x run.

Kernel images, guest fixtures, ISO images, transcripts and checksums are
retained in `~/.local/state/vinix/section17-vmx-irq-20261201/`.

## 4 GiB memory qualification, 2026-12-07

The isolated x86-64 build used `1b3143227cc5f161e1e2bb286bb3aa1e1b7157c2`
plus the 4 GiB change, V `05e6af6` and QEMU 11.1.3. The 5 GiB TCG run passed
4 GiB allocation and zeroing, EPT directory-boundary copies, injected rollback,
high-offset public I/O and directory-spanning shared mappings. Under physical
memory pressure a second allocation returned `ENOMEM`, a smaller retry worked
on the same descriptor, and the first VM retained its data.

All 100 user sessions passed, including shared mapping lifetime, concurrent
creation and ordinary-user denial. Live slab counts increased by at most three
objects in any class, within the four-object tolerance. The kernel self-test
verified exact physical free bytes after rollback and teardown. The production
x86-64 TCG and AArch64 HVF kernels passed the unavailable-device boot check
with both memory fixture tags disabled. The AArch64 guest fixture linked with
musl GCC. Host checks passed the public ABI, interrupt policy, 19-case sanitizer
comparison and the 7,680-case VMX control model with assembly inspection.

The controller ran with `VFLAGS=-nocache` to work around the local V module
cache build failure. All three ISO kernels matched their pinned ELFs. The
receipt, transcripts, ISOs and checksums are retained in
`~/.local/state/vinix/section17-vm-memory.Vmqm1W/`. Hardware entry with the
larger memory layout needs a host with nested VT-x or physical Intel hardware.

## Indexed vCPU qualification, 2026-12-07

The x86-64 kernel used `6c4df27d0` plus the indexed vCPU patch, V `8f00b73`
and QEMU 11.1.3. The 5 GiB TCG fixture restored exact physical free bytes
after every injected rollback and 100 eight-vCPU kernel lifetimes. After
100 public sessions and the retirement grace period, the largest growth in
a live slab class was three objects. The eight register banks and interrupt
slots stayed independent, and direct ioctls accessed vCPU 0. The 4 GiB memory
and `ENOMEM` retry checks also passed.

The production x86-64 TCG and AArch64 HVF boots passed the absent-device
check. Host checks passed the public ABI, interrupt policy, the 19-case
sanitizer comparison and 7,680 VMX control cases. The `--require-vcpus`
runner selected KVM, which the local x86 QEMU build lacks. Two-vCPU guest
execution remains to be qualified on a host exposing VT-x.

All three boot ISOs contained the expected kernel and fixture init bytes.
Decoding their compressed copies reproduced the tested ISO hashes. The
46-entry manifest, exact ISOs, build logs, serial transcripts and receipt
are in `~/.local/state/vinix/section17-vcpus.TpP9lZ`. `SHA256SUMS` verified
with SHA-256
`1e580f462792196c00dd325f4783405860cdc1e8651fd462860af4cd0bc20fce`.

## Detailed EPT exit qualification, 2026-12-07

The production and memory-fixture x86-64 kernels used `9dcbb2088` plus
the detailed exit patch, V `8f00b73` and QEMU 11.1.3. The VMCS field
model, public wire layout and 19-case legacy sanitizer comparison passed.
The 5 GiB TCG fixture passed direct and indexed ioctl validation with guest
entry disabled. The production TCG boot passed the absent-device check.
The hardware-required runner selected KVM, which the host QEMU build
lacks. The device-read execution marker needs a host exposing nested VT-x.

The pinned kernels, exact ISOs, source patch, transcripts and receipts are
in `~/.local/state/vinix/section17-vmx-exit.sdg9F9/vmx-exit-details.tar.zst`.
Restoring the archive verified all 185 file hashes. The archive SHA-256 is
`ce40e8a99b7a42c206ea018ddc3e1806e6451207e6d76761530e65d7bd53c3b2`.
