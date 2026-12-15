#!/usr/bin/env bash
# Stage LibreOffice and its Linux/aarch64 runtime for Vinix.
#
# LibreOffice's toolkit layer is VCL, which Alpine builds with a GTK 3 plugin
# (libreoffice-gtk). That is the same GTK the Firefox layer already qualifies,
# so the office suite runs as ordinary userspace on Vinix's hosted X11 display;
# no VCL or UNO ABI is implemented in the kernel or the native desktop.
#
# The suite also brings a UNO scripting runtime (python3) and a Qt 6 VCL plugin
# that libreoffice-common hard-depends on. Both come along in the closure; the
# launcher pins SAL_USE_VCLPLUGIN=gtk3 so the Qt plugin is never loaded.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${VINIX_LIBREOFFICE_BUILD_DIR:-$SCRIPT_DIR/build-aarch64-libreoffice}"
DOWNLOADS="$BUILD_DIR/downloads"
PUBLISHED_STAGING="$BUILD_DIR/staging"

# v3.22 is the branch the Firefox layer is on, and LibreOffice 25.2 wants the
# same ICU 76 and GTK 3 those packages carry. Mixing it with the v3.21 base
# userland is what the Firefox layer already does.
ALPINE_BRANCH="${ALPINE_BRANCH:-v3.22}"
ALPINE_MIRROR="${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}"
ALPINE_REPOSITORY="${ALPINE_MIRROR%/}/$ALPINE_BRANCH"
ALPINE_ARCH=aarch64
ALPINE_KEY="$SCRIPT_DIR/build-support/alpine-keys/alpine-devel@lists.alpinelinux.org-616ae350.rsa.pub"
ALPINE_KEY_SHA256=d11f6b21c61b4274e182eb888883a8ba8acdbf820dcc7a6d82a7d9fc2fd2836d
BRANCH_KEY="$(printf '%s' "$ALPINE_BRANCH" | tr '/:' '__')"

for tool in curl openssl tar; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "missing build tool: $tool" >&2
        exit 1
    fi
done

mkdir -p "$DOWNLOADS"
work=$(mktemp -d "$BUILD_DIR/.alpine-libreoffice.XXXXXX")
published=false
retain_work=false
cleanup() {
    if [[ $retain_work == true || ( $published == false && (
        -e "$work/staging.previous" || -L "$work/staging.previous" ||
        -e "$work/packages.previous" || -L "$work/packages.previous"
    ) ) ]]; then
        echo "LibreOffice workspace retained at $work" >&2
    else
        rm -rf "$work"
    fi
}
trap cleanup EXIT
mkdir "$work/indexes" "$work/archives"
STAGING="$work/staging"

snapshot_download() {
    local cached="$1" destination="$2" url="$3" message="$4"
    if [ -e "$cached" ] || [ -L "$cached" ]; then
        if [ ! -f "$cached" ] || [ -L "$cached" ]; then
            echo "ERROR: cached LibreOffice input is not a regular file: $cached" >&2
            return 1
        fi
        cp "$cached" "$destination"
    else
        echo "  $message"
        curl -fsSL --retry 3 -o "$destination" "$url"
    fi
}

for repository in main community; do
    index="${BRANCH_KEY}_${repository}_APKINDEX.tar.gz"
    cached="$DOWNLOADS/$index"
    # Earlier builds used branch-specific unpacked indexes and shared signed
    # archives. The authenticated content must agree with the old branch below.
    if [ ! -e "$cached" ] && [ ! -L "$cached" ] && [ -f "$DOWNLOADS/${index%.tar.gz}" ]; then
        cached="$DOWNLOADS/${repository}_APKINDEX.tar.gz"
    fi
    snapshot_download "$cached" "$work/indexes/$index" \
        "$ALPINE_REPOSITORY/$repository/$ALPINE_ARCH/APKINDEX.tar.gz" "fetching signed $repository index"
done

# Writer and Calc are the two document types the desktop opens; both sit on
# the same 311 MiB libreoffice-common, so the second one is nearly free.
# libreoffice-gtk is the VCL plugin that draws them. The extra roots are what
# an office suite needs and Alpine does not make it depend on: metric-compatible
# document fonts, a UI icon theme, and a font with wide coverage.
ROOT_PACKAGES=(
    libreoffice-writer
    libreoffice-calc
    libreoffice-gtk
    libreoffice-lang-en_us
    ttf-liberation
    font-dejavu
    adwaita-icon-theme
)

echo "=== resolving LibreOffice for Vinix/$ALPINE_ARCH ($ALPINE_BRANCH) ==="
"$SCRIPT_DIR/build-support/alpine-resolve" \
    --with-apk-identities \
    --signed-index main "$work/indexes/${BRANCH_KEY}_main_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    --signed-index community "$work/indexes/${BRANCH_KEY}_community_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    "${ROOT_PACKAGES[@]}" > "$work/packages-with-identities"
cut -f1,2 "$work/packages-with-identities" > "$work/packages"

# A migration cannot silently replace an older package selection. Only the
# signed snapshots above determine what to download and extract.
for repository in main community; do
    name="${BRANCH_KEY}_${repository}_APKINDEX"
    legacy="$DOWNLOADS/$name"
    if [ -f "$legacy" ] && ! tar xOf "$work/indexes/$name.tar.gz" APKINDEX | cmp -s "$legacy" -; then
        echo "ERROR: signed LibreOffice index differs from the prior $ALPINE_BRANCH/$repository selection" >&2
        exit 1
    fi
done

while IFS=$'\t' read -r repository filename; do
    snapshot_download "$DOWNLOADS/$filename" "$work/archives/$filename" \
        "$ALPINE_REPOSITORY/$repository/$ALPINE_ARCH/$filename" "downloading $filename"
done < "$work/packages"

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" verify-packages \
    "$ALPINE_ARCH" "$work/packages-with-identities" "$work/archives" "$work/payloads" \
    "$ALPINE_KEY" "$ALPINE_KEY_SHA256"

mkdir "$STAGING"
while IFS=$'\t' read -r _ filename; do
    echo "  extracting $filename"
    tar xzf "$work/payloads/$filename.tar.gz" -C "$STAGING"
done < "$work/packages"

# Absolute library links from an APK would otherwise point into the build host,
# and Vinix's musl loader opens shared objects with O_NOFOLLOW. Materialise file
# links as hard links; Vinix's ustar unpacker preserves them, so LibreOffice's
# several hundred shared objects are not duplicated in the image.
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

mkdir -p "$STAGING/usr/bin" "$STAGING/root" "$STAGING/usr/share/vinix"
install -m755 "$SCRIPT_DIR/build-support/libreoffice/run-libreoffice" \
    "$STAGING/usr/bin/run-libreoffice"
# A persistent /root shadows whatever the image ships there, so the document
# the launcher opens lives under /usr/share as well as in the home directory.
install -m644 "$SCRIPT_DIR/build-support/libreoffice/welcome.fodt" \
    "$STAGING/usr/share/vinix/libreoffice-welcome.fodt"
install -m644 "$SCRIPT_DIR/build-support/libreoffice/welcome.fodt" \
    "$STAGING/root/libreoffice-welcome.fodt"
mkdir -p "$STAGING/etc/libreoffice"
install -m644 "$SCRIPT_DIR/build-support/libreoffice/vinix-registrymodifications.xcu" \
    "$STAGING/etc/libreoffice/vinix-registrymodifications.xcu"

# The launcher pins the GTK 3 plugin, so a missing one is a broken image
# rather than a silent fall back to a Qt plugin that needs a KDE session.
if [ ! -x "$STAGING/usr/lib/libreoffice/program/soffice.bin" ]; then
    echo "ERROR: the staged packages have no LibreOffice program binary" >&2
    exit 1
fi
if [ ! -e "$STAGING/usr/lib/libreoffice/program/libvclplug_gtk3lo.so" ]; then
    echo "ERROR: the staged packages have no GTK 3 VCL plugin" >&2
    exit 1
fi
if [ ! -e "$STAGING/usr/lib/libreoffice/program/libswlo.so" ]; then
    echo "ERROR: the staged packages have no Writer" >&2
    exit 1
fi

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" \
    stage libreoffice "$STAGING" "$ALPINE_ARCH" "$ALPINE_REPOSITORY" "$work/packages" "$work/archives"

# Keep the workspace if the shell or publisher is interrupted during a rename.
retain_work=true
if "$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/publish-alpine-layer.v" \
    libreoffice "$BUILD_DIR" "$work"; then
    published=true
    retain_work=false
else
    status=$?
    if [ "$status" -ne 75 ] && [ "$status" -lt 128 ]; then
        retain_work=false
    fi
    exit "$status"
fi

echo
echo "staged packages: $(wc -l < "$BUILD_DIR/packages" | tr -d ' ')"
echo "staged size: $(du -sh "$PUBLISHED_STAGING" | cut -f1)"
echo "manifest: $BUILD_DIR/packages"
echo "launcher: /usr/bin/run-libreoffice"
