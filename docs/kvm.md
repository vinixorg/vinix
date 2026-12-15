# Experimental Linux KVM descriptor ABI (x86-64)

This is the first opt-in step toward Linux KVM compatibility. It does not
replace the native VT-x interface and cannot run guests yet.

Build an isolated x86-64 kernel with `VFLAGS='-d experimental_kvm'`.
The root-only `/dev/kvm` node is installed after the native hypervisor's
availability gate. Default builds and arm64 are unchanged. For descriptor
testing without VMX, combine the flag with the existing
`-d hv_memory_fixture` non-executing fixture.

## Supported Linux UAPI

| Descriptor | Operation | Behavior |
| --- | --- | --- |
| System | KVM_GET_API_VERSION | 12 |
| System | KVM_CHECK_EXTENSION | 0; no execution capabilities advertised |
| System | KVM_GET_VCPU_MMAP_SIZE | One 4 KiB page |
| System | KVM_CREATE_VM | Type zero; anonymous close-on-exec VM FD |
| VM | KVM_CREATE_VCPU | ID zero; anonymous close-on-exec vCPU FD |
| vCPU | KVM_GET_REGS, KVM_SET_REGS | Linux x86-64 register layout; staged state only |
| vCPU | mmap | Shared zero-initialized run page, offset zero |

The vCPU retains its VM resource and mappings retain the vCPU resource.
Private mappings, duplicate vCPU IDs, unsupported VM types and unknown
ioctls are rejected. VM/vCPU ioctls check the calling process and address
space identity. No user memory address is retained. This initial check must
be strengthened to a lifetime-safe address-space ownership contract before
guest memory slots or VM entry are added.

KVM_SET_USER_MEMORY_REGION and KVM_RUN return EOPNOTSUPP. There are no
synthetic guest exits or hidden fallbacks to software emulation. QEMU's KVM
accelerator remains unsupported. The mapped run page is inert; the kernel
does not consume its contents.

## Validation

Build in an isolated checkout with kernel dependencies installed. Run
the native V fixture with QEMU TCG and the non-executing memory fixture.
The host needs `x86_64-linux-musl-gcc`, QEMU with x86-64 UEFI firmware,
and the usual amd64 ISO build tools.

```sh
make -C kernel ARCH=x86_64 VFLAGS='-d experimental_kvm -d hv_memory_fixture'
sh build-support/run-v-tool.sh tests/native-guest-tools/hv-kvm-main.v kernel
```

The controller boots a temporary guest and requires the memory fixture
and descriptor test success markers. The guest checks register staging,
descriptor ownership, root-only access, shared mappings after close and
unsupported operations. It compares live slab counts across 100 lifetimes
after a warm-up and a grace period. The controller removes its temporary
files on exit. This test needs no host KVM or physical VT-x.

For an independent check against standard x86-64 Linux UAPI headers,
compile the C smoke test:

```sh
cc -std=c11 -D_GNU_SOURCE -Wall -Wextra -Werror -O2 \
  tests/hypervisor/kvm-api-smoke.c -o kvm-api-smoke
```

Run the resulting binary as root in the flagged Vinix guest (use a
Vinix-compatible libc/toolchain). It checks ioctl constants, register
round trips, FD scope and lifetime, mmap aliasing, cross-process ioctl
rejection and explicit refusal of guest execution. Compiling the test on
Linux only verifies the C source and the Linux UAPI assertions; it does
not validate Vinix's kernel implementation.

## Remaining work

- Implement memory-slot registration with address-space ownership, safe
  pinning/invalidation, bounds and concurrent unmap/remap handling.
- Connect VM and vCPU objects to the native VMX backend, including special
  registers, entry state and exit translation.
- Implement KVM_RUN and I/O completion semantics, interrupts, CPUID/MSRs,
  and report capabilities only after implementation and validation.
- Test guest execution on physical or nested VT-x and with an unmodified
  QEMU KVM accelerator.

See the [Linux KVM API](https://docs.kernel.org/virt/kvm/api.html) and
[Vinix native hypervisor](hypervisor.md).
