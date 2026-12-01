#!/usr/bin/env bash
# Страж seed-sqlcipher-cache.sh (ledger:RL-matrix-sdk-upgrade, AC:RL-matrix-sdk-upgrade/18).
# Герметично: копия скрипта во временном дереве, фейковый пакет sqlite3 с
# закреплёнными хэшами, источник — file://, запасной путь (ssh) выключен.
# Живая сеть и настоящий .dart_tool не трогаются.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
flutter_dir=$(cd "$here/../.." && pwd)
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

src="$work/src"
tree="$work/tree"
pkg="$work/pkg/sqlite3"
mkdir -p "$src" "$tree/scripts/sdk-upgrade" "$tree/.dart_tool" "$pkg/lib/src/hook"
cp "$here/seed-sqlcipher-cache.sh" "$tree/scripts/sdk-upgrade/"

printf 'x64-dll' >"$src/sqlcipher.x64.windows.dll"
printf 'arm64-dll' >"$src/sqlcipher.arm64.windows.dll"
h_x64=$(shasum -a 256 "$src/sqlcipher.x64.windows.dll" | cut -d' ' -f1)
h_arm=$(shasum -a 256 "$src/sqlcipher.arm64.windows.dll" | cut -d' ' -f1)
cat >"$pkg/lib/src/hook/asset_hashes.dart" <<EOF
const String? releaseTag = 'sqlite3-test';
const assetNameToSha256Hash = {
  'sqlcipher.x64.windows.dll': '$h_x64',
  'sqlcipher.arm64.windows.dll': '$h_arm',
};
EOF
: >"$tree/pubspec.lock"
sleep 1
printf '{"packages":[{"name":"sqlite3","rootUri":"file://%s"}]}' "$pkg" >"$tree/.dart_tool/package_config.json"

seed() { LIZA_SEED_SSH= LIZA_SEED_URL="file://$1" "$tree/scripts/sdk-upgrade/seed-sqlcipher-cache.sh" windows; }
cache="$tree/.dart_tool/hooks_runner/shared/sqlite3/build"
x64_dest="$cache/download-${h_x64:0:8}/sqlcipher.dll"

# AC-18.1 скачанное с верным sha256 кладётся туда, где его ищет хук.
if out=$(seed "$src" 2>&1) && [[ "$(cat "$x64_dest" 2>/dev/null)" == x64-dll ]] &&
  [[ -f "$cache/download-${h_arm:0:8}/sqlcipher.dll" ]]; then
  ok "AC-18.1 файл в download-<sha8>/sqlcipher.dll"
else bad "AC-18.1 — $out"; fi

# AC-18.2 повтор берёт кэш, источник не нужен.
if out=$(seed "$work/nowhere" 2>&1) && grep -q '^есть  sqlcipher.x64.windows.dll' <<<"$out"; then
  ok "AC-18.2 повтор из кэша без сети"
else bad "AC-18.2 — $out"; fi

# AC-18.3 подменённый файл не принимается и в кэш не попадает.
rm -rf "$cache"
mkdir -p "$work/evil"
printf 'evil' >"$work/evil/sqlcipher.x64.windows.dll"
cp "$src/sqlcipher.arm64.windows.dll" "$work/evil/"
out=$(seed "$work/evil" 2>&1)
rc=$?
if [[ $rc -eq 1 ]] && grep -q 'sha256 не совпал' <<<"$out" && [[ ! -e "$x64_dest" ]]; then
  ok "AC-18.3 чужой sha256 → exit 1, кэш пуст"
else bad "AC-18.3 rc=$rc — $out"; fi

# AC-18.4 источника нет → быстрый exit 3 с объяснением вместо зависания.
start=$(date +%s)
out=$(seed "$work/nowhere" 2>&1)
rc=$?
took=$(($(date +%s) - start))
if [[ $rc -eq 3 ]] && grep -q 'зависнет' <<<"$out" && [[ $took -lt 30 ]] && [[ ! -e "$x64_dest" ]]; then
  ok "AC-18.4 нет источника → exit 3 за ${took}с"
else bad "AC-18.4 rc=$rc ${took}s — $out"; fi

# AC-18.5 сторовые скрипты подкладывают кэш до flutter build своей платформы.
for pair in ios:build-ios.sh macos:build-macos.sh android:build-android.sh; do
  plat=${pair%%:*}
  f="$flutter_dir/scripts/${pair#*:}"
  seed_line=$(grep -n "seed-sqlcipher-cache.sh\" $plat\$" "$f" | head -1 | cut -d: -f1)
  build_line=$(grep -n "^flutter build $plat" "$f" | head -1 | cut -d: -f1)
  [[ $plat == android ]] && build_line=$(grep -n '^flutter build apk' "$f" | head -1 | cut -d: -f1)
  if [[ -n "$seed_line" && -n "$build_line" && $seed_line -lt $build_line ]]; then
    ok "AC-18.5 ${pair#*:}: seed $plat до flutter build"
  else bad "AC-18.5 ${pair#*:}: seed=$seed_line build=$build_line"; fi
done

# AC-18.7/18.8 тест-входы (не только сторовые сборки) засевают кэш СВОЕЙ платформы раньше
# первого flutter test и раньше подъёма сима/эмулятора (27.11: тест-контур засева не имел —
# свежее дерево или сбой CDN вешали flutter test молча; отказ засева после boot оставил бы
# поднятое без teardown).
repo_root=$(cd "$flutter_dir/../.." && pwd)
first_line() { grep -nE -e "$2" "$1" | grep -vE "^[0-9]+:[[:space:]]*#" | head -1 | cut -d: -f1; }
check_entry() { # check_entry <файл> <платформы-регекс> <регекс-первого-flutter-test> [регекс-boot]
  local f="$1" plats="$2" tre="$3" bre="${4:-}" name s t b
  name=${f#"$repo_root"/}
  [[ -f "$f" ]] || { ok "AC-18.7 $name: нет в этом чекауте (owner-local) — пропуск"; return; }
  s=$(first_line "$f" "seed-sqlcipher-cache\.sh\"? $plats")
  t=$(first_line "$f" "$tre")
  if [[ -n "$s" && -n "$t" && $s -lt $t ]]; then ok "AC-18.7 $name: засев до flutter test"
  else bad "AC-18.7 $name: seed=$s test=$t (платформа ${plats})"; fi
  if [[ -n "$bre" ]]; then
    b=$(first_line "$f" "$bre")
    if [[ -n "$s" && -n "$b" && $s -lt $b ]]; then ok "AC-18.8 $name: засев до boot"
    else bad "AC-18.8 $name: seed=$s boot=$b"; fi
  fi
}
check_entry "$flutter_dir/scripts/e2e/run-ios.sh" 'ios' '^flutter test' 'simctl (create|boot)'
check_entry "$flutter_dir/scripts/e2e/run-android.sh" 'android' '^\s*(if )?flutter test' '"\$EMULATOR" @'
check_entry "$flutter_dir/scripts/sdk-upgrade/golden-run.sh" '"\$PLAT"' 'flutter test' 'simctl boot'
check_entry "$repo_root/.claude/tools/prove-ui/run.sh" 'ios android' '^\s*flutter test' 'simctl boot'
# Makefile: каждая цель, гоняющая flutter test на хосте, зависит от client-seed (macos).
mk="$repo_root/Makefile"
if grep -qE '^client-seed:' "$mk" && grep -A2 -E '^client-seed:' "$mk" | grep -q 'seed-sqlcipher-cache.sh macos'; then
  missing=$(awk '/^[a-z0-9-]+:/{t=$0} /cd clients\/flutter && flutter test/{print t}' "$mk" \
    | grep -v ' client-seed ' | cut -d: -f1 | sort -u | tr '\n' ' ')
  [[ -z "$missing" ]] && ok "AC-18.7 Makefile: все цели с flutter test зависят от client-seed (macos)" \
    || bad "AC-18.7 Makefile: без client-seed: $missing"
else bad "AC-18.7 Makefile: нет цели client-seed с засевом macos"; fi

# AC-18.9 дерево без хука sqlite3 (срез отката на matrix 4.1) → exit 0, а не падение:
# тест-входы зовут засев безусловно.
old="$work/old"
mkdir -p "$old/scripts/sdk-upgrade" "$old/.dart_tool"
cp "$here/seed-sqlcipher-cache.sh" "$old/scripts/sdk-upgrade/"
: >"$old/pubspec.lock"; sleep 1
printf '{"packages":[{"name":"matrix","rootUri":"file:///nowhere"}]}' >"$old/.dart_tool/package_config.json"
out=$(LIZA_SEED_SSH= "$old/scripts/sdk-upgrade/seed-sqlcipher-cache.sh" macos 2>&1); rc=$?
if [[ $rc -eq 0 ]] && grep -q 'засев не нужен' <<<"$out"; then ok "AC-18.9 без хука sqlite3 → exit 0"
else bad "AC-18.9 rc=$rc — $out"; fi

# AC-18.6 каждый ассет скрипта есть в закреплённых хэшах текущего sqlite3
# (апгрейд пакета, переименовавший бинари, ловится здесь, а не зависанием).
real_root=$(cd "$flutter_dir" && python3 -I -c '
import json
cfg = json.load(open(".dart_tool/package_config.json"))
print(next(p for p in cfg["packages"] if p["name"] == "sqlite3")["rootUri"].removeprefix("file://"))')
missing=""
for a in $(grep -o '[a-z]*sqlcipher\.[a-z0-9_]*\.[a-z_]*\.\(dylib\|so\|dll\)' "$here/seed-sqlcipher-cache.sh" | sort -u); do
  grep -q "'$a'" "$real_root/lib/src/hook/asset_hashes.dart" || missing="$missing $a"
done
if [[ -z "$missing" ]]; then ok "AC-18.6 все ассеты скрипта закреплены в $(basename "$real_root")"
else bad "AC-18.6 нет в asset_hashes:$missing"; fi

exit $fail
