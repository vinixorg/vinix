#!/usr/bin/env bash
# Deploy the amd64 Vinix ISO alongside Linux on a 64-bit UEFI ThinkPad.
set -euo pipefail

root="$(cd "$(dirname "$0")" && pwd)"
usage() {
    cat <<'EOF'
Usage:
  ./deploy-to-thinkpad.sh inspect USER@HOST /dev/DISK
  ./deploy-to-thinkpad.sh install ADMIN@HOST /dev/DISK DISK_UUID AMD64_ISO ISO_SHA256
  ./deploy-to-thinkpad.sh bundle AMD64_ISO ISO_SHA256 NEW_DIRECTORY

Inspect is read-only. Install requires sudo on the target and uses the largest
aligned unallocated region on the selected GPT disk. It leaves the existing
OS first in the UEFI boot order and does not reboot.
EOF
}

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

ssh_target() {
    ssh -o StrictHostKeyChecking=yes -o ConnectTimeout=10 "$@"
}

make_bundle() {
    local iso="$1" digest="$2" out="$3" actual compiler
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || die 'Supply the amd64 ISO SHA-256.'
    iso="$(cd "$(dirname "$iso")" && pwd)/$(basename "$iso")"
    actual="$(shasum -a 256 < "$iso")"
    [[ "${actual%% *}" = "$digest" ]] || die 'The ISO SHA-256 does not match.'
    mkdir -m 700 -- "$out"
    xorriso -abort_on FAILURE -osirrox on -indev "$iso" \
        -extract /EFI/BOOT/BOOTX64.EFI "$out/BOOTX64.EFI" \
        -extract /boot/install-disk.gz "$out/install-disk.gz" \
        -extract /boot/initramfs.tar.gz "$out/initramfs.tar.gz"

    . "$root/build-support/find-v.sh"
    compiler="${CC_AMD64:-x86_64-linux-musl-gcc}"
    if [ "$(uname -sm)" = 'Linux x86_64' ]; then
        compiler="${CC_AMD64:-cc}"
    elif [ -x /opt/homebrew/opt/musl-cross/bin/"$compiler" ]; then
        compiler=/opt/homebrew/opt/musl-cross/bin/"$compiler"
    fi
    "$V" -os linux -arch amd64 -gc none -cc "$compiler" -ldflags -static \
        -path "$root/kernel/sysdisk|@vlib|@vmodules" -o "$out/install" "$root/tools/thinkpad-deploy"
    rm -- "$out/BOOTX64.EFI"
    (cd "$out" && shasum -a 256 install install-disk.gz initramfs.tar.gz > SHA256SUMS)
}

case "${1:---help}" in
    --help|-h) usage; exit 0 ;;
    inspect) [ "$#" -eq 3 ] || die "$(usage)" ;;
    install) [ "$#" -eq 6 ] || die "$(usage)" ;;
    bundle) [ "$#" -eq 4 ] || die "$(usage)" ;;
    *) die "$(usage)" ;;
esac

if [ "$1" != bundle ]; then
    host="$2"
    disk="$3"
    [[ "$host" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*@[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] ||
        die 'Use USER@HOST for the SSH destination.'
    [[ "$disk" =~ ^/dev/[a-zA-Z0-9_]+$ ]] || die 'Use a whole-disk path such as /dev/nvme0n1.'
fi

if [ "$1" = inspect ]; then
    ssh_target "$host" "set -e; uname -sm; cat /sys/class/dmi/id/product_version; \
        lsblk -b -o PATH,TYPE,SIZE,START,LOG-SEC,PTTYPE,PTUUID,PARTLABEL,MOUNTPOINTS '$disk'; \
        efibootmgr"
    exit
fi

work="$(mktemp -d /tmp/vinix-thinkpad.XXXXXXXX)"
remote=''
connected=0
cleanup() {
    if [ -n "$remote" ]; then
        ssh_target -S "$work/ssh" -o BatchMode=yes "$host" "rm -rf -- '$remote'" </dev/null || true
    fi
    if [ "$connected" -eq 1 ]; then
        ssh_target -S "$work/ssh" -O exit "$host" >/dev/null 2>&1 || true
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$1" = bundle ]; then
    [ ! -e "$4" ] && [ ! -L "$4" ] || die 'Choose a new bundle directory.'
    make_bundle "$2" "$3" "$work/bundle"
    mkdir -m 700 -- "$4"
    cp -p "$work/bundle/"* "$4/"
    exit
fi

uuid="$4"
[[ "$uuid" =~ ^[0-9a-fA-F-]{36}$ ]] || die 'Supply the GPT disk UUID from inspect.'
make_bundle "$5" "$6" "$work/bundle"
ssh_target -M -S "$work/ssh" -o ServerAliveInterval=15 -Nf "$host"
connected=1
remote="$(ssh_target -S "$work/ssh" "$host" 'mktemp -d /var/tmp/vinix-thinkpad.XXXXXXXX')"
[[ "$remote" =~ ^/var/tmp/vinix-thinkpad\.[a-zA-Z0-9]+$ ]] || {
    remote=''
    die 'Invalid remote temporary directory.'
}
scp -o StrictHostKeyChecking=yes -o ConnectTimeout=10 -o "ControlPath=$work/ssh" \
    "$work/bundle/"* "$host:$remote/"
ssh_target -S "$work/ssh" -t "$host" "cd '$remote' && sha256sum -c SHA256SUMS && \
    sudo flock -n /run/vinix-thinkpad-deploy.lock \
    '$remote/install' '$disk' '$uuid' '$remote'"
