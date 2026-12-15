#!/usr/bin/env bash
# Build the Vinix Aquamarine backend and stage Hyprland for Vinix/aarch64.
#
# Hyprland itself comes from Alpine edge's musl package; Aquamarine is rebuilt
# with Vinix's framebuffer and console-input backend, against the exact ABI
# required by that package. The build runs on ARM64 Linux or macOS.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${VINIX_HYPRLAND_BUILD_DIR:-$SCRIPT_DIR/build-aarch64-hyprland}"
DOWNLOADS="$BUILD_DIR/downloads"
ALPINE_MIRROR="${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine/edge}"
ALPINE_ARCH=aarch64
ALPINE_KEY="$SCRIPT_DIR/build-support/alpine-keys/alpine-devel@lists.alpinelinux.org-616ae350.rsa.pub"
ALPINE_KEY_SHA256=d11f6b21c61b4274e182eb888883a8ba8acdbf820dcc7a6d82a7d9fc2fd2836d
# This older noarch package still carries Alpine's previous AArch64 signature.
CURSOR_KEY="$SCRIPT_DIR/build-support/alpine-keys/alpine-devel@lists.alpinelinux.org-58199dcc.rsa.pub"
CURSOR_KEY_SHA256=73867d92083f2f8ab899a26ccda7ef63dfaa0032a938620eda605558958a8041
AQUAMARINE_VERSION=0.12.0
AQUAMARINE_TARBALL="aquamarine-v$AQUAMARINE_VERSION.tar.gz"
AQUAMARINE_URL="https://github.com/hyprwm/aquamarine/archive/v$AQUAMARINE_VERSION/aquamarine-v$AQUAMARINE_VERSION.tar.gz"
AQUAMARINE_SHA512=14eea03cba498ed398f90933bebd987e6d3f319f5223efdeb808e194b4237486d2b05334799415930821b0e17d9478709bea8ab4f9d6c8aaf297e95f251b0b84
NPROC="${NPROC:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)}"

if [ "$(uname -m)" != aarch64 ] && [ "$(uname -m)" != arm64 ]; then
    echo "scripts/build-hyprland-aarch64.sh requires an ARM64 host" >&2
    exit 1
fi

for tool in curl openssl tar patch cmake ninja pkg-config clang clang++ ld.lld \
    file install; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "missing build tool: $tool" >&2
        exit 1
    fi
done

mkdir -p "$DOWNLOADS" "$BUILD_DIR"

if [ "$(uname -s)" = Darwin ]; then
    TARGET_CLANG="${TARGET_CLANG:-/opt/homebrew/opt/llvm/bin/clang}"
    TARGET_CLANGXX="${TARGET_CLANGXX:-/opt/homebrew/opt/llvm/bin/clang++}"
    TARGET_READELF="${TARGET_READELF:-/opt/homebrew/opt/llvm/bin/llvm-readelf}"
else
    TARGET_CLANG="${TARGET_CLANG:-$(command -v clang)}"
    TARGET_CLANGXX="${TARGET_CLANGXX:-$(command -v clang++)}"
    TARGET_READELF="${TARGET_READELF:-$(command -v readelf)}"
fi
for tool in "$TARGET_CLANG" "$TARGET_CLANGXX" "$TARGET_READELF"; do
    if [ ! -x "$tool" ]; then
        echo "missing target tool: $tool" >&2
        exit 1
    fi
done

work=$(mktemp -d "$BUILD_DIR/.alpine-hyprland.XXXXXX")
retain_work=false
cleanup() {
    if [ "$retain_work" = true ]; then
        echo "Hyprland workspace retained at $work" >&2
    else
        rm -rf "$work"
    fi
}
trap cleanup EXIT
mkdir "$work/archives"
SYSROOT="$work/sysroot"
SOURCE="$work/aquamarine-$AQUAMARINE_VERSION"
TARGET_BUILD="$work/aquamarine-build"
CUSTOM_INSTALL="$work/aquamarine-install"
STAGING="$work/staging"
AQUAMARINE_ARCHIVE="$work/archives/$AQUAMARINE_TARBALL"

snapshot_download() {
    local name="$1" destination="$2" url="$3"
    local cached="$DOWNLOADS/$name"
    if [ -e "$cached" ] || [ -L "$cached" ]; then
        if [ ! -f "$cached" ] || [ -L "$cached" ]; then
            echo "ERROR: cached Hyprland input is not a regular file: $cached" >&2
            return 1
        fi
        cp "$cached" "$destination"
    else
        echo "  fetching $name"
        curl -fsSL --retry 3 -o "$destination" "$url"
    fi
}

resolve_closure() {
    "$SCRIPT_DIR/build-support/alpine-resolve" \
        --with-apk-identities --legacy-cache "$DOWNLOADS" \
        --signed-index main "$work/main_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
        --signed-index community "$work/community_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
        "$@"
}

extract_packages() {
    local list="$1" destination="$2" filename
    mkdir "$destination"
    while IFS=$'\t' read -r _ filename; do
        echo "  extracting $filename"
        # Case-insensitive volumes cannot contain both Hyprland and hyprland.
        # Vinix starts the canonical executable, so the lowercase alias is
        # unnecessary on every host.
        tar xzf "$work/payloads/$filename.tar.gz" -C "$destination" \
            --exclude='./usr/bin/hyprland' --exclude='usr/bin/hyprland'
    done < "$list"
}

for repository in main community; do
    index="${repository}_APKINDEX.tar.gz"
    snapshot_download "$index" "$work/$index" \
        "$ALPINE_MIRROR/$repository/$ALPINE_ARCH/APKINDEX.tar.gz"
done

RUNTIME_LIST="$work/runtime-packages.txt"
BUILD_LIST="$work/build-packages.txt"
resolve_closure hyprland foot font-dejavu capitaine-cursors xkeyboard-config mesa-dri-gallium \
    > "$work/runtime-with-identities"
cut -f1,2 "$work/runtime-with-identities" > "$RUNTIME_LIST"

if ! grep -q $'community\thyprland-0.54.3-r0.apk' "$RUNTIME_LIST" || \
   ! grep -q $'community\taquamarine-0.12.0-r0.apk' "$RUNTIME_LIST"; then
    echo "Alpine edge no longer carries the tested Hyprland 0.54.3/Aquamarine 0.12 ABI pair" >&2
    echo "Update this script, the Aquamarine patch, and their version pins together." >&2
    exit 1
fi

resolve_closure musl-dev linux-headers libstdc++-dev libgcc libgcc-static \
    eudev-dev hwdata-dev hyprutils-dev hyprwayland-scanner \
    libdisplay-info-dev libinput-dev libseat-dev mesa-dev pixman-dev \
    wayland-dev wayland-protocols > "$work/build-with-identities"
cut -f1,2 "$work/build-with-identities" > "$BUILD_LIST"

LC_ALL=C sort -u "$work/runtime-with-identities" "$work/build-with-identities" \
    > "$work/selected-with-identities"
while IFS=$'\t' read -r repository filename _; do
    snapshot_download "$filename" "$work/archives/$filename" \
        "$ALPINE_MIRROR/$repository/$ALPINE_ARCH/$filename"
done < "$work/selected-with-identities"

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" verify-packages \
    "$ALPINE_ARCH" "$work/selected-with-identities" "$work/archives" "$work/payloads" \
    "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    --package-key capitaine-cursors-4-r1.apk "$CURSOR_KEY" "$CURSOR_KEY_SHA256"

snapshot_download "$AQUAMARINE_TARBALL" "$AQUAMARINE_ARCHIVE" "$AQUAMARINE_URL"
"$SCRIPT_DIR/build-support/graphics-tools/run" checksum sha512 \
    "$AQUAMARINE_ARCHIVE" "$AQUAMARINE_SHA512" 'Aquamarine archive'

echo "==> Staging the Hyprland runtime closure"
extract_packages "$RUNTIME_LIST" "$STAGING"

echo "==> Preparing the Alpine musl build sysroot"
extract_packages "$BUILD_LIST" "$SYSROOT"
ln -sf libgcc_s.so.1 "$SYSROOT/usr/lib/libgcc_s.so"

CXX_VERSION="$(basename "$(find "$SYSROOT/usr/include/c++" -mindepth 1 -maxdepth 1 -type d | head -n1)")"
CXX_ARCH_INCLUDE="$SYSROOT/usr/include/c++/$CXX_VERSION/aarch64-alpine-linux-musl"
GCC_INSTALL_DIR="$SYSROOT/usr/lib/gcc/aarch64-alpine-linux-musl/$CXX_VERSION"
if [ -z "$CXX_VERSION" ] || [ ! -d "$CXX_ARCH_INCLUDE" ] || \
   [ ! -f "$GCC_INSTALL_DIR/crtbeginS.o" ]; then
    echo "Alpine libstdc++ headers are incomplete" >&2
    exit 1
fi

tar xzf "$AQUAMARINE_ARCHIVE" -C "$work"
patch -p1 -d "$SOURCE" < "$SCRIPT_DIR/patches/aquamarine/vinix-backend.patch"

TOOLCHAIN="$work/aarch64-vinix.cmake"
# Aquamarine records source paths in assertions and debug information.
# Use one source prefix across private workspaces.
cat > "$TOOLCHAIN" <<EOF
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_SYSROOT "$SYSROOT")
set(CMAKE_C_COMPILER "$TARGET_CLANG")
set(CMAKE_C_COMPILER_TARGET aarch64-linux-musl)
set(CMAKE_CXX_COMPILER "$TARGET_CLANGXX")
set(CMAKE_CXX_COMPILER_TARGET aarch64-linux-musl)
set(CMAKE_C_FLAGS_INIT "-O2 -fPIC -D__vinix__ --gcc-install-dir=$GCC_INSTALL_DIR -ffile-prefix-map=$work=/usr/src/vinix/hyprland")
set(CMAKE_CXX_FLAGS_INIT "-O2 -fPIC -D__vinix__ --gcc-install-dir=$GCC_INSTALL_DIR -nostdinc++ -isystem $SYSROOT/usr/include/c++/$CXX_VERSION -isystem $CXX_ARCH_INCLUDE -ffile-prefix-map=$work=/usr/src/vinix/hyprland")
set(CMAKE_EXE_LINKER_FLAGS_INIT "-fuse-ld=lld --rtlib=libgcc --unwindlib=libgcc")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "-fuse-ld=lld --rtlib=libgcc --unwindlib=libgcc")
set(CMAKE_FIND_ROOT_PATH "$SYSROOT")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
EOF

echo "==> Building Aquamarine $AQUAMARINE_VERSION for Vinix"
export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
export PKG_CONFIG_LIBDIR="$SYSROOT/usr/lib/pkgconfig:$SYSROOT/usr/share/pkgconfig"
cmake -S "$SOURCE" -B "$TARGET_BUILD" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DAQUAMARINE_VINIX_BACKEND=ON \
    -DBUILD_TESTING=OFF
cmake --build "$TARGET_BUILD" -j "$NPROC"
DESTDIR="$CUSTOM_INSTALL" cmake --install "$TARGET_BUILD"

install -m755 "$CUSTOM_INSTALL/usr/lib/libaquamarine.so.$AQUAMARINE_VERSION" \
    "$STAGING/usr/lib/libaquamarine.so.$AQUAMARINE_VERSION"
ln -sf "libaquamarine.so.$AQUAMARINE_VERSION" "$STAGING/usr/lib/libaquamarine.so.11"

echo "==> Installing the Vinix session"
mkdir -p "$STAGING/usr/bin" "$STAGING/usr/share/vinix" \
    "$STAGING/root/.config/hypr" "$STAGING/root/.config/foot" \
    "$STAGING/sys/dev/char/226:0/device/drm/card0" \
    "$STAGING/sys/dev/char/226:128/device/drm/card0" \
    "$STAGING/sys/dev/char/226:128/device/drm/renderD128"
install -m755 "$SCRIPT_DIR/build-support/hyprland/start-hyprland-vinix" \
    "$STAGING/usr/bin/start-hyprland-vinix"
install -m755 "$SCRIPT_DIR/build-support/hyprland/demo.sh" \
    "$STAGING/usr/bin/hyprland-demo"
install -m644 "$SCRIPT_DIR/build-support/hyprland/hyprland.conf" \
    "$STAGING/root/.config/hypr/hyprland.conf"
install -m644 "$SCRIPT_DIR/build-support/hyprland/foot.ini" \
    "$STAGING/root/.config/foot/foot.ini"
install -m644 "$SCRIPT_DIR/tests/hyprland/smoke.sh" \
    "$STAGING/root/hyprland-smoke.sh"
chmod +x "$STAGING/root/hyprland-smoke.sh"

# Vinix's musl loader opens shared objects with O_NOFOLLOW. Materialize package
# library aliases now so dlopen and ordinary DT_NEEDED resolution both work.
find "$STAGING/lib" "$STAGING/usr/lib" -type l -name '*.so*' 2>/dev/null | while IFS= read -r link; do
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

# The complete desktop overlays its patched Asahi Mesa after this layer.  Keep
# the Alpine software renderer internally consistent for machines without an
# Asahi render node; the launcher selects this private set only for card0.
SOFTWARE_MESA="$STAGING/usr/lib/vinix-hyprland-software"
mkdir -p "$SOFTWARE_MESA/dri" "$SOFTWARE_MESA/gbm"
for soname in libEGL.so.1 libGL.so.1 libGLESv2.so.2 libgbm.so.1; do
    install -m755 "$STAGING/usr/lib/$soname" "$SOFTWARE_MESA/$soname"
done
for gallium in "$STAGING/usr/lib"/libgallium-*.so; do
    [ -f "$gallium" ] || continue
    install -m755 "$gallium" "$SOFTWARE_MESA/$(basename "$gallium")"
done
install -m755 "$STAGING/usr/lib/dri/kms_swrast_dri.so" \
    "$SOFTWARE_MESA/dri/kms_swrast_dri.so"
install -m755 "$STAGING/usr/lib/gbm/dri_gbm.so" \
    "$SOFTWARE_MESA/gbm/dri_gbm.so"

# Alpine exposes LLVM through both its versioned directory and top-level
# aliases. The only runtime consumer in this pinned closure asks for
# libLLVM.so.22.1; after materializing that SONAME the other two 168 MiB copies
# are redundant in an initramfs.
rm -rf "$STAGING/usr/lib/llvm22"
rm -f "$STAGING/usr/lib/libLLVM-22.so"

if ! "$TARGET_READELF" -d "$STAGING/usr/bin/Hyprland" | grep -q 'libaquamarine.so.11'; then
    echo "staged Hyprland does not use the Aquamarine ABI this backend provides" >&2
    exit 1
fi
if ! "$TARGET_READELF" -d "$STAGING/usr/lib/libaquamarine.so.11" | grep -q 'SONAME.*libaquamarine.so.11'; then
    echo "custom Aquamarine has the wrong SONAME" >&2
    exit 1
fi

printf '%s\n' \
    "hyprland=0.54.3-r0" \
    "aquamarine=$AQUAMARINE_VERSION vinix-framebuffer-backend" \
    "alpine=edge aarch64" \
    > "$STAGING/usr/share/vinix/hyprland"

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" \
    stage hyprland "$STAGING" "$ALPINE_ARCH" "$ALPINE_MIRROR" "$RUNTIME_LIST" "$work/archives"

# Keep the previous files available for recovery if publication is interrupted.
retain_work=true
if "$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/publish-alpine-layer.v" \
    hyprland "$BUILD_DIR" "$work"; then
    retain_work=false
else
    status=$?
    if [ "$status" -ne 75 ] && [ "$status" -lt 128 ]; then
        retain_work=false
    fi
    exit "$status"
fi

STAGING="$BUILD_DIR/staging"
echo "==> Hyprland staging ready: $STAGING"
du -sh "$STAGING"
file "$STAGING/usr/bin/Hyprland" "$STAGING/usr/lib/libaquamarine.so.11"
