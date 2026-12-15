#!/usr/bin/env bash
# Stage Firefox ESR and its Linux/aarch64 (or x86_64) runtime for Vinix.
#
# Firefox's widgets are Gecko/XUL, but its Linux window-system glue is GTK 3.
# We use Alpine's musl build and package GTK as an ordinary userspace library;
# no GTK code or ABI is implemented in the Vinix kernel or native desktop.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# VINIX_ARCH=x86_64 stages the same layer for amd64; scripts/build-firefox-amd64.sh
# does that.
VINIX_ARCH="${VINIX_ARCH:-aarch64}"
case "$VINIX_ARCH" in
    aarch64)
        ARCH_DIR=aarch64
        ALPINE_KEY_ID=616ae350
        ALPINE_KEY_SHA256=d11f6b21c61b4274e182eb888883a8ba8acdbf820dcc7a6d82a7d9fc2fd2836d
        ;;
    x86_64)
        ARCH_DIR=amd64
        ALPINE_KEY_ID=6165ee59
        ALPINE_KEY_SHA256=207e4696d3c05f7cb05966aee557307151f1f00217af4143c1bcaf33b8df733f
        ;;
    *) echo "ERROR: unsupported VINIX_ARCH: $VINIX_ARCH" >&2; exit 1 ;;
esac
BUILD_DIR="${VINIX_FIREFOX_BUILD_DIR:-$SCRIPT_DIR/build-$ARCH_DIR-firefox}"
DOWNLOADS="$BUILD_DIR/downloads"
PUBLISHED_STAGING="$BUILD_DIR/staging"
ALPINE_KEY="$SCRIPT_DIR/build-support/alpine-keys/alpine-devel@lists.alpinelinux.org-$ALPINE_KEY_ID.rsa.pub"

ALPINE_MIRROR="${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}"
# Alpine 3.24 links Firefox against Scudo, whose allocator VM contract is not
# implemented by Vinix yet. 3.22 carries the same Firefox 140 ESR generation
# with the normal musl allocator, so keep the compatibility bundle on it.
ALPINE_BRANCH="${ALPINE_BRANCH:-v3.22}"
ALPINE_REPOSITORY="${ALPINE_MIRROR%/}/$ALPINE_BRANCH"
ALPINE_ARCH="$VINIX_ARCH"
FIREFOX_PACKAGE="${VINIX_FIREFOX_PACKAGE:-firefox-esr}"

BRANCH_KEY="$(printf '%s' "$ALPINE_BRANCH" | tr '/:' '__')"

mkdir -p "$DOWNLOADS"
work=$(mktemp -d "$BUILD_DIR/.alpine-firefox.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/indexes" "$work/archives"
STAGING="$work/staging"
RESOLVED="$work/resolved-packages.txt"

snapshot_download() {
    local destination="$1" url="$2" message="$3"
    local cached="$DOWNLOADS/${destination##*/}"
    if [ -e "$cached" ] || [ -L "$cached" ]; then
        if [ ! -f "$cached" ]; then
            echo "ERROR: cached Firefox input is not a regular file: $cached" >&2
            return 1
        fi
        cp "$cached" "$destination"
    else
        echo "  $message"
        curl -fsSL --retry 3 -o "$destination" "$url"
    fi
}

# Rebuild from authenticated inputs even when every download is cached. The
# legacy staging key and unpacked indexes carry no authentication evidence.
echo "=== staging $FIREFOX_PACKAGE for Vinix/$ALPINE_ARCH ==="
for repository in main community; do
    index="${BRANCH_KEY}_${repository}_APKINDEX.tar.gz"
    snapshot_download "$work/indexes/$index" \
        "$ALPINE_REPOSITORY/$repository/$ALPINE_ARCH/APKINDEX.tar.gz" \
        "fetching $ALPINE_BRANCH/$repository package index"
done

# Firefox itself does not depend on a font package or the system TLS bundle,
# although a useful browser needs both. The resolver follows the full runtime
# closure, including GTK/X11, media codecs and their shared-library providers.
"$SCRIPT_DIR/build-support/alpine-resolve" \
    --with-apk-identities \
    --signed-index main "$work/indexes/${BRANCH_KEY}_main_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    --signed-index community "$work/indexes/${BRANCH_KEY}_community_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    "$FIREFOX_PACKAGE" ca-certificates font-dejavu > "$work/packages-with-identities"
cut -f1,2 "$work/packages-with-identities" > "$RESOLVED"
while IFS=$'\t' read -r repository filename; do
    snapshot_download "$work/archives/$filename" \
        "$ALPINE_REPOSITORY/$repository/$ALPINE_ARCH/$filename" "downloading $filename"
done < "$RESOLVED"

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" verify-packages \
    "$ALPINE_ARCH" "$work/packages-with-identities" "$work/archives" "$work/payloads" \
    "$ALPINE_KEY" "$ALPINE_KEY_SHA256"

mkdir "$STAGING"
while IFS=$'\t' read -r _ filename; do
    echo "  extracting $filename"
    tar xzf "$work/payloads/$filename.tar.gz" -C "$STAGING"
done < "$RESOLVED"

# Absolute library links from an APK would otherwise point into the build host.
# Materialise file links as hard links. This avoids O_NOFOLLOW limitations in
# the current Vinix VFS without putting a second 100+ MiB copy of large shared
# objects into the initramfs; Vinix's ustar unpacker preserves hard links.
find "$STAGING" -type l | while IFS= read -r link; do
    target="$(readlink "$link")"
    case "$target" in
        /*) real="$STAGING$target" ;;
        *)  real="$(dirname "$link")/$target" ;;
    esac
    if [ -f "$real" ]; then
        rm "$link"
        ln "$real" "$link"
    fi
done

mkdir -p "$STAGING/usr/bin" "$STAGING/root" "$STAGING/usr/share/vinix" \
    "$STAGING/etc/firefox/policies"
install -m755 "$SCRIPT_DIR/build-support/firefox/run-firefox" \
    "$STAGING/usr/bin/run-firefox"
install -m644 "$SCRIPT_DIR/tests/browsers/firefox-smoke.html" \
    "$STAGING/usr/share/vinix/firefox-smoke.html"
install -m644 "$SCRIPT_DIR/tests/browsers/firefox-smoke.html" \
    "$STAGING/root/firefox-smoke.html"
install -m644 "$SCRIPT_DIR/build-support/firefox/policies.json" \
    "$STAGING/etc/firefox/policies/policies.json"

# Alpine has used both directories over Firefox's lifetime. Install prefs and
# enterprise policy beside whichever application directory this APK contains.
found_app=0
for app_dir in "$STAGING/usr/lib/firefox" "$STAGING/usr/lib/firefox-esr"; do
    if [ -d "$app_dir" ]; then
        found_app=1
        mkdir -p "$app_dir/defaults/pref" "$app_dir/distribution"
        install -m644 "$SCRIPT_DIR/build-support/firefox/vinix.js" \
            "$app_dir/defaults/pref/vinix.js"
        install -m644 "$SCRIPT_DIR/build-support/firefox/policies.json" \
            "$app_dir/distribution/policies.json"
    fi
done

if [ "$found_app" -ne 1 ]; then
    echo "ERROR: the staged package has no Firefox application directory" >&2
    exit 1
fi
if [ ! -x "$STAGING/usr/bin/firefox-esr" ] && [ ! -x "$STAGING/usr/bin/firefox" ]; then
    echo "ERROR: the staged package has no Firefox launcher" >&2
    exit 1
fi

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" \
    stage firefox "$STAGING" "$ALPINE_ARCH" "$ALPINE_REPOSITORY" "$RESOLVED" "$work/archives"

if "$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/publish-alpine-layer.v" \
    firefox "$BUILD_DIR" "$work"; then
    :
else
    status=$?
    if [ "$status" -eq 75 ]; then
        # Publication could not restore a prior file. Retain its private copy.
        trap - EXIT
    fi
    exit "$status"
fi

RESOLVED="$BUILD_DIR/resolved-packages.txt"
echo
echo "staged packages: $(wc -l < "$RESOLVED" | tr -d ' ')"
echo "staged size: $(du -sh "$PUBLISHED_STAGING" | cut -f1)"
echo "manifest: $RESOLVED"
echo "launcher: /usr/bin/run-firefox"
