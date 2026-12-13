#!/usr/bin/env bash
# halogen-stack — температуры и SMART для node-exporter (textfile-коллектор).
#
# Зачем: node-exporter у нас сознательно запущен с `--no-collector.hwmon` и
# `--no-collector.nvme` (compose.monitoring.yaml), и единственная температура,
# которая приходила сама — `node_thermal_zone_temp{type="acpitz"}` = 20 °C,
# константная за 3 часа при загрузке GPU 78% (замер 2026-12-13), то есть
# датчик-заглушка. Решение человека от 2026-12-13: GPU, CPU/hwmon и SMART —
# root-кроном в textfile, флаги node-exporter не трогать.
#
# ПРАВА. Запуск — КОРЕНЬ (cron из /etc/cron.d), как в mon-wg-textfile.sh:
# smartctl требует доступа к устройству, а `halogen` sudo не имеет (CLAUDE.md §5).
# Каталог textfile принадлежит `halogen`, root туда пишет всегда, читает
# контейнер node-exporter (файл обязательно 0644).
#
#   sudo install -d -o halogen -g halogen -m 0755 <репозиторий>/monitoring/textfile
#   printf '* */5 * * * root /bin/bash /путь/к/репозиторию/scripts/mon-sensors-textfile.sh\n' \
#     | sudo tee /etc/cron.d/halogen-sensors-metrics
#
# ИНТЕРВАЛ. */5 — консервативный выбор: SMART (percentage used, media errors)
# меняется на масштабе месяцев, а `smartctl -A` — единственная дорогая часть
# скрипта. Ничего в конвейере пяти минут не требует: node-exporter читает файл
# каждый скрейп (30 с), правила алертов стоят с `for: 10–15m`. Короткий
# перегрев при этом теряется — график идёт ступенями по 5 минут. Если нужна
# термальная картина, ставьте `* * * * *`: цена — один smartctl в минуту
# (десятки миллисекунд CPU) и втрое больше записей в VM.
#
# Что публикуется:
#   halogen_hwmon_temp_celsius{chip=…,sensor=…} — все temp*_input из
#     /sys/class/hwmon/hwmon*: chip — содержимое `name` (k10temp, amdgpu, nvme,
#     …), sensor — `tempN_label` (Tctl, edge, junction, …), а если метки нет —
#     `tempN`. Температура GPU — это chip="amdgpu".
#   halogen_nvme_smart_*{disk=…} — SMART NVMe-контроллера через smartctl.
#     Температуру контроллера не дублирует: она уже есть в hwmon-скане. Если
#     smartctl не установлен, блок пропускается с сообщением в stderr, а
#     отсутствие серий видно как absent().
#
# Ничего, кроме чтения sysfs и `smartctl -A`, не делает.

set -uo pipefail

HERE=$(cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR=${MON_TEXTFILE_DIR:-$HERE/monitoring/textfile}
[ -d "$OUT_DIR" ] || { echo "нет каталога $OUT_DIR (см. шапку скрипта)" >&2; exit 1; }

# Четыре переопределения — только ради самопроверки
# (/notes/tools/sensors-selftest.sh гоняет скрипт на подставном дереве sysfs:
# в песочнице агента ни hwmon, ни smartctl нет). На сервере их быть не должно.
HWMON_GLOB=${HWMON_GLOB:-/sys/class/hwmon/hwmon*}
NVME_GLOB=${NVME_GLOB:-/sys/class/nvme/nvme*}
DEV_ROOT=${DEV_ROOT:-/dev}
SMARTCTL=${SMARTCTL:-smartctl}

# Всё собирается в переменные ДО записи: partial-файла в textfile быть не
# должно, а атомарность даёт mktemp + rename. Буфера четыре, а не один: у каждой
# метрики HELP/TYPE обязаны стоять ПЕРЕД её строками, а SMART-метрики в один
# буфер смешались бы.
hwmon="" spare="" used="" media=""
nhwmon=0 nsmart=0

# ── hwmon: температуры CPU, GPU и контроллера NVMe ────────────────────────────
# Миллиградусы делим на 1000 с одним знаком. Дубли (chip,sensor) бывают на
# машинах с несколькими одинаковыми чипами — вторую такую же серию не заводим:
# в VM две неразличимые серии, и запрос по `==` на них ломается.
# awk на сервере — mawk, поэтому регистр понижаем tolower(), а не IGNORECASE.
seen=""
for d in $HWMON_GLOB; do
    [ -d "$d" ] || continue
    # `[ -f ]` перед каждым чтением обязательно: при пропавшем редиректе ругается
    # сама оболочка, и `2>/dev/null` у `tr` её молчать не заставляет (замер
    # самопроверки: hwmon без temp1_label печатал ошибку в stderr крону).
    [ -f "$d/name" ] || continue
    chip=$(tr -d '[:space:]' <"$d/name") || continue
    [ -n "$chip" ] || continue
    for f in "$d"/temp*_input; do
        [ -f "$f" ] || continue
        raw=$(tr -d '[:space:]' <"$f") || continue
        case "$raw" in '' | *[!0-9-]*) continue ;; esac
        key=${f##*/}; key=${key%_input}
        label=""
        [ -f "$d/${key}_label" ] && label=$(tr -d '[:space:]' <"$d/${key}_label")
        [ -n "$label" ] || label=$key
        dedup="$chip/$label"
        case " $seen " in *" $dedup "*) continue ;; esac
        seen="$seen $dedup"
        val=$(awk -v m="$raw" 'BEGIN{printf "%.1f", m/1000}')
        hwmon="${hwmon:+$hwmon$'\n'}halogen_hwmon_temp_celsius{chip=\"$chip\",sensor=\"$label\"} $val"
        nhwmon=$((nhwmon + 1))
    done
done
[ "$nhwmon" = 0 ] && echo "ни одного читаемого /sys/class/hwmon/*/temp*_input — температур не будет" >&2

# ── SMART NVMe (только если smartctl на хосте есть) ───────────────────────────
pick() { # $1 — ключ (в нижнем регистре, можно с якорем $), $smart — вывод smartctl
    printf '%s\n' "$smart" | awk -F: -v k="$1" '
        { line = tolower($1); gsub(/^[ \t]+|[ \t]+$/, "", line)
          if (line ~ k) { v = $2; gsub(/[ \t%]/, "", v); print v; exit } }'
}
if command -v "${SMARTCTL%% *}" >/dev/null 2>&1; then
    for cdir in $NVME_GLOB; do
        [ -d "$cdir" ] || continue
        ctrl=${cdir##*/}
        dev="$DEV_ROOT/${ctrl}n1"
        [ -e "$dev" ] || dev="$DEV_ROOT/$ctrl"
        [ -e "$dev" ] || continue
        smart=$($SMARTCTL -A "$dev" 2>/dev/null) || { echo "smartctl -A $dev не отработал" >&2; continue; }
        s_spare=$(pick 'available spare$')
        s_used=$(pick 'percentage used')
        s_media=$(pick 'media and data integrity errors')
        for pair in "spare:$s_spare" "used:$s_used" "media:$s_media"; do
            value=${pair#*:}
            case "$value" in '' | *[!0-9]*) continue ;; esac
            nsmart=$((nsmart + 1))
            case "${pair%%:*}" in
                spare) spare="${spare:+$spare$'\n'}halogen_nvme_smart_available_spare_percent{disk=\"$ctrl\"} $value" ;;
                used)  used="${used:+$used$'\n'}halogen_nvme_smart_percentage_used{disk=\"$ctrl\"} $value" ;;
                media) media="${media:+$media$'\n'}halogen_nvme_smart_media_errors_total{disk=\"$ctrl\"} $value" ;;
            esac
        done
    done
    [ "$nsmart" = 0 ] && echo "smartctl есть, но SMART-полей не взято (нет NVMe или прав?) — блок опущен" >&2
else
    echo "smartctl не установлен — SMART-блок пропущен (apt install smartmontools)" >&2
fi

if [ "$nhwmon" = 0 ] && [ "$nsmart" = 0 ]; then
    echo "брать нечего, $OUT_DIR не трогаю" >&2
    exit 1
fi

tmp=$(mktemp "$OUT_DIR/.sensors.XXXXXX")
{
    echo "# HELP halogen_hwmon_temp_celsius Hardware monitor temperature in Celsius (chip=k10temp is CPU, chip=amdgpu is GPU)"
    echo "# TYPE halogen_hwmon_temp_celsius gauge"
    [ -n "$hwmon" ] && printf '%s\n' "$hwmon"
    echo "# HELP halogen_nvme_smart_available_spare_percent NVMe SMART available spare percentage"
    echo "# TYPE halogen_nvme_smart_available_spare_percent gauge"
    [ -n "$spare" ] && printf '%s\n' "$spare"
    echo "# HELP halogen_nvme_smart_percentage_used NVMe SMART fraction of rated endurance used, percent"
    echo "# TYPE halogen_nvme_smart_percentage_used gauge"
    [ -n "$used" ] && printf '%s\n' "$used"
    echo "# HELP halogen_nvme_smart_media_errors_total NVMe SMART media and data integrity errors"
    echo "# TYPE halogen_nvme_smart_media_errors_total counter"
    [ -n "$media" ] && printf '%s\n' "$media"
} >"$tmp" || { rm -f "$tmp"; echo "не удалось записать $tmp" >&2; exit 1; }
# 0644 обязателен: читает не root, а uid контейнера node-exporter.
chmod 0644 "$tmp"
mv -f "$tmp" "$OUT_DIR/sensors.prom"
echo "hwmon=$nhwmon smart=$nsmart → $OUT_DIR/sensors.prom"
