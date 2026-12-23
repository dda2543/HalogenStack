#!/usr/bin/env bash
# mon-metrics-list.sh — снимок «что видит коллектор» для инвентаря t01.
#
# Пара к агентскому /notes/tools/mon-vm-inventory.mjs: тот снимает приёмник
# (что доехало до VM), этот — коллектор (что было проскрейплено). Diff двух
# снимков показывает серии, потерянные remote_write. Разбор — docs/admin-monitoring.md.
#
# Выполняется НА СЕРВЕРЕ пользователем halogen (podman у агента нет, CLAUDE.md §3):
#   bash scripts/mon-metrics-list.sh [выходной-каталог]
# Выход: names-<job>.txt по каждой цели + сводка в stdout.
#
# ВНИМАНИЕ: instant-запросы к ещё не скрейпнувшимся целям дают пустоту
# (lookback 5 минут, урок смены 34) — снимать не раньше минуты после mon-up.
set -u

# blackbox-public в списке больше нет (2026-12-23): публичная проба переехала на
# monitoring.dda.srv — вопрос 7.12, docs/admin-monitoring.md п. 7.8.3.
JOBS="halogen node blackbox-lan collector"
OUT="${1:-.}"
mkdir -p "$OUT"

for job in $JOBS; do
  # match[] и кавычки — percent-encoded: вложенность кавычек внутри podman exec
  # не читаема (тот же приём, что в mon-check).
  q="match%5B%5D=%7Bjob%3D%22${job}%22%7D"
  body=$(podman exec halogen-mon-collector wget -qO- \
    "http://localhost:9090/api/v1/label/__name__/values?${q}" 2>/dev/null) || body=""
  if [ -z "$body" ]; then
    echo "$job: ПУСТО — коллектор не отвечает или цель ещё не скрейпнулась"
    continue
  fi
  # JSON-массив разбиваем по запятой; jq в образе нет и не предвидится.
  # Оболочку {"data":[...],"status":"success"} снимаем ЦЕЛИКОМ до разбивки:
  # прежний sed съедал кавычки раньше, и первая/последняя имена приехали
  # облепленными «data:»/«status:success» (замер 2026-12-13, портит diff).
  printf '%s\n' "$body" \
    | sed -e 's/^{"data":\[//' -e 's/\],"status":"success"}$//' \
    | tr ',' '\n' | tr -d '"' | grep -v '^$' | sort > "$OUT/names-$job.txt"
  echo "$job: $(wc -l < "$OUT/names-$job.txt") имён -> $OUT/names-$job.txt"
done
