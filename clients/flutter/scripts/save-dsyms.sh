#!/usr/bin/env bash
# Архив dSYM ровно этой сборки (LABA-3005): GlitchTip их не принимает, а без них
# нативное падение из TestFlight не расшифровать, когда каталог build перезаписан.
# Использование: save-dsyms.sh <Runner.xcarchive> <ios|macos>
set -euo pipefail
archive="$1"
platform="$2"
build="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleVersion' "$archive/Info.plist")"
dir="${LIZA_SYMBOLS_DIR:-$HOME/liza-symbols}"
mkdir -p "$dir"
out="$dir/$platform-$build.zip"
rm -f "$out"
ditto -c -k --keepParent "$archive/dSYMs" "$out"
echo "→ символы сборки: $out"
