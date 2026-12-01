#!/usr/bin/env bash
# Golden-БД обновления matrix SDK на Windows (задача 20 доски updateMatrix):
# снять снимки схемы этой сборки И открыть их той же сборкой во второй процесс.
# Гонять через `orch heavy --` (VM = тяжёлый процесс, бюджет — один).
#
#   golden-run-windows.sh [generate+open|open]    по умолчанию generate+open
#
# Сеть: UTM-VM в режиме Emulated (slirp) — хост виден гостю как 10.0.2.2, его
# 127.0.0.1-сервисы (Synapse :8008 из make local-up, golden-server :8765)
# доступны без проброса. Exe собирается из integration_test/sdk_upgrade/
# golden_windows_entry.dart (release, как нативный страж pilot-miniapp-window.sh)
# и запускается в интерактивном сеансе через schtasks /it.
# Снимки — ~/.liza-golden-db/<схема>/windows/<вариант>/, отчёты —
# test-results/golden-open/, сводка — test-results/golden-open-windows.json.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
FLUTTER_DIR="$(cd "$HERE/../.." && pwd)"
REPO="$(cd "$FLUTTER_DIR/../.." && pwd)"
source "$FLUTTER_DIR/scripts/windows-vm/_vm-common.sh"
PLAN="${1:-generate+open}"
case "$PLAN" in generate+open|open) ;; *) sed -n 2,14p "$0"; exit 2 ;; esac

curl -skf --max-time 5 https://synapse.liza.local/_matrix/client/versions >/dev/null \
  || { echo "ИНФРА: локальный стек liza.local не отвечает (make local-up)" >&2; exit 3; }

PORT="${GOLDEN_PORT:-8765}"
REPORTS="$REPO/test-results/golden-open"
mkdir -p "$REPORTS"
work="$(mktemp -d /tmp/liza-golden-win.XXXX)"
started_here=0; SERVER_PID=""
cleanup() {
  local rc=$?
  winssh 'Stop-Process -Name liza -Force -ErrorAction SilentlyContinue; schtasks /delete /tn lizagolden /f | Out-Null' >/dev/null 2>&1 || true
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  if [ "$started_here" = 1 ]; then echo "→ гашу VM"; vm_stop; fi
  rm -rf "$work"
  exit $rc
}
trap cleanup EXIT INT TERM

python3 "$HERE/golden-server.py" --port "$PORT" --reports "$REPORTS" &
SERVER_PID=$!
sleep 1
kill -0 "$SERVER_PID" 2>/dev/null || { echo "golden-server не стартовал (порт $PORT занят?)" >&2; exit 3; }

(cd "$REPO" && git ls-files -z clients/flutter | tar --null -T - -cf -) | tar -x -C "$work"
# Неотслеживаемые файлы golden (ещё не закоммиченная правка) — поверх.
cp -R "$FLUTTER_DIR/integration_test/sdk_upgrade/." "$work/clients/flutter/integration_test/sdk_upgrade/"
H="http://10.0.2.2"
# GOLDEN_SCHEMA (по умолчанию — схема сборки) и GOLDEN_TREE_LABEL (head) —
# как --dart-define у golden-run.sh: открыть чужой снимок, пометить прогон.
LABEL="${GOLDEN_TREE_LABEL:-head}"
EXTRA="--dart-define=GOLDEN_TREE_LABEL=$LABEL"
[ -n "${GOLDEN_SCHEMA:-}" ] && EXTRA="$EXTRA --dart-define=GOLDEN_SCHEMA=$GOLDEN_SCHEMA"
sed -e "s#^flutter build windows --release --dart-define=APP_ENV=\$AppEnv @monitoringArgs\$#flutter build windows --release -t integration_test/sdk_upgrade/golden_windows_entry.dart --dart-define=APP_ENV=local --dart-define=E2E_HOMESERVER=$H:8008 --dart-define=GOLDEN_SERVER=$H:$PORT $EXTRA#" \
  "$FLUTTER_DIR/scripts/build-windows.ps1" > "$work/clients/flutter/scripts/golden-build.ps1"
grep -q 'golden_windows_entry' "$work/clients/flutter/scripts/golden-build.ps1" || { echo "sed не сработал" >&2; exit 1; }
ps1_with_bom "$work/clients/flutter/scripts/golden-build.ps1"
tar -czf "$work/src.tgz" -C "$work/clients/flutter" .

if [ "$(vm_status)" != "started" ]; then
  preflight_memory
  started_here=1
  vm_start
fi
wait_ssh 900
# Версия Flutter в VM — из provision.ps1 этого дерева (как build-windows.sh): иначе прогон тихо
# идёт на чужом фреймворке, а Dart может уйти в arm64 (RL-windows-vm-build, AC-15).
vm_ensure_flutter "$work/clients/flutter/scripts/windows-vm/provision.ps1" || exit 1

echo "→ сеть гостя до хоста"
winssh "try { (Invoke-WebRequest $H:8008/_matrix/client/versions -UseBasicParsing -TimeoutSec 15).StatusCode } catch { \"synapse FAIL: \$_\" }; try { (Invoke-WebRequest $H:$PORT/golden/x/x/x/x -UseBasicParsing -TimeoutSec 15).StatusCode } catch { \"golden-server: \$(\$_.Exception.Response.StatusCode.value__)\" }" | LC_ALL=C tr -d '\r'

echo "→ исходники в VM"
winssh "if (Test-Path '$GUEST_SRC') { Get-ChildItem '$GUEST_SRC' -Force | Where-Object { \$_.Name -notin @('build', '.dart_tool') } | Remove-Item -Recurse -Force } else { New-Item -ItemType Directory -Force -Path '$GUEST_SRC' | Out-Null }"
winscp_to "$work/src.tgz" 'C:/src/liza.tgz'
winssh "tar -xzf C:\\src\\liza.tgz -C $GUEST_SRC; Remove-Item C:\\src\\liza.tgz"

# С2: build hook sqlite3 качает sqlcipher.dll с GitHub без таймаута — из VM
# (как и с хоста) CDN висит. Кладём проверенный по sha256 файл в кэш хука гостя.
"$HERE/seed-sqlcipher-cache.sh" windows >/dev/null
sqlite3_root="$(cd "$FLUTTER_DIR" && python3 -I -c 'import json
cfg = json.load(open(".dart_tool/package_config.json"))
print(next(p for p in cfg["packages"] if p["name"] == "sqlite3")["rootUri"].removeprefix("file://"))')"
dll_sha="$(grep "'sqlcipher.x64.windows.dll'" "$sqlite3_root/lib/src/hook/asset_hashes.dart" | grep -o '[0-9a-f]\{64\}')"
dll_dir=".dart_tool/hooks_runner/shared/sqlite3/build/download-${dll_sha:0:8}"
winssh "New-Item -ItemType Directory -Force -Path '$GUEST_SRC\\${dll_dir//\//\\}' | Out-Null"
winscp_to "$FLUTTER_DIR/$dll_dir/sqlcipher.dll" "C:/src/liza/$dll_dir/sqlcipher.dll"
echo "→ sqlcipher.dll (sha ${dll_sha:0:8}) в кэше хука гостя"

# С3: cargokit flutter_vodozemac качает крейты (vodozemac 0.11.2) с crates.io —
# из VM он не отвечает, зеркало ustc гостю даёт 403, а переменные CARGO_SOURCE_*
# cargo не читает. Вендорим с хоста (его кэш cargo уже собирал эти крейты для
# iOS/Android) и на время сборки подменяем источник в конфиге cargo гостя.
vz_root="$(cd "$FLUTTER_DIR" && python3 -I -c 'import json
cfg = json.load(open(".dart_tool/package_config.json"))
print(next(p for p in cfg["packages"] if p["name"] == "flutter_vodozemac")["rootUri"].removeprefix("file://"))')"
PATH="$HOME/.cargo/bin:$PATH" cargo vendor -q --locked --manifest-path "$vz_root/rust/Cargo.toml" "$work/cargo-vendor" >/dev/null \
  || { echo "cargo vendor упал ($vz_root)" >&2; exit 1; }
tar -czf "$work/vendor.tgz" -C "$work" cargo-vendor
winssh "if (Test-Path C:\\src\\cargo-vendor) { Remove-Item -Recurse -Force C:\\src\\cargo-vendor }"
winscp_to "$work/vendor.tgz" 'C:/src/vendor.tgz'
winssh "tar -xzf C:\\src\\vendor.tgz -C C:\\src; Remove-Item C:\\src\\vendor.tgz"
echo "→ крейты flutter_vodozemac ($(ls "$work/cargo-vendor" | wc -l | tr -d ' ')) в C:\\src\\cargo-vendor"

cat > "$work/remote.ps1" <<'PS1'
$env:Path = [Environment]::GetEnvironmentVariable("Path","Machine") + ";" + [Environment]::GetEnvironmentVariable("Path","User") + ";$env:USERPROFILE\.cargo\bin"
$env:OPENSSL_ROOT_DIR = [Environment]::GetEnvironmentVariable("OPENSSL_ROOT_DIR","Machine")
$env:JAVA_HOME = [Environment]::GetEnvironmentVariable("JAVA_HOME","Machine")
$env:LIZA_WINVM_KEEP_BUILD = "1"
# Крейты flutter_vodozemac — из C:\src\cargo-vendor на время сборки (см. выше).
$cfg = "$env:USERPROFILE\.cargo\config.toml"
$bak = "$cfg.golden-bak"
if (Test-Path $cfg) { Move-Item -Force $cfg $bak }
Set-Content -Encoding ascii $cfg "[source.crates-io]`nreplace-with = `"golden-vendor`"`n[source.golden-vendor]`ndirectory = `"C:/src/cargo-vendor`"`n"
try {
  Set-Location C:\src\liza
  & .\scripts\golden-build.ps1
  $rc = $LASTEXITCODE
} finally {
  Remove-Item -Force $cfg
  if (Test-Path $bak) { Move-Item -Force $bak $cfg }
}
if ($rc) { exit $rc }
PS1
ps1_with_bom "$work/remote.ps1"
winscp_to "$work/remote.ps1" 'C:/src/remote-golden.ps1'
echo "→ сборка golden-exe в VM"
set +e
winssh 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\src\remote-golden.ps1' 2>&1 | tail -30
BUILD_RC=${PIPESTATUS[0]}
set -e
[ "$BUILD_RC" = 0 ] || { echo "ИНФРА: сборка golden-exe в VM упала (rc=$BUILD_RC)" >&2; exit 4; }

run_mode() {  # $1 — generate|open; ждёт отчёт-метку golden-windows-<mode>-done.json
  local mode="$1" limit="${GOLDEN_WIN_TIMEOUT:-1500}" waited=0 done="$REPORTS/golden-windows-$1-done.json"
  rm -f "$done"
  printf '@echo off\r\nset GOLDEN_MODE=%s\r\nC:\\src\\liza\\build\\windows\\x64\\runner\\Release\\liza.exe > C:\\src\\golden-%s.txt 2>&1\r\n' "$mode" "$mode" > "$work/run.cmd"
  winscp_to "$work/run.cmd" 'C:/src/golden-run.cmd'
  winssh 'schtasks /create /tn lizagolden /tr C:\src\golden-run.cmd /sc once /st 00:00 /ru liza /it /f | Out-Null; schtasks /run /tn lizagolden' >/dev/null
  echo "→ $mode в интерактивном сеансе (лимит ${limit} с)"
  until [ -f "$done" ]; do
    sleep 10; waited=$((waited + 10))
    if ! winssh 'if (Get-Process liza -ErrorAction SilentlyContinue) { "up" }' 2>/dev/null | grep -q up && [ "$waited" -gt 60 ]; then
      echo "процесс liza вышел без метки завершения ($mode)" >&2; break
    fi
    [ "$waited" -ge "$limit" ] && { echo "таймаут $mode ($limit с)" >&2; break; }
  done
  winssh 'Stop-Process -Name liza -Force -ErrorAction SilentlyContinue; schtasks /delete /tn lizagolden /f | Out-Null' >/dev/null 2>&1 || true
  winscp_from "C:/src/golden-$mode.txt" "$work/golden-$mode.txt" 2>/dev/null || true
  [ -f "$work/golden-$mode.txt" ] && grep -v -iE 'password|recovery_key|access_token' "$work/golden-$mode.txt" \
    > "$REPORTS/$mode-windows-${GOLDEN_SCHEMA:-own}-$LABEL.log" || true
  [ -f "$done" ]
}

RC=0
if [ "$PLAN" = "generate+open" ]; then run_mode generate || RC=5; fi
[ "$RC" = 0 ] && { run_mode open || RC=6; }

python3 - "$REPORTS" "$REPO/test-results/golden-open-windows.json" <<'PY'
import glob, json, os, sys
src, out = sys.argv[1:3]
runs = [json.load(open(f)) for f in sorted(glob.glob(os.path.join(src, "golden-open-windows-*.json")))]
ok = bool(runs) and all(r.get("ok") for r in runs)
json.dump({"platform": "windows", "ok": ok, "runs": runs}, open(out, "w"), ensure_ascii=False, indent=2)
print("[golden] сводка %s: %d прогон(ов), ok=%s" % (out, len(runs), ok))
PY
exit "$RC"
