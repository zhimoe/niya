#!/bin/sh
# Install a prebuilt Niya release on macOS or Linux.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/zhimoe/niya/main/install.sh | sh
#
# Environment variables:
#   NIYA_VERSION       Release tag to install, for example 1.0.2 or v1.0.2.
#   NIYA_INSTALL_DIR   Directory that receives the niya binary (default: ~/.local/bin).
#   NIYA_RELEASES_URL  Release base URL (default: https://github.com/zhimoe/niya/releases).

set -eu

REPOSITORY="zhimoe/niya"
RELEASES_URL="${NIYA_RELEASES_URL:-https://github.com/${REPOSITORY}/releases}"
INSTALL_DIR="${NIYA_INSTALL_DIR:-${HOME:-}/.local/bin}"

fail() {
    printf 'niya: %s\n' "$*" >&2
    exit 1
}

need() {
    command -v "$1" > /dev/null 2>&1 || fail "required command not found: $1"
}

need curl
need tar
need awk
need uname

[ -n "${HOME:-}" ] || fail "HOME is not set; pass NIYA_INSTALL_DIR explicitly"
[ -n "$INSTALL_DIR" ] || fail "NIYA_INSTALL_DIR is empty"

case "$(uname -s)" in
    Darwin) platform="macos" ;;
    Linux) platform="linux" ;;
    *)
        fail "unsupported operating system: $(uname -s). Download a package from ${RELEASES_URL}/latest"
        ;;
esac

case "$(uname -m)" in
    x86_64 | amd64)
        arch="x64"
        ;;
    arm64 | aarch64)
        if [ "$platform" = "linux" ]; then
            fail "Linux arm64 packages are not published. Build from source: https://github.com/${REPOSITORY}#build-from-source"
        fi
        # macOS releases are x64 only; Apple Silicon runs them through Rosetta 2.
        arch="x64"
        printf 'niya: no native macOS arm64 package yet; installing the x64 build (Rosetta 2 required)\n' >&2
        ;;
    *)
        fail "unsupported architecture: $(uname -m)"
        ;;
esac

if [ "$platform" = "macos" ]; then
    asset="niya-macos-${arch}"
else
    asset="niya-linux-${arch}.tar.gz"
fi

if [ -n "${NIYA_VERSION:-}" ]; then
    tag="$NIYA_VERSION"
    case "$tag" in
        v*) ;;
        *) tag="v$tag" ;;
    esac
else
    latest_url=$(curl --fail --show-error --silent --location \
        --retry 2 --max-time 30 \
        --output /dev/null --write-out '%{url_effective}' \
        "${RELEASES_URL}/latest") ||
        fail "could not resolve the latest release from ${RELEASES_URL}/latest"
    tag="${latest_url##*/}"
    [ -n "$tag" ] || fail "could not determine the latest release tag"
fi

workdir=$(mktemp -d "${TMPDIR:-/tmp}/niya.XXXXXX")
cleanup() {
    rm -rf "$workdir"
}
trap cleanup EXIT HUP INT TERM

download_url="${RELEASES_URL}/download/${tag}/${asset}"
printf 'niya: downloading %s\n' "$download_url"
curl --fail --show-error --silent --location --retry 2 --max-time 300 \
    --output "$workdir/$asset" "$download_url" ||
    fail "could not download $asset for $tag"
curl --fail --show-error --silent --location --retry 2 --max-time 60 \
    --output "$workdir/SHA256SUMS" "${RELEASES_URL}/download/${tag}/SHA256SUMS" ||
    fail "could not download SHA256SUMS for $tag"

expected=$(awk -v name="$asset" '
    {
        path = $NF
        sub(/^.*\//, "", path)
        sub(/^\*/, "", path)
        sub(/\r$/, "", path)
        if (path == name) {
            print $1
            exit
        }
    }
' "$workdir/SHA256SUMS")
[ -n "$expected" ] || fail "$asset is not listed in SHA256SUMS for $tag"

if command -v sha256sum > /dev/null 2>&1; then
    actual=$(sha256sum "$workdir/$asset" | awk '{print $1}')
else
    need shasum
    actual=$(shasum -a 256 "$workdir/$asset" | awk '{print $1}')
fi
[ "$actual" = "$expected" ] || fail "checksum verification failed for $asset"

if [ "$platform" = "macos" ]; then
    binary="$workdir/$asset"
    chmod 0755 "$binary" || fail "could not mark $asset executable"
else
    mkdir -p "$workdir/unpack"
    tar -xzf "$workdir/$asset" -C "$workdir/unpack" ||
        fail "could not extract $asset"
    binary="$workdir/unpack/niya"
fi
[ -f "$binary" ] || fail "$asset does not contain an executable niya binary"

if ! "$binary" --version > /dev/null 2>&1; then
    if [ "$platform" = "macos" ] && [ "$(uname -m)" = "arm64" ]; then
        fail "the x64 binary could not run. Install Rosetta 2 with 'softwareupdate --install-rosetta', or build from source."
    fi
    if [ "$platform" = "linux" ]; then
        fail "the downloaded binary could not run. Linux packages require glibc 2.28+ and OpenSSL 3."
    fi
    fail "the downloaded binary could not run on this system"
fi

mkdir -p "$INSTALL_DIR" || fail "could not create $INSTALL_DIR"
target="$INSTALL_DIR/niya"
staged="$INSTALL_DIR/.niya.$$"
cp "$binary" "$staged" || fail "could not write to $INSTALL_DIR"
chmod 0755 "$staged" || fail "could not mark $staged executable"
mv -f "$staged" "$target" || {
    rm -f "$staged"
    fail "could not replace $target"
}

printf 'niya: installed %s to %s\n' "$("$target" --version)" "$target"
case ":${PATH:-}:" in
    *":${INSTALL_DIR}:"*) ;;
    *)
        printf 'niya: add %s to PATH, for example:\n' "$INSTALL_DIR"
        printf '  export PATH="%s:$PATH"\n' "$INSTALL_DIR"
        ;;
esac
