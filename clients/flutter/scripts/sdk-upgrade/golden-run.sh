#!/usr/bin/env bash
# Golden-БД обновления matrix SDK (задача 20 доски updateMatrix): снять снимок
# или открыть его сборкой дерева. Одна платформа за запуск (бюджет — один
# тяжёлый эмулятор, глобальный CLAUDE.md). Гонять через `orch heavy --`.
#
#   golden-run.sh generate <ios|android>                    снять снимки схемы этой сборки
#   golden-run.sh open <ios|android> <схема> [--tree DIR] [--label L]
#                                                           открыть снимок <схема> сборкой DIR
#   доп.: --variants backup,nobackup
#
# --tree — корень другого дерева (по умолчанию — это), напр. выгрузка прошлой
# ступени из golden-rollback.sh. Отчёты пишутся в test-results/ ЭТОГО репо:
#   test-results/golden-open/<платф>-<схема>-<вариант>-<label>.json — сырые,
#   test-results/golden-open-<платф>.json — сводка по платформе.
# Снимки — ~/.liza-golden-db/<схема>/<платф>/<вариант>/ (вне git, AC-13).
#
# Эмулятор, поднятый скриптом, гасится им же (trap). Уже запущенный — переиспользуется
# и не гасится. Локальный стек liza.local должен быть поднят (make local-up) —
# скрипт его не пересобирает: rebuild рестартит Synapse и рвёт токены снимков.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
FLUTTER_DIR="$(cd "$HERE/../.." && pwd)"
REPO="$(cd "$FLUTTER_DIR/../.." && pwd)"
MODE="${1:-}"; PLAT="${2:-}"; shift 2 || true
SCHEMA=""
if [ "$MODE" = "open" ]; then SCHEMA="${1:-}"; shift || true; fi
TREE="$FLUTTER_DIR"; LABEL="head"; VARIANTS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --tree) TREE="$(cd "$2" && pwd)"; shift 2 ;;
    --label) LABEL="$2"; shift 2 ;;
    --variants) VARIANTS="$2"; shift 2 ;;
    *) echo "неизвестный аргумент: $1" >&2; exit 2 ;;
  esac
done
case "$MODE:$PLAT" in generate:ios|generate:android|open:ios|open:android) ;; *)
  sed -n 2,20p "$0"; exit 2 ;;
esac
[ "$MODE" = "open" ] && [ -z "$SCHEMA" ] && { echo "open: нужна схема (v10, v11, …)" >&2; exit 2; }
[ -f "$TREE/integration_test/sdk_upgrade/golden_${MODE}_test.dart" ] \
  || { echo "в дереве $TREE нет integration_test/sdk_upgrade/golden_${MODE}_test.dart" >&2; exit 2; }

if [ -f "$HOME/.claude/emu/pressure-critical" ]; then
  echo "ОТКАЗ: ~/.claude/emu/pressure-critical — память на пределе, эмулятор не поднимаю" >&2; exit 3
fi
curl -skf --max-time 5 https://synapse.liza.local/_matrix/client/versions >/dev/null \
  || { echo "ИНФРА: локальный стек liza.local не отвечает (make local-up)" >&2; exit 3; }

ANDROID_SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export PATH="$PATH:$ANDROID_SDK/platform-tools"
if [ "$PLAT" = "android" ] && ! command -v adb >/dev/null; then
  echo "ИНФРА: нет adb ($ANDROID_SDK/platform-tools)" >&2; exit 3
fi

PORT="${GOLDEN_PORT:-8765}"
REPORTS="$REPO/test-results/golden-open"
mkdir -p "$REPORTS"
BOOTED_IOS=""; BOOTED_ANDROID=""; SERVER_PID=""
teardown() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  if [ -n "$BOOTED_IOS" ]; then
    echo "[golden] гашу поднятый мной iOS-сим $BOOTED_IOS"
    xcrun simctl shutdown "$BOOTED_IOS" >/dev/null 2>&1 || true
  fi
  if [ -n "$BOOTED_ANDROID" ]; then
    echo "[golden] гашу поднятый мной эмулятор $BOOTED_ANDROID"
    adb -s "$BOOTED_ANDROID" emu kill >/dev/null 2>&1 || true
    # adb ещё секунды числит гаснущий эмулятор «device» — следующий запуск
    # подцепил бы его и упал на adb reverse («error: closed»).
    for _ in $(seq 1 30); do
      adb devices 2>/dev/null | grep -q "^$BOOTED_ANDROID[[:space:]]" || break
      sleep 2
    done
  fi
}
# Кэш SQLCipher для build hook sqlite3 3.x — ДО подъёма сима/эмулятора: хук качает бинарь с GitHub
# без таймаута, при сбое CDN `flutter test` висит молча (RL-matrix-sdk-upgrade, AC-18.7).
# Дерево до С2 (откат на 4.1) скрипта засева не имеет — хука sqlite3 там тоже нет.
if [ -x "$TREE/scripts/sdk-upgrade/seed-sqlcipher-cache.sh" ]; then
  "$TREE/scripts/sdk-upgrade/seed-sqlcipher-cache.sh" "$PLAT" || exit 3
fi

trap teardown EXIT INT TERM

python3 "$HERE/golden-server.py" --port "$PORT" --reports "$REPORTS" &
SERVER_PID=$!
sleep 1
kill -0 "$SERVER_PID" 2>/dev/null || { echo "golden-server не стартовал (порт $PORT занят?)" >&2; exit 3; }

DEFINES=(--dart-define=APP_ENV=local --dart-define=GOLDEN_TREE_LABEL="$LABEL"
  --dart-define=GOLDEN_SERVER="http://localhost:$PORT")
[ -n "$SCHEMA" ] && DEFINES+=(--dart-define=GOLDEN_SCHEMA="$SCHEMA")
[ -n "$VARIANTS" ] && DEFINES+=(--dart-define=GOLDEN_VARIANTS="$VARIANTS")

if [ "$PLAT" = "ios" ]; then
  DEV="$(xcrun simctl list devices booted 2>/dev/null \
    | grep -oE '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}' | head -1 || true)"
  if [ -z "$DEV" ]; then
    if adb devices 2>/dev/null | grep -qE 'emulator-.*device$' && [ ! -f "$HOME/.claude/emu/allow-extra" ]; then
      echo "ОТКАЗ: уже запущен Android-эмулятор — второй тяжёлый не поднимаю (бюджет 1)" >&2; exit 3
    fi
    DEV="$(xcrun simctl list devices available 2>/dev/null | grep -E 'iPhone' \
      | grep -oE '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}' | head -1 || true)"
    [ -n "$DEV" ] || { echo "ИНФРА: нет доступного iPhone-сима" >&2; exit 3; }
    xcrun simctl boot "$DEV"; BOOTED_IOS="$DEV"
    xcrun simctl bootstatus "$DEV" -b >/dev/null
  fi
  PLATFORM_CODE="ios-sim"
else
  DEV="$(adb devices 2>/dev/null | awk '/emulator-.*device$/{print $1; exit}')"
  if [ -z "$DEV" ]; then
    if xcrun simctl list devices booted 2>/dev/null | grep -qE '\(Booted\)' && [ ! -f "$HOME/.claude/emu/allow-extra" ]; then
      echo "ОТКАЗ: уже запущен iOS-сим — второй тяжёлый не поднимаю (бюджет 1)" >&2; exit 3
    fi
    ( "$ANDROID_SDK/emulator/emulator" -avd "${GOLDEN_AVD:-liza_test}" \
        -no-window -no-audio -no-boot-anim -no-snapshot-save >/tmp/golden-avd.log 2>&1 & )
    for _ in $(seq 1 80); do
      DEV="$(adb devices 2>/dev/null | awk '/emulator-.*device$/{print $1; exit}')"
      [ -n "$DEV" ] && adb -s "$DEV" shell getprop sys.boot_completed 2>/dev/null | grep -q 1 && break
      sleep 3
    done
    [ -n "$DEV" ] || { echo "ИНФРА: эмулятор не загрузился (/tmp/golden-avd.log)" >&2; exit 3; }
    BOOTED_ANDROID="$DEV"
  fi
  adb -s "$DEV" reverse tcp:8008 tcp:8008 >/dev/null
  adb -s "$DEV" reverse tcp:"$PORT" tcp:"$PORT" >/dev/null
  DEFINES+=(--dart-define=E2E_HOMESERVER=http://localhost:8008)
  PLATFORM_CODE="android-emu"
fi
DEFINES+=(--dart-define=GOLDEN_SERVER="http://localhost:$PORT")

echo "[golden] $MODE $PLATFORM_CODE ${SCHEMA:-<схема сборки>} дерево=$TREE label=$LABEL устройство=$DEV"
LOG="$REPORTS/$MODE-$PLATFORM_CODE-${SCHEMA:-gen}-$LABEL.log"
set +e
# Сторож: зависший flutter test не должен держать эмулятор часами (coreutils
# timeout на маке нет — perl alarm, сигнал уходит самому flutter).
( cd "$TREE" && perl -e 'alarm shift; exec @ARGV' "${GOLDEN_TIMEOUT:-2400}" flutter test \
    "integration_test/sdk_upgrade/golden_${MODE}_test.dart" -d "$DEV" "${DEFINES[@]}" ) 2>&1 \
  | grep -v -iE 'password|recovery_key|access_token' | tee "$LOG"
RC=${PIPESTATUS[0]}
set -e

if [ "$MODE" = "open" ]; then
  python3 - "$REPORTS" "$REPO/test-results/golden-open-$PLATFORM_CODE.json" "$PLATFORM_CODE" <<'PY'
import glob, json, os, sys
src, out, plat = sys.argv[1:4]
runs = []
for f in sorted(glob.glob(os.path.join(src, "golden-open-%s-*.json" % plat))):
    with open(f) as fh:
        runs.append(json.load(fh))
with open(out, "w") as fh:
    json.dump({"platform": plat, "ok": bool(runs) and all(r.get("ok") for r in runs), "runs": runs},
              fh, ensure_ascii=False, indent=2)
print("[golden] сводка %s: %d прогон(ов), ok=%s" % (out, len(runs), all(r.get("ok") for r in runs)))
PY
fi
exit "$RC"
