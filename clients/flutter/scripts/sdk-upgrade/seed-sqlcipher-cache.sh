#!/usr/bin/env bash
# Подкладывает готовые библиотеки SQLCipher в кэш build hook пакета sqlite3.
#
# Зачем: с С2 SQLCipher приносит sqlite3 3.x (pubspec `hooks.user_defines.sqlite3.
# source: sqlcipher`) — хук при первой сборке/тесте качает бинарь с GitHub
# Releases. Скачивание идёт без таймаута: если CDN GitHub недоступен (26.11 с Мака
# владельца — 302 есть, release-assets висит), `flutter test`/`flutter build`
# зависают молча. Хук берёт файл из кэша, если sha256 совпадает с закреплённым
# в пакете, — этим и пользуемся.
#
# Использование (из clients/flutter):
#   scripts/sdk-upgrade/seed-sqlcipher-cache.sh [платформа …]
# Платформы: macos ios android windows (по умолчанию все четыре).
# Источник: сначала напрямую (таймаут 60 с), иначе через laba-dev
# (LIZA_SEED_SSH, по умолчанию `ssh -o HostName=158.160.230.48 laba-dev`;
# пустая строка — без запасного пути). Оба пути не дали файл — exit 3 с
# объяснением: лучше упасть за минуты, чем висеть в хуке без таймаута.
# Сторовые build-{ios,macos,android}.sh зовут скрипт перед `flutter build`.
set -euo pipefail

cd "$(dirname "$0")/../.."

if [[ ! -f .dart_tool/package_config.json || pubspec.lock -nt .dart_tool/package_config.json ]]; then
  flutter pub get >/dev/null
fi

pkg_root=$(python3 -I -c '
import json
cfg = json.load(open(".dart_tool/package_config.json"))
p = next((p for p in cfg["packages"] if p["name"] == "sqlite3"), None)
print(p["rootUri"].removeprefix("file://") if p else "")
')
hashes="$pkg_root/lib/src/hook/asset_hashes.dart"
# Срез без хука sqlite3 3.x (откат на matrix 4.1 / до С2): качать нечего — тест-входы
# зовут засев безусловно, падать здесь значило бы ронять golden/откат на старом дереве.
if [[ -z "$pkg_root" || ! -f "$hashes" ]]; then
  echo "seed-sqlcipher-cache: хука sqlite3 в этом дереве нет — засев не нужен"
  exit 0
fi
tag=$(sed -n "s/^const String? releaseTag = '\(.*\)';/\1/p" "$hashes")
[[ -n "$tag" ]] || { echo "releaseTag не найден в $hashes" >&2; exit 1; }

cache=.dart_tool/hooks_runner/shared/sqlite3/build
ssh_cmd=${LIZA_SEED_SSH-ssh -o HostName=158.160.230.48 -o ConnectTimeout=20 laba-dev}
url="${LIZA_SEED_URL:-https://github.com/simolus3/sqlite3.dart/releases/download/$tag}"

platforms=("$@")
[[ ${#platforms[@]} -gt 0 ]] || platforms=(macos ios android windows)

assets=()
for p in "${platforms[@]}"; do
  case "$p" in
    macos) assets+=(libsqlcipher.arm64.macos.dylib libsqlcipher.x64.macos.dylib) ;;
    ios) assets+=(libsqlcipher.arm64.ios.dylib libsqlcipher.arm64.ios_sim.dylib libsqlcipher.x64.ios_sim.dylib) ;;
    android) assets+=(libsqlcipher.arm64.android.so libsqlcipher.arm.android.so libsqlcipher.x64.android.so) ;;
    windows) assets+=(sqlcipher.x64.windows.dll sqlcipher.arm64.windows.dll) ;;
    *) echo "неизвестная платформа: $p" >&2; exit 2 ;;
  esac
done

# Имя файла в кэше — как его называет хук для DynamicLoadingBundled.
cache_name() {
  case "$1" in
    *.android.so) echo libsqlcipher.so ;;
    *.dylib) echo libsqlcipher.dylib ;;
    *.windows.dll) echo sqlcipher.dll ;;
  esac
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for a in "${assets[@]}"; do
  want=$(grep "'$a'" "$hashes" | grep -o "'[0-9a-f]\{64\}'" | tr -d "'")
  [[ -n "$want" ]] || { echo "нет sha256 для $a в $tag" >&2; exit 1; }
  dir="$cache/download-${want:0:8}"
  dest="$dir/$(cache_name "$a")"
  if [[ -f "$dest" ]] && [[ $(shasum -a 256 "$dest" | cut -d' ' -f1) == "$want" ]]; then
    echo "есть  $a"
    continue
  fi
  if ! curl -sSfL --connect-timeout 15 --max-time 60 -o "$tmp/$a" "$url/$a" 2>/dev/null; then
    if [[ -z "$ssh_cmd" ]] || ! $ssh_cmd "curl -sSfL --max-time 120 '$url/$a'" > "$tmp/$a"; then
      cat >&2 <<MSG
seed-sqlcipher-cache: не удалось скачать $a ни напрямую, ни через запасной путь.
Без этого файла build hook sqlite3 зависнет на скачивании без таймаута.
Положи файл вручную: sha256 $want → $dest
(источник: $url/$a).
MSG
      exit 3
    fi
  fi
  got=$(shasum -a 256 "$tmp/$a" | cut -d' ' -f1)
  [[ "$got" == "$want" ]] || { echo "sha256 не совпал: $a ($got)" >&2; exit 1; }
  mkdir -p "$dir"
  rm -f "$dest.tmp"
  mv "$tmp/$a" "$dest"
  echo "ок    $a → $dest"
done
