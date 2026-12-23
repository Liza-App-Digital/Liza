#!/usr/bin/env bash
# Тесты Synapse на Маке — в официальном образе той же версии: готового колеса с synapse_rust под
# macOS нет, а собирать Rust ради одного теста — минуты.
#   synapse-tests.sh trial  tests.rest.client.test_x …      форк (servers/synapse/src/tests)
#   synapse-tests.sh pytest modules/x/tests/test_y.py …     модули (пути от servers/synapse)
set -euo pipefail
cd "$(dirname "$0")/../../../../servers"
mode=$1; shift
v=$(sed -n 's/^version = "\(.*\)"/\1/p' synapse/src/pyproject.toml | head -1)
deps=${TMPDIR:-/tmp}/liza-synapse-test-deps-$v
mkdir -p "$deps"
exec docker run --rm -i --entrypoint sh -v "$PWD:/repo/servers:ro" -v "$deps:/deps" -e PYTHONDONTWRITEBYTECODE=1 \
  "matrixdotorg/synapse:v$v" -c '
  set -e
  [ -e /deps/.ok ] || { pip install -q --root-user-action=ignore --target /deps pytest pytest-asyncio parameterized && touch /deps/.ok; }
  mode=$1; shift
  if [ "$mode" = trial ]; then
    mkdir /w && cp -R /repo/servers/synapse/src/synapse /repo/servers/synapse/src/tests /w/
    # В форке нет двоичной части и схемы SQLite (*.sqlite в .gitignore) — берём из образа.
    cd /usr/local/lib/python3*/site-packages/synapse
    cp synapse_rust*.so /w/synapse/
    for f in $(find storage/schema -name "*.sqlite"); do [ -e "/w/synapse/$f" ] || cp "$f" "/w/synapse/$f"; done
    cd /w && PYTHONPATH=/w:/deps exec python -m twisted.trial "$@"
  fi
  mkdir /shim && ln -s /repo/servers/synapse/modules /shim/synapse_modules
  cd /repo/servers/synapse
  PYTHONPATH=/shim:/repo/servers/synapse/modules/miniapp:/deps exec python -m pytest -q -p no:cacheprovider "$@"
' sh "$mode" "$@"
