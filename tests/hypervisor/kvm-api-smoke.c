/* SPDX-License-Identifier: GPL-2.0-only */
/* Run inside a Vinix kernel built with -d experimental_kvm. */
#include <errno.h>
#include <fcntl.h>
#include <linux/kvm.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

_Static_assert(KVM_GET_API_VERSION == 0xae00, "version ioctl");
_Static_assert(KVM_CREATE_VM == 0xae01, "create VM ioctl");
_Static_assert(KVM_CHECK_EXTENSION == 0xae03, "extension ioctl");
_Static_assert(KVM_GET_VCPU_MMAP_SIZE == 0xae04, "mmap size ioctl");
_Static_assert(KVM_CREATE_VCPU == 0xae41, "create vCPU ioctl");
_Static_assert(KVM_SET_USER_MEMORY_REGION == 0x4020ae46, "memory ioctl");
_Static_assert(KVM_RUN == 0xae80, "run ioctl");
_Static_assert(KVM_GET_REGS == 0x8090ae81, "get registers ioctl");
_Static_assert(KVM_SET_REGS == 0x4090ae82, "set registers ioctl");
_Static_assert(sizeof(struct kvm_regs) == 144, "register layout");

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "KVM API FAIL line %d: %s (errno %d)\n", __LINE__, #x, errno); \
    return 1; \
} } while (0)
#define CHECK_ERROR(x, e) do { errno = 0; CHECK((x) == -1 && errno == (e)); } while (0)

int main(void)
{
    int kvm = open("/dev/kvm", O_RDWR | O_CLOEXEC);
    CHECK(kvm >= 0);
    CHECK(ioctl(kvm, KVM_GET_API_VERSION, 0UL) == KVM_API_VERSION);
    CHECK_ERROR(ioctl(kvm, KVM_GET_API_VERSION, 1UL), EINVAL);
    CHECK(ioctl(kvm, KVM_CHECK_EXTENSION, (unsigned long)KVM_CAP_USER_MEMORY) == 0);
    CHECK(ioctl(kvm, KVM_CHECK_EXTENSION, ~0UL) == 0);
    CHECK_ERROR(ioctl(kvm, KVM_CREATE_VCPU, 0UL), ENOTTY);
    CHECK_ERROR(ioctl(kvm, KVM_CREATE_VM, 1UL), EINVAL);
    long size = ioctl(kvm, KVM_GET_VCPU_MMAP_SIZE, 0UL);
    CHECK(size == sysconf(_SC_PAGESIZE));
    CHECK((size_t)size >= sizeof(struct kvm_run));
    int vm = ioctl(kvm, KVM_CREATE_VM, 0UL);
    CHECK(vm >= 0 && (fcntl(vm, F_GETFD) & FD_CLOEXEC));
    CHECK(close(kvm) == 0);
    CHECK_ERROR(ioctl(vm, KVM_GET_API_VERSION, 0UL), ENOTTY);
    CHECK_ERROR(ioctl(vm, KVM_CREATE_VCPU, 1UL), EINVAL);
    struct kvm_userspace_memory_region region = {0};
    CHECK_ERROR(ioctl(vm, KVM_SET_USER_MEMORY_REGION, &region), EOPNOTSUPP);
    int vcpu = ioctl(vm, KVM_CREATE_VCPU, 0UL);
    CHECK(vcpu >= 0 && (fcntl(vcpu, F_GETFD) & FD_CLOEXEC));
    CHECK_ERROR(ioctl(vm, KVM_CREATE_VCPU, 0UL), EEXIST);
    CHECK(close(vm) == 0);
    struct kvm_regs regs = {0}, got = {0};
    CHECK(ioctl(vcpu, KVM_GET_REGS, &got) == 0);
    CHECK(got.rip == 0xfff0 && got.rflags == 2);
    /* Give every 64-bit field a distinct value to detect wire-order errors. */
    uint64_t words[18];
    for (size_t i = 0; i < 18; ++i) words[i] = UINT64_C(0x1234567800000000) + i;
    memcpy(&regs, words, sizeof(regs));
    regs.rflags |= 2;
    CHECK(ioctl(vcpu, KVM_SET_REGS, &regs) == 0);
    CHECK(ioctl(vcpu, KVM_GET_REGS, &got) == 0);
    CHECK(memcmp(&regs, &got, sizeof(regs)) == 0);
    CHECK_ERROR(ioctl(vcpu, KVM_SET_REGS, 0UL), EFAULT);
    CHECK_ERROR(ioctl(vcpu, KVM_GET_REGS, 0UL), EFAULT);
    CHECK_ERROR(ioctl(vcpu, KVM_RUN, 0UL), EOPNOTSUPP);
    CHECK(mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE, MAP_PRIVATE, vcpu, 0) == MAP_FAILED);
    CHECK(mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE, MAP_SHARED, vcpu, size) == MAP_FAILED);
    struct kvm_run *run = mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE, MAP_SHARED, vcpu, 0);
    CHECK(run != MAP_FAILED);
    CHECK(run->exit_reason == 0 && run->immediate_exit == 0);
    run->immediate_exit = 1;
    struct kvm_run *alias = mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE, MAP_SHARED, vcpu, 0);
    CHECK(alias != MAP_FAILED && alias->immediate_exit == 1);
    CHECK(munmap(alias, (size_t)size) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        errno = 0;
        _exit(ioctl(vcpu, KVM_GET_REGS, &got) == -1 && errno == EIO ? 0 : 1);
    }
    int status = 0;
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(close(vcpu) == 0);
    CHECK(run->immediate_exit == 1);
    run->immediate_exit = 0;
    CHECK(munmap(run, (size_t)size) == 0);
    puts("VINIX KVM DESCRIPTOR ABI: PASS (guest execution disabled)");
    return 0;
}
