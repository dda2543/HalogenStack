# Наблюдения за хостом: ноябрь 2026

Боёвые замеры хоста-сервера, перенесённые из `CLAUDE.md` §5 (перенос — 2026-11-15,
гигиена документов). Здесь — разбор и числа; в `CLAUDE.md` остались только вывод и
ссылка на этот файл.

Инструмент сбора — `scripts/diag-stall.sh` (создан 2026-11-13, прогнан на сервере
дважды). Тема зависаний закрыта переходом на проводной uplink (вопрос §7.3
`CLAUDE.md`, закрыт 2026-11-15).

Обезличивание по `CLAUDE.md` §8: SSID, BSSID/MAC и ключи сюда не выписаны — в
разборе есть только коды причин, имена драйверов/маршрутов и числа.

## 1. Зависания 2026-11-13: это НЕ память и не halogen — сервер стоял на Wi-Fi

Исключено измерением:

- нехватка памяти и компакция — за 293 с нагрузки `delta pgscan_direct = 0`,
  `delta compact_stall = 0`, PSI memory `total = 0`, `MemAvailable` не шевельнулся
  (90 GiB);
- reclaim весов под n-gram-таблицу —
  `halogen:gpu_queues_evicted_seconds_total` = 0.795 с за жизнь контейнера,
  максимум 542 мс;
- GTT — `GTT in use before this start: 0.0 GiB`;
- драйвер и железо — в журнале ядра за две загрузки ноль совпадений по
  `blocked for more than`, `amdgpu`, OOM; pstore пуст.

Симптом: **хост сходит с сети** — SSH рвётся с `Operation timed out`, переподключение
даёт `No route to host` / `Host is down` (сбой ARP), пробы на `LAN_IP` дают `000`
×18 из 29, стрим замирает на 212 с и оттаивает, а ядро живёт всё это время (сэмплер
записал 286 отсчётов из 298).

Причина подтверждена журналом в тот же день: адрес сервера жил на **`wlp194s0`
(Wi-Fi)**, оба проводных интерфейса (`eno1`, `enp195s0`) — в `NO-CARRIER`.

Настройки halogen ни при чём: за нагрузку `usage_ratio` максимум 0.719,
`waiting_for_room 0`, `queue_waited_total 0 → 0`.

## 2. Wi-Fi-разрывы: измеренная картина

Выгрузка журнала человеком 2026-11-13, окно 03:58–04:27.

Механизм «зависаний»: за 29 минут ~40 обрывов ассоциации, восстановление от 2 с до
~2 мин; `wpa_supplicant` сам временно запрещал сеть (`CTRL-EVENT-SSID-TEMP-DISABLED
auth_failures=1…2 duration=10…20`).

Причины разрывов:

- `reason=4 locally_generated=1` — разрыв начал **наш** адаптер (пропуск beacon /
  неактивность);
- `reason=2 PREV_AUTH_NOT_VALID`;
- `reason=9 STA_REQ_ASSOC_WITHOUT_AUTH`;
- `reason=34 DISASSOC_LOW_ACK`.

AP (5 ГГц, 5745 МГц = канал 149, лимитирует TX 30 dBm) сам отказывал: `status=30 …
rejected association temporarily; comeback duration 1001 TU`. Рядом `WPA: Failed to
configure IGTK to the driver` — `mt7925e` не настроил ключ защиты управляющих
кадров (802.11w/PMF), и после такой строки ассоциация рвалась в течение секунды.

Обрыв уносит и DHCP (`DHCP lease lost` → повторное `<LAN_IP>`) — отсюда `No route to
host` вместо таймаута.

Интенсивность скачет на порядки: той же ночью (~07:25) — «пара сбросов за 5–6
часов».

Обрыв рвёт соединения клиентов, а движок продолжает генерировать в мёртвый сокет
(сгоревший GPU); watchdog halogen не пострадает — 180 с тишины считаются по движку,
а не по сети.

Разрывы **логируются** (поправка к записи смены 10):

- ядро — `Connection to AP … lost`, `deauthenticated … (Reason: N=NAME)`,
  `authentication with … timed out`;
- userspace — `systemd-networkd: Lost carrier / Gained carrier / DHCP lease lost`,
  `wpa_supplicant: CTRL-EVENT-DISCONNECTED reason=N`.

Проводных шаблонов `link is down` в этих строках нет — на них первая версия
`diag-stall.sh` и промахнулась.

## 3. Замеренные параметры хоста (2026-11-13)

- ядро `7.0.0-43-generic`; `MemTotal` 122 GiB; своп 7 GiB не используется;
- `amd_iommu=off` — как эталон справочника (`performance.md:280`);
  `amdgpu.gttsize=120000`, `ttm.pages_limit=30720000`, `amdgpu.noretry` НЕ задан;
- `crashkernel=…128G-:4096M` — это kdump, ramoops не настроен, поэтому жёсткое
  зависание следа не оставит;
- старт halogen: `host memory left for everything else: 8680 contiguous 2 MiB blocks
  (33.7 GiB)` — здоровый бюджет, `0 compaction stalls` и на пиннинге весов, и на
  резервировании пула;
- GTT: `0.0 GiB of 117.2` до старта, ~23 GiB занято в бою — **запас большой**,
  `HALOGEN_KV_POOL_POSITIONS=786432` (+7.2 GiB) влезает без риска;
- `memlock hard = 8192` (8 MiB) — `HALOGEN_WEIGHTS_LOCK=1` молча не залочил бы
  ничего, но он и не нужен;
- на хосте рядом стоит Docker (`docker0` 172.17.0.1).

## 4. Побочная находка: массовый бесплодный direct reclaim ВНЕ окон нагрузки

Между прогонами (01:43 → 03:16) `pgscan_direct` вырос с 26 009 до 8 165 736
страниц, а `pgsteal_direct` — лишь до 128 424 (успех ≈1.6%), `compact_stall` 961 →
2187, `compact_fail` 85 → 520. Внутри обоих нагрузочных окон дельты нулевые, значит
сканирует обычная работа: агенты + web-ui + нехватка page cache под таблицу
47.7 GiB.

К обрыву сети это не относится, но это тот самый механизм «останавливается на минуты
при 100% одного ядра» (`host-setup.md:10-15`).

Мерить повторно: `grep -E 'pgscan_direct|pgsteal_direct|compact_' /proc/vmstat`.

## 5. Измерительские уроки (стоят дороже, чем выглядят)

1. **mawk буферизует вход** и отдаёт строки пачкой в конце — живой поток им измерять
   нельзя, на Ubuntu `/usr/bin/awk` это тоже mawk; разбор SSE в `diag-stall.sh`
   сделан циклом на bash с `EPOCHSECONDS`.
2. При `HALOGEN_REASONING_EFFORT=xhigh` паузу надо считать по **любому**
   `data:`-чанку: первая версия считала только `delta.content` и показала «зависание
   на 288 с» там, где модель ~4.5 минуты думала (дельты размышлений в `content` не
   приходят).
3. **Ловушка поиска интерфейса:** `ip route get <собственный адрес>` возвращает
   `dev lo`, а не интерфейс, на котором живёт адрес (из-за этого `ethtool -i` на
   сервере выдал «Operation not supported»). Правильно — `ip -o addr show` и
   сравнение префикса.
4. `case`-шаблоны с кавычками в этом bash то не матчились, то ломали парсер —
   перевод в `[[ == ]]`.
