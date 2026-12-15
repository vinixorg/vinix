#!/usr/bin/env bash
# Stage OpenJDK (JDK plus its full JRE) for the Vinix aarch64 userland.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${VINIX_JAVA_BUILD_DIR:-$SCRIPT_DIR/build-aarch64-java}"
DOWNLOADS="$BUILD_DIR/downloads"
PUBLISHED_STAGING="$BUILD_DIR/staging"

# Pin the Alpine branch and OpenJDK major version. The signed index selects
# the exact package versions for a cold build or retained download cache.
ALPINE_MIRROR="${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine/v3.24}"
ALPINE_ARCH=aarch64
ALPINE_KEY="$SCRIPT_DIR/build-support/alpine-keys/alpine-devel@lists.alpinelinux.org-616ae350.rsa.pub"
ALPINE_KEY_SHA256=d11f6b21c61b4274e182eb888883a8ba8acdbf820dcc7a6d82a7d9fc2fd2836d
OPENJDK_PACKAGE=openjdk25-jdk
JAVA_HOME=/usr/lib/jvm/java-25-openjdk

for tool in curl openssl tar; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "missing build tool: $tool" >&2
        exit 1
    fi
done

mkdir -p "$DOWNLOADS"
work=$(mktemp -d "$BUILD_DIR/.alpine-java.XXXXXX")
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

echo "=== resolving $OPENJDK_PACKAGE for $ALPINE_ARCH ==="
"$SCRIPT_DIR/build-support/alpine-resolve" \
    --with-apk-identities \
    --signed-index main "$work/main_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    --signed-index community "$work/community_APKINDEX.tar.gz" "$ALPINE_KEY" "$ALPINE_KEY_SHA256" \
    "$OPENJDK_PACKAGE" ca-certificates-bundle > "$work/packages-with-identities"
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

mkdir -p "$STAGING/root" "$STAGING/usr/bin" "$STAGING/etc/profile.d"
install -m644 "$SCRIPT_DIR/tests/java/VinixJavaSmoke.java" \
    "$STAGING/root/VinixJavaSmoke.java"
install -m755 "$SCRIPT_DIR/tests/java/smoke.sh" \
    "$STAGING/root/java-smoke.sh"

# Alpine normally creates the architecture-independent Java trust store from
# its Mozilla certificate package in an apk trigger. Raw APK extraction does
# not execute triggers, so produce the same JKS input explicitly and keep the
# package's standard $JAVA_HOME/lib/security/cacerts symlink usable.
"$SCRIPT_DIR/build-support/java-cacerts" \
    "$STAGING/usr/share/ca-certificates/mozilla" \
    "$STAGING/etc/ssl/certs/java/cacerts"

# java-common normally creates these alternatives from apk maintainer scripts.
# This overlay extracts APK payloads without executing scripts, so publish the
# JDK commands explicitly. Relative aliases remain valid after the tree is
# merged into the initramfs.
for command_path in "$STAGING$JAVA_HOME/bin/"*; do
    [ -x "$command_path" ] || continue
    command_name=$(basename "$command_path")
    ln -sf "../lib/jvm/java-25-openjdk/bin/$command_name" \
        "$STAGING/usr/bin/$command_name"
done

cat > "$STAGING/etc/profile.d/java.sh" <<'EOF'
export JAVA_HOME=/usr/lib/jvm/java-25-openjdk
export PATH="$JAVA_HOME/bin:$PATH"
EOF

# Vinix's dynamic loader currently opens shared objects without following
# aliases. Materialize library links, but retain command and JVM-directory
# aliases such as /usr/bin/java and $JAVA_HOME/jre.
find "$STAGING/lib" "$STAGING/usr/lib" -type l -name '*.so*' 2>/dev/null | \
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

for binary in java javac jar; do
    if [ ! -x "$STAGING/usr/bin/$binary" ]; then
        echo "missing staged Java binary: $binary" >&2
        exit 1
    fi
done
if [ ! -f "$STAGING$JAVA_HOME/lib/server/libjvm.so" ]; then
    echo "missing staged HotSpot server VM" >&2
    exit 1
fi
if [ ! -s "$STAGING/etc/ssl/certs/java/cacerts" ]; then
    echo "missing staged Java CA trust store" >&2
    exit 1
fi

"$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/alpine-provenance.v" \
    stage java "$STAGING" "$ALPINE_ARCH" "$ALPINE_MIRROR" "$work/packages" "$work/archives"

if "$SCRIPT_DIR/build-support/run-v-tool.sh" "$SCRIPT_DIR/build-support/publish-alpine-layer.v" \
    java "$BUILD_DIR" "$work"; then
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
echo "java home: $JAVA_HOME"
