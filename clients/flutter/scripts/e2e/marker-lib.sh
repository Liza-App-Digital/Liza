#!/usr/bin/env bash
# Запись маркера e2e test-results/e2e-pass.json (подключается из run-all.sh).
# Страж: clients/flutter/scripts/e2e/test-run-all-marker.sh (ledger:RL-prove-ui-device-lifecycle).
#
# Фазу device-flow пишет ДРУГОЙ прогон (prove-ui, owner-local) в тот же маркер. Прогон
# run-all перезаписывал маркер целиком и стирал её, красный — удалял файл: /mr не мог
# держать обе отметки на одном HEAD (спека 2026-11-27-mr-device-flow-mandatory-design.md).
# Поэтому device-flow ТОГО ЖЕ sha переносится; при другом sha — отбрасывается.

E2E_MARKER="${E2E_MARKER:-test-results/e2e-pass.json}"

# Печатает «device-flow», если в старом маркере она есть для sha $1.
_marker_device_flow_for() {
  [ -f "$E2E_MARKER" ] || return 0
  python3 - "$E2E_MARKER" "$1" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
if d.get("sha") == sys.argv[2] and "device-flow" in (d.get("pass") or []):
    print("device-flow")
PY
}

# write_marker: PASS/SKIP — массивы вызывающего скрипта.
write_marker() {
  local sha ts keep
  sha=$(git rev-parse HEAD 2>/dev/null || echo unknown)
  ts=$(date +%s)
  keep="$(_marker_device_flow_for "$sha")"
  local phases=("${PASS[@]}")
  [ -n "$keep" ] && phases+=("$keep")
  mkdir -p "$(dirname "$E2E_MARKER")"
  {
    printf '{\n'
    printf '  "sha": "%s",\n' "$sha"
    printf '  "ts": %s,\n' "$ts"
    printf '  "pass": [%s],\n' "$(printf '"%s",' "${phases[@]}" | sed 's/,$//')"
    printf '  "skip": [%s]\n'  "$(printf '"%s",' "${SKIP[@]:-}" | sed 's/,$//;s/""//')"
    printf '}\n'
  } > "$E2E_MARKER"
  echo "Маркер e2e записан: $E2E_MARKER (sha=${sha:0:8}${keep:+, device-flow сохранён})"
}

# Красный прогон: прошлые фазы run-all недействительны (pre-push не должен пройти по
# старому маркеру), но device-flow ТОГО ЖЕ sha — отдельный зелёный прогон, его храним.
drop_marker_keep_device_flow() {
  local sha keep
  sha=$(git rev-parse HEAD 2>/dev/null || echo unknown)
  keep="$(_marker_device_flow_for "$sha")"
  if [ -n "$keep" ]; then
    printf '{\n  "sha": "%s",\n  "ts": %s,\n  "pass": ["device-flow"],\n  "skip": []\n}\n' \
      "$sha" "$(date +%s)" > "$E2E_MARKER"
  else
    rm -f "$E2E_MARKER" 2>/dev/null || true
  fi
}
