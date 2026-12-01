#!/usr/bin/env bash
# Страж записи маркера e2e: фаза device-flow (пишет prove-ui) переживает прогон run-all.
# ledger:RL-prove-ui-device-lifecycle
# Спека: docs/superpowers/specs/2026-11-27-mr-device-flow-mandatory-design.md
# Работает во временном git-репо, живой test-results/e2e-pass.json не трогает.
#
# Запуск: bash clients/flutter/scripts/e2e/test-run-all-marker.sh
set -uo pipefail

LIB="$(cd "$(dirname "$0")" && pwd)/marker-lib.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
cd "$TMP" || exit 1
git init -q . && git config user.email t@t && git config user.name t
git commit -q --allow-empty -m one
SHA1="$(git rev-parse HEAD)"

pass=0; fail=0
expect() {
  if [ "$1" = "$2" ]; then pass=$((pass+1)); printf '  ✅ %s\n' "$3"
  else fail=$((fail+1)); printf '  ❌ %s (ждали «%s», получили «%s»)\n' "$3" "$1" "$2"; fi
}
phases() { [ -f test-results/e2e-pass.json ] || { echo none; return; }
  python3 -c 'import json; d=json.load(open("test-results/e2e-pass.json")); print(" ".join(d["pass"]))'; }
seed() { mkdir -p test-results
  python3 -c 'import json,sys; json.dump({"sha":sys.argv[1],"pass":sys.argv[2].split()},open("test-results/e2e-pass.json","w"))' "$1" "$2"; }

# shellcheck source=marker-lib.sh
. "$LIB"
PASS=(golden macOS ledger Android); SKIP=()

seed "$SHA1" "device-flow"
write_marker >/dev/null
expect "golden macOS ledger Android device-flow" "$(phases)" "зелёный run-all на том же sha сохраняет device-flow"

write_marker >/dev/null
expect "golden macOS ledger Android device-flow" "$(phases)" "повторная запись не дублирует device-flow"

seed "$SHA1" "golden macOS ledger Android device-flow"
drop_marker_keep_device_flow
expect "device-flow" "$(phases)" "красный run-all: остаётся только device-flow (pre-push по нему не пройдёт)"

seed "$SHA1" "golden macOS ledger Android"
drop_marker_keep_device_flow
expect "none" "$(phases)" "красный run-all без device-flow: маркер удалён (как раньше)"

seed "$SHA1" "device-flow"
git commit -q --allow-empty -m two
write_marker >/dev/null
expect "golden macOS ledger Android" "$(phases)" "device-flow чужого sha не переносится"

rm -f test-results/e2e-pass.json
write_marker >/dev/null
expect "golden macOS ledger Android" "$(phases)" "нет старого маркера — обычная запись"

echo "── итог: pass=$pass fail=$fail ──"
[ "$fail" = 0 ]
