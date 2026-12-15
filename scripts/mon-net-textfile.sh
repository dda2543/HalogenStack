#!/usr/bin/env bash
# halogen-stack — трафик и линк хостовых сетевых интерфейсов для node-exporter
# (textfile-коллектор).
#
# Зачем: `node_network_*` у нас НЕ про хост. node-exporter живёт в сети
# `internal` и читает `/host/proc/net/dev` и `/host/sys/class/net`, а оба
# рендерятся по сетевому пространству имён **читающего** — то есть в VM приезжают
# `eth0` и `lo` самого контейнера экспортёра (замер 2026-12-15: `eth0` = 5 МБ
# собственного скрейка против 4.06 ГБ на `enp195s0` хоста). Разбор и следствия —
# `docs/metrics-catalog.md` (ловушка про netns), решение человека 2026-12-15 —
# брать хостовый трафик этим кроном, тем же путь, что выбран для hwmon и SMART.
#
# ПРАВА. В отличие от `wg show` (требует root) здесь делать нечего:
# `/sys/class/net/<dev>/statistics/*` и `carrier` — world-readable (0444),
# поэтому крон идёт от `halogen`, как `mon-gpu-textfile.sh` и
# `mon-containers-textfile.sh`, а не из `/etc/cron.d` root'ом.
#
#   sudo install -d -o halogen -g halogen -m 0755 <репозиторий>/monitoring/textfile
#   printf '* * * * * halogen /bin/bash /путь/к/репозиторию/scripts/mon-net-textfile.sh\n' \
#     | sudo tee /etc/cron.d/halogen-net-metrics
#
# Интервал — раз в минуту, а не `*/5`, как у крона датчиков: здесь счётчики, и
# при обновлении раз в 5 минут `rate(...[5m])` превращается в пилу (значение
# стоит неизменным, потом прыгает). Четыре чтения sysfs в минуту ничего стоят.
#
# Список интерфейсов: аргументом или `NET_IFACES` (по умолчанию `enp195s0 wg0` —
# uplink VLAN 20 и туннель агентов). `wlp194s0` не включён: Wi-Fi выключен
# 2026-11-15, счётчики на нём только исторические.
#
# Ничего, кроме чтения sysfs, не меняет. Значений, специфичных для клиента, не
# публикуется: имена интерфейсов и числа.
#
# СВЕЖЕСТЬ. Как и все наши textfile-кроны: если крон умрёт, коллектор продолжит
# отдавать последний файл и `node_textfile_scrape_error` останется нулём
# (каталог метрик §10.9). Отличается тем, что метрики — счётчики: после гибели
# крона `rate()` по ним молча станет нулём, и это единственный видимый признак.

set -uo pipefail

HERE=$(cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR=${MON_TEXTFILE_DIR:-$HERE/monitoring/textfile}
IFACES=${*:-${NET_IFACES:-enp195s0 wg0}}
SYS_NET=${SYS_NET_DIR:-/sys/class/net}

[ -d "$OUT_DIR" ] || { echo "нет каталога $OUT_DIR (см. шапку скрипта)" >&2; exit 1; }
[ -d "$SYS_NET" ] || { echo "нет $SYS_NET — не тот хост?" >&2; exit 1; }

rx_lines=""
tx_lines=""
carrier_lines=""
ok=0

for dev in $IFACES; do
    dir="$SYS_NET/$dev"
    if [ ! -d "$dir" ]; then
        echo "нет интерфейса $dev — пропускаю" >&2
        continue
    fi
    rx=$(cat "$dir/statistics/rx_bytes" 2>/dev/null) || rx=""
    tx=$(cat "$dir/statistics/tx_bytes" 2>/dev/null) || tx=""
    case "$rx" in '' | *[!0-9]*) echo "у $dev нет читаемого rx_bytes — пропускаю" >&2; continue ;; esac
    case "$tx" in '' | *[!0-9]*) echo "у $dev нет читаемого tx_bytes — пропускаю" >&2; continue ;; esac
    rx_lines+="halogen_net_receive_bytes_total{device=\"$dev\"} $rx"$'\n'
    tx_lines+="halogen_net_transmit_bytes_total{device=\"$dev\"} $tx"$'\n'
    # carrier есть не у всех интерфейсов (у туннельных его нет вовсе, а у
    # WireGuard он зависит от драйвера): молча пропускаем, где файла нет или он
    # не читается, — метрика тогда просто не появляется для этого устройства.
    carrier=$(cat "$dir/carrier" 2>/dev/null) || carrier=""
    case "$carrier" in
        0 | 1) carrier_lines+="halogen_net_carrier{device=\"$dev\"} $carrier"$'\n' ;;
        *) echo "у $dev carrier не читается — метрики для него не будет" >&2 ;;
    esac
    ok=$((ok + 1))
done

if [ "$ok" = 0 ]; then
    echo "ни одного интерфейса из «$IFACES» не прочитано — метрику не пишу" >&2
    exit 1
fi

tmp=$(mktemp "$OUT_DIR/.net-metrics.XXXXXX")
{
    echo "# HELP halogen_net_receive_bytes_total Host NIC received bytes from sysfs (node_network_* is the exporter's own netns)"
    echo "# TYPE halogen_net_receive_bytes_total counter"
    printf '%s' "$rx_lines"
    echo "# HELP halogen_net_transmit_bytes_total Host NIC transmitted bytes from sysfs (node_network_* is the exporter's own netns)"
    echo "# TYPE halogen_net_transmit_bytes_total counter"
    printf '%s' "$tx_lines"
    if [ -n "$carrier_lines" ]; then
        echo "# HELP halogen_net_carrier Host NIC carrier from sysfs; absent where the driver has no carrier file"
        echo "# TYPE halogen_net_carrier gauge"
        printf '%s' "$carrier_lines"
    fi
} >"$tmp" || { rm -f "$tmp"; echo "не удалось записать $tmp" >&2; exit 1; }
# 0644 обязателен: читает не root, а uid контейнера node-exporter.
chmod 0644 "$tmp"
# Переименование в пределах одного каталога атомарно: textfile-коллектор не
# увидит половину файла. Расширение .prom — требование коллектора.
mv -f "$tmp" "$OUT_DIR/net-metrics.prom"
echo "интерфейсов=$ok → $OUT_DIR/net-metrics.prom"
