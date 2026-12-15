#!/bin/sh
# Bootstrap a pinned, known-working V compiler for the Wi-Fi build.
# Refuse an existing destination; never reset/clean a user's compiler checkout.
#
# The kernel requires native-width uint support and -target-libc-headers.
# Pin the bootstrap compiler alongside V so later vc changes cannot affect
# a clean build. The local=1 make option preserves the checked-out vc.
set -eu
DEST=${1:-build-tools/v-m1-wifi}
HOST_CC=${HOST_CC:-clang}
PIN=7453bb0060f8b49fc5df4f7c75a16ee003b78db3
VC_PIN=539a96e2cd9239f14a906d34c63cac6883ee0a71
if [ -e "$DEST" ]; then
    echo "Destination already exists: $DEST (set V to its v executable instead)" >&2
    exit 1
fi
mkdir -p "$DEST"
DEST=$(CDPATH= cd -- "$DEST" && pwd)
git -C "$DEST" init
git -C "$DEST" remote add origin https://github.com/vlang/v.git
git -C "$DEST" fetch --depth=1 origin "$PIN"
git -C "$DEST" checkout --detach FETCH_HEAD
test "$(git -C "$DEST" rev-parse HEAD)" = "$PIN"
git init "$DEST/vc"
git -C "$DEST/vc" remote add origin https://github.com/vlang/vc.git
git -C "$DEST/vc" fetch --depth=1 origin "$VC_PIN"
git -C "$DEST/vc" checkout --detach FETCH_HEAD
test "$(git -C "$DEST/vc" rev-parse HEAD)" = "$VC_PIN"
# Supply Boehm before make: V's post-build tools and the Vinix host generator
# link it, and a failed detect_tcc aborts make even when the compiler itself
# built. Build the one object from V's own bundled libgc sources.
mkdir -p "$DEST/thirdparty/tcc/lib"
"$HOST_CC" -O2 -D_GNU_SOURCE -DUSE_MMAP=1 -DUSE_MUNMAP=1 \
    -DGC_THREADS=1 -DTHREAD_LOCAL_ALLOC=1 -DGC_BUILTIN_ATOMIC=1 \
    -DALL_INTERIOR_POINTERS=1 -I "$DEST/thirdparty/libgc/include" \
    -c "$DEST/thirdparty/libgc/gc.c" -o "$DEST/thirdparty/tcc/lib/gc.o"
llvm-ar rcs "$DEST/thirdparty/tcc/lib/libgc.a" "$DEST/thirdparty/tcc/lib/gc.o" \
    || ar rcs "$DEST/thirdparty/tcc/lib/libgc.a" "$DEST/thirdparty/tcc/lib/gc.o"

# env -u: an inherited VEXE/VFLAGS can redirect make's output to a different
# compiler tree. _GNU_SOURCE supplies the host's `environ` declaration.
env -u VEXE -u VFLAGS SOURCE_DATE_EPOCH=0 V_MACOS_V3_NO_FALLBACK=1 \
    CC="$HOST_CC" make -C "$DEST" local=1 VEXE="$DEST/v" \
    VFLAGS="-w -cc $HOST_CC -cflags -D_GNU_SOURCE -no-parallel"
"$DEST/v" version
printf 'Compiler ready: %s/v\n' "$DEST"
