#!/usr/bin/env bash
# Stage MobileVLCKit (libVLC, LGPL-2.1+) into YouMod.bundle so the tweak can
# dlopen it at runtime, the same way FFmpegKit is staged. Pinned release,
# checksum-verified; only the arm64 slice of the device framework is kept.
set -euo pipefail

STAGING="${1:?usage: stage-vlckit.sh <THEOS_STAGING_DIR>}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="3.7.2"
ARCHIVE_NAME="MobileVLCKit-${VERSION}-3e42ae47-79128878.tar.xz"
URL="https://download.videolan.org/pub/cocoapods/prod/${ARCHIVE_NAME}"
SHA256="77b867667e5e62aa4062e71b7a4f76a0e2f505425916091c0eb0f94d9ad4af80"
CACHE_ROOT="${YOUMOD_VLCKIT_CACHE_DIR:-$ROOT/.cache/vlckit}"
FRAMEWORK_CACHE="$CACHE_ROOT/MobileVLCKit.framework"
MARKER="$CACHE_ROOT/.youmod-vlckit-${VERSION}"

info() { printf '\033[36m==>\033[0m %s\n' "$*"; }
die()  { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

if [[ ! -f "$MARKER" || ! -f "$FRAMEWORK_CACHE/MobileVLCKit" \
      || ! -f "$FRAMEWORK_CACHE/Info.plist" || ! -f "$CACHE_ROOT/COPYING-VLCKit.txt" ]]; then
  info "fetching MobileVLCKit $VERSION (LGPL-2.1+, download.videolan.org)"
  mkdir -p "$CACHE_ROOT"
  TMP="$(mktemp -d "$CACHE_ROOT/download.XXXXXX")"
  trap 'rm -rf "$TMP"' EXIT
  curl --fail --silent --show-error --location --retry 3 "$URL" -o "$TMP/$ARCHIVE_NAME"
  if command -v sha256sum >/dev/null 2>&1; then
    echo "$SHA256  $TMP/$ARCHIVE_NAME" | sha256sum -c - >/dev/null || die 'MobileVLCKit checksum verification failed'
  else
    echo "$SHA256  $TMP/$ARCHIVE_NAME" | shasum -a 256 -c - >/dev/null || die 'MobileVLCKit checksum verification failed'
  fi
  SLICE="MobileVLCKit-binary/MobileVLCKit.xcframework/ios-arm64_armv7_armv7s/MobileVLCKit.framework"
  tar -xJf "$TMP/$ARCHIVE_NAME" -C "$TMP" "$SLICE" "MobileVLCKit-binary/COPYING.txt"
  rm -rf "$FRAMEWORK_CACHE"
  mv "$TMP/$SLICE" "$FRAMEWORK_CACHE"
  cp "$TMP/MobileVLCKit-binary/COPYING.txt" "$CACHE_ROOT/COPYING-VLCKit.txt"
  # Thin the fat binary to arm64 (the tweak is arm64-only): drop armv7/armv7s.
  python3 - "$FRAMEWORK_CACHE/MobileVLCKit" <<'PYEOF'
import struct, sys
path = sys.argv[1]
data = open(path, 'rb').read()
magic, count = struct.unpack('>II', data[:8])
assert magic == 0xCAFEBABE, 'not a fat binary'
for i in range(count):
    cpu, _sub, offset, size, _align = struct.unpack('>IIIII', data[8 + i * 20:28 + i * 20])
    if cpu == 0x0100000C:  # CPU_TYPE_ARM64
        open(path, 'wb').write(data[offset:offset + size])
        break
else:
    raise SystemExit('no arm64 slice in MobileVLCKit')
PYEOF
  chmod +x "$FRAMEWORK_CACHE/MobileVLCKit"
  rm -rf "$FRAMEWORK_CACHE/Headers" "$FRAMEWORK_CACHE/PrivateHeaders" \
         "$FRAMEWORK_CACHE/Modules" "$FRAMEWORK_CACHE/_CodeSignature"
  touch "$MARKER"
  info "cached MobileVLCKit $VERSION arm64 ($(du -sh "$FRAMEWORK_CACHE" | cut -f1))"
else
  info "using cached MobileVLCKit $VERSION"
fi

BUNDLE="$(find "$STAGING" -type d -name 'YouMod.bundle' -print -quit 2>/dev/null || true)"
[[ -n "$BUNDLE" ]] || die "no YouMod.bundle under $STAGING"

info "staging MobileVLCKit into ${BUNDLE#$STAGING}"
rm -rf "$BUNDLE/MobileVLCKit.framework"
cp -R "$FRAMEWORK_CACHE" "$BUNDLE/MobileVLCKit.framework"
cp "$CACHE_ROOT/COPYING-VLCKit.txt" "$BUNDLE/COPYING-VLCKit.txt"
if command -v ldid >/dev/null 2>&1; then
  ldid -S "$BUNDLE/MobileVLCKit.framework/MobileVLCKit" || echo "warning: ldid failed, signer must re-sign MobileVLCKit"
fi
info "staged MobileVLCKit.framework ($(du -sh "$BUNDLE/MobileVLCKit.framework" | cut -f1))"
