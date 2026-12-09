#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "usage: verify-artifacts.sh YTKACE.dylib [YTKACE_YouTube.ipa]" >&2
  exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DYLIB="$1"
test -f "$DYLIB"

if command -v lipo >/dev/null 2>&1; then
  INFO="$(lipo -info "$DYLIB")"
elif command -v llvm-lipo >/dev/null 2>&1; then
  INFO="$(llvm-lipo -info "$DYLIB")"
else
  INFO=""
fi

if [[ -n "$INFO" ]]; then
  [[ "$INFO" == *arm64* ]]
fi

if command -v otool >/dev/null 2>&1; then
  DEPS="$(otool -L "$DYLIB")"
  [[ "$DEPS" != *CydiaSubstrate* ]]
  [[ "$DEPS" != *MobileSubstrate* ]]
fi

if [[ $# -eq 2 ]]; then
  IPA="$2"
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
  unzip -q "$IPA" -d "$WORK"
  APP="$(find "$WORK/Payload" -mindepth 1 -maxdepth 1 -type d -name '*.app' -print -quit)"
  test -n "$APP"
  test ! -e "$APP/Frameworks/CydiaSubstrate.framework"
  test -f "$APP/Frameworks/YTKACE.dylib"
  test -f "$APP/YTKACE.bundle/Licenses/COPYING.x264"
  test -f "$APP/YTKACE.bundle/Licenses/COPYING.LAME"
  test -f "$APP/YTKACE.bundle/Licenses/COPYING.GPLv2"

  EXECUTABLE="$(
    python3 - "$APP/Info.plist" <<'PY'
import plistlib
import sys
with open(sys.argv[1], "rb") as handle:
    print(plistlib.load(handle)["CFBundleExecutable"])
PY
  )"
  test -x "$APP/$EXECUTABLE"
  while IFS= read -r binary; do
    if [[ ! -x "$binary" ]]; then
      echo "Missing executable permission: $binary" >&2
      exit 1
    fi
  done < <(python3 "$ROOT/Tools/list_macho.py" "$APP")
  LOADS="$(python3 "$ROOT/Tools/macho_inject.py" "$APP/$EXECUTABLE" --list)"
  [[ "$LOADS" == *'@rpath/YTKACE.dylib'* ]]
fi

echo "verified"
