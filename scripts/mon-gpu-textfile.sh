#!/usr/bin/env bash
# halogen-stack — загрузка GPU и VRAM для node-exporter (textfile-коллектор).
#
# Зачем: GPU-метрики были единственным пробелом, для которого требовался бы
# третий проброс хостового устройства (amdgpu_exporter, t2b). Обход без него:
# sysfs amdgpu world-readable, скрипт читает его с хоста и кладёт в textfile —
# тем же путём, что WG-хендшейки (scripts/mon-wg-textfile.sh, docs/admin-monitoring.md §4).
# Задача t03, шаг 1.
#
# ПРАВА. В отличие от WG-скрипта здесь root НЕ нужен: файлы
# /sys/class/drm/card*/device/{gpu_busy_percent,mem_info_vram_used,mem_info_vram_total}
# на amdgpu обычно читаются всеми. Запуск от `halogen` (тот же пользователь,
# что поднимает стек). Если на сервере окажется иначе — скрипт честно упадёт в
# stderr, НЕ написав частичный файл; это сигнал вернуться к amdgpu_exporter
# (решение человека по t03 шаг 1), а не чинить права молча.
#
#   # каталог textfile уже должен существовать от WG-скрипта:
#   #   sudo install -d -o halogen -g halogen -m 0755 <репозиторий>/monitoring/textfile
#   # крон — от halogen, каждую минуту (crontab -e ИЛИ /etc/cron.d с колонкой halogen):
#   printf '* * * * * halogen /bin/bash /путь/к/репозиторию/scripts/mon-gpu-textfile.sh\n' \
#     | sudo tee /etc/cron.d/halogen-gpu-metrics
#
# Каталог берётся из MON_TEXTFILE_DIR (тот же, что монтируется в
# mon-node-exporter как /textfile, compose.monitoring.yaml), по умолчанию —
# рядом с репозиторием. Ничего, кроме чтения sysfs, не меняет.

set -uo pipefail

HERE=$(cd -- "$(dirname -- "$0")/.." && pwd)
OUT_DIR=${MON_TEXTFILE_DIR:-$HERE/monitoring/textfile}
# Каталог device-а конкретной карты можно задать явно (например, когда карт
# несколько и нужна не первая). По умолчанию — поиск глобом ниже.
GPU_SYSFS_DEVICE=${GPU_SYSFS_DEVICE:-}

[ -d "$OUT_DIR" ] || { echo "нет каталога $OUT_DIR (см. шапку скрипта)" >&2; exit 1; }

# Первый drm-карточный device с gpu_busy_percent — не хардкодь card0: нумерация
# на хосте гуляет (card0/card1, у iGPU+дискретных пар). Каталоги вида
# card0-DP-1 файла не имеют и в глоб не попадут.
if [ -n "$GPU_SYSFS_DEVICE" ]; then
    dev=$GPU_SYSFS_DEVICE
else
    dev=""
    for d in /sys/class/drm/card*/device; do
        if [ -f "$d/gpu_busy_percent" ]; then dev=$d; break; fi
    done
    [ -n "$dev" ] || { echo "ни на одном /sys/class/drm/card*/device нет gpu_busy_percent (нет amdgpu?)" >&2; exit 1; }
fi

# Читаем ВСЁ заранее: если хоть один файл нечитаем или содержит не число —
# выходим до записи, частичного файла в textfile быть не должно.
read_sysfs() { # $1 — путь; печатает содержимое одной строкой
    tr -d '[:space:]' <"$1" 2>/dev/null || return 1
}
busy=$(read_sysfs "$dev/gpu_busy_percent") || { echo "не читается $dev/gpu_busy_percent (права?) — метрику не пишу" >&2; exit 1; }
vram_used=$(read_sysfs "$dev/mem_info_vram_used") || { echo "не читается $dev/mem_info_vram_used (права?) — метрику не пишу" >&2; exit 1; }
vram_total=$(read_sysfs "$dev/mem_info_vram_total") || { echo "не читается $dev/mem_info_vram_total (права?) — метрику не пишу" >&2; exit 1; }
for v in "$busy" "$vram_used" "$vram_total"; do
    case "$v" in '' | *[!0-9]*) echo "в $dev нечисловое значение (busy=$busy used=$vram_used total=$vram_total) — метрику не пишу" >&2; exit 1 ;; esac
done

tmp=$(mktemp "$OUT_DIR/.gpu-metrics.XXXXXX")
{
    echo "# HELP halogen_gpu_busy_percent AMDGPU busy percent (0..100), from $dev/gpu_busy_percent"
    echo "# TYPE halogen_gpu_busy_percent gauge"
    echo "halogen_gpu_busy_percent $busy"
    echo "# HELP halogen_gpu_vram_used_bytes AMDGPU VRAM in use, bytes"
    echo "# TYPE halogen_gpu_vram_used_bytes gauge"
    echo "halogen_gpu_vram_used_bytes $vram_used"
    echo "# HELP halogen_gpu_vram_total_bytes AMDGPU total VRAM, bytes"
    echo "# TYPE halogen_gpu_vram_total_bytes gauge"
    echo "halogen_gpu_vram_total_bytes $vram_total"
} >"$tmp" || { rm -f "$tmp"; echo "не удалось записать $tmp" >&2; exit 1; }
# 0644 обязателен: читает не root, а uid контейнера node-exporter.
chmod 0644 "$tmp"
# Переименование в пределах одного каталога атомарно: textfile-коллектор не
# увидит половину файла. Расширение .prom — требование коллектора.
mv -f "$tmp" "$OUT_DIR/gpu.prom"
echo "busy=$busy vram=$vram_used/$vram_total ($dev) → $OUT_DIR/gpu.prom"
