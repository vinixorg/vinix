#!/usr/bin/env bash
# Stage a native development environment for the Vinix aarch64 userland.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${VINIX_DEVELOPER_TOOLS_BUILD_DIR:-$SCRIPT_DIR/build-aarch64-developer-tools}"
DOWNLOADS="$BUILD_DIR/downloads"
PUBLISHED_STAGING="$BUILD_DIR/staging"

ALPINE_MIRROR="${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine/v3.21}"
ALPINE_ARCH=aarch64
ALPINE_KEY="$SCRIPT_DIR/build-support/alpine-keys/alpine-devel@lists.alpinelinux.org-616ae350.rsa.pub"
ALPINE_KEY_SHA256=d11f6b21c61b4274e182eb888883a8ba8acdbf820dcc7a6d82a7d9fc2fd2836d

for tool in curl openssl tar; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "missing build tool: $tool" >&2
        exit 1
    fi
done

mkdir -p "$DOWNLOADS"
work=$(mktemp -d "$BUILD_DIR/.alpine-developer-tools.XXXXXX")
retain_work=false
cleanup() {
    if [ "$retain_work" = true ]; then
        echo "Developer tools workspace retained at $work" >&2
    else
        rm -rf "$work"
    fi
}
trap cleanup EXIT
mkdir "$work/archives"
STAGING="$work/staging"

snapshot_download() {
    local name="$1" destination="$2" url="$3"
    local cached="$DOWNLOADS/$name"
    if [ -e "$cached" ] || [ -L "$cached" ]; then
        if [ ! -f "$cached" ] || [ -L "$cached" ]; then
            echo "ERROR: cached developer tools input is not a regular file: $cached" >&2
            return 1
        fi
        cp "$cached" "$destination"
    else
        echo "  fetching $name"
        curl -fsSL --retry 3 -o "$destination" "$url"
    fi
}

for repository in main community; do
    index="${repository}_APKINDEX.tar.gz"
    snapshot_download "$index" "$work/$index" \
        "$ALPINE_MIRROR/$repository/$ALPINE_ARCH/APKINDEX.tar.gz"
done

# Keep this explicit: it is both the image manifest and the user-facing set of
# tools Vinix promises. Dependencies (including Perl/Python runtimes and all
# shared libraries) are resolved from the pinned Alpine release above.
ROOT_PACKAGES=(
    autoconf
    automake
    bash
    ca-certificates-bundle
    cmake
    coreutils
    diffutils
    file
    findutils
    gdb
    git
    grep
    libtool
    m4
    make
    meson
    patch
    pkgconf
    radare2
    samurai
    sed
    strace
    tar
    tmux
    xz
)

echo "=== resolving native developer tools for $ALPINE_ARCH ==="
"$SCRIPT_DIR/build-support/alpine-resolve" \
    --with-apk-identities \
    --signed-index main "$work/main_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    --signed-index community "$work/community_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    "${ROOT_PACKAGES[@]}" > "$work/packages-with-identities"
cut -f1,2 "$work/packages-with-identities" > "$work/packages"

# Check any legacy selection against the authenticated snapshot before using
# it to replace the stage. Only the signed indexes supply package identities.
for repository in main community; do
    name="${repository}_APKINDEX"
    legacy="$DOWNLOADS/$name"
    if [ -f "$legacy" ] && ! tar xOf "$work/$name.tar.gz" APKINDEX | cmp -s "$legacy" -; then
        echo "ERROR: signed developer tools index differs from the prior $repository selection" >&2
        exit 1
    fi
done

while IFS=$'\t' read -r repository filename; do
    snapshot_download "$filename" "$work/archives/$filename" \
        "$ALPINE_MIRROR/$repository/$ALPINE_ARCH/$filename"
done < "$work/packages"

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" verify-packages \
    "$ALPINE_ARCH" "$work/packages-with-identities" "$work/archives" "$work/payloads" \
    "$ALPINE_KEY" "$ALPINE_KEY_SHA256"

mkdir "$STAGING"
while IFS=$'\t' read -r _ filename; do
    echo "  extracting $filename"
    tar xzf "$work/payloads/$filename.tar.gz" -C "$STAGING"
done < "$work/packages"

mkdir -p "$STAGING/root"
install -m755 "$SCRIPT_DIR/tests/developer-tools/smoke.sh" \
    "$STAGING/root/developer-tools-smoke.sh"
"$SCRIPT_DIR/build-support/python-smoke" --arch aarch64 \
    --output "$STAGING/root/python3-smoke"

# Several GNU packages still install compatibility commands in /bin. The base
# image has BusyBox applet symlinks there, and a plain overlay copy would follow
# those destination links and overwrite BusyBox itself. Keep bash in /bin, move
# real GNU commands to /usr/bin, and let the base image retain its applets.
mkdir -p "$STAGING/usr/bin"
for entry in "$STAGING/bin/"*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    name=$(basename "$entry")
    [ "$name" = bash ] && continue
    if [ -f "$entry" ] && [ ! -L "$entry" ]; then
        rm -f "$STAGING/usr/bin/$name"
        mv "$entry" "$STAGING/usr/bin/$name"
    else
        rm -f "$entry"
    fi
done

# Vinix's dynamic loader currently needs shared-object aliases to be regular
# files. Preserve command aliases such as ninja -> samu and automake -> 1.17.
find "$STAGING/lib" "$STAGING/usr/lib" -type l 2>/dev/null | \
while IFS= read -r link; do
    target=$(readlink "$link")
    case "$target" in
        /*) real="$STAGING$target" ;;
        *)  real="$(dirname "$link")/$target" ;;
    esac
    if [ -f "$real" ]; then
        rm "$link"
        cp "$real" "$link"
    fi
done

for binary in autoconf automake cmake diff file find gdb git grep \
    libtool m4 make meson ninja patch pkg-config r2 rabin2 radare2 sed strace \
    tar tmux xz; do
    if [ ! -x "$STAGING/usr/bin/$binary" ] \
        && [ ! -x "$STAGING/bin/$binary" ]; then
        echo "missing staged binary: $binary" >&2
        exit 1
    fi
done
if [ ! -x "$STAGING/bin/bash" ]; then
    echo "missing staged binary: bash" >&2
    exit 1
fi

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" \
    stage developer-tools "$STAGING" "$ALPINE_ARCH" "$ALPINE_MIRROR" \
    "$work/packages" "$work/archives"

# Keep the previous files available for recovery if publication is interrupted.
retain_work=true
if "$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/publish-alpine-layer.v" \
    developer-tools "$BUILD_DIR" "$work"; then
    retain_work=false
else
    status=$?
    if [ "$status" -ne 75 ] && [ "$status" -lt 128 ]; then
        retain_work=false
    fi
    exit "$status"
fi

echo
echo "staged: $(du -sh "$PUBLISHED_STAGING" | cut -f1)"
echo "packages: $(wc -l < "$BUILD_DIR/packages" | tr -d ' ')"
