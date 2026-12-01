#!/bin/sh -ve

flutter pub get

# WASM собираем из того же релиза dart-vodozemac, что и Dart-пакет `vodozemac`
# (dart/ в том же репо), который реально стоит в pubspec.lock. Тег из диапазона
# `flutter_vodozemac: ^0.7.0` в pubspec.yaml промахивается: lock берёт 0.7.1, а
# с 0.9.1 теги пишутся как `v0.9.1` — `git clone -b 0.9.1` падает.
version=$(yq '.packages.vodozemac.version' < pubspec.lock)
rm -rf .vodozemac
git clone --depth 1 https://github.com/famedly/dart-vodozemac.git -b "${version}" .vodozemac \
  || git clone --depth 1 https://github.com/famedly/dart-vodozemac.git -b "v${version}" .vodozemac

# Гейт: биндинги, собранные не из того исходника, грузятся, но в рантайме
# flutter_rust_bridge падает на несовпадении content hash — E2EE на Web мёртв,
# а сборка «зелёная». Сверяем хэш клона с хэшем Dart-пакета из pub-cache.
pkg_dir=$(python3 -c 'import json,sys
from urllib.parse import urlparse, unquote
for p in json.load(open(".dart_tool/package_config.json"))["packages"]:
    if p["name"] == "vodozemac":
        print(unquote(urlparse(p["rootUri"]).path))' )
want=$(grep -o 'rustContentHash => -*[0-9]*' "$pkg_dir/lib/src/generated/frb_generated.dart")
got=$(grep -o 'rustContentHash => -*[0-9]*' .vodozemac/dart/lib/src/generated/frb_generated.dart)
if [ -z "$want" ] || [ "$want" != "$got" ]; then
  echo "✗ vodozemac ${version}: rustContentHash клона ($got) ≠ pub-пакета ($want)" >&2
  exit 1
fi

cd .vodozemac
# Уже установленный codegen не переустанавливаем: `cargo install` и тогда идёт в
# индекс crates.io, а без сети (или в кэше CI) это лишний отказ/10 минут.
command -v flutter_rust_bridge_codegen >/dev/null || cargo install flutter_rust_bridge_codegen
flutter_rust_bridge_codegen build-web --dart-root dart --rust-root $(readlink -f rust) --release
cd ..
rm -f ./assets/vodozemac/vodozemac_bindings_dart*
mv .vodozemac/dart/web/pkg/vodozemac_bindings_dart* ./assets/vodozemac/
rm -rf .vodozemac

flutter gen-l10n

dart compile js ./web/native_executor.dart -o ./web/native_executor.js -m

# Мониторинг ошибок (dart-defines, no-op без LIZA_FLUTTER_DSN)
. "$(dirname "$0")/_monitoring-args.sh"

# Контур сборки. Без APP_ENV=dev клиент берёт defaultValue 'prod' из
# app_config.dart и ходит в прод-auth-proxy — даже будучи выложенным на
# dev.web.liza.ru (так dev-домен раздавал prod-авторизацию до 2026-08-03).
APP_ENV="${APP_ENV:-prod}"

# Идентификатор деплоя: одна переменная уходит и в бандл (константа
# WEB_DEPLOY_ID), и в version.json (поле deploy_id). Открытая вкладка
# сравнивает их и предлагает перезагрузиться (WebUpdateChecker, заявка №42).
# Время в id — чтобы различались и пересборки одного коммита с правками.
WEB_DEPLOY_ID="$(git rev-parse --short HEAD 2>/dev/null || echo nogit)-$(date +%s)"

flutter build web --release --dart-define=APP_ENV="$APP_ENV" \
  --dart-define=WEB_DEPLOY_ID="$WEB_DEPLOY_ID" $MONITORING_ARGS
python3 - "$WEB_DEPLOY_ID" <<'PY'
import json, sys
path = "build/web/version.json"
with open(path, encoding="utf-8") as f:
    data = json.load(f)
data["deploy_id"] = sys.argv[1]
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False)
PY
python3 ./scripts/remove_legacy_branding.py

# Cache-busting главного бандла.
#
# Flutter НЕ версионирует имена: main.dart.js одинаков от сборки к сборке,
# поэтому браузер с закешированной копией может отдать старый код до
# ревалидации (а service worker — ещё одну перезагрузку сверх того).
# Дописываем к ссылке ?v=<sha256 бандла> в flutter_bootstrap.js: URL меняется
# ТОЛЬКО когда изменилось содержимое, поэтому лишних загрузок 11 МБ нет.
#
# Именно query, а не переименование файла: внутри main.dart.js захардкожены
# имена 53 deferred-частей (main.dart.js_NNN.part.js) — переименование
# потребовало бы переписывать минифицированный JS. Для nginx query-строка при
# поиске файла на диске игнорируется, а для браузера это другой URL.
# flutter_bootstrap.js отдаётся с no-store, поэтому новую ссылку клиент
# увидит сразу; index.html править не нужно — он грузит bootstrap по имени.
./scripts/web-cache-bust.sh
# rm -rf ../../liza/test/**
# cp -rf ./build/web/* ../../liza/test/
