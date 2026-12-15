#!/usr/bin/env bash
# Stage Ruby for the Vinix aarch64 userland from Alpine's musl packages.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${VINIX_RUBY_BUILD_DIR:-$SCRIPT_DIR/build-aarch64-ruby}"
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
work=$(mktemp -d "$BUILD_DIR/.alpine-ruby.XXXXXX")
trap 'rm -rf "$work"' EXIT
STAGING="$work/staging"

for repository in main community; do
    index="${repository}_APKINDEX.tar.gz"
    if [ -f "$DOWNLOADS/$index" ]; then
        cp "$DOWNLOADS/$index" "$work/$index"
    else
        echo "  fetching ${repository} index"
        curl -fL --retry 3 -o "$work/$index" \
            "$ALPINE_MIRROR/$repository/$ALPINE_ARCH/APKINDEX.tar.gz"
    fi
done

# Ruby itself, common developer tools, and the libraries used by its native
# standard-library extensions (OpenSSL, Psych, Fiddle, readline and GDBM).
PKGS=(
    ruby
    ruby-libs
    ruby-bundler
    ruby-rake
    ca-certificates
    gmp
    libucontext
    yaml
    libffi
    libgcc
    libcrypto3
    libssl3
    zlib
    gdbm
    readline
    ncurses-libs
    ncurses-terminfo-base
)

echo "=== selecting curated Ruby packages for $ALPINE_ARCH ==="
"$SCRIPT_DIR/build-support/alpine-resolve" \
    --exact-packages --with-apk-identities \
    --signed-index main "$work/main_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    --signed-index community "$work/community_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    "${PKGS[@]}" > "$work/packages-with-identities"
cut -f1,2 "$work/packages-with-identities" > "$work/packages"

mkdir "$work/archives"
while IFS=$'\t' read -r repository filename; do
    archive="$work/archives/$filename"
    if [ -f "$DOWNLOADS/$filename" ]; then
        cp "$DOWNLOADS/$filename" "$archive"
    else
        echo "  downloading $filename"
        curl -fL --retry 3 -o "$archive" \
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

mkdir -p "$STAGING/root"
install -m644 "$SCRIPT_DIR/tests/ruby/smoke.rb" "$STAGING/root/ruby-smoke.rb"

# Make absolute package symlinks self-contained in the staging tree.
find "$STAGING" -type l | while IFS= read -r link; do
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

if [ ! -x "$STAGING/usr/bin/ruby" ]; then
    echo 'missing staged Ruby interpreter' >&2
    exit 1
fi

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" \
    stage ruby "$STAGING" "$ALPINE_ARCH" "$ALPINE_MIRROR" "$work/packages" "$work/archives"

if "$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/publish-alpine-layer.v" \
    ruby "$BUILD_DIR" "$work"; then
    :
else
    status=$?
    if [ "$status" -eq 75 ]; then
        # Publication could not restore a prior file. Retain its private copy.
        trap - EXIT
    fi
    exit "$status"
fi

echo
echo "staged: $(du -sh "$PUBLISHED_STAGING" | cut -f1)"
echo "packages: $(wc -l < "$BUILD_DIR/packages" | tr -d ' ')"
echo "interpreter: $(ls -l "$PUBLISHED_STAGING"/usr/bin/ruby* | head -3)"
