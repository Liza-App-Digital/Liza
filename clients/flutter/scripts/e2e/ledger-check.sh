#!/usr/bin/env bash
# Реконсиляция реестра регрессии (tests/registry/) с тестами (см. tests/registry/README.md).
# Источник правды о НАЛИЧИИ стража — grep тега `ledger:RL-<slug>` в тестах, НЕ парсинг
# markdown. Зелёность даёт прогон (/e2e-full), здесь — только присутствие/потеря.
#
# Три множества:
#   OK        — у записи есть страж-тег (auto/golden), присутствует и не @Skip
#   UNCOVERED — запись есть, стража нет / он skip / manual не отмечен → «возможно потеряно»
#   ORPHAN    — тег в тесте есть, записи нет → реестр отстал
# exit≠0 при любом UNCOVERED (кроме явно manual — те идут в чек-лист, не валят grep-чек).
#
# ledger-check.sh                      весь реестр (/e2e-full, run-all.sh)
# ledger-check.sh --scope [ключи scope.sh]   только записи, задетые правкой (сессия). scope.sh живёт
#   локально у владельца; без него сверяется весь реестр.
#   INDEX.md не пишет, чужой долг не показывает, полную сверку НЕ заменяет.
set -uo pipefail
cd "$(dirname "$0")/../../../.."   # корень репо

LEDGER_DIR="tests/registry"
# Сканим и серверные тесты: стражи с тегом ledger:RL-* живут не только во Flutter
# (авто-аудит 2026-07-30 нашёл теги в servers/auth-proxy/tests, невидимые скану).
# Глоб synapse-модулей разворачивается при подстановке без кавычек ниже.
TEST_DIRS="clients/flutter/test clients/flutter/integration_test clients/flutter/android/app/src/test servers/capsules/web/src/components/capsule/*.test.tsx servers/liza-bot-api/tests servers/miniapp-store/backend/tests servers/auth-proxy/tests servers/version-gate/tests servers/sygnal/tests servers/transcribe/tests servers/synapse/modules/*/tests servers/synapse/src/docker servers/synapse/src/tests/rest/client servers/synapse/src/tests/app servers/synapse/src/tests/handlers servers/bots servers/liza-memory/tests servers/pf2-demo-bot/tests servers/monitoring-notifier servers/laba-pro-site/scripts deploy/tests deploy/scripts scripts/etalon-console tests/whitelists"

[ -d "$LEDGER_DIR" ] || { echo "Нет $LEDGER_DIR — реестр не заведён"; exit 0; }

SCOPED=0
FILES=("$LEDGER_DIR"/RL-*.md)
if [ "${1:-}" = "--scope" ] && [ ! -f clients/flutter/scripts/e2e/scope.sh ]; then
  echo "scope.sh в этой копии нет (он локальный у владельца) — сверяю весь реестр."
elif [ "${1:-}" = "--scope" ]; then
  SCOPED=1; shift
  scope_ids=$(bash clients/flutter/scripts/e2e/scope.sh "$@" --ids) || exit 2
  [ -n "$scope_ids" ] || { echo "Правка не задела ни одной записи реестра (подробности — scope.sh)."; exit 0; }
  FILES=()
  while IFS= read -r i; do FILES+=("$LEDGER_DIR/$i.md"); done <<< "$scope_ids"
fi

# Теги, реально присутствующие в тестах: ledger:RL-<slug>
present_tags=$(grep -rhoE -I --exclude-dir=__pycache__ 'ledger:RL-[a-z0-9-]+' $TEST_DIRS 2>/dev/null | sed 's/^ledger://' | sort -u)
# Те же теги, но в @Skip/skip:-контексте (страж выключен) — грубо: строка с тегом или
# файл с тегом, где есть @Skip. Best-effort: файлы со skip рядом с тегом.
skipped_files=$(grep -rlE -I --exclude-dir=__pycache__ 'ledger:RL-[a-z0-9-]+' $TEST_DIRS 2>/dev/null | while read -r f; do
  grep -qE '@Skip|[^a-z]skip:[[:space:]]*(true|['\''"])' "$f" && echo "$f"; done)
# Теги этих файлов — одним проходом: grep всего дерева на каждую запись стоил двух минут.
skipped_tags_blob=$'\n'"$(printf '%s\n' "$skipped_files" | while read -r f; do
  [ -n "$f" ] && grep -hoE 'ledger:RL-[a-z0-9-]+' "$f"; done | sed 's/^ledger://' | sort -u)"$'\n'

# Ассерты критериев приёмки, реально присутствующие в тестах: AC:RL-<slug>/<N>.
# (внедрено после инцидента 3704 — см. README.md → «Критерии приёмки»)
present_ac=$(grep -rhoE -I --exclude-dir=__pycache__ 'AC:RL-[a-z0-9-]+/[0-9]+' $TEST_DIRS 2>/dev/null | sort -u)
# Тот же набор, но одной строкой с разделителями — для БЕЗ-ПОДПРОЦЕССНОЙ проверки
# принадлежности ниже. Прежде на каждый из ~1100 критериев порождалась пара
# `printf | grep -qx`; под нагрузкой запуск изредка не удавался, ненулевой код
# трактовался как «ассерта нет», и гейт ФЛАКОВАЛ на неизменном дереве
# (замерено 2026-09-08: AC_OK 879–881, AC_UNASSERTED 0–2 в трёх прогонах подряд,
# каждый раз с РАЗНЫМИ пунктами). Для блокирующего гейта это хуже, чем строгость:
# красный по случайности учит его игнорировать.
present_ac_blob=$'\n'"$present_ac"$'\n'
present_tags_blob=$'\n'"$present_tags"$'\n'   # та же флака была у UNCOVERED/ORPHAN (22.12.2026: 8 и 19 ложных)

# Поля всех записей — одним проходом awk (по процессу на поле полная сверка шла 50 с).
# Строка: файл US id US guard.type US status US created US visual US guard.render US area US заголовок
US=$'\x1f'
meta=$(LC_ALL=C awk -v US="$US" '
  function out() { if (file!="") print file US v["id"] US v["type"] US v["status"] US v["created"] US v["visual"] US v["render"] US v["area"] US title }
  function clean(s) { gsub(/[ \r"\047]/,"",s); return s }
  function put(k, s) { if (!(k in v)) v[k]=clean(s) }
  function top(s) { sub(/^[a-z]+: */,"",s); sub(/: .*/,"",s); return s }
  function bare(s) { sub(/[[:space:]]*#.*/,"",s); return s }
  FNR==1 { out(); file=FILENAME; split("",v); title=""; g=0 }
  /^id:[[:space:]]/     { put("id", top($0)) }
  /^status:[[:space:]]/ { put("status", top($0)) }
  /^area:[[:space:]]/   { put("area", top($0)) }
  /^visual:[[:space:]]/ { put("visual", bare(top($0))) }
  /^created:/ { s=$0; sub(/^created:[^0-9]*/,"",s); match(s,/^[0-9-]*/); put("created", substr(s,1,RLENGTH)) }
  /^guard:/ { g=1 }
  g && /^[[:space:]]+type:[[:space:]]/   { s=$0; sub(/.*type:[[:space:]]*/,"",s); put("type", s) }
  g && /^[[:space:]]+render:[[:space:]]/ { s=$0; sub(/.*render:[[:space:]]*/,"",s); put("render", bare(s)) }
  /^# / && title=="" { title=substr($0,3) }
  END { out() }
' "${FILES[@]}")

declare -a ok uncovered manual
# Перебор записей реестра
while IFS="$US" read -r f id gtype status _; do
  [ "$status" = "retired" ] && continue
  [ -z "$id" ] && continue

  case "$gtype" in
    manual) manual+=("$id") ;;
    none)   uncovered+=("$id (guard:none — нет автостража)") ;;
    auto|golden|*)
      if [[ "$present_tags_blob" == *$'\n'"$id"$'\n'* ]]; then
        # тег есть — проверим, не в skip-файле ли он
        if [[ "$skipped_tags_blob" == *$'\n'"$id"$'\n'* ]]; then
          uncovered+=("$id (страж под @Skip)")
        else
          ok+=("$id")
        fi
      else
        uncovered+=("$id (нет страж-тега в тестах)")
      fi
      ;;
  esac
done <<< "$meta"

# Сироты: теги в тестах без записи в реестре
ledger_ids=$(LC_ALL=C awk 'FNR==1{s=0} !s && /^id:[[:space:]]/{s=1; sub(/^id: */,""); gsub(/[ \r"\047]/,""); print}' "$LEDGER_DIR"/RL-*.md | sort -u)
ledger_ids_blob=$'\n'"$ledger_ids"$'\n'
declare -a orphan
while IFS= read -r t; do
  [ -z "$t" ] && continue
  [[ "$ledger_ids_blob" == *$'\n'"$t"$'\n'* ]] || orphan+=("$t")
done <<< "$present_tags"

# ── СЛОВАРЬ area ──
# Неизвестное значение БЛОКИРУЕТ; прежнее написание из словаря — предупреждение, чтобы
# запись параллельной сессии не роняла чужой прогон.
declare -a bad_area old_area
AREAS="$LEDGER_DIR/_areas.tsv"
if [ -f "$AREAS" ]; then
  while IFS=$'\t' read -r kind id val new; do
    case "$kind" in
      BAD) bad_area+=("$id ($val)") ;;
      OLD) old_area+=("$id ($val → $new)") ;;
    esac
  done < <(LC_ALL=C awk -F'\t' '
    FILENAME==ARGV[1] { if ($0 !~ /^#/ && $1!="") { ok[$1]=1; n=split($3,o,","); for(i=1;i<=n;i++) old[o[i]]=$1 } next }
    FNR==1 { seen=0 }
    !seen && /^area:/ { seen=1; v=$0; sub(/^area:[ ]*/,"",v); sub(/[ ]*#.*/,"",v); gsub(/[ \r"]/,"",v)
      id=FILENAME; sub(/.*\//,"",id); sub(/\.md$/,"",id)
      if (v in ok) next
      if (v in old) print "OLD\t" id "\t" v "\t" old[v]; else print "BAD\t" id "\t" (v==""?"пусто":v) "\t-" }
  ' "$AREAS" "${FILES[@]}")
fi

# ── КРИТЕРИИ ПРИЁМКИ: каждое заявленное утверждение AC-N покрыто? ──
# (внедрено после инцидента 3704: требование «оба времени ВСЕГДА на одном уровне»
# было в прозе, но страж проверял РЕПЛИКУ → баг уехал. Теперь покрытие меряется
# на гранулярности УТВЕРЖДЕНИЯ, а не файла.) Для каждой записи с разделом
# «## Критерии приёмки» разбираем пункты «- [ ] **AC-N** …»:
#   AC_OK         — пункт помечен manual ИЛИ есть ассерт-тег AC:RL-<slug>/N в тестах
#   AC_MANUAL     — пункт с «manual» → в обязательный чек-лист /e2e-full
#   AC_UNASSERTED — заявлен, но ни ассерта, ни manual → БЛОКИРУЕТ (аналог UNCOVERED
#                   на уровне утверждения приёмки — ядро механизма)
#   AC_DROPPED    — «- [~] **AC-N** … списан: ГГГГ-ММ-ДД (причина)»: проверять больше нечего.
#                   Без даты или причины отметка [~] ничего не значит — пункт идёт обычным путём.
NEVER_CHECKED='last_manual_check:[[:space:]]*(—|-|нет|никогда)'
declare -a ac_ok ac_manual ac_unasserted ac_stale_manual mock_only ac_dropped
AC_DROP_RE='списан:[[:space:]]*20[0-9][0-9]-[01][0-9]-[0-3][0-9][[:space:]]*\([^)]+\)'
while IFS="$US" read -r f fid _ fstatus _ vis render _; do
  [ "$fstatus" = "retired" ] && continue
  [ -z "$fid" ] && continue
  # пункты критериев приёмки: "- [ ] **AC-N** …" — МНОГОСТРОЧНЫЕ (перенос строки в
  # markdown), поэтому склеиваем весь текст пункта до следующего AC/раздела, иначе
  # «manual» на перенесённой строке не виден (баг ретро-заполнения footer). awk
  # эмитит "N<US>полный_текст_пункта".
  while IFS= read -r item; do
    n=${item%%$'\x1f'*}
    text=${item#*$'\x1f'}
    [ -z "$n" ] && continue
    if [[ "$text" =~ ^[[:space:]]*-\ \[~\] && "$text" =~ $AC_DROP_RE ]]; then
      ac_dropped+=("$fid/AC-$n")
      continue
    fi
    if [[ "$text" == *[Mm][Aa][Nn][Uu][Aa][Ll]* ]]; then
      ac_manual+=("$fid/AC-$n")
      # AC_STALE_MANUAL (advisory, НЕ блокирует): пункт объявлен ручным, но
      # ручной проверки не было НИ РАЗУ (`last_manual_check: —`). Без этого
      # бакета «—» неотличимо от вчерашней даты, и критерий молчит бессрочно:
      # у RL-media-send-instant-bubble так пролежали пять пунктов, один из
      # которых (AC-14) был записан ОБРАТНО реальности и вскрылся только
      # состязательной комиссией 2026-09-08.
      #
      # Почему advisory, а не блок. Сейчас достаточно, чтобы подстрока
      # `manual` встретилась в тексте пункта ГДЕ УГОДНО — включая саму подпись
      # `last_manual_check`. По репозиторию так классифицированы ~299 пунктов.
      # Ужесточение матча (только токен после «— guard:») переклассифицирует
      # неизвестную их долю в блокирующий AC_UNASSERTED и разом уронит
      # /e2e-full ВСЕМ задачам. Поэтому сперва мерим долг громко, разбираем
      # его отдельной задачей — и только потом ужесточаем.
      if [[ "$text" =~ $NEVER_CHECKED ]]; then
        ac_stale_manual+=("$fid/AC-$n")
      fi
    elif [[ "$present_ac_blob" == *$'\n'"AC:$fid/$n"$'\n'* ]]; then
      ac_ok+=("$fid/AC-$n")
    else
      ac_unasserted+=("$fid/AC-$n (нет ассерта AC:$fid/$n на реальном виджете)")
    fi
  done < <(awk '
    /^## Критерии приёмки/{inac=1; next}
    inac && /^## /{if(cur!="")print curN "\x1f" cur; inac=0; cur=""}
    inac && /- \[.\][[:space:]]*\*\*AC-[0-9]+\*\*/{
      if(cur!="")print curN "\x1f" cur;
      match($0,/AC-[0-9]+/); curN=substr($0,RSTART+3,RLENGTH-3); cur=$0; next
    }
    inac && cur!=""{cur=cur " " $0}
    END{if(cur!="")print curN "\x1f" cur}
  ' "$f")

  # MOCK_ONLY (advisory): UI-запись (visual required/recommended), чей страж —
  # не реальный виджет (guard.render pure-function / не указан). Это тот класс,
  # на котором горели: мок-реплика зелёная, реальный рендер багованный.
  if [ "$vis" = "required" ] || [ "$vis" = "recommended" ]; then
    if [ "$render" = "pure-function" ] || [ -z "$render" ]; then
      mock_only+=("$fid (visual:$vis, guard.render:${render:-НЕ_УКАЗАН} — не реальный рендер)")
    fi
  fi
done <<< "$meta"

# ── ОБРАТНЫЙ АУДИТ: серверные feature-signal без ledger-стража ──
# Прежде реестр был ОДНОНАПРАВЛЕННЫМ: «у каждой RL-записи есть тег?». Он НЕ ловил
# «у каждой фичи есть RL-запись?», из-за чего серверная фича без записи давала
# ложные «UNCOVERED 0» (инцидент 2026-07-20: attach/rename задеплоены без реестра).
# Теперь: «фича» liza-bot-api = именованная button_id-константа botfather
# (_X = "prefix."). Перечисляем их ИЗ КОДА (источник истины — новый префикс
# войдёт в аудит сам) и каждую КЛАССИФИЦИРУЕМ:
#   • в карте _rl_slug_for → её RL-slug должен иметь живой тег (иначе UNPINNED);
#   • в _feat_ignored → осознанно вне аудита (не фича / задокументированный долг);
#   • ни там ни там → UNCLASSIFIED (новый сигнал — заведи RL+тег или внеси в ignore).
# НЕ блокирует (advisory): честный сигнал вместо тишины. Правила — tests/registry/README.md.
_rl_slug_for() {  # button_id-префикс → RL-slug пинованной фичи ("" = нет в карте)
  case "$1" in
    myapps.attach.|myapps.attach.pick.) echo "RL-miniapp-attach-to-bot" ;;
    mybots.rename.)                      echo "RL-botfather-rename-bot" ;;
    mybots.describe.)                    echo "RL-botfather-bot-description-topic" ;;
    mybots.visibility.)                  echo "RL-private-bots" ;;
    # конфиг кнопок быстрого доступа (вкл/выкл + label, композер и список чатов)
    mybots.buttons.|myapps.buttons.|myapps.btn.composer.label.|myapps.btn.composer.toggle.|myapps.btn.list.label.|myapps.btn.list.toggle.)
                                         echo "RL-bot-miniapp-button-config" ;;
    # пикер бота в режиме «собрать в конструкторе» (/miniapp-constraction)
    buildapp.bot.pick.|buildapp.bot.create) echo "RL-botfather-miniapp-constructor-command" ;;
    *) echo "" ;;
  esac
}
_feat_ignored() {  # префиксы осознанно вне аудита (return 0 = игнор)
  case "$1" in
    # BACKLOG (долг реестра, НЕ тихая потеря): /mybots detail и /newapp picker
    # исторически без RL — завести RL-botfather-mybots-detail / RL-newapp-bot-picker.
    mybots.show.|mybots.token.|mybots.delete.|mybots.delete_confirm.|newapp.bot.pick.) return 0 ;;
    *) return 1 ;;
  esac
}
declare -a unpinned_feat unclassified_feat
_BF="servers/liza-bot-api/botfather"
if [ -d "$_BF" ]; then
  while IFS= read -r pfx; do
    [ -z "$pfx" ] && continue
    slug=$(_rl_slug_for "$pfx")
    if [ -n "$slug" ]; then
      printf '%s\n' "$present_tags" | grep -qx "$slug" || unpinned_feat+=("$pfx → $slug (тег пропал)")
    elif _feat_ignored "$pfx"; then :
    else unclassified_feat+=("$pfx"); fi
  done < <(grep -rhoE '_[A-Z][A-Z_]*[[:space:]]*=[[:space:]]*"[a-z][a-z_]*(\.[a-z_]+)*\."' \
             "$_BF"/handlers.py "$_BF"/miniapp.py 2>/dev/null \
           | sed -E 's/.*=[[:space:]]*"([^"]+)"/\1/' | sort -u)
fi

# ── отчёт ──
echo "════════ Реконсиляция реестра регрессии ════════"
printf 'OK (%d): %s\n'        "${#ok[@]}"        "${ok[*]:-—}"
printf 'MANUAL (%d): %s\n'    "${#manual[@]}"    "${manual[*]:-—}"
printf 'UNCOVERED (%d): %s\n' "${#uncovered[@]}" "${uncovered[*]:-—}"
printf 'ORPHAN (%d): %s\n'    "${#orphan[@]}"    "${orphan[*]:-—}"
printf 'AC_OK (%d): %s\n'         "${#ac_ok[@]}"         "${ac_ok[*]:-—}"
printf 'AC_MANUAL (%d): %s\n'     "${#ac_manual[@]}"     "${ac_manual[*]:-—}"
printf 'AC_STALE_MANUAL (%d): %s\n' "${#ac_stale_manual[@]}" "${ac_stale_manual[*]:-—}"
printf 'AC_DROPPED (%d): %s\n'    "${#ac_dropped[@]}"    "${ac_dropped[*]:-—}"
printf 'AC_UNASSERTED (%d): %s\n' "${#ac_unasserted[@]}" "${ac_unasserted[*]:-—}"
printf 'MOCK_ONLY (%d): %s\n'     "${#mock_only[@]}"     "${mock_only[*]:-—}"
printf 'UNPINNED_FEATURES (%d): %s\n'     "${#unpinned_feat[@]}"     "${unpinned_feat[*]:-—}"
printf 'UNCLASSIFIED_FEATURES (%d): %s\n' "${#unclassified_feat[@]}" "${unclassified_feat[*]:-—}"
printf 'BAD_AREA (%d): %s\n'      "${#bad_area[@]}"      "${bad_area[*]:-—}"
printf 'OLD_AREA (%d): %s\n'      "${#old_area[@]}"      "${old_area[*]:-—}"
[ ${#bad_area[@]} -gt 0 ] && echo "→ BAD_AREA: значения нет в словаре $AREAS — БЛОКИРУЕТ. Возьми существующее или добавь строку в словарь."
[ ${#old_area[@]} -gt 0 ] && echo "→ OLD_AREA (advisory): прежнее написание, замени на указанное."
[ ${#ac_unasserted[@]} -gt 0 ] && echo "→ AC_UNASSERTED: критерий приёмки без стража-ассерта (AC:RL-…/N) — БЛОКИРУЕТ. Напиши ассерт на РЕАЛЬНОМ виджете или пометь пункт manual."
[ ${#ac_manual[@]} -gt 0 ] && echo "→ AC_MANUAL: ручные критерии приёмки — в обязательный чек-лист /e2e-full (нельзя пропустить молча)."
[ ${#ac_stale_manual[@]} -gt 0 ] && echo "→ ⚠ AC_STALE_MANUAL: ручной критерий, не проверявшийся НИ РАЗУ (last_manual_check: —). Не блокирует, но это долг: проверь и проставь дату либо переведи в авто-ассерт."
[ ${#mock_only[@]} -gt 0 ] && echo "→ MOCK_ONLY (advisory): UI-запись без guard.render:real-widget/device — страж, вероятно, тестирует реплику/примитив, а не реальный рендер (см. README → «страж рендерит прод-виджет»)."
[ ${#unpinned_feat[@]} -gt 0 ] && echo "→ UNPINNED_FEATURES: фича в карте, но ledger-тег стража исчез — верни тег."
[ ${#unclassified_feat[@]} -gt 0 ] && echo "→ UNCLASSIFIED_FEATURES: новый серверный button_id-сигнал. Заведи RL-запись + тег и внеси в _rl_slug_for; либо в _feat_ignored, если это не пользовательская фича. (Не блокирует — честный сигнал.)"
[ ${#manual[@]} -gt 0 ] && echo "→ MANUAL-стражи требуют ручной проверки (см. тело записей в $LEDGER_DIR)."
[ ${#orphan[@]} -gt 0 ] && echo "→ ORPHAN: заведи RL-запись на эти теги (реестр отстал)."

if [ "$SCOPED" = 0 ]; then
if [ -f clients/flutter/scripts/e2e/scope.py ]; then
  stale=$(python3 clients/flutter/scripts/e2e/scope.py lint) || true
  [ -n "$stale" ] && printf '%s\n→ COVERS_STALE/COVERS_ZONE (advisory): covers указывает в пустоту — файл переехал? Поправь путь в записи, иначе scope.sh её не найдёт.\n' "$stale"
fi

# ── генерируемый индекс (журнал «отражает текущее состояние», не ведётся руками) ──
# Это снимок ПОСЛЕДНЕЙ реконсиляции, а не хранимый статус: бакет (OK/UNCOVERED/MANUAL)
# вычислен прогоном, дедуп — по slug. INDEX.md в .gitignore (реестр избегает
# merge-конфликтов агрегатов — потому формат «файл-на-запись»; индекс регенерируем).
ok_blob=" ${ok[*]:-} "; manual_blob=" ${manual[*]:-} "
bucket_of() {  # id → бакет по уже посчитанным множествам
  case "$ok_blob" in *" $1 "*) echo OK; return ;; esac
  case "$manual_blob" in *" $1 "*) echo MANUAL; return ;; esac
  echo UNCOVERED
}
INDEX="$LEDGER_DIR/INDEX.md"
{
  echo "# Реестр регрессии — индекс (СГЕНЕРИРОВАН, не править руками)"
  echo
  echo "Снимок последней реконсиляции \`make e2e-ledger\`. Источник правды о"
  echo "зелёности — прогон \`/e2e-full\`, не этот файл. Описание — \`README.md\`,"
  echo "детали инварианта — в \`RL-<slug>.md\`."
  echo
  echo "| ID | Область | Страж | Статус реестра | Инвариант |"
  echo "|---|---|---|---|---|"
  while IFS="$US" read -r f id gtype status _ _ _ area title; do
    [ -z "$id" ] && { echo "⚠ $f без поля id: — пропущен в индексе" >&2; continue; }
    title=${title//$'\r'/}; title=${title//\\/\\\\}; title=${title//|/\\|}  # разделитель таблицы
    if [ "$status" = "retired" ]; then b="retired"; else b=$(bucket_of "$id"); fi
    echo "| \`$id\` | ${area:-—} | ${gtype:-—} | $b | ${title:-—} |"
  done <<< "$meta"
} > "$INDEX"
echo "→ Индекс обновлён: $INDEX (gitignored, снимок реконсиляции)."
fi

if [ ${#uncovered[@]} -eq 0 ] && [ ${#ac_unasserted[@]} -eq 0 ] && [ ${#bad_area[@]} -eq 0 ]; then
  [ "$SCOPED" = 1 ] && echo "→ Проверено записей: ${#FILES[@]} (только задетые правкой; весь реестр — /e2e-full)."
  echo "→ Все авто-записи имеют живой страж-тег; заявленные критерии приёмки покрыты."
  exit 0
else
  [ ${#uncovered[@]} -gt 0 ] && echo "→ UNCOVERED: возможно потеряно — заведи/почини страж."
  [ ${#ac_unasserted[@]} -gt 0 ] && echo "→ AC_UNASSERTED: критерий приёмки без покрытия — ассерт на реальном виджете или manual."
  exit 1
fi
