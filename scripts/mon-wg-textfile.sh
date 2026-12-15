#!/usr/bin/env bash
# halogen-stack — состояние WireGuard для node-exporter (textfile-коллектор).
#
# Зачем: «путь агентов жив» до сих пор проверялся глазами по `wg show` и
# scripts/check-wg.sh. Здесь только то, что годится в метрику: сколько пиров и у
# скольких хендшейк старше порога. docs/admin-monitoring.md §4.
#
# ПРАВА. `wg show` на Ubuntu доступен только root (сокет в /var/run/wireguard —
# см. шапку scripts/check-wg.sh), а стек поднят от `halogen`, у которого sudo нет.
# Значит скрипт запускает КОРЕНЬ (cron из /etc/cron.d), а пишет в каталог,
# принадлежащий `halogen`: root туда пишет всегда, а контейнер node-exporter
# читает. Каталог обязан существовать и быть 0755 — иначе файл не появится.
# Алерта по этим метрикам сейчас нет (решение человека 2026-12-13: спящий ноут
# — норма), так что пропажа видна только с панели — это тот же класс молчаливой
# проверки, что с `ausearch` в своё время.
#
#   sudo install -d -o halogen -g halogen -m 0755 <репозиторий>/monitoring/textfile
#   printf '* * * * * root /bin/bash /путь/к/репозиторию/scripts/mon-wg-textfile.sh\n' \
#     | sudo tee /etc/cron.d/halogen-wg-metrics
#
# Ничего, кроме вывода `wg show`, не меняет. Ключи пиров в метрики НЕ кладутся —
# в лейблах их нет, наружу уходит только число устаревших.

set -uo pipefail

IFACE=${1:-${WG_IFACE:-wg0}}
# По умолчанию — рядом с репозиторием (тот же каталог, что монтируется в
# mon-node-exporter как /textfile через MON_TEXTFILE_DIR в .env).
HERE=$(cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR=${MON_TEXTFILE_DIR:-$HERE/monitoring/textfile}
# Пир без хендшейка свежее этого срока считается живым. 180 с — с запасом по
# типичному keepalive (25 с) и по логике check-wg.sh.
STALE_AFTER=${STALE_AFTER:-180}

command -v wg >/dev/null 2>&1 || { echo "нет wg — sudo apt install wireguard-tools" >&2; exit 1; }
[ -d "$OUT_DIR" ] || { echo "нет каталога $OUT_DIR (см. шапку скрипта)" >&2; exit 1; }

# `wg show <iface> latest-handshakes`: строка на пира, «<pubkey>\t<timestamp>»,
# где 0 = «никогда». Публичные ключи не разбираем и не сохраняем — только числа.
#
# ЕДИНИЦЫ. `oldest_handshake_seconds` — ВОЗРАСТ хендшейка в секундах, а не
# unixtime: этого требует имя метрики, юнит панели («с») и её описание
# «насколько давно пир выходил на связь». Запись сырого timestamp'а (так было
# до 2026-12-15) даёт на панели ~57 лет — это возраст эпохи Unix, а не хендшейка.
now=$(date +%s)
total=0
stale=0
oldest=0
while read -r _key ts; do
    case "$ts" in '' | *[!0-9]*) continue ;; esac
    total=$((total + 1))
    # ts = 0 — пир ни разу не здоровался. В «возраст» он не входит: нулевой
    # timestamp стягивал бы минимум к 0, и панель показывала бы идеальное
    # здоровье при мёртвом пире. Свой знак — `stale`.
    if [ "$ts" = 0 ]; then
        stale=$((stale + 1))
        continue
    fi
    if [ "$oldest" = 0 ] || [ "$ts" -lt "$oldest" ]; then oldest=$ts; fi
    if [ $((now - ts)) -gt "$STALE_AFTER" ]; then stale=$((stale + 1)); fi
done < <(wg show "$IFACE" latest-handshakes 2>/dev/null)

if [ "$total" = 0 ]; then
    echo "на $IFACE нет пиров (или $IFACE не поднят) — метрику не пишу" >&2
    exit 1
fi

# 0 здесь означает «ни у одного пира не было хендшейка» — штатно для только что
# поднятого интерфейса. Замороженное на любом числе значение = крон умер:
# textfile-коллектор свежести не проверяет (каталог метрик §10.9), здесь об этом
# помнят по плоской линии на панели.
if [ "$oldest" = 0 ]; then oldest_age=0; else oldest_age=$((now - oldest)); fi

tmp=$(mktemp "$OUT_DIR/.wg-metrics.XXXXXX")
{
    echo "# HELP halogen_wg_peers_total Peer count on $IFACE"
    echo "# TYPE halogen_wg_peers_total gauge"
    echo "halogen_wg_peers_total $total"
    echo "# HELP halogen_wg_peers_stale Peers without a handshake in ${STALE_AFTER}s"
    echo "# TYPE halogen_wg_peers_stale gauge"
    echo "halogen_wg_peers_stale $stale"
    echo "# HELP halogen_wg_oldest_handshake_seconds Age in seconds of the oldest handshake (0 = no peer has ever handshook)"
    echo "# TYPE halogen_wg_oldest_handshake_seconds gauge"
    echo "halogen_wg_oldest_handshake_seconds $oldest_age"
} >"$tmp" || { rm -f "$tmp"; echo "не удалось записать $tmp" >&2; exit 1; }
# 0644 обязателен: читает не root, а uid контейнера node-exporter.
chmod 0644 "$tmp"
# Переименование в пределах одного каталога атомарно: textfile-коллектор не
# увидит половину файла. Расширение .prom — требование коллектора.
mv -f "$tmp" "$OUT_DIR/wg-metrics.prom"
echo "peers=$total stale=$stale oldest_age=${oldest_age}s → $OUT_DIR/wg-metrics.prom"
