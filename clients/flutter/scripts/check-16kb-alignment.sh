#!/usr/bin/env bash
# Проверка требования Google Play (с 01.02.2027): все .so arm64-v8a/x86_64 в APK
# выровнены под страницы 16 КБ (ELF LOAD align >= 0x4000) и zip-выравнивание 16 КБ.
# Использование: scripts/check-16kb-alignment.sh [путь/к/app-release.apk]
set -euo pipefail
APK="${1:-build/app/outputs/flutter-apk/app-release.apk}"
SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
RE=$(ls "$SDK"/ndk/*/toolchains/llvm/prebuilt/*/bin/llvm-readelf | sort -V | tail -1)
ZA=$(ls "$SDK"/build-tools/*/zipalign | sort -V | tail -1)
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
unzip -q -o "$APK" 'lib/arm64-v8a/*' 'lib/x86_64/*' -d "$D"
bad=0
for f in "$D"/lib/arm64-v8a/*.so "$D"/lib/x86_64/*.so; do
  al=$("$RE" -lW "$f" | awk '$1=="LOAD"{print $NF}' | sort -u | head -1)
  if (( al < 0x4000 )); then echo "FAIL $(basename "$(dirname "$f")")/$(basename "$f") align=$al"; bad=1; fi
done
"$ZA" -c -P 16 4 "$APK" >/dev/null || { echo "FAIL zipalign -P 16"; bad=1; }
(( bad )) && exit 1 || echo "OK: все .so и zip выровнены под 16 КБ"
