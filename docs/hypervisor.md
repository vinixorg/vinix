# Intel VT-x hypervisor

This is Vinix's native hardware virtualization backend. It exposes the
Vinix-specific `/dev/hypervisor` API, separate from the opt-in [Linux KVM
descriptor ABI](kvm.md). Neither interface currently supports QEMU's KVM
accelerator. For running Vinix as a guest
under Linux KVM, see [Virtualization and KVM support](virtualization.md).

Vinix enables Intel VT-x on every x86_64 CPU during SMP bring-up. If the CPU,
firmware, or outer hypervisor does not provide VMX, Vinix logs the reason and
continues booting normally. On supported systems an EPT-backed real-mode guest
is run as a boot-time self-test before `/dev/hypervisor` is registered.

The initial interface intentionally targets small firmware, boot-loader, and
device-model experiments. Each VM can have up to eight vCPUs and 4 GiB of
shared guest RAM, backed by separate 4 KiB physical pages and a four-level EPT.
Sizes are rounded up to a page. Creation returns `ENOMEM` if the allocation
would run into the kernel's critical page reserve or VM setup cannot finish.
An allocation failure releases partial RAM and vCPU state and allows another
create request on the same descriptor.
Guest execution stops for `HLT`, I/O,
CPUID, external interrupts, EPT faults, and the other architectural VM exits;
userspace decides how to emulate each exit.

## Userspace API

Include `<vinix/hypervisor.h>`, open `/dev/hypervisor` once per VM, then:

1. Check `VINIX_HV_GET_API_VERSION`.
2. Pass `struct vinix_hv_create` to `VINIX_HV_CREATE_VM`.
3. Load guest bytes with `write(2)` or a shared `mmap(2)` of the descriptor.
4. Set the initial RIP, RSP, and RFLAGS with `VINIX_HV_SET_ENTRY`.
5. Set general registers if needed with `VINIX_HV_SET_REGISTERS`.
6. Call `VINIX_HV_RUN` and emulate the returned `struct vinix_hv_exit`.
7. For an emulated instruction, pass its length to `VINIX_HV_ADVANCE_RIP`
   before running again. Decode the length when the exit does not supply it.

Guest memory supports unaligned reads/writes across physical-page boundaries.
Only shared mappings within the rounded RAM size are accepted; private mappings
return `EINVAL`. A mapping retains the VM after its last descriptor is closed,
including across fork. Concurrent creation on one session returns `EBUSY`.

The VM and its pages are released after the final descriptor or mapping is
closed. When that release occurs under a kernel spinlock, the existing
maintenance reaper owns cleanup after its five-second retirement grace; a
large RAM tree is not freed under the caller's pagemap lock. VMCS ownership is
cleared after every exit, so a vCPU may resume on a different scheduler CPU.
The backend requires INVEPT support and flushes EPT translations before each
entry, including migration and reuse of an old EPT root's physical page.

### Detailed EPT exits

Check for `VINIX_HV_CAP_EXIT_DETAILS` in `VINIX_HV_GET_CAPABILITIES`, then
pass a writable `struct vinix_hv_exit_details` to `VINIX_HV_RUN_DETAILS`.
The same command can go through `VINIX_HV_VCPU` with the index and payload
address. The `exit` member contains the API v1 exit fields. The
`raw_reason` member includes the Intel reason flags, including
`VINIX_HV_EXIT_ENTRY_FAILURE` when set.

For EPT violations and misconfigurations, `VINIX_HV_EXIT_ADDRESS_PHYSICAL`
marks the guest physical address. An EPT violation also returns a guest
linear address when the exit qualification marks it valid. In that case
`VINIX_HV_EXIT_ADDRESS_LINEAR` is set. Inspect the flags because an address
of zero can be valid. Fields with clear flags contain zero. An EPT violation
can arise from a paging-structure access, so inspect the exit qualification
before treating the access as device MMIO. Decode any instruction you emulate
and advance RIP by its decoded length. [Intel SDM Volume 3C, §28.2.3](https://cdrdv2-public.intel.com/789585/326019-sdm-vol-3c.pdf#page=102)

Run the emulated device-read fixture on an x86 KVM host exposing nested VT-x
with `tests/hypervisor/run-vm --arch x86_64 --require-exit-details`.

### Multiple vCPUs

Check for `VINIX_HV_CAP_MULTI_VCPU` in `VINIX_HV_GET_CAPABILITIES`. Pass
`struct vinix_hv_create_vcpus` to `VINIX_HV_CREATE_VM_VCPUS` with the RAM
size, a vCPU count from 1 through `VINIX_HV_MAX_VCPUS`, and a zero reserved
field. All vCPUs are created before the VM is published. Each vCPU owns
its VMCS, general registers, FPU state and pending interrupt slot. File I/O
and mappings still refer to the same guest RAM for the whole VM.

For an indexed operation, pass `struct vinix_hv_vcpu` to `VINIX_HV_VCPU`.
Set `vcpu` to a zero-based index, `reserved` to zero, `request` to an existing
register, entry, run, advance or interrupt command, and `argument` to the
address of that command's normal payload. Invalid indices or reserved fields
return `EINVAL`. Other nested commands return `ENOTTY`. The direct API v1
commands address vCPU 0 and `VINIX_HV_CREATE_VM` creates one vCPU.

Userspace sets each vCPU's entry and schedules it. Operation serialization is
per vCPU. An in-kernel interrupt controller and AP startup by SIPI remain
open.

### External interrupts

`VINIX_HV_GET_CAPABILITIES` returns a bitmask directly, even before VM creation.
When `VINIX_HV_CAP_EXTERNAL_INTERRUPT` is set, pass a pointer to a `uint32_t`
vector in the range 0–255 to `VINIX_HV_QUEUE_INTERRUPT` on a created VM.
Earlier API v1 kernels may return `ENOTTY` for the capability query. A kernel
without usable interrupt-window controls returns `EOPNOTSUPP` for queue requests.
Each vCPU has one pending slot. Queueing another vector returns `EBUSY` and
preserves the original vector. Queue requests serialize with `RUN` and take
effect on a subsequent entry.

On `RUN`, the backend injects a pending vector when guest IF is set and there
is no STI or MOV SS/POP SS interrupt shadow. If blocked, the guest can run
until it reports `VINIX_HV_EXIT_INTERRUPT_WINDOW`. At that exit, call `RUN`
again without advancing RIP. Other exits can occur while the interrupt is
pending. Failed entries and exits during delivery retain the vector for
retry. After successful delivery, the slot is available for a new vector.
Each entry programs the VMCS from the current slot. Hardware dispatch uses
the guest's interrupt table, so the VMM must install the table and handler first.
See [Intel SDM Volume 3C, chapters 26–28](https://cdrdv2-public.intel.com/825750/326019-sdm-vol-3c.pdf).

These controls deliver maskable external interrupts to the existing vCPU.
Userspace supplies the vector selection, timing, HLT scheduling and device
emulation. An interrupt controller, NMI and SIPI remain open.

The [memory checks](../tests/hypervisor/README.md) boot the production allocator
with a test-only device that disables VM entry. They exercise 4 GiB allocation,
I/O and shared mappings across EPT directory boundaries, and rollback under
memory pressure. Real VM entry requires Intel VMX hardware or a host exposing
nested VT-x.

This example executes an `OUT 0xe9, AL` followed by `HLT`:

```c
#include <fcntl.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <vinix/hypervisor.h>

int main(void) {
    static const uint8_t guest[] = {
        0xba, 0xe9, 0x00,       /* mov dx, 0xe9 */
        0xb0, 0x56,             /* mov al, 'V' */
        0xee,                   /* out dx, al */
        0xf4                    /* hlt */
    };
    int fd = open("/dev/hypervisor", O_RDWR);
    struct vinix_hv_create create = { .memory_size = 64 * 1024 };
    struct vinix_hv_entry entry = { .rip = 0x1000, .rsp = 0x8000, .rflags = 2 };
    struct vinix_hv_exit exit;

    if (fd < 0 || ioctl(fd, VINIX_HV_GET_API_VERSION) != VINIX_HV_API_VERSION)
        return 1;
    if (ioctl(fd, VINIX_HV_CREATE_VM, &create) ||
        lseek(fd, 0x1000, SEEK_SET) < 0 ||
        write(fd, guest, sizeof(guest)) != sizeof(guest) ||
        ioctl(fd, VINIX_HV_SET_ENTRY, &entry))
        return 1;

    for (;;) {
        if (ioctl(fd, VINIX_HV_RUN, &exit))
            return 1;
        if (exit.reason == VINIX_HV_EXIT_HLT)
            break;
        if (exit.reason != VINIX_HV_EXIT_IO)
            return 1;
        if (ioctl(fd, VINIX_HV_ADVANCE_RIP, &exit.instruction_length))
            return 1;
    }
    close(fd);
    return 0;
}
```

AMD SVM, ARM virtualization and a complete device model remain open.
