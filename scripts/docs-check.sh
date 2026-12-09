#!/usr/bin/env bash
# halogen-stack — проверка самих документов, а не сервера.
#
# Назначение: не давать CLAUDE.md расползаться и вести его в противоречие с
# docs/. Правила сформулированы в самом CLAUDE.md, §8 «Соглашения»; этот скрипт
# — их механическая часть. Прогонять перед финальным коммитом смены:
#
#   node scripts/docs-check.sh      # нет — bash: bash scripts/docs-check.sh
#   bash scripts/docs-check.sh -v   # печатать найденные вхождения
#
# Проверяет:
#   1. бюджет размера CLAUDE.md (≤ 70 KB и ≤ 700 строк);
#   2. «Точка смены» упоминается ровно один раз и это ссылка на /notes/entrypoint.md;
#   3. нигде нет зачёркнутого `~~…~~` — принятое решение уезжает в /notes/archive/revoked.md;
#   4. в CLAUDE.md и чек-листе нет реальных адресов: ни LAN-интерфейса (там
#      <LAN_IP>), ни публичного (там <PUBLIC_IP>); если .env читается,
#      фактический LAN_IP не встречается в репозитории;
#   5. разделы CLAUDE.md на месте (1…10, 1.1, 1.2) и §-ссылки разрешаются —
#      и в самом CLAUDE.md, и в ссылках вида «CLAUDE.md §5», и «чек-лист §B»;
#   6. чек-лист не велит писать результат прогона в CLAUDE.md §10;
#   7. /notes/ (если примонтирован) содержит то, на что указывают документы.
#
# Ничего не меняет. На сервере /notes/ нет — соответствующие проверки уходят в SKIP.

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
cd -- "$ROOT" || exit 1

VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

if [ -t 1 ]; then C_G=$(printf '\033[32m'); C_R=$(printf '\033[31m')
  C_Y=$(printf '\033[33m'); C_B=$(printf '\033[1m'); C_0=$(printf '\033[0m')
else C_G=""; C_R=""; C_Y=""; C_B=""; C_0=""; fi

N_PASS=0; N_FAIL=0; N_SKIP=0
pass()  { N_PASS=$((N_PASS+1)); printf '  %sPASS%s %s\n' "$C_G" "$C_0" "$1"; }
fail()  { N_FAIL=$((N_FAIL+1)); printf '  %sFAIL%s %s\n' "$C_R" "$C_0" "$1"; }
skip()  { N_SKIP=$((N_SKIP+1)); printf '  %sSKIP%s %s\n' "$C_Y" "$C_0" "$1"; }
info()  { printf '  ·    %s\n' "$1"; }
note()  { printf '       %s\n' "$1"; }
show()  { [ "$VERBOSE" = 1 ] && printf '       %s\n' "$1"; return 0; }

DOC=CLAUDE.md
CHK=docs/server-test-checklist.md
NOTES=${NOTES_DIR:-/notes}
MAX_BYTES=$((70*1024)); MAX_LINES=700

printf '%s1. Бюджет и структура CLAUDE.md%s\n' "$C_B" "$C_0"
[ -f "$DOC" ] || { fail "$DOC не найден"; exit 1; }
BYTES=$(wc -c < "$DOC" | tr -d ' '); LINES=$(wc -l < "$DOC" | tr -d ' ')
if [ "$BYTES" -le "$MAX_BYTES" ]; then
  pass "CLAUDE.md $((BYTES/1024)) KB из $((MAX_BYTES/1024)) KB"
else
  fail "CLAUDE.md $BYTES байт — превышен бюджет $MAX_BYTES; что-то нужно перенести в /notes/ или docs/"
fi
if [ "$LINES" -le "$MAX_LINES" ]; then
  pass "CLAUDE.md $LINES строк из $MAX_LINES"
else
  fail "CLAUDE.md $LINES строк — превышен бюджет $MAX_LINES"
fi

for n in 1 2 3 4 5 6 7 8 9 10; do
  grep -q "^## $n\. " "$DOC" || fail "в CLAUDE.md нет раздела ## $n."
done
for n in "1.1" "1.2"; do
  grep -q "^### $n" "$DOC" || fail "в CLAUDE.md нет подраздела ### $n"
done
grep -q '^## 1\. ' "$DOC" && grep -q '^## 10\. ' "$DOC" && pass "разделы 1…10 и 1.1/1.2 на месте"

printf '\n%s2. Точка смены%s\n' "$C_B" "$C_0"
EP=$(grep -cE 'Точка (смены|входа)' "$DOC")
if [ "$EP" -eq 1 ]; then
  pass "блок «Точка …» в единственном экземпляре"
else
  fail "упоминаний «Точка смены / Точка входа»: $EP — актуальная одна, и она в /notes/entrypoint.md"
  grep -nE 'Точка (смены|входа)' "$DOC" | while IFS= read -r l; do note "$l"; done
fi
if grep -q '/notes/entrypoint\.md' "$DOC"; then
  pass "CLAUDE.md ссылается на /notes/entrypoint.md"
else
  fail "CLAUDE.md не ссылается на /notes/entrypoint.md — точка смены потерялась"
fi
if grep -q '/notes/journal' "$DOC"; then
  pass "CLAUDE.md §10 указывает на /notes/journal/"
else
  fail "CLAUDE.md §10 не указывает на /notes/journal/ — журнал поедет обратно в репозиторий"
fi

printf '\n%s3. Зачёркнутое%s\n' "$C_B" "$C_0"
STRIKE=$(grep -rn '~~' "$DOC" README.md docs/ 2>/dev/null | wc -l | tr -d ' ')
if [ "$STRIKE" -eq 0 ]; then
  pass "зачёркнутого нет — закрытые решения живут в /notes/archive/revoked.md"
else
  fail "записей с «~~»: $STRIKE — вычеркнутое переезжает в /notes/archive/revoked.md"
  grep -rn '~~' "$DOC" README.md docs/ 2>/dev/null | head -5 | while IFS= read -r l; do note "$l"; done
fi

printf '\n%s4. Реальные адреса в репозитории%s\n' "$C_B" "$C_0"
# Рабочие документы (CLAUDE.md, чек-лист) обязаны использовать <LAN_IP>. В
# admin-router-mikrotik.md адреса — учебные примеры RouterOS, они допустимы, но
# печатаются как info: если адрес хоста совпадёт с примером, его стоит сменить.
ADDR=$(grep -nE '192\.168\.[0-9]+\.[0-9]+' "$DOC" "$CHK" 2>/dev/null | wc -l | tr -d ' ')
if [ "$ADDR" -eq 0 ]; then
  pass "в CLAUDE.md и чек-листе адреса LAN-интерфейса нет — только <LAN_IP>"
else
  fail "строк с адресом из 192.168.0.0/16 в рабочих документах: $ADDR — там должен быть <LAN_IP> (§8)"
  grep -nE '192\.168\.[0-9]+\.[0-9]+' "$DOC" "$CHK" 2>/dev/null | head -5 | while IFS= read -r l; do note "$l"; done
fi
# 4b. публичные адреса. В рабочих документах их быть не может — там <PUBLIC_IP>
# (§8). Литералы ниже служебные: wildcard, loopback и DNS-пробы чек-листа;
# приватные диапазоны тоже не считаются (10.80.0.1 — туннель WG, §1.2).
PUB=""
for ip in $(grep -hoE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "$DOC" "$CHK" 2>/dev/null | sort -u); do
  case "$ip" in
    0.0.0.0|127.0.0.1|1.1.1.1|9.9.9.9) continue ;;
    10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) continue ;;
  esac
  PUB="$PUB $ip"
done
if [ -z "$PUB" ]; then
  pass "публичных адресов в CLAUDE.md и чек-листе нет — там <PUBLIC_IP>"
else
  fail "похоже на реальный публичный адрес:$PUB — в репозиторий он не пишется (§8)"
fi
# если .env читается (на сервере), сверяем с фактическим LAN_IP
if [ -f .env ]; then
  LAN=$(grep -m1 -E '^[[:space:]]*(export[[:space:]]+)?LAN_IP[[:space:]]*=[[:space:]]*[^[:space:]]' .env 2>/dev/null | sed 's/.*=[[:space:]]*//')
  if [ -n "${LAN:-}" ]; then
    HIT=$(grep -rl --include='*.md' --include='*.yaml' --include='*.sh' --include='Makefile' -F "$LAN" . 2>/dev/null | wc -l | tr -d ' ')
    if [ "$HIT" = 0 ]; then pass "фактический LAN_IP из .env в репозиторий не попадает"; else
      fail "LAN_IP из .env встречается в $HIT файлах репозитория — это реальный адрес хоста"; fi
  else
    info "в .env нет строки LAN_IP — сверку фактического адреса пропущено"; fi
else
  info ".env недоступен (у агента секретов нет) — сверка фактического LAN_IP не выполнена"
fi

printf '\n%s5. §-ссылки%s\n' "$C_B" "$C_0"
# 5a. собственные ссылки CLAUDE.md. Чужие (§3.1 architecture.md, §D чек-листа)
# сначала вырезаются — они проверяются ниже.
bad=0
bare=$(sed -e 's/architecture\.md[^§]\{0,3\}§[0-9.]*//g' \
           -e 's/чек-листа\?[^§]\{0,3\}§[A-ЯA-Z0-9]*//g' "$DOC")
for ref in $(printf '%s' "$bare" | grep -ohE '§[0-9]+(\.[0-9]+)?' | sort -u); do
  num=${ref#§}
  case "$num" in
    *.*) sec=${num%%.*}; sub=${num##*.}
         grep -q "^## $sec\. " "$DOC" || { fail "$ref: раздела §$sec нет"; bad=1; continue; }
         seg=$(printf '%s\n' "$bare" | sed -n "/^## $sec\. /,/^## /p")
         # пункт бывает нумерованным («9.»), таблицным («| 7.2 |») или заголовком («### 3.1»)
         printf '%s' "$seg" | grep -qE "^ *${sub}\. |\| *${num} *\||^### ${num}" \
           || { fail "$ref: в §$sec нет пункта ${sub}"; bad=1; } ;;
    *)   grep -q "^## $num\. " "$DOC" || { fail "$ref: раздела §$num нет"; bad=1; } ;;
  esac
done
[ "$bad" = 0 ] && pass "ссылки вида §N и §N.M внутри CLAUDE.md разрешаются"

# 5b. ссылки других файлов на CLAUDE.md
bad=0
for ref in $(grep -rhoE 'CLAUDE\.md[[:space:]]*§[0-9]+(\.[0-9]+)?' README.md docs scripts 2>/dev/null | grep -ohE '§[0-9]+(\.[0-9]+)?' | sort -u); do
  num=${ref#§}
  case "$num" in
    *.*) sec=${num%%.*}; grep -q "^## $sec\. " "$DOC" || { fail "внешняя ссылка $ref: §$sec отсутствует"; bad=1; } ;;
    *)   grep -q "^## $num\. " "$DOC" || { fail "внешняя ссылка $ref: §$num отсутствует"; bad=1; } ;;
  esac
done
[ "$bad" = 0 ] && pass "внешние ссылки «CLAUDE.md §…» ведут на существующие разделы"

# 5c. ссылки на чек-лист: §A/§A1/§B/§C/§D/§E/§Ж; кириллические §Б/§Е — дефект
if grep -qn '§Б\|§Е' "$DOC" README.md docs scripts 2>/dev/null; then
  fail "встретились §Б/§Е кириллицей — в чек-листе заголовки латинские §B/§E"
  grep -rn '§Б\|§Е' "$DOC" README.md docs scripts 2>/dev/null | head -5 | while IFS= read -r l; do note "$l"; done
else
  pass "кириллических §Б/§Е нет"
fi
bad=0
for ref in $(grep -rhoE 'чек-листа?[[:space:]]*§[A-ЯA-Z][0-9]?' README.md docs "$DOC" 2>/dev/null | grep -ohE '§[A-ЯA-Z][0-9]?' | sort -u); do
  letter=${ref#§}; letter=${letter%[0-9]}
  grep -q "^## $letter\." "$CHK" || { fail "$ref: в чек-листе нет раздела $letter"; bad=1; }
done
[ "$bad" = 0 ] && pass "ссылки «чек-лист §…» соответствуют заголовкам чек-листа"

printf '\n%s6. Куда писать результат прогона%s\n' "$C_B" "$C_0"
if grep -qE 'запись в `CLAUDE\.md` §10|в CLAUDE\.md §10 \(журнал\)' "$CHK"; then
  fail "чек-лист по-прежнему велит писать прогон в CLAUDE.md §10 — надо в /notes/journal/"
else
  pass "чек-лист отправляет прогоны в /notes/journal/, а не в CLAUDE.md"
fi

printf '\n%s7. /notes/%s\n' "$C_B" "$C_0"
if [ -d "$NOTES" ]; then
  for f in README.md entrypoint.md questions.md; do
    [ -f "$NOTES/$f" ] && pass "/notes/$f" || fail "/notes/$f отсутствует"
  done
  [ -d "$NOTES/journal" ] && pass "/notes/journal/" || fail "/notes/journal отсутствует"
  [ -d "$NOTES/journal/archive" ] && pass "/notes/journal/archive/" || info "архива смен пока нет"
  [ -f "$NOTES/archive/revoked.md" ] && pass "/notes/archive/revoked.md" || info "revoked.md нет — нечего архивировать"
  [ -d "$NOTES/tools" ] && pass "/notes/tools/" || info "/notes/tools нет (инструменты агента)"
else
  skip "/notes/ не примонтирован (на сервере его и не должно быть) — проверки пропущены"
fi

printf '\n%sИтог:%s PASS %d · FAIL %d · SKIP %d\n' "$C_B" "$C_0" "$N_PASS" "$N_FAIL" "$N_SKIP"
[ "$N_FAIL" -eq 0 ] || exit 1
