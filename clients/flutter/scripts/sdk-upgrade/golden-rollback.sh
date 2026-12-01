#!/usr/bin/env bash
# Проверка отката (AC-5 RL-matrix-sdk-upgrade): открыть golden <схема>, снятый
# сборкой ступени N, сборкой ступени N−1 — без смены ветки. Дерево N−1
# выгружается `git archive <ref>` во временный каталог, там pub get и тот же
# харнесс golden_open_test (он сам выбирает режим rollback по схемам).
#
#   golden-rollback.sh <ref> <ios|android> <схема> [--variants …]
#     <ref> — sha вехи c(N-1).ready, коммит golden.tool (для 4.1) или main.
#
# Ожидание: ровно один clearCache, файл БД не удалён, тот же device (без
# релогина), входящие megolm-сессии целы, контрольные события расшифровываются.
# Откат «на самого себя» (снимок схемы = схема дерева) — режим same: без изменений.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
FLUTTER_DIR="$(cd "$HERE/../.." && pwd)"
REPO="$(cd "$FLUTTER_DIR/../.." && pwd)"
REF="${1:?ref}"; PLAT="${2:?ios|android}"; SCHEMA="${3:?схема}"; shift 3

SHA="$(git -C "$REPO" rev-parse --short=10 "$REF^{commit}")"
DEST="${GOLDEN_PREV_DIR:-/tmp/liza-prev-$SHA}"
if [ ! -f "$DEST/clients/flutter/pubspec.yaml" ]; then
  mkdir -p "$DEST"
  git -C "$REPO" archive "$SHA" clients/flutter | tar -x -C "$DEST"
  # gitignored, но нужен сборке Android (тот же для всех ступеней).
  for f in android/app/google-services.json; do
    [ -f "$FLUTTER_DIR/$f" ] && cp "$FLUTTER_DIR/$f" "$DEST/clients/flutter/$f"
  done
  ( cd "$DEST/clients/flutter" && flutter pub get >/dev/null && flutter gen-l10n >/dev/null )
fi
grep -E '^  matrix:' "$DEST/clients/flutter/pubspec.yaml" | sed "s/^/[golden-rollback] дерево $SHA: /"
exec bash "$HERE/golden-run.sh" open "$PLAT" "$SCHEMA" --tree "$DEST/clients/flutter" --label "prev-$SHA" "$@"
