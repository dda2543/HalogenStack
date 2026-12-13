#!/usr/bin/env bash
# halogen-stack — состояние контейнеров стека для node-exporter (textfile-коллектор).
#
# Зачем: «стек жив» одной панелью, включая waf и egress-proxy (squid), до которых
# mon-collector не дотянется никогда (у них нет /metrics и сети общей с
# коллектором). Задача t03, шаг 2. docs/admin-monitoring.md §4.
#
# ПРАВА. Запуск от `halogen` — того же пользователя, под которым поднят
# rootless-podman-стек: его `podman ps` видит контейнеры без root. Скрипт только
# читает (`ps`), никаких side-effects — подъёму/спуску стека не мешает.
#
#   # каталог textfile уже должен существовать от WG-скрипта:
#   #   sudo install -d -o halogen -g halogen -m 0755 <репозиторий>/monitoring/textfile
#   # крон — от halogen, каждую минуту (crontab -e ИЛИ /etc/cron.d с колонкой halogen):
#   printf '* * * * * halogen /bin/bash /путь/к/репозиторию/scripts/mon-containers-textfile.sh\n' \
#     | sudo tee /etc/cron.d/halogen-container-metrics
#
# Каталог берётся из MON_TEXTFILE_DIR (тот же, что монтируется в
# mon-node-exporter как /textfile, compose.monitoring.yaml), по умолчанию —
# рядом с репозиторием.

set -uo pipefail

HERE=$(cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR=${MON_TEXTFILE_DIR:-$HERE/monitoring/textfile}

# Ожидаемый состав стека — вычитан из container_name в compose-файлах
# (compose.yaml, compose.public.yaml, compose.monitoring.yaml). Если состав
# изменится — править список здесь.
CONTAINERS=(
    halogen-flash-server
    halogen-reverse-proxy
    halogen-auth-provider
    halogen-web-ui
    halogen-egress-proxy
    halogen-waf
    halogen-mon-node
    halogen-mon-blackbox
    halogen-mon-collector
)

command -v podman >/dev/null 2>&1 || { echo "нет podman в PATH — скрипт обязан идти от пользователя стека (halogen)" >&2; exit 1; }
[ -d "$OUT_DIR" ] || { echo "нет каталога $OUT_DIR (см. шапку скрипта)" >&2; exit 1; }

# `-a`: остановленный контейнер без него просто исчезает из вывода — метрика от
# этого та же (0), но с `-a` в сводной строке видна причина (exited/created/paused).
# Формат: «<имя> <состояние>» на строку; имена стека без пробелов, делим безопасно.
if ! ps_out=$(podman ps -a --format '{{.Names}} {{.State}}' 2>/dev/null); then
    # Сам podman недоступен (сокет пользователя не поднят и т.п.) — писать
    # «все умерли» подло и неверно: выходим, прежний файл остаётся.
    echo "podman ps не отработал (сокет пользователя halogen жив?) — метрику не пишу" >&2
    exit 1
fi

declare -A state_of=()
while read -r name state _; do
    [ -n "$name" ] && state_of[$name]=$state
done <<<"$ps_out"

tmp=$(mktemp "$OUT_DIR/.containers-metrics.XXXXXX")
{
    echo "# HELP halogen_container_up Stack container up (1 = running, 0 = anything else or absent)"
    echo "# TYPE halogen_container_up gauge"
    for c in "${CONTAINERS[@]}"; do
        up=0
        [ "${state_of[$c]:-}" = "running" ] && up=1
        echo "halogen_container_up{name=\"$c\"} $up"
    done
} >"$tmp" || { rm -f "$tmp"; echo "не удалось записать $tmp" >&2; exit 1; }
# 0644 обязателен: читает не root, а uid контейнера node-exporter.
chmod 0644 "$tmp"
# Переименование в пределах одного каталога атомарно: textfile-коллектор не
# увидит половину файла. Расширение .prom — требование коллектора.
mv -f "$tmp" "$OUT_DIR/containers.prom"

# Сводка в stdout (в лог крона): только упавшие — живые не интересны.
down=""
ndown=0
for c in "${CONTAINERS[@]}"; do
    if [ "${state_of[$c]:-}" != "running" ]; then
        down="$down $c(${state_of[$c]:-absent})"
        ndown=$((ndown + 1))
    fi
done
echo "up=$((${#CONTAINERS[@]} - ndown))${down:+ down:$down} → $OUT_DIR/containers.prom"
