#!/usr/bin/env bash
# Cross-compile static OpenSSL 3 libraries for the Windows Niya build.
#
# Requirements: zig (tested with 0.17.1), perl, make, curl, tar and a SHA-256 tool.
# Output: <output-dir>/libssl.a, <output-dir>/libcrypto.a, <output-dir>/LICENSE.txt

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPENSSL_VERSION="${OPENSSL_VERSION:-3.5.10}"
OPENSSL_SHA256="${OPENSSL_SHA256:-809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03}"
ARCH="x64"
OUTPUT_DIR=""

usage() {
    cat <<'USAGE'
Usage: scripts/build_openssl_windows.sh [--arch x64|arm64] [--output-dir DIR]

Build static OpenSSL 3 libraries for Windows using Zig's MinGW target.

Options:
  --arch x64|arm64    Target architecture (default: x64)
  --output-dir DIR    Output directory (default: dist/openssl-windows-<arch>)
  -h, --help          Show this help

Environment:
  OPENSSL_VERSION     OpenSSL version to download (default: 3.5.10)
  OPENSSL_SHA256      Expected SHA-256 of the source tarball
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --arch)
            [ $# -ge 2 ] || { echo "error: --arch requires a value" >&2; exit 2; }
            ARCH="$2"
            shift 2
            ;;
        --output-dir)
            [ $# -ge 2 ] || { echo "error: --output-dir requires a value" >&2; exit 2; }
            OUTPUT_DIR="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "error: unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "$ARCH" in
    x64)
        ZIG_TARGET="x86_64-windows-gnu"
        OPENSSL_TARGET="mingw64"
        ;;
    arm64)
        ZIG_TARGET="aarch64-windows-gnu"
        OPENSSL_TARGET="niya-mingwarm64"
        ;;
    *)
        echo "error: unsupported arch '$ARCH' (use x64 or arm64)" >&2
        exit 2
        ;;
esac

for tool in zig perl make curl tar; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "error: $tool not found on PATH" >&2
        exit 1
    fi
done

if [ -z "$OUTPUT_DIR" ]; then
    OUTPUT_DIR="$ROOT_DIR/dist/openssl-windows-$ARCH"
fi
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/niya-openssl-XXXXXX")"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "Downloading OpenSSL $OPENSSL_VERSION"
archive="$WORK_DIR/openssl.tar.gz"
curl --fail --show-error --silent --location --retry 2 --max-time 180 \
    "https://www.openssl.org/source/openssl-$OPENSSL_VERSION.tar.gz" --output "$archive"
if command -v sha256sum >/dev/null 2>&1; then
    printf '%s  %s\n' "$OPENSSL_SHA256" "$archive" | sha256sum -c -
else
    printf '%s  %s\n' "$OPENSSL_SHA256" "$archive" | shasum -a 256 -c -
fi

mkdir -p "$WORK_DIR/src"
tar -xzf "$archive" -C "$WORK_DIR/src" --strip-components=1

if [ "$ARCH" = "arm64" ]; then
    # OpenSSL's MinGW configs only cover x86; add an AArch64 target using the
    # existing mingw-common base and the Windows ARM64 COFF perlasm scheme.
    cat > "$WORK_DIR/src/Configurations/99-niya-windows-arm64.conf" <<'EOF'
my %targets = (
    "niya-mingwarm64" => {
        inherit_from     => [ "mingw-common" ],
        sys_id           => "MINGW64",
        bn_ops           => add("SIXTY_FOUR_BIT"),
        asm_arch         => "aarch64",
        uplink_arch      => "armv8",
        perlasm_scheme   => "win64",
        shared_rcflag    => "--target=pe-aarch64",
        multilib         => "64",
    },
);
EOF
fi

export ZIG_TARGET WORK_DIR
cat > "$WORK_DIR/zig-cc" <<'EOF'
#!/bin/sh
exec zig cc -target "$ZIG_TARGET" "$@"
EOF
cat > "$WORK_DIR/zig-ar" <<'EOF'
#!/bin/sh
exec zig ar "$@"
EOF
cat > "$WORK_DIR/zig-ranlib" <<'EOF'
#!/bin/sh
exec zig ranlib "$@"
EOF
chmod +x "$WORK_DIR/zig-cc" "$WORK_DIR/zig-ar" "$WORK_DIR/zig-ranlib"

cd "$WORK_DIR/src"
CC="$WORK_DIR/zig-cc" AR="$WORK_DIR/zig-ar" RANLIB="$WORK_DIR/zig-ranlib" \
    ./Configure "$OPENSSL_TARGET" no-shared no-module no-tests --prefix="$WORK_DIR/install" >/dev/null

jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
make -j"$jobs" build_libs AR="$WORK_DIR/zig-ar" RANLIB="$WORK_DIR/zig-ranlib" >/dev/null

test -f libssl.a
test -f libcrypto.a
test -f LICENSE.txt

cp libssl.a libcrypto.a LICENSE.txt "$OUTPUT_DIR/"
echo "Built static OpenSSL libraries in $OUTPUT_DIR"
