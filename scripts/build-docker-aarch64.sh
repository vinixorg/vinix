#!/usr/bin/env bash
# Stage the Docker engine, CLI, containerd and runc for the Vinix aarch64
# userland, together with an offline busybox image for the smoke test.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${VINIX_DOCKER_BUILD_DIR:-$SCRIPT_DIR/build-aarch64-docker}"
DOWNLOADS="$BUILD_DIR/downloads"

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
work=$(mktemp -d "$BUILD_DIR/.alpine-docker.XXXXXX")
retain_work=false
cleanup() {
    if [ "$retain_work" = true ]; then
        echo "Docker workspace retained at $work" >&2
    else
        rm -rf "$work"
    fi
}
trap cleanup EXIT
mkdir "$work/archives"
STAGING="$work/staging"
IMAGE_ROOT="$work/image-root"

snapshot_download() {
    local name="$1" destination="$2" url="$3"
    local cached="$DOWNLOADS/$name"
    if [ -e "$cached" ] || [ -L "$cached" ]; then
        if [ ! -f "$cached" ] || [ -L "$cached" ]; then
            echo "ERROR: cached Docker input is not a regular file: $cached" >&2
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

resolve_packages() {
    "$SCRIPT_DIR/build-support/alpine-resolve" \
        --with-apk-identities \
        --signed-index main "$work/main_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
        --signed-index community "$work/community_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
        "$@"
}

echo "=== resolving Docker for $ALPINE_ARCH ==="
resolve_packages docker-engine docker-cli containerd runc tini-static ca-certificates-bundle \
    > "$work/runtime-with-identities"
resolve_packages busybox-static > "$work/image-with-identities"

# Only signed indexes supply package identities. Check legacy unpacked indexes
# before a previously used cache can be migrated to these authenticated inputs.
for repository in main community; do
    name="${repository}_APKINDEX"
    legacy="$DOWNLOADS/$name"
    if [ -f "$legacy" ] && ! tar xOf "$work/$name.tar.gz" APKINDEX | cmp -s "$legacy" -; then
        echo "ERROR: signed Docker index differs from the prior $repository selection" >&2
        exit 1
    fi
done

LC_ALL=C sort -u "$work/runtime-with-identities" "$work/image-with-identities" \
    > "$work/provenance-with-identities"
cut -f1,2 "$work/runtime-with-identities" > "$work/packages"
cut -f1,2 "$work/image-with-identities" > "$work/image-packages"
cut -f1,2 "$work/provenance-with-identities" > "$work/provenance-packages"

while IFS=$'\t' read -r repository filename; do
    snapshot_download "$filename" "$work/archives/$filename" \
        "$ALPINE_MIRROR/$repository/$ALPINE_ARCH/$filename"
done < "$work/provenance-packages"

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" verify-packages \
    "$ALPINE_ARCH" "$work/provenance-with-identities" "$work/archives" "$work/payloads" \
    "$ALPINE_KEY" "$ALPINE_KEY_SHA256"

extract_packages() {
    local destination="$1" list="$2" filename
    mkdir "$destination"
    while IFS=$'\t' read -r _ filename; do
        echo "  extracting $filename"
        tar xzf "$work/payloads/$filename.tar.gz" -C "$destination"
    done < "$list"
}
extract_packages "$STAGING" "$work/packages"

# Vinix's dynamic loader currently needs shared-object aliases to be regular
# files. Leave command symlinks intact, but materialize library aliases.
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

for binary in dockerd docker containerd containerd-shim-runc-v2 runc; do
    if [ ! -x "$STAGING/usr/bin/$binary" ]; then
        echo "missing staged Docker component: $binary" >&2
        exit 1
    fi
done

# The smoke test must not depend on a registry, so it loads a busybox image
# assembled here from Alpine's statically linked busybox.
echo "=== assembling the offline busybox test image ==="
extract_packages "$IMAGE_ROOT" "$work/image-packages"
"$SCRIPT_DIR/build-support/make-docker-image" \
    --busybox "$IMAGE_ROOT/bin/busybox.static" \
    --output "$work/busybox-rootfs.tar"

mkdir -p "$STAGING/usr/share/vinix-docker" "$STAGING/root" \
    "$STAGING/etc/docker"
install -m644 "$work/busybox-rootfs.tar" \
    "$STAGING/usr/share/vinix-docker/busybox-rootfs.tar"
install -m755 "$SCRIPT_DIR/tests/docker/smoke.sh" "$STAGING/root/docker-smoke.sh"
install -m755 "$SCRIPT_DIR/build-support/docker/vinix-dockerd" \
    "$STAGING/usr/bin/vinix-dockerd"
install -m644 "$SCRIPT_DIR/build-support/docker/daemon.json" \
    "$STAGING/etc/docker/daemon.json"

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" \
    stage docker "$STAGING" "$ALPINE_ARCH" "$ALPINE_MIRROR" \
    "$work/provenance-packages" "$work/archives"

# Keep the previous files available for recovery if publication is interrupted.
retain_work=true
if "$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/publish-alpine-layer.v" \
    docker "$BUILD_DIR" "$work"; then
    retain_work=false
else
    status=$?
    if [ "$status" -ne 75 ] && [ "$status" -lt 128 ]; then
        retain_work=false
    fi
    exit "$status"
fi

echo
echo "staged: $(du -sh "$BUILD_DIR/staging" | cut -f1)"
echo "packages: $(wc -l < "$BUILD_DIR/packages" | tr -d ' ')"
