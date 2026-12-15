#!/usr/bin/env bash
# Stage a native AArch64 QEMU system emulator and UEFI firmware for Vinix.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${VINIX_QEMU_SYSTEM_BUILD_DIR:-$SCRIPT_DIR/build-aarch64-qemu-system}"
DOWNLOADS="$BUILD_DIR/downloads"
PUBLISHED_STAGING="$BUILD_DIR/staging"
ALPINE_MIRROR="${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine/v3.21}"
ALPINE_ARCH=aarch64
ALPINE_KEY="$SCRIPT_DIR/build-support/alpine-keys/alpine-devel@lists.alpinelinux.org-616ae350.rsa.pub"
ALPINE_KEY_SHA256=d11f6b21c61b4274e182eb888883a8ba8acdbf820dcc7a6d82a7d9fc2fd2836d

for tool in curl openssl tar; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "missing build tool: $tool" >&2
        exit 1
    }
done

mkdir -p "$DOWNLOADS"
work=$(mktemp -d "$BUILD_DIR/.alpine-qemu-system.XXXXXX")
trap 'rm -rf "$work"' EXIT
STAGING="$work/staging"

for repository in main community; do
    index="${repository}_APKINDEX.tar.gz"
    if [ -f "$DOWNLOADS/$index" ]; then
        cp "$DOWNLOADS/$index" "$work/$index"
    else
        echo "  fetching ${repository} index"
        curl -fsSL --retry 3 -o "$work/$index" \
            "$ALPINE_MIRROR/$repository/$ALPINE_ARCH/APKINDEX.tar.gz"
    fi
done

"$SCRIPT_DIR/build-support/alpine-resolve" \
    --with-apk-identities \
    --signed-index main "$work/main_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    --signed-index community "$work/community_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    qemu-system-aarch64 qemu-img libx11 > "$work/packages-with-identities"
cut -f1,2 "$work/packages-with-identities" > "$work/packages"

mkdir "$work/archives"
while IFS=$'\t' read -r repository filename; do
    archive="$work/archives/$filename"
    if [ -f "$DOWNLOADS/$filename" ]; then
        cp "$DOWNLOADS/$filename" "$archive"
    else
        echo "  downloading $filename"
        curl -fsSL --retry 3 -o "$archive" \
            "$ALPINE_MIRROR/$repository/$ALPINE_ARCH/$filename"
    fi
done < "$work/packages"

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" verify-packages \
    "$ALPINE_ARCH" "$work/packages-with-identities" "$work/archives" "$work/payloads" \
    "$ALPINE_KEY" "$ALPINE_KEY_SHA256"

mkdir "$STAGING"
while IFS=$'\t' read -r _ filename; do
    echo "  extracting $filename"
    tar xzf "$work/payloads/$filename.tar.gz" -C "$STAGING"
done < "$work/packages"

# Vinix's loader opens DT_NEEDED objects without following symlinks.
for directory in "$STAGING/lib" "$STAGING/usr/lib"; do
    [ -d "$directory" ] || continue
    find "$directory" -type l | while IFS= read -r link; do
        target="$(readlink "$link")"
        case "$target" in
            /*) real="$STAGING$target" ;;
            *) real="$(dirname "$link")/$target" ;;
        esac
        if [ -f "$real" ]; then
            rm "$link"
            cp "$real" "$link"
        fi
    done
done

for binary in qemu-system-aarch64 qemu-img; do
    if [ ! -x "$STAGING/usr/bin/$binary" ]; then
        echo "QEMU layer is missing $binary" >&2
        exit 1
    fi
done

# Alpine packages QEMU's UEFI descriptor, but not the firmware images it
# references. Copy the host QEMU firmware into the runtime layer.
find_firmware() {
    local name="$1" candidate
    for candidate in \
        "$SCRIPT_DIR/boot-image/$name" \
        /opt/homebrew/share/qemu/"$name" \
        /usr/local/share/qemu/"$name" \
        /usr/share/qemu/"$name"; do
        if [ -f "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}
FIRMWARE_CODE="${VINIX_QEMU_FIRMWARE_CODE:-$(find_firmware edk2-aarch64-code.fd || true)}"
FIRMWARE_VARS="${VINIX_QEMU_FIRMWARE_VARS:-$(find_firmware edk2-arm-vars.fd || true)}"
if [ ! -f "$FIRMWARE_CODE" ] || [ ! -f "$FIRMWARE_VARS" ]; then
    echo "AArch64 QEMU UEFI firmware is missing; install host QEMU or set" >&2
    echo "VINIX_QEMU_FIRMWARE_CODE and VINIX_QEMU_FIRMWARE_VARS." >&2
    exit 1
fi
firmware_mode=bundled
if [ -n "${VINIX_QEMU_FIRMWARE_CODE:-}" ] || [ -n "${VINIX_QEMU_FIRMWARE_VARS:-}" ]; then
    firmware_mode=explicit
fi
"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/stage-qemu-firmware.v" \
    "$STAGING" "$FIRMWARE_CODE" "$FIRMWARE_VARS" "$firmware_mode"
install -m755 "$SCRIPT_DIR/build-support/qemu-system/vinix-qemu" \
    "$STAGING/usr/bin/vinix-qemu"
install -m755 "$SCRIPT_DIR/build-support/qemu-system/vinix-qemu-desktop" \
    "$STAGING/usr/bin/vinix-qemu-desktop"

# The desktop's Xvfb host needs a fixed-size RFB client. Compile it against
# the same AArch64 X11 sysroot used by the desktop instead of pulling in a
# larger toolkit with its own window resizing and graphics stack.
X11_SYSROOT="${VINIX_X11_SYSROOT:-$SCRIPT_DIR/build-aarch64-x11/sysroot}"
GCCLIB="$(find "$SCRIPT_DIR/build-aarch64-userland/staging/usr/lib/gcc/aarch64-alpine-linux-musl" \
    -mindepth 1 -maxdepth 1 -type d 2>/dev/null | LC_ALL=C sort | tail -n1 || true)"
CLANG="${VINIX_QEMU_CLANG:-/opt/homebrew/opt/llvm/bin/clang}"
if [ ! -x "$CLANG" ]; then
    CLANG="$(command -v clang || true)"
fi
if [ -z "$CLANG" ] || [ -z "$GCCLIB" ] || \
   [ ! -f "$X11_SYSROOT/usr/include/X11/Xlib.h" ] || \
   [ ! -f "$X11_SYSROOT/usr/lib/libX11.so" ]; then
    echo "AArch64 X11 sysroot or cross compiler is missing; build the X11 layer first." >&2
    exit 1
fi
"$SCRIPT_DIR/build-support/compile-v-module" \
    "$SCRIPT_DIR/build-support/qemu-system/vnccore" \
    "$work/vinix-vnc-window.c" --arch arm64
"$CLANG" --target=aarch64-linux-musl --sysroot="$X11_SYSROOT" \
    --gcc-install-dir="$GCCLIB" -static-libgcc -O2 -Wall -Wextra -Werror \
    -Wno-unused-function -Wno-unused-label -Wno-unused-parameter \
    -I"$X11_SYSROOT/usr/include" \
    "$work/vinix-vnc-window.c" \
    -fuse-ld=lld -L"$X11_SYSROOT/usr/lib" -L"$X11_SYSROOT/lib" \
    -Wl,-rpath-link,"$X11_SYSROOT/usr/lib" \
    -Wl,-rpath-link,"$X11_SYSROOT/lib" \
    -lX11 -lxcb -o "$STAGING/usr/bin/vinix-vnc-window"

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" \
    stage qemu-system "$STAGING" "$ALPINE_ARCH" "$ALPINE_MIRROR" "$work/packages" "$work/archives"

if "$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/publish-alpine-layer.v" \
    qemu-system "$BUILD_DIR" "$work"; then
    :
else
    status=$?
    if [ "$status" -eq 75 ]; then
        # Publication could not restore a prior file. Retain its private copy.
        trap - EXIT
    fi
    exit "$status"
fi

echo "staged QEMU: $(du -sh "$PUBLISHED_STAGING" | cut -f1)"
