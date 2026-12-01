#!/usr/bin/env bash
# Манифест golden-БД (tests/sdk_upgrade/golden-manifest.json, в git) и сверка
# локальной копии снимков (~/.liza-golden-db, ВНЕ git) по sha256.
#
#   golden-fetch.sh                         сверить все записи status=ok с локальной копией
#   golden-fetch.sh --record <схема> <платф>  внести снятые снимки платформы (sha256, размер,
#                                           sha генератора и дерева, дата из meta.json)
#   golden-fetch.sh --mark <схема> <платф> <status> "<note>"
#                                           платформа без снимка: infra-fail | not-captured
#
# В git — только хэши и метаданные. Сами БД, пароль БД и ключ восстановления
# лежат лишь в ~/.liza-golden-db (синтетические аккаунты liza.local).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
FLUTTER_DIR="$(cd "$HERE/../.." && pwd)"
REPO="$(cd "$FLUTTER_DIR/../.." && pwd)"
MANIFEST="${GOLDEN_MANIFEST:-$REPO/tests/sdk_upgrade/golden-manifest.json}"
ROOT="${GOLDEN_DB_ROOT:-$HOME/.liza-golden-db}"
GEN_SHA="$(git -C "$REPO" log -1 --format=%H -- clients/flutter/integration_test/sdk_upgrade/golden_generate_test.dart 2>/dev/null || true)"
HEAD_SHA="$(git -C "$REPO" rev-parse HEAD)"

exec python3 - "$MANIFEST" "$ROOT" "$GEN_SHA" "$HEAD_SHA" "$@" <<'PY'
import hashlib, json, os, sys
manifest, root, gen_sha, head_sha, *args = sys.argv[1:]

def load():
    if os.path.exists(manifest):
        with open(manifest) as f:
            return json.load(f)
    return {"about": "golden-БД обновления matrix SDK; файлы — в ~/.liza-golden-db/<схема>/<платформа>/<вариант>/, "
                     "здесь только sha256. Сверка: clients/flutter/scripts/sdk-upgrade/golden-fetch.sh",
            "entries": []}

def save(m):
    m["entries"].sort(key=lambda e: (e["schema"], e["platform"], e["variant"]))
    os.makedirs(os.path.dirname(manifest), exist_ok=True)
    with open(manifest, "w") as f:
        json.dump(m, f, ensure_ascii=False, indent=2)
        f.write("\n")

def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def upsert(m, e):
    m["entries"] = [x for x in m["entries"]
                    if (x["schema"], x["platform"], x["variant"]) != (e["schema"], e["platform"], e["variant"])]
    m["entries"].append(e)

if not args:
    m = load()
    bad = 0
    for e in m["entries"]:
        tag = "%s/%s/%s" % (e["schema"], e["platform"], e["variant"])
        if e.get("status") != "ok":
            print("--  %-36s %s: %s" % (tag, e.get("status"), e.get("note", "")))
            continue
        was = bad
        for name, info in sorted(e["files"].items()):
            p = os.path.join(root, e["schema"], e["platform"], e["variant"], name)
            if not os.path.exists(p):
                print("НЕТ %s/%s" % (tag, name)); bad += 1
            elif sha(p) != info["sha256"]:
                print("SHA %s/%s не совпадает" % (tag, name)); bad += 1
        if bad == was:
            print("ok  %s" % tag)
    sys.exit(1 if bad else 0)

cmd = args[0]
if cmd == "--record" and len(args) == 3:
    schema, plat = args[1], args[2]
    base = os.path.join(root, schema, plat)
    variants = sorted(d for d in os.listdir(base) if os.path.isdir(os.path.join(base, d))) if os.path.isdir(base) else []
    if not variants:
        sys.exit("нет снимков в %s" % base)
    m = load()
    for v in variants:
        d = os.path.join(base, v)
        files = {n: {"sha256": sha(os.path.join(d, n)), "size": os.path.getsize(os.path.join(d, n))}
                 for n in sorted(os.listdir(d)) if not n.endswith(".part")}
        if "db.sqlite" not in files or "meta.json" not in files:
            sys.exit("неполный снимок %s" % d)
        with open(os.path.join(d, "meta.json")) as f:
            meta = json.load(f)
        upsert(m, {"schema": schema, "platform": plat, "variant": v, "status": "ok",
                   "generated_at": meta.get("generated_at"), "user_id": meta.get("user_id"),
                   "device_id": meta.get("device_id"), "has_wal": meta.get("has_wal"),
                   "generator_sha": gen_sha, "tree_sha": head_sha, "files": files})
        print("записано %s/%s/%s (%d файлов)" % (schema, plat, v, len(files)))
    save(m)
elif cmd == "--mark" and len(args) == 5:
    schema, plat, status, note = args[1:]
    if status not in ("infra-fail", "not-captured"):
        sys.exit("status: infra-fail | not-captured")
    m = load()
    upsert(m, {"schema": schema, "platform": plat, "variant": "*", "status": status, "note": note,
               "tree_sha": head_sha})
    save(m)
    print("помечено %s/%s: %s" % (schema, plat, status))
else:
    sys.exit("использование: см. шапку golden-fetch.sh")
PY
