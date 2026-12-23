# Каталог метрик halogen-стека

Документ для **агента мониторинга** (репозиторий `dda2543/monitoring`): по нему
пишется дашборд `json/projects/halogen.json` — канон этого файла в их репозитории,
копии у нас нет (`docs/admin-monitoring.md` §12). Сам дашборд здесь не пишется —
панель допускается только по метрике, подтверждённой живой инвентаризацией
`scripts/metrics-inventory.mjs` по рабочей VM (правило их репозитория,
`docs/admin-monitoring.md` §12).

Источники каталога: снимок имён из живой VictoriaMetrics
`/notes/reports/metrics-shipped-2026-12-13c/` (снят 2026-12-13T23:47Z, 702
уникальных имени — это текущая база каталога, дальше «снимок c»). Два прежних
снимка оставлены как точки «до»: **b** —
`/notes/reports/metrics-shipped-2026-12-13b/` (698 имён, 22:59Z, снят до
подъёма крона датчиков), **a** —
`/notes/reports/metrics-shipped-2026-12-13/` (685 имён, 20:59Z, до пересборки
образа auth-provider и кронов textfile). Разница между ними перечислена в §12.
Снимок со стороны коллектора
`/notes/names/names/`, пороги — `monitoring/alerts.yml`, состав целей и лейблы — `monitoring/prometheus.yml.in`,
модули проб — `monitoring/blackbox.yml`, смысл метрик движка —
`/docs/halogen-flash-server/docs/codex.md` (раздел Observability).

## 1. Как читать каталог

**Статусы.**

- `подтв.` (он же `подтв. 2026-12-13`) — метрика **лежит в VM на текущем снимке
  c** (2026-12-13T23:47Z, 702 имени). Только этот статус даёт право ставить
  панель. Все три снимка сделаны 2026-12-13 с разницей в три часа, поэтому дата
  в статусе одна; различия снимков — §12.
- `не подтверждена` — имя есть в нашей кодовой базе, но его нет в снимке:
  источник не развёрнут (метрики Caddy, web-ui и squid — §8.2).

**Имена.** У метрик движка имя содержит двоеточие (`halogen:`, `llamacpp:`) —
это часть имени, а не синтаксис PromQL; в запросе оно пишется как есть
(`monitoring/alerts.yml`, `/docs/halogen-flash-server/docs/codex.md`).
Прочие источники (node-exporter, blackbox, сам коллектор, auth-provider) —
обычные имена с подчёркиваниями.

**Типы.** Справочник апстрима TYPE-строк не печатает, поэтому тип указан по
суффиксу `_total` (счётчик) и по формулировке таблицы метрик; для наших
textfile-скриптов и auth-provider тип взят из `# TYPE` в самих скриптах
(`scripts/mon-gpu-textfile.sh`, `scripts/mon-containers-textfile.sh`,
`scripts/mon-wg-textfile.sh`, `auth-provider/server.js`). При живой
инвентаризации типы стоит сверить с `# TYPE` живого скрейка.

**Лейблы.** Во всех примерах PromQL фильтр `{cluster="halogen"}` опущен для
читаемости — **в панели он обязателен всегда** (§2). Кроме него у всех серий
есть `job` и `instance` (значения — в шапках групп). Прочие лейблы (`phase`,
версия TLS, `name`, `mountpoint`, `device`) в снимке не снимались — состав
сверяется живой инвентаризацией.

**Запросы.** В колонке «Запрос» сравнения (`> 0.95`, `< 0.10`) — примеры для
панели, а не алерты: канон порогов — `monitoring/alerts.yml` (§11 п. 6).

**Режим скрейка.** `scrape_interval: 30s`, `external_labels: cluster: halogen`
(`monitoring/prometheus.yml.in`). Ретенция коллектора — 2 суток
(`compose.monitoring.yaml`, флаг `--storage.tsdb.retention.time`), приёмник —
VictoriaMetrics на `monitoring.dda.srv`: по их репозиторию ретеншен 90 суток
(`docs/admin-monitoring.md` §6.1), но фактическое значение на этом Pi не сверено
— оно лежит в их `deploy/host.env.local` (`docs/admin-monitoring.md` §11).

## 2. `cluster="halogen"` — приёмник общий, лейбл обязателен

VM на `monitoring.dda.srv` **одна на два стенда**: в той же базе лежат серии их
собственных целей. Замер `count by (job)({job=~".+"})` без фильтра по cluster
(снимок c): `grafana` (7639 серий), `victoria-metrics` (1580),
`victorialogs` (503), `blackbox` (66), `probe_tcp_components` (45). Наши цели
отличаются ровно лейблом `cluster="halogen"`:

| `job` | `instance` | серий в снимке c |
|---|---|---|
| `halogen` | `halogen-flash-server:8731` | 48 |
| `node` | `mon-node-exporter:9100` | 1593 |
| `blackbox-lan` | `http://<LAN_IP>:8731/healthz` | 23 |
| `collector` | `localhost:9090` | 830 |
| `auth` | `internal-auth-provider:9000` | 10 |

Строка `blackbox-public` (`https://<LAN_IP>:443/`, 30 серий) из таблицы убрана
2026-12-23: публичная проба переехала на monitoring.dda.srv, а в этом снимке
(2026-12-13) она ещё была — замеры и разбор в `docs/admin-monitoring.md`
п. 7.8.3. Её `probe_*` приходят в тот же VictoriaMetrics, но с их `job`, поэтому
фильтр `cluster="halogen"` их не поймает и путать их с нашими не нужно.

`auth` в снимке a отсутствовал целиком (`up{job="auth"} = 0` — контейнер стоял
на старом образе без `/metrics`); образ пересобран 2026-12-13, и 10 серий — это
4 `halogen_authz_*` + служебные (`up`, `scrape_*`). Счёт `collector` зависит от
аптайма процесса (896 на снимке a, 829 на b, 830 на c: коллектор пересоздавали, а
его собственные histogram'ы правил и SD-агрегаторов копят серии с момента
старта) — на пороги это не влияет, на «сравнение с прошлым снимком» да.

Значения `instance` для blackbox ставит relabel — это URL цели пробы
(`monitoring/prometheus.yml.in`).

Следствия для дашборда:

- **каждый** запрос панели обязан носить `cluster="halogen"`, иначе в график
  поедат серии их стенда — визуально это выглядит как «данные есть, но странные»;
- их собственный `blackbox` (66 серий) и `probe_tcp_components` — **не наши
  пробы**: наша единственная живёт в джобе `blackbox-lan`. С 2026-12-23 к ним
  переехала и публичная проба halogen-хоста — искать её надо среди их джобов, а
  не среди наших;
- `up` без фильтра по cluster покажет чужие цели как «наши упавшие/живые».

## 3. Группа 1 — движок: KV-пул, очереди, производительность

`job="halogen"`, `instance="halogen-flash-server:8731"`. Источник — штатный
`GET /metrics` движка, «always on, no flag»
(`/docs/halogen-flash-server/docs/api.md`, таблица в
`/docs/halogen-flash-server/docs/codex.md`). Все строки — `подтв. 2026-12-13`.

### 3.1 KV-пул

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `halogen:kv_pool_waiting_for_room` | gauge | запросов | ждут места в пуле — точный признак вопроса 7.2 (`was shortened` в логе — следствие, это причина) | `halogen:kv_pool_waiting_for_room > 0` | `KVPoolWaitingForRoom` |
| `llamacpp:kv_cache_usage_ratio` | gauge | доля **0…1** | занятость пула по отчёту движка; шкала 0…1 подтверждена 2026-12-13 (`0.6826171875` при занятом пуле) | `llamacpp:kv_cache_usage_ratio > 0.95` | `KVPoolNearFull` |
| `llamacpp:kv_cache_tokens` | gauge | позиции | сколько позиций держит движок, по его собственному отчёту | `llamacpp:kv_cache_tokens` | — |
| `halogen:kv_pool_positions` | gauge | позиции | позиции пула по отчёту front end (в паре со следующей строкой) | `halogen:kv_pool_positions` | — |
| `halogen:kv_pool_reserved_tokens` | gauge | токены | резерв front end в пуле (`/docs/halogen-flash-server/docs/codex.md`) | `halogen:kv_pool_reserved_tokens` | — |
| `halogen:gpu_queues_evicted_seconds_total` | counter | секунды | драйвер держал GPU-очереди выгруженными (reclaim/compaction) — признак вопроса 7.5 | `increase(halogen:gpu_queues_evicted_seconds_total[1h]) > 1` | `GpuQueuesEvicted` |

### 3.2 Очереди и живость

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `halogen:engine_up` | gauge | 0/1 | жив ли сам движок (front end может отвечать, движок — нет) | `halogen:engine_up == 0` | `HalogenEngineDown` |
| `halogen:queue_wait_longest_seconds` | gauge | секунды | самое длинное ожидание слота сейчас (слотов `HALOGEN_KV_SLOTS=4`) | `halogen:queue_wait_longest_seconds > 60` | `HalogenQueueWaitLong` |
| `halogen:queue_gave_up_total` | counter | запросов | ушли из очереди (клиент ушёл или `HALOGEN_QUEUE_TIMEOUT`) | `increase(halogen:queue_gave_up_total[15m]) > 0` | `HalogenQueueGaveUp` |
| `halogen:queue_waited_total` | counter | запросов | ждали слота ≥ 1 с | `increase(halogen:queue_waited_total[15m])` | — |
| `halogen:queue_wait_seconds_total` | counter | секунды | суммарное время ожидания | `rate(halogen:queue_wait_seconds_total[15m])` | — |
| `llamacpp:requests_processing` | gauge | запросов | обрабатывается прямо сейчас | `llamacpp:requests_processing` | — |
| `llamacpp:requests_deferred` | gauge | запросов | отложено (очередь движка) | `llamacpp:requests_deferred` | — |
| `halogen:busy_for_seconds` | gauge | секунды | как давно идёт самый старый запрос — ловит зависший ход | `halogen:busy_for_seconds > 600` | — |
| `halogen:build_info` | gauge (info) | — | версия сборки; состав лейблов по живому скрейку не сверялся | `halogen:build_info` | — |

### 3.3 Производительность и счётчики запросов

| Метрика | Тип | Единицы | Что читать | Запрос |
|---|---|---|---|---|
| `halogen:requests_total` | counter | запросов | запросы к API | `rate(halogen:requests_total[15m])` |
| `llamacpp:prompt_tokens_total` | counter | токены | обработано на prefill | `rate(llamacpp:prompt_tokens_total[15m])` |
| `llamacpp:tokens_predicted_total` | counter | токены | сгенерировано | `rate(llamacpp:tokens_predicted_total[15m])` |
| `llamacpp:prompt_seconds_total` | counter | секунды | время prefill | `rate(llamacpp:prompt_seconds_total[15m])` |
| `llamacpp:tokens_predicted_seconds_total` | counter | секунды | время генерации | `rate(llamacpp:tokens_predicted_seconds_total[15m])` |
| `llamacpp:prompt_tokens_seconds` | gauge | токенов/с | **уже готовая скорость** за время между скрейками — `rate()` к ней применять нельзя (§10.7) | `llamacpp:prompt_tokens_seconds` |
| `llamacpp:predicted_tokens_seconds` | gauge | токенов/с | то же для генерации (медиана боёвых замеров — 76.9 t/s на 0.20.4, 82.5 на 0.21.0, `docs/observations-halogen-2026-11.md`) | `llamacpp:predicted_tokens_seconds` |
| `halogen:draft_tokens_total` | counter | токены | предложения draft-головы и prompt-lookup-цепочек | `rate(halogen:draft_tokens_total[15m])` |
| `halogen:draft_tokens_accepted_total` | counter | токены | принято черновиков | `rate(halogen:draft_tokens_accepted_total[15m])` |
| `halogen:draft_list_tokens_total` | counter | токены | **не описано апстримом** (есть в живом скрейке 0.21.0) | `rate(halogen:draft_list_tokens_total[15m])` |
| `halogen:draft_list_misses_total` | counter | раз | **не описано апстримом** | `rate(halogen:draft_list_misses_total[15m])` |
| `halogen:structured_requests_total` | counter | запросов | запросы со structured output | `rate(halogen:structured_requests_total[15m])` |
| `halogen:strict_tool_requests_total` | counter | запросов | **не описано апстримом** | `rate(halogen:strict_tool_requests_total[15m])` |
| `halogen:strict_tools_unenforced_total` | counter | запросов | strict tools не обеспечен (`/docs/halogen-flash-server/docs/codex.md`) | `rate(halogen:strict_tools_unenforced_total[15m])` |

**Коэффициент принятых черновиков** — отдельного счётчика нет, он производный из
двух строк выше:
`rate(halogen:draft_tokens_accepted_total{cluster="halogen"}[15m]) / rate(halogen:draft_tokens_total{cluster="halogen"}[15m])`.
Отношение самих счётчиков не годится: оба накопительные и показывали бы среднее
с момента старта движка, а не текущее. На простое отношение пусто (0/0) — это
отсутствие данных, а не ноль. Замер 2026-12-16 (их агент, живой запрос к VM):
0,849 (2670 принято / 3267 предложено), коридор за 6 ч — 70–86 %. Порогов нет:
канон порогов у нас (§11.6). Панель с этим рядом — у них (§11.5).

## 4. Группа 2 — prompt-кэш

`job="halogen"`. Все строки — `подтв. 2026-12-13`. Дисковый слой включён
намеренно и является принятым решением (`CLAUDE.md` §1.2,
`docs/admin-cache-disk.md`): `HALOGEN_CACHE_DIR=/cache`,
`HALOGEN_CACHE_DISK_GIB=640`, `HALOGEN_CACHE_PRUNE_OLD=1`.

### 4.1 Дисковый слой

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `halogen:cache_disk_enabled` | gauge | 0/1 | **единственное надёжное доказательство**, что диск принят движком: ФС без direct I/O отвергается молча, и кэш остаётся в RAM | `halogen:cache_disk_enabled == 0` | `CacheDiskTierOff` |
| `halogen:cache_disk_bytes` | gauge | байты | сколько занимает поддерево текущей конфигурации | `halogen:cache_disk_bytes > 0.95 * halogen:cache_disk_budget_bytes` | `CacheDiskNearBudget` |
| `halogen:cache_disk_budget_bytes` | gauge | байты | лимит `HALOGEN_CACHE_DISK_GIB=640` (638.47 GiB из 640 зафиксировано 2026-12-02 — штатно, `docs/observations-halogen-2026-11.md`) | `halogen:cache_disk_budget_bytes` | — |
| `halogen:cache_disk_hits_total` | counter | попаданий | возобновления с диска | `rate(halogen:cache_disk_hits_total[15m])` | — |
| `halogen:cache_disk_cut_back_total` | counter | раз | диск подрезал файлы разговора вместо второй копии | `rate(halogen:cache_disk_cut_back_total[1h])` | — |
| `halogen:cache_stats_age_seconds` | gauge | секунды | возраст чисел кэша: скрейк не вешает занятый движок, числа обновляются в фоне | `halogen:cache_stats_age_seconds > 300` | `CacheStatsStale` |

### 4.2 RAM-слой, вытеснения, экономия

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `halogen:cache_evicted_total` | counter | записей | вытеснено записей; при дисковом слое это в первую очередь cap записей, а не нехватка RAM | `increase(halogen:cache_evicted_total[30m]) > 10` | `PromptCacheEvictions` |
| `halogen:cache_entries` | gauge | записей | сколько записей держится; cap выводится из ветвлений — `слоты × (3 + 2 × ветвления)`, при `HALOGEN_CACHE_BRANCHES=3` = 36 (`CLAUDE.md` §1.2) | `halogen:cache_entries` | — |
| `halogen:cache_bytes` | gauge | байты | размер кэша | `halogen:cache_bytes` | — |
| `halogen:cache_hits_total` | counter | попаданий | доля попаданий: `rate(cache_hits)/(rate(cache_hits)+rate(cache_misses))` | `rate(halogen:cache_hits_total[15m]) / (rate(halogen:cache_hits_total[15m]) + rate(halogen:cache_misses_total[15m]))` | — |
| `halogen:cache_misses_total` | counter | промахов | то же знаменателем | `rate(halogen:cache_misses_total[15m])` | — |
| `halogen:cache_prompt_tokens_saved_total` | counter | токены | токены prefill, которых не было благодаря кэшу | `rate(halogen:cache_prompt_tokens_saved_total[15m])` | — |
| `halogen:prompt_tokens_cached_total` | counter | токены | закэшированная доля промптов запросов | `rate(halogen:prompt_tokens_cached_total[15m])` | — |
| `halogen:cache_last_message_rewrites_total` | counter | запросов | клиент переписывает/выбрасывает хвост прошлого сообщения — признак «каждый ход холодный хвост» | `rate(halogen:cache_last_message_rewrites_total[1h])` | — |

## 5. Группа 3 — хост

`job="node"`, `instance="mon-node-exporter:9100"`. В снимке c у этой джобы
**318 имён** — ниже только ядро, нужное панелям; полный перечень —
`/notes/reports/metrics-shipped-2026-12-13c/names-node.txt`. Все строки §5.1–5.2
— `подтв. 2026-12-13`.

### 5.1 Память и разделы (то, на чём пороги)

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `node_memory_MemAvailable_bytes` | gauge | байты | запас под рост KV-пула считается отсюда | `node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes < 0.10` | `HostMemLow` |
| `node_memory_MemTotal_bytes` | gauge | байты | бюджет хоста (на сервере 122 GiB — `docs/observations-host-2026-11.md`) | — | — |
| `node_filesystem_avail_bytes` | gauge | байты | свободное место; **обязателен фильтр по `mountpoint`** — `/` и `/srv/halogen-cache` | `node_filesystem_avail_bytes{mountpoint="/srv/halogen-cache"} / node_filesystem_size_bytes{mountpoint="/srv/halogen-cache"} < 0.10` | `CacheDiskSpaceLow` |
| `node_filesystem_size_bytes` | gauge | байты | размер раздела (знаменатель тех же порогов) | `node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"} < 0.15` | `RootDiskSpaceLow` |

### 5.2 Прочее подтверждённое ядро

| Метрика | Тип | Единицы | Что читать | Запрос |
|---|---|---|---|---|
| `node_load1`, `node_load5`, `node_load15` | gauge | задачи | загрузка в целом | `node_load1` |
| `node_cpu_seconds_total` | counter | секунды | доля CPU: `1 - avg(rate(...{mode="idle"}[5m]))` | `1 - avg(rate(node_cpu_seconds_total{mode="idle"}[5m]))` |
| `node_pressure_cpu_waiting_seconds_total` | counter | секунды | PSI: ожидание CPU | `rate(node_pressure_cpu_waiting_seconds_total[5m])` |
| `node_pressure_memory_waiting_seconds_total` | counter | секунды | PSI: ожидание памяти | `rate(node_pressure_memory_waiting_seconds_total[5m])` |
| `node_pressure_io_stalled_seconds_total` | counter | секунды | PSI: I/O без прогресса | `rate(node_pressure_io_stalled_seconds_total[5m])` |
| `node_disk_read_bytes_total`, `node_disk_written_bytes_total` | counter | байты | активность дисков хоста (`/proc/diskstats` не netns — здесь всё честно); **имени устройства не верят**: `nvmeXn1` переставляются между загрузками (раздел «Диск» в `docs/admin-cache-disk.md`), 2026-12-15 кэш сидит на `nvme1n1` — 32.0 MB/s записей против 0.13 на системном и на `dm-0` | `rate(node_disk_written_bytes_total{device="<тот, что под mountpoint>"}[5m])` |
| `node_disk_io_time_seconds_total` | counter | секунды | занятость диска | `rate(node_disk_io_time_seconds_total[5m])` |
| `node_network_receive_bytes_total`, `node_network_transmit_bytes_total` | counter | байты | трафик, **но не хоста**: netns самого `mon-node-exporter`, в VM только `eth0` и `lo` (замер 2026-12-15), `enp195s0` и `wg0` не приезжают (§10.13) | для хоста непригодны |
| `node_network_up`, `node_network_carrier` | gauge | 0/1 | то же: netns контейнера, `enp195s0`/`wlp194s0` в VM нет, поэтому историю 2026-11-13 про Wi-Fi здесь читать нельзя — только по `scripts/diag-stall.sh` и логам хоста (§10.13) | для хоста непригодны |
| `node_vmstat_pswpout` | counter | страниц | своп — при нашем бюджете его быть не должно | `rate(node_vmstat_pswpout[5m]) > 0` |
| `node_vmstat_oom_kill` | counter | раз | OOM-убийства (halogen ставит `oom_score_adj 500` и уходит первым) | `increase(node_vmstat_oom_kill[1h]) > 0` |
| `node_filefd_allocated`, `node_filefd_maximum` | gauge | дескрипторы | исчерпание fd на хосте | `node_filefd_allocated / node_filefd_maximum > 0.8` |
| `node_boot_time_seconds` | gauge | unixtime | аптайм хоста | `time() - node_boot_time_seconds` |
| `node_uname_info` | gauge (info) | — | ядро/хост | `node_uname_info` |
| `node_textfile_scrape_error` | gauge | 0/1 | textfile-файл не разобран; **свежесть не проверяет** (§10.9) | `node_textfile_scrape_error == 1` |

### 5.3 textfile WG — `подтв. 2026-12-13`, единицы исправлены 2026-12-15

Скрипт `scripts/mon-wg-textfile.sh` (root-крон из `/etc/cron.d`) поднят
2026-12-13, все три имени приехали в VM. Живой замер: `peers_total = 2`,
`peers_stale = 1` — это **штатная картина** (один ноутбук выключен). Алерта по
устареванию нет по решению человека от 2026-12-13: «спит один» — норма, «спят
все» — тоже.

**Что исправлено 2026-12-15.** До этой правки скрипт писал в
`oldest_handshake_seconds` сырой unixtime самого старого хендшейка, тогда как
имя метрики, юнит панели («с») и её описание обещали возраст: на дашборде это
**≈57 лет** — возраст эпохи Unix, а не хендшейка (заметил человек по панели).
Прежняя запись этого раздела утверждала «замер: 7669 с ≈ 2,1 ч» — такого
значения метрика не выдавала никогда, цифра взята не из метрики. Вторым
дефектом шёл ноль: пир, который ни разу не здоровался (`timestamp = 0`),
стягивал минимум к 0, и панель показывала идеальное здоровье при мёртвом пире;
теперь у такого пира знак только в `peers_stale`. Панель правки не потребовала
— правильной была метрика, а не запрос. Проверка без сервера:
`/notes/tools/wg-metrics-selftest.sh` (PASS 19 · FAIL 0; на прежней версии
скрипта ловит все три дефекта). Замороженное значение = крон умер:
свежести textfile-файла коллектор не проверяет (§10.9), здесь это плоская
линия на панели. **Правка поднята на сервере в тот же день и подтверждена
живым запросом:** до ≈21:08 UTC в VM лежал `1 797 368 795` (те самые 57 лет),
после — `71` при `peers_stale = 0`. Ступенька в истории остаётся навсегда, и
это ожидаемый след, а не новый баг.

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `halogen_wg_peers_stale` | gauge | пиров | пир без свежего хендшейка (порог `STALE_AFTER=180` с); алерта по ней **нет** по решению человека 2026-12-13: спящий ноутбук — норма, а «спят все» — тоже | `halogen_wg_peers_stale` | — |
| `halogen_wg_peers_total` | gauge | пиров | пиров на интерфейсе (постановка t04 это имя не называла) | `halogen_wg_peers_total` | — |
| `halogen_wg_oldest_handshake_seconds` | gauge | секунды (**возраст**, не unixtime — правка 2026-12-15) | насколько давно самый старый пир выходил на связь; 0 = ни у одного пира хендшейка не было | `halogen_wg_oldest_handshake_seconds` | — |

### 5.4 textfile GPU и контейнеры — `подтв. 2026-12-13`

Кроны t03 подняты 2026-12-13 (`/etc/cron.d/halogen-stack-metrics`, от
пользователя `halogen`), все четыре имени в VM. Живой замер: `busy_percent = 78`
и `vram_used = 0,16 GiB` при `vram_total = 1 GiB` — на Strix Halo это carve-out,
а не то, что берёт движок: свои 40.1 GiB он берёт из GTT/общей памяти, и этот
счётчик их не видит (давление памяти читают по
`node_memory_MemAvailable_bytes`, §5.1). `container_up = 1` на всех 9
контейнерах стека.

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `halogen_gpu_busy_percent` | gauge | % 0…100 | загрузка GPU из sysfs amdgpu, без третьего проброса устройств | `halogen_gpu_busy_percent` | `GpuMetricsMissing` (через `absent()`) |
| `halogen_gpu_vram_used_bytes` | gauge | байты | VRAM занята | `halogen_gpu_vram_used_bytes / (halogen_gpu_vram_total_bytes > 0) > 0.95` | `GpuVramNearFull` |
| `halogen_gpu_vram_total_bytes` | gauge | байты | VRAM всего (Strix Halo — разделяемая, поэтому в правиле фильтр `> 0`) | — | `GpuVramNearFull` |
| `halogen_container_up{name="…"}` | gauge | 0/1 | «стек жив» одной панелью: 9 контейнеров, включая waf и squid, до которых коллектор не дотянется | `halogen_container_up == 0` | `StackContainerDown` |

Значения `name` — из `scripts/mon-containers-textfile.sh` (состав стека по
`container_name` в compose-файлах). Для `halogen-mon-*` правило можно смягчить
фильтром `{name!~"halogen-mon-.*"}`.

### 5.5 textfile датчики: температуры, мощность, обороты и SMART — `подтв. 2026-12-13`, мощность и обороты добавлены 2026-12-23

`scripts/mon-sensors-textfile.sh` — root-крон, каждые 5 минут (интервал и цена
его — в шапке скрипта). Решение человека от 2026-12-13: датчики идут кроном в
textfile, а не флагами node-exporter (`--no-collector.hwmon` и
`--no-collector.nvme` в `compose.monitoring.yaml` остались). Крон поднят после
снимка b и попал только в снимок c.

С 2026-12-23 тот же скан берёт `power*_input` и `fan*_input` (запрос человека —
следить за здоровьем охлаждения). Один скан на три семейства намеренно: мощность и
температура попадают в один файл за один проход, поэтому отношение «°C на ватт»
считается по значениям одного момента, а не двух разных скрейпов — дробить их по
разным кронам нельзя именно поэтому.

Зачем: единственная температура, которая приходила сама, —
`node_thermal_zone_temp{type="acpitz"} = 20`, живая (58 скрейпов за 30 мин), но
константная за 3 часа при `gpu_busy_percent = 78` — датчик-заглушка. Имен
`node_hwmon_*`/SMART в VM не было ни у нас, ни у чужого стенда (селектор
`{__name__=~"node_hwmon.*|node_nvme.*|.*smart.*"}` → 0 имён).

Живой состав серий (снимок c, 9 температурных серий): `chip="k10temp",
sensor="Tctl"` = 66 — процессор; `chip="amdgpu", sensor="edge"` = 66 — GPU
(у этого драйвера на данной машине есть только `edge`, `junction` не
публикуется); `chip="nvme"` — контроллер SSD (`Composite` = 43.9, `Sensor1` =
37.9, `Sensor2` = 43.9); `chip="eno1"` — PHY и MAC проводного порта (по 55);
`chip="mt7925_phy0"` — Wi-Fi карта (45); `chip="acpitz", sensor="temp1"` = 20 —
**та самая заглушка, в панели её быть не должно**. SMART-блока два контроллера:
`disk="nvme0"` и `disk="nvme1"` — имена контроллеров, и **они переставляются
вместе с именами дисков**: `nvmeXn1` на этом хосте между загрузками не
стабильны (раздел «Диск» в `docs/admin-cache-disk.md`: диск prompt-кэша
2026-11-12 был `nvme0n1`, а 2026-12-15 — `nvme1n1`). Ключ — **точка
монтирования**:
`node_filesystem_*{mountpoint="/srv/halogen-cache"}` → `device=/dev/nvme1n1p1`
(983 349 346 304 Б) → контроллер `nvme1`, то есть на 2026-12-15 кэш — это
`disk="nvme1"`; рядом `dm-0` бит в бит совпадает с `nvme0n1` по записям, то
есть LVM-корень на системном. `disk=` напрямую с железом не связываем: либо в
запросе оба контроллера, либо пересчёт через `mountpoint`. На момент замера
`percentage_used` = 1 у системного и 0 у кэш-диска,
`available_spare_percent` = 100 у обоих, `media_errors_total` = 0.

Мощность и обороты — по sysfs того же хоста, замер 2026-12-23; в тот же день крон
отработал и серия доехала до VM. **Мощность тут одна: `chip="amdgpu"`,
`power1_label` = `PPT` (подтверждено прямым чтением файла), то есть
`sensor="PPT"`, и это мощность пакета APU (CPU+GPU+NPU одним кристаллом), а не
отдельный «ватт видеокарты».** На простое — 7.03…9.92 Вт. Для
теплонагрузки радиатора это даже лучше — весь пакет и есть её источник, — но
подписывать метрику `gpu_power` было бы неправдой. `power1_average` рядом есть и
сознательно не берётся: `sensors` показывает по нему то же число, что и по
`power1_input`. `power1_cap`/`power1_max` на этой машине нет, поэтому смену лимита
мощности (BIOS, EPP) по hwmon не увидеть — она видна только как скачок самого
отношения.

**Тахометра из коробки нет.** Ни один из семи hwmon-чипов (`acpitz`, `nvme`×2,
`eno1`, `k10temp`, `mt7925_phy0`, `amdgpu`) `fan*_input` не публикует; `dmidecode`
отвечает
`Default string` (плата без DMI-строк), из EC-драйверов загружены только `wmi` и
`wmi_bmof`. Обороты достались бы только через EC по адресам конкретной платы — не
подбирали. **Второй путь тоже был закрыт:** в `/sys/class/thermal/cooling_device*`
ни одного типа `fan` (замер 2026-12-23 — 30 × `Processor` и
`PCIe_Port_Link_Speed_*`, у всех `Processor` `cur_state = 0`), то есть и **ступени
ШИМ** не видно.

**Но тахометр всё-таки вынули.** Замер 2026-12-23, тем же вечером:
`sudo modprobe it87 force_id=0x8622` поднимает Super-IO на ISA-адресе `0xa30`
(`sensors` показывает чип `it8622-isa-0a30`) — два тахометра и пять ШИМ-выходов.
Наш скрипт подхватывает их **без правок** — за тем самым блоком скана `fan*_input`
они и оставлялись.

Прогон «простой → нагрузка» (2026-12-23): `fan2` 1967…1985 → 2351 → **3260 RPM**,
то есть это кулер и он реагирует монотонно; `fan3` 1548 → 1548 → 1588, на тепловой
контур почти не смотрит (корпусный либо фиксированная скорость). Из температур того
же чипа раньше всех отозвалась `temp3` (28…32 → 47 → 58 °C), `temp1`/`temp2`/`temp4`
подтянулись позже (36 → 50) — какие термисторы за ними стоят, неизвестно, в панель
их не берём.

Три оговорки:

- **модуль закреплён решением человека 2026-12-23**: `/etc/modules-load.d/halogen-it87.conf`
  (`it87`) + `/etc/modprobe.d/halogen-it87.conf` (`options it87 force_id=0x8622`).
  **Через перезагрузку ещё не проверено** — признак, что закрепление сработало:
  `sensors | grep it8622` непустой, и в VM есть `halogen_hwmon_fan_rpm`. Откат —
  удалить оба файла и `sudo rmmod it87`;
- **чип опознан принудительно**: `force_id` пропускает сверку ID-регистра, и
  соседние каналы читаются мусором (`in0…in6` все ≈ 1,21 В, `3VSB` 3.53 В при
  `+3.3V` 3.58 В, `intrusion0: ALARM`). Тахометры ведут себя осмысленно, но
  **достоверность самих чисел RPM не доказана**: для тренда это неважно (сравниваем
  серию с самой собой), для «паспортных оборотов» — важно;
- **режим только чтение.** `it87` загружен с дефолтным `init=0` — чип он не
  инициализирует (для этого и существует `init=1`), управление кулером не
  перестраивает. Записи в `pwm*`/`pwm*_enable` на неправильно опознанном чипе
  способны остановить вентилятор — их не делаем. Откат — `sudo rmmod it87`.
  Косвенное подтверждение, что мы не владеем кулером: под нагрузкой `pwm1…pwm5`
  остались 64/60/25/64/64, а `fan2` вырос — петля управления в EC, нам от этого
  чипа нужны только тахометры.

Температуры того же чипа (`temp1…temp4`, 28…32 °C) в панель не берём: какие
термисторы за ними стоят — не известно. `absent(halogen_hwmon_fan_rpm)` не ставим и
с модулем: после перезагрузки серий нет, правило горело бы каждые несколько дней.

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `halogen_hwmon_power_watts{chip,sensor}` | gauge | Вт | мощность пакета APU; на этой машине одна серия — `chip="amdgpu", sensor="PPT"` (на простое 7.03…9.92, под нагрузкой 111–115) | `halogen_hwmon_power_watts` | `GpuPowerMissing` (через `absent()`) |
| `halogen_hwmon_fan_rpm{chip,sensor}` | gauge | об/мин | обороты — **серии есть только с загруженным `it87`** (не персистентно): `chip="it8622", sensor="fan2"` — кулер, реагирует на нагрузку (1967 → 2351 RPM); `sensor="fan3"` стоит на 1548 | `halogen_hwmon_fan_rpm{chip="it8622",sensor="fan2"}` | — |
| `halogen_hwmon_temp_celsius{chip,sensor}` | gauge | °C | `chip="k10temp"` — CPU (sensor `Tctl`), `chip="amdgpu"` — GPU (`edge`, `junction`), `chip="nvme"` — контроллер SSD; `sensor` берётся из `tempN_label`, иначе `tempN` | `halogen_hwmon_temp_celsius{chip="amdgpu"}` | — |
| `halogen_nvme_smart_available_spare_percent{disk}` | gauge | % | запас over-provisioning SSD | `halogen_nvme_smart_available_spare_percent < 90` | — |
| `halogen_nvme_smart_percentage_used{disk}` | gauge | % | выработка ресурса (может превысить 100) | `halogen_nvme_smart_percentage_used > 80` | — |
| `halogen_nvme_smart_media_errors_total{disk}` | counter | ошибок | ошибки носителя: ненулевой прирост — уже повод | `increase(halogen_nvme_smart_media_errors_total[1h]) > 0` | — |

**Как по этому судить о деградации охлаждения (запрос человека 2026-12-23).** Пыль
поднимает тепловое сопротивление R, а в установившемся режиме
`T = T_воздух + P·R`, поэтому при **той же** мощности кристалл горячее и кривая
вентилятора крутит быстрее. Индикатор — `°C на ватт` и, с загруженным `it87`,
`об/мин на ватт` по `fan2`, — а не абсолютные температуры и не «мощность упала, а
обороты выросли»: падение мощности означает уже сработавший термоярмо, это последняя
стадия и она зависит от нагрузки. Два конфаундера: **сезон** (абсолютные °C зимой и
летом несопоставимы — отношение их снимает) и **профиль нагрузки** (мощность
меняется вместе с ней, поэтому отношение осмысленно только в окнах загрузки GPU).

```promql
# грубый взгляд: включает часы простоя, поэтому ездит по профилю нагрузки
avg_over_time(halogen_hwmon_temp_celsius{chip="amdgpu",sensor="edge"}[1h])
  / ignoring(sensor) avg_over_time(halogen_hwmon_power_watts{chip="amdgpu"}[1h])

# то же, но только в окнах загрузки GPU (подзапрос)
avg_over_time((halogen_hwmon_temp_celsius{chip="amdgpu",sensor="edge"}
                and on() halogen_gpu_busy_percent > 50)[1h:1m])
  / ignoring(sensor)
avg_over_time((halogen_hwmon_power_watts{chip="amdgpu"}
                and on() halogen_gpu_busy_percent > 50)[1h:1m])

# обороты кулера на ватт — тот же индикатор со стороны вентилятора (нужен it87)
avg_over_time(halogen_hwmon_fan_rpm{chip="it8622",sensor="fan2"}[1h])
  / ignoring(chip,sensor) avg_over_time(halogen_hwmon_power_watts{chip="amdgpu"}[1h])
```

Все три формы проверены живым запросом к VictoriaMetrics 2026-12-23 (подзапрос VM
принимает), и четыре замечания по ним:

- **между сериями разных чипов обязан быть `ignoring(chip,sensor)`**: с одним
  `ignoring(sensor)` деление оборотов (`chip="it8622"`) на мощность
  (`chip="amdgpu"`) не матчится и **молча отдаёт пусто** — проверено, ошибка ничем
  не проявляется;

- **`ignoring(sensor)` возвращает результат без метки `sensor`** (замер:
  `{chip="amdgpu",instance="mon-node-exporter:9100",job="node"}`), а форма с
  оборотами теряет и `chip` — легенду панели приходится писать текстом, а не
  меткой;
- вторая форма на простое отдаёт пусто, и это **«GPU не загружен», а не сломанный
  запрос**: та же форма с заведомо верным условием (`>= 0`) значение возвращает;
- пока метрика не накопила час данных, число бессмысленно — сразу после подъёма
  крона отношение показывало 5.67 при 26 °C, потому что `avg_over_time[1h]`
  усреднял две точки.

Первая точка отсчёта уже есть в замере 2026-12-15: 66 °C при 111–115 Вт — это
0,57…0,59 по сырому отношению. **Это не R:** температура воздуха из него не
вычтена, а вычитать нечего — датчика воздуха на машине нет. Как «что делалось в
комнате» можно поглядывать `chip="eno1"` (31 °C) или `nvme Sensor2` (25.9), но оба
сами греются и как слагаемое R не годятся. Порог «R вырос» здесь не записан
намеренно: сравнивать надо длинные медианы (30 дней против 180), считать их обязан
приёмник (у коллектора ретенция 2 суток, движка правил нет — `vmalert` заводится в
репозитории мониторинга, вопрос 7.10), и до 4–6 недель накопленных данных любой
порог был бы выдуман.

Единственное правило по этим метрикам — `GpuPowerMissing` (что мощность вообще
появляется в приёмнике). Порогов по температурам и SMART сознательно нет: деградация
SSD — масштаб месяцев, а штатный диапазон температур этой машины ещё не измерен.
Крон сверен с хостовым
`sensors` 2026-12-15 в обоих режимах: на простое `amdgpu edge` = +35.0 °C на
хосте против 36 в VM, под нагрузкой (PPT 111–115 W, `sclk` 3 GHz,
`halogen_gpu_busy_percent` = 96) — 66.0 и 68.0 на хосте против 67 в VM.
Минута между чтениями, то есть текстайл-крон не отстаёт и не врёт. Значение `disk` — имя
контроллера (`nvme0`). Если `smartctl` на хосте не установлен, SMART-блок не
публикуется вовсе (видно как `absent()`), температуры при этом остаются.

### 5.6 textfile сеть — `поднят 2026-12-15`

Четвёртый крон, `scripts/mon-net-textfile.sh`, идёт от `halogen` (sysfs
мирно доступен на чтение, root не нужен — в отличие от `wg show`), крон — **раз в
минуту**: здесь счётчики, и при обновлении раз в 5 минут `rate()` по окну 5м
даёт пилу. Появился
именно потому, что `node_network_*` у нас про контейнер экспортёра (§10.13):
счётчики читаются прямо из `/sys/class/net/<dev>/statistics/`, то есть с хоста,
где netns настоящий. Интерфейсы по умолчанию — `enp195s0` (uplink VLAN 20) и
`wg0` (туннель агентов); список задаётся `NET_IFACES` или аргументом.

| Метрика | Тип | Единицы | Что читать | Запрос |
|---|---|---|---|---|
| `halogen_net_receive_bytes_total{device}` | counter | байты | приём интерфейса хоста | `rate(halogen_net_receive_bytes_total{device="wg0"}[5m])` |
| `halogen_net_transmit_bytes_total{device}` | counter | байты | передача интерфейса хоста | `rate(halogen_net_transmit_bytes_total{device="enp195s0"}[5m])` |
| `halogen_net_carrier{device}` | gauge | 0/1 | линк; метрики **нет** для интерфейсов без `carrier` в sysfs — у нас такого нет: `carrier` читается и у `enp195s0`, и у `wg0` (замер 2026-12-15, оба = 1) | `halogen_net_carrier{device="enp195s0"} == 0` |

Самопроверка без сервера: `/notes/tools/mon-net-selftest.sh` (подставное дерево
sysfs; PASS 19 · FAIL 0). Смысл панели: `wg0` — единственный путь агентов, и по
замеру хоста 2026-12-15 на него пришлось 2.4 GiB из 3.8 GiB всего входящего.
Счётчики — обычные counter, `rate()` переживает перезагрузку хоста; если крон
умрёт, прирост станет нулём (свежести textfile-файла коллектор не проверяет,
§10.9). Панели приёмной стороны («Сеть хоста: приём и передача», «Линк хоста:
carrier») переведены на эти три метрики 2026-12-16; литералов `device` в их
запросах нет намеренно — устройства читает легенда `{{device}}`.

Доставка подтверждена из VM 2026-12-15 21:48 UTC, сразу после подъёма крона:
шесть серий (два устройства × три имени), `carrier` = 1 у обоих, счётчики
растут — `rate(...[10m])` = 27.2 KB/s на `enp195s0` и 24.6 KB/s на `wg0`
(туннель — почти половина входящего, в панель он и просится рядом).

## 6. Группа 4 — проб (blackbox)

Одна проба, один `job`: `blackbox-lan` (`instance="http://<LAN_IP>:8731/healthz"`,
модуль `http_2xx_halogen`). Публичной пробы у нас больше нет с 2026-12-23: джоб
`blackbox-public` и модуль `https_2xx_public` сняты, проба переехала на
monitoring.dda.srv — из нашей podman-сети адрес хоста на VLAN 20 недоступен
вовсе, и проба не могла идти путём клиента (`docs/admin-monitoring.md` п. 7.8.3,
вопрос 7.12). Её серии при этом приходят в тот же VictoriaMetrics: приёмник
общий, поэтому таблицы §6.1 и §6.2 продолжают описывать форму серий, а
`CertExpiringSoon` в `monitoring/alerts.yml` остаётся в силе — его выражение
намеренно не фильтрует по `job`.

`probe_success = 1` **уже** означает «код из `valid_status_codes`» (у LAN-модуля
пустой список = любой 2xx), отдельная проверка «код не 403» не нужна. Значение
`instance` при смене цели меняется, серия начинается заново.

### 6.1 Обе пробы — `подтв. 2026-12-13`

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `probe_success` | gauge | 0/1 | прошла ли проба (не путать с `up` — §10.3) | `probe_success == 0` | `ProbeFailed` |
| `probe_http_status_code` | gauge | код | код ответа; **`probe_status_code` не бывает** — имя подтверждено перечислением 2026-12-13 | `probe_http_status_code` | — |
| `probe_duration_seconds` | gauge | секунды | длительность пробы целиком | `probe_duration_seconds` | — |
| `probe_http_duration_seconds` | gauge | секунды | длительность по фазам пробы (лейбл фазы — по живому скрейку) | `probe_http_duration_seconds` | — |
| `probe_timeout_seconds` | gauge | секунды | таймаут модуля (15 с) | `probe_timeout_seconds` | — |
| `probe_dns_lookup_time_seconds` | gauge | секунды | резолв имени цели; у нашей LAN-пробы цель — адрес, поэтому резолва нет вовсе. У публичной пробы (с 2026-12-23 на их стороне) измеряется настоящий DNS — пока проба была нашей, имя сидело в `extra_hosts` и метрика меряла чтение `/etc/hosts` | `probe_dns_lookup_time_seconds` | — |
| `probe_http_redirects` | gauge | редиректов | `follow_redirects: false`, поэтому видно редирект на вход WebUI | `probe_http_redirects` | — |
| `probe_http_ssl` | gauge | 0/1 | TLS применён | `probe_http_ssl` | — |
| `probe_http_version` | gauge | версия | 1.1 от reverse-proxy, 2 от waf — **суммировать по имени нельзя** (§10.1) | `probe_http_version` | — |
| `probe_http_content_length` | gauge | байты | размер тела ответа | `probe_http_content_length` | — |
| `probe_http_uncompressed_body_length` | gauge | байты | размер без сжатия | `probe_http_uncompressed_body_length` | — |
| `probe_ip_protocol` | gauge | версия | 4 (модули фиксируют `preferred_ip_protocol: ip4`) | `probe_ip_protocol` | — |
| `probe_ip_addr_hash` | gauge | хэш | адрес цели хэшем — отличает один адрес цели от другого | `probe_ip_addr_hash` | — |
| `probe_failed_due_to_regex` | gauge | 0/1 | тело не прошло regex (регуляров у наших модулей нет) | `probe_failed_due_to_regex` | — |

### 6.2 Только публичная проба — `подтв. 2026-12-13`, с 2026-12-23 серию даёт не наш пробер

TLS-метрик у LAN-пробы нет в принципе: там `http://`, а не `https://`. Таблица
остаётся описанием формы серий и порогов: с 2026-12-23 эти метрики кладёт в
приёмник их публичная проба, а не наша — `job` у них другой, и `cluster="halogen"`
на них не выставлен.

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `probe_ssl_earliest_cert_expiry` | gauge | unixtime | срок самого раннего сертификата в цепи; если проба идёт с `insecure_skip_verify`, это **единственный** сигнал о сроке (§10.2) | `probe_ssl_earliest_cert_expiry - time() < 7 * 86400` | `CertExpiringSoon`, при отсутствии серии — `CertExpiryProbeMissing` |
| `probe_ssl_last_chain_expiry_timestamp_seconds` | gauge | unixtime | срок последнего звена цепи; при пустой верифицированной цепи равно `-62135596800` — **правило обязано это отбрасывать** (§10.2) | `probe_ssl_last_chain_expiry_timestamp_seconds > 0` | — |
| `probe_ssl_last_chain_info` | gauge (info) | — | сведения о последнем звене | `probe_ssl_last_chain_info` | — |
| `probe_tls_version_info` | gauge (info) | — | версия TLS (имя версии — в лейбле по живому скрейку) | `probe_tls_version_info` | — |
| `probe_tls_cipher_info` | gauge (info) | — | набор шифров | `probe_tls_cipher_info` | — |
| `probe_tls_key_exchange_info` | gauge (info) | — | метод обмена ключами | `probe_tls_key_exchange_info` | — |
| `probe_http_last_modified_timestamp_seconds` | gauge | unixtime | `Last-Modified` ответа (есть только у публичной пробы) | `probe_http_last_modified_timestamp_seconds` | — |

## 7. Группа 5 — доставка remote_write

`job="collector"`, `instance="localhost:9090"` — метрики самого коллектора
(Prometheus 3.17.0). Смысл группы один: `monitoring.dda.srv лёг или принимает
медленно, и метрики начинают теряться`. Ретенция коллектора — 2 суток, дольше —
потеря. Все строки — `подтв. 2026-12-13`.

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `prometheus_remote_storage_samples_pending` | gauge | сэмплов | очередь отправки; **в одиночку не читается** (§10.5) | `prometheus_remote_storage_samples_pending > 10000` | `RemoteWriteBacklog` |
| `prometheus_remote_storage_samples_in_total` | counter | сэмплов | вошло в очередь отправки | `rate(prometheus_remote_storage_samples_in_total[5m])` | — |
| `prometheus_remote_storage_samples_total` | counter | сэмплов | **отправлено** (метрики `…_sent_total` в 3.17.0 нет — §10.6) | `rate(prometheus_remote_storage_samples_total[5m])` | — |
| `prometheus_remote_storage_samples_retried_total` | counter | сэмплов | повторные попытки — вместе с растущим `pending` это и есть авария | `increase(prometheus_remote_storage_samples_retried_total[15m]) > 0` | — |
| `prometheus_remote_storage_samples_failed_total` | counter | сэмплов | отказы отправки; **`0` не означает «всё доставляется»** (§10.5) | `increase(prometheus_remote_storage_samples_failed_total[15m]) > 0` | — |
| `prometheus_remote_storage_bytes_total` | counter | байты | объём отправки | `rate(prometheus_remote_storage_bytes_total[5m])` | — |
| `prometheus_remote_storage_enqueue_retries_total` | counter | раз | очередь была полна при постановке | `increase(prometheus_remote_storage_enqueue_retries_total[15m])` | — |
| `prometheus_remote_storage_max_samples_per_send` | gauge | сэмплов | `max_samples_per_send: 2000` (`monitoring/prometheus.yml.in`) | `prometheus_remote_storage_max_samples_per_send` | — |
| `prometheus_remote_storage_highest_timestamp_in_seconds` | gauge | unixtime | самая свежая метка времени во входящем потоке | `time() - prometheus_remote_storage_highest_timestamp_in_seconds` | — |
| `prometheus_remote_storage_queue_highest_sent_timestamp_seconds` | gauge | unixtime | самая свежая метка, ушедшая в приёмник — отставание доставки | `time() - prometheus_remote_storage_queue_highest_sent_timestamp_seconds` | — |

Соседи в той же джобе (подтверждены снимком, для панелей не нужны):
`prometheus_remote_storage_{histograms,exemplars}_{in_total,total,pending,
retried_total,failed_total}`, `prometheus_remote_storage_metadata_*`,
`prometheus_remote_storage_sent_batch_duration_seconds_{bucket,sum,count}`.
Отдельная страховка конфигурации коллектора: `prometheus_config_last_reload_successful`
(gauge 0/1) и `prometheus_config_last_reload_success_timestamp_seconds` (gauge
unixtime) — `make mon-render` меняет конфиг, а reload виден только здесь.

## 8. Группа 6 — auth-provider (t02a) и то, чего ещё нет

### 8.1 `halogen_authz_*` — `подтв. 2026-12-13`

`job="auth"`, `instance="internal-auth-provider:9000"`. Имена — из
`auth-provider/server.js` (`# TYPE` там же). На снимке a их не было: контейнер
стоял на старом образе без `/metrics`, поэтому и `up{job="auth"} = 0`. Образ
пересобран 2026-12-13, метрики едут. Живой замер: `keys_active = 4`,
`requests_total` — 9 `allow` / 4 `deny` (четыре отказа — штатные проверки
`check.sh` без ключа), `keys_reloads_total = 1`, `up{job="auth"} = 1`.

| Метрика | Тип | Единицы | Что читать | Запрос | Правило |
|---|---|---|---|---|---|
| `halogen_authz_requests_total` | counter | решений | серии `decision="allow"` и `decision="deny"`; «агент получает 401» становится различимым: растёт `decision="deny"` (ключ не найден) или `keys_active=0` (файл нечитаем, fail-closed) | `rate(halogen_authz_requests_total{decision="deny"}[15m])` | — |
| `halogen_authz_keys_active` | gauge | ключей | активных ключей в `keys.acl`; 0 при нечитаемом файле | `halogen_authz_keys_active == 0` | — |
| `halogen_authz_keys_reloads_total` | counter | раз | перечитываний `keys.acl` (по mtime) | `increase(halogen_authz_keys_reloads_total[1h])` | — |
| `halogen_authz_uptime_seconds` | gauge | секунды | аптайм процесса — рестарт-циклы видны как сброс в 0 | `halogen_authz_uptime_seconds` | — |
| `up{job="auth"}` | gauge | 0/1 | жив ли сервис: forward_auth без ответа не пропускает ничего, то есть мёртв весь LLM API | `up{job="auth"} == 0` | `AuthProviderDown` |

### 8.2 web-ui, squid, Caddy — имён не вводим

У `web-ui`, `egress-proxy` (squid), `reverse-proxy` и `waf-firewall`
собственных метрик в VM **нет**, и ни одного имени для них в каталоге нет
намеренно: пробы web-ui/squid ждут решения о входе `mon-blackbox` в сети
`internal`/`egress`, метрики Caddy требуют правки проверенных Caddyfile
(модуль `http.handlers.metrics`) — оба решения за человеком
(`docs/admin-monitoring.md` §9, `/notes/tasks/README.md`). Пустые панели по
несуществующим метрикам — ровно тот дефект, против которого их правило
приёмной стороны (§11).

## 9. Служебные метрики скрейка (не группа панелей)

Есть у **каждой** джобы, `подтв. 2026-12-13`. Нужны как «жив ли источник», а не
как содержание панелей.

| Метрика | Тип | Единицы | Что читать | Правило |
|---|---|---|---|---|
| `up` | gauge | 0/1 | коллектор достал до цели (для blackbox-джобов — до экспортёра, §10.3) | `HalogenScrapeFailing` (`up{job="halogen"} == 0`), `AuthProviderDown` |
| `scrape_samples_scraped` | gauge | сэмплов | объём скрейка; обвал до нуля = источник изменился | — |
| `scrape_samples_post_metric_relabeling` | gauge | сэмплов | после relabeling | — |
| `scrape_duration_seconds` | gauge | секунды | длительность скрейка; растёт = занятый движок или медленный хост | — |
| `scrape_series_added` | gauge | серий | новые серии за скрейк — всплеск означает кардинал-взрыв лейблов | — |

## 10. Ловушки

Все измерены на нашем стеке; каждая — с источником.

**10.1. gauge нельзя суммировать по `__name__`.** Приём `sum by (__name__)({__name__=~"probe_.+"})`
складывает две пробы в одно число: «400» в `probe_http_status_code` есть
200 + 200, «8» в `probe_ip_protocol` есть 4 + 4, «3.1» в `probe_http_version`
есть HTTP/1.1 от reverse-proxy плюс h2 от waf. Складывать по имени безопасно
только счётчики; gauge читается по сериям
(`docs/admin-monitoring.md` п. 7.8.1).

**10.2. `probe_ssl_last_chain_expiry_timestamp_seconds = -62135596800`.** Это
нулевое время Go (0001-01-01), которое blackbox отдаёт при пустой
верифицированной цепи — у нашей прежней публичной пробы она была пустая из-за
`insecure_skip_verify: true` (модуль `https_2xx_public` снят 2026-12-23 вместе с
пробой). Требование к их пробе поэтому: верификация цепи БЕЗ этого флага. Любое
правило про срок обязано отбрасывать отрицательные значения, иначе алерт горит
всегда. Рядом вторая половина той же
ловушки: с `insecure_skip_verify` Go не проверяет ни цепь, ни срок, поэтому
проба **не падает на истёкший сертификат** — `probe_ssl_earliest_cert_expiry`
единственный сигнал. На момент снимка там был self-signed предполёта со сроком
2026-12-17; с 2026-12-20 на бою Let's Encrypt (`notAfter=2027-03-20`), предсказание
про «срок уйдёт в прошлое» снято переездом на боевой сертификат.

**10.2.1. отсутствие `probe_ssl_*` ≠ «сертификат в порядке».** У алерта
`CertExpiringSoon` нет данных, и он молчит — это «нет метрики», а не «срок
дальше недели». Так было 2026-12-20…23: публичная проба падала ещё до рукопожатия
(цель была адресом, SNI не уходил), `probe_success = 0` при
`probe_duration_seconds = 0.00055` из 15 с модуля, а TLS-метрик не было вовсе.
Причина у нас оказалась НЕ SNI (он всплыл бы позже), а TCP: `10.20.0.10:443`
отвечает `connection refused` из podman-контейнера, хотя с хоста тот же адрес
работает (`docs/admin-monitoring.md` п. 7.8.3, вопрос 7.12).
После переезда пробы на monitoring.dda.srv источник стал чужим и молчание алерта
стало вероятнее, поэтому отсутствие серии — отдельное правило
`CertExpiryProbeMissing` (`absent(probe_ssl_earliest_cert_expiry)`).

**10.3. `up = 1` у blackbox-джобов ≠ проба успешна.** `up` означает, что
коллектор достал до `mon-blackbox:9115`. Живость цели — только `probe_success`.

**10.4. instant-запрос — это lookback 5 минут.** Запрос без окна возвращает
последнее значение серии в пределах 5 минут; при `scrape_interval: 30s` это
обычно есть, но «проверка сразу после подъёма цели» и «метрики не едут»
выглядят одинаково. Проверять свежую цель — запросом с явным окном
(`last_over_time(…[10m])`) или по `up`. Обратный случай опаснее: когда падает
**сам коллектор**, новых сэмплов нет вообще, и `up{…}=1` читается ещё пять
минут после остановки. Замер 2026-12-15: `make down` (он снимает и коллектор —
общий pod `pod_halogen-stack`, см. `docs/admin-monitoring.md`) оборвал все шесть
серий на 22:08:45, а instant-запрос всё это время отвечал `up=1`. Молчание
видно только range-запросом либо сравнением `timestamp(<метрика>)` с `time()`.

**10.5. Очередь remote_write читается тождеством, а не одним числом.**
`prometheus_remote_storage_samples_in_total − prometheus_remote_storage_samples_total =
prometheus_remote_storage_samples_pending`. `failed_total = 0` **не** означает
«всё доставляется»: при недоступном приёмнике сэмпл может висеть в `pending` и
переотправляться (`retried_total`), а `failed_total` при этом стоять нулём.
Авария = растущий `pending` **плюс** ненулевой `retried_total`
(`docs/admin-monitoring.md` п. 7.3, п. 7.9).

**10.6. `prometheus_remote_storage_…_sent_total` в Prometheus 3.17.0 нет.**
Доставленное лежит в `prometheus_remote_storage_samples_total` — имя
подтверждено перечислением живого коллектора 2026-12-13
(`docs/admin-monitoring.md` §4).

**10.7. `llamacpp:prompt_tokens_seconds` и `llamacpp:predicted_tokens_seconds` —
уже готовые скорости**, «rates over the requests since the last scrape»
(`/docs/halogen-flash-server/docs/codex.md`). Это gauge: оборачивать их в
`rate()` нельзя (получится производная от скорости). Счётчики для `rate()` —
`llamacpp:prompt_tokens_total` / `llamacpp:tokens_predicted_total`.

**10.8. Имена с двоеточием — часть имени.** `halogen:` и `llamacpp:` пишутся в
PromQL как есть, кавычек не требуют; сквозь `remote_write` и запрос к VM они
проходят (проверено 2026-12-13: VM вернула ту же серию и то же значение,
`cluster="halogen"` приехал) (`docs/admin-monitoring.md` п. 7.5.1).

**10.9. textfile-слой не чистит протухшие файлы.** `absent(halogen_gpu_busy_percent)`
ловит только «скрипт ни разу не отработал»; застывшее значение после смерти
крона — нет, и `node_textfile_scrape_error = 0` freshness не подтверждает
(он про разбор файла). Принято осознанно, записано в шапке группы
`host-gpu-and-containers` в `monitoring/alerts.yml`.

**10.10. `node_filesystem_*` требует фильтра по `mountpoint`.** В rootless-контейнере
хостовые `/run` и `/tmp` после снятия префикса rootfs совпадают с tmpfs самого
контейнера, и node-exporter отбрасывает дубль (выжила хостовая копия —
проверено 2026-12-13); в логе это пачка из 16 ошибок раз в 30 с, к `up = 1`
отношения не имеет. По `device="tmpfs"` копии не различить — различает только
`mountpoint` (`docs/admin-monitoring.md` п. 7.4.1–7.4.3).

**10.11. Числа кэша могут быть устаревшими при живом скрейке.** Скрейк никогда
не ждёт занятый движок: `halogen:cache_*` — последний отчёт, обновляемый в
фоне, а `halogen:cache_stats_age_seconds` говорит, насколько он свеж
(`/docs/halogen-flash-server/docs/codex.md`). Длинный prefill выглядит как
«метрики кэша встали» — это не падение скрейка.

**10.12. У histogram'ов коллектора в VM базового имени нет.** Шесть базовых
имён существуют только на коллекторе, в VM они приезжают разложенными в
`_bucket`/`_sum`/`_count` (§12). `histogram_quantile()` требует `_bucket`,
запрос по базовому имени вернёт пустоту — а пустой график в панели выглядит
исправным.

**10.13. Весь сетевой раздел node-exporter — netns контейнера, а не хост.**
Проверено живым запросом к VM 2026-12-15: у `node_network_*` у нас **ровно два
устройства — `eth0` и `lo`**, и одинаково в обоих семействах: и счётчики из
`/proc/net/dev` (`receive_bytes_total`), и данные из `sysfs` (`up`, `carrier`,
`mtu_bytes`). Хост в ту же минуту показывал шесть устройств, `enp195s0` с
4 055 441 246 байт на приёме и `wg0` с 2 547 511 920, а у экспортёра
`eth0` = 5 081 380 — это собственный скрейк. Механизм: `/proc/net` — симлинк на
`self/net`, и файл рендерится по пространству имён **того процесса, который
читает** (замер в песочнице 2026-12-15: тот же примонтированный `/proc` из
нового netns отдаёт другой список устройств). `sysfs` фильтруется так же —
наивная надежда «счётчики из `/proc`, зато `up`/`carrier` из `sysfs`, а значит
там хост» не подтвердилась. `mon-node-exporter` живёт в сети `internal`, и
`/host/proc/net/dev`, и `/host/sys/class/net` отдают его собственный netns.
Следствия: панель «Сеть: приём и передача» показывает трафик контейнера
(главным образом свой скрейк); «Линк: up и carrier» — тоже не хост, и историю
2026-11-13 про Wi-Fi она не показывает (`wlp194s0` там нет); `node_netstat_*` и
`node_sockstat_*` — про контейнер (`Tcp_CurrEstab = 1`, `sockstat_TCP_inuse = 0`
при живом стеке). Ни одна из этих метрик не годится для выводов о хосте. Что
делать с панелью — `/notes/questions.md` 7.11.

**10.14. Что в `node_*` хостовое, а что — про контейнер экспортёра.**
Сверено живыми запросами 2026-12-15 по включённым у нас коллекторам — список
закрытый:

| Семейство | Источник | Чей узел |
|---|---|---|
| `node_cpu_*`, `node_load*`, `node_vmstat_*`, `node_memory_*`, `node_pressure_*`, `node_filefd_*`, `node_disk_*`, `node_intr*`, `node_schedstat_*`, `node_boot_time_seconds`, `node_time_seconds` | `/proc/stat`, `/proc/meminfo`, `/proc/vmstat`, `/proc/pressure`, `/proc/diskstats`, `/proc/interrupts`, `/proc/schedstat` — всё вне namespace'ов | **хост**; значения сверены: `MemTotal` = 131 209 895 936, 32 CPU, диски `dm-0`/`nvme0n1`/`nvme1n1`, аптайм 6.2 суток |
| `node_thermal_zone_temp` | `/sys/class/thermal` | **хост** (наш `acpitz` — заглушка, §5.5) |
| `node_network_*` | `/proc/net/dev` **и** `/sys/class/net` | **контейнер**: только `eth0` и `lo` (§10.13) |
| `node_netstat_*`, `node_sockstat_*`, `node_nf_conntrack_*`, `node_softnet_*` | `/proc/net/*` | **контейнер**: `Tcp_CurrEstab = 1`, `TCP_inuse = 0`, `nf_conntrack_entries = 0` при живом стеке |
| `node_uname_info` | `uname(2)` | **пополам**: `release`/`version`/`machine` — ядро хоста, а `nodename = 04d4b856abfe` — hostname контейнера, а не хоста |
| `node_filesystem_*` | `/proc/self/mountinfo` + `statfs` | **mount ns контейнера**: настоящие разделы видны через bind `/` и значения у них хостовые, но рядом едет мусор контейнера (`/etc/hostname`, `/etc/hosts`, `/etc/resolv.conf` как tmpfs) — фильтр по `mountpoint` обязателен (§10.10) |

Практический вывод: для выводов о хосте не годятся все сетевые семейства,
`node_uname_info.nodename` и любая панель «по устройствам» без фильтра.
Хостовые трафик и линк берутся из `halogen_net_*` (§5.6), а не из
`node_network_*`.

## 11. Правила приёмной стороны (для их агента)

1. **Метрика допускается в панель только подтверждённая живой инвентаризацией**
   `scripts/metrics-inventory.mjs` по рабочей VM. Статус `подтв.` в этом
   каталоге — снимок c (2026-12-13T23:47Z), а не живая проверка: перед правкой
   дашборда
   инвентаризацию прогнать заново (§12).
2. **uid дашборда равен имени файла** — на uid заводятся ссылки и алерт-правила,
   это проверяет их `scripts/validate.mjs`.
3. **datasource — по uid `victoriametrics`**, не «по умолчанию».
4. **`allowUiUpdates=false`** (правки в UI не сохраняются) и
   **`disableDeletion=true`** (удалить в обход git нельзя); каталог перечитывается
   раз в минуту, рестарт Grafana не нужен.
5. **Канон дашборда — `json/projects/halogen.json` в их репозитории** (решение
   человека от 2026-12-16, `docs/admin-monitoring.md` §12): файла
   `monitoring/dashboards/halogen.json` у нас нет, правки в панели приходят в
   передачу текстом, а не файлом — sync «от нас» не существует и затереть их
   правки не может.
6. **Пороги не дублируются в панели**: канон порогов — `monitoring/alerts.yml`
   (его переведёт на себя `vmalert` в их репозитории); панель показывает
   значения, а не собственную интерпретацию.
7. **Каждый запрос панели носит `cluster="halogen"`** (§2).

## 12. Дифф-протокол

- **Чем сверялось.** Снимки приёмника, оба — инструментом
  `/notes/tools/mon-vm-inventory.mjs` (запросы к VM через `HTTP_PROXY`, ответ
  chunked — деканч в инструменте): **a** —
  `/notes/reports/metrics-shipped-2026-12-13/`, 685 имён, 2026-12-13T20:59:42Z;
  **b** — `/notes/reports/metrics-shipped-2026-12-13b/`, 698 имён,
  2026-12-13T22:59:21Z (до крона датчиков); **c** —
  `/notes/reports/metrics-shipped-2026-12-13c/`, 702 имени, 2026-12-13T23:47:38Z
  — текущая база. Там же лежит
  `/notes/tools/mon-vm-query.mjs` — одиночный запрос к VM из песочницы
  (имена по селектору, `--series`, `--query` promql); им сняты «живые замеры»
  из §5.3, §5.4 и §8.1. Снимок коллектора:
  `scripts/mon-metrics-list.sh` → `/notes/names/names/` (тот же инвентарь со
  стороны источника, снят на снимке a). Пороги: `monitoring/alerts.yml`.
- **Результат diff коллектор ↔ VM: совпадение полное, `remote_write` ничего не
  теряет.** Ровно одно ожидаемое расхождение: **6 базовых имён histogram'ов
  коллектора** (`prometheus_rule_evaluation_duration_seconds`,
  `prometheus_rule_group_duration_seconds`, `prometheus_sd_consul_rpc_duration_seconds`,
  `prometheus_sd_file_scan_duration_seconds`, `prometheus_sd_kuma_fetch_duration_seconds`,
  `prometheus_tsdb_wal_fsync_duration_seconds`) существуют только на коллекторе —
  в VM они приезжают разложенными в `_bucket`/`_sum`/`_count`, базового имени
  нет. Это не потеря (§10.12). Уточнение по снимку b: из этих шести
  `prometheus_tsdb_wal_fsync_duration_seconds` всё-таки приехал базовым именем
  (он и в diff a→b попадает), то есть утверждение держится для пяти имён, а не
  для шести.
- **Diff снимка a → b (685 → 698 имён) — ровно ожидавшееся, ничего лишнего:**
  `halogen_authz_{requests_total,keys_active,keys_reloads_total,uptime_seconds}`,
  `halogen_gpu_{busy_percent,vram_used_bytes,vram_total_bytes}`,
  `halogen_container_up`,
  `halogen_wg_{peers_total,peers_stale,oldest_handshake_seconds}`, плюс
  `node_textfile_mtime_seconds` (появляется, когда в textfile что-то легло) и
  тот самый `prometheus_tsdb_wal_fsync_duration_seconds`. **Diff b → c
  (698 → 702) — ровно четыре имени датчиков (§5.5), ничего постороннего.**
- **Расхождения постановки t04 со снимком** (каталог везде следует снимку):
  1. постановка писала метрики движка без префикса (`queue_wait_longest_seconds`,
     `cache_disk_enabled`, `engine_up`, …) — в VM они с `halogen:`;
  2. `halogen_wg_peers_stale` названа в группе «хост», но на момент постановки
     её **не было ни в одном снимке**: root-крон WG-textfile не поднят. Крон
     поднят 2026-12-13, имя приехало — закрыто снимком b (§5.3); там же два
     имени, которых постановка не называла (`halogen_wg_peers_total`,
     `halogen_wg_oldest_handshake_seconds`);
  3. `halogen_gpu_*`, `halogen_container_up` и `halogen_authz_*` на момент
     постановки отсутствовали (прогон t02a/t03 был за человеком) — подняты и
     подтверждены снимком b (§5.4, §8.1);
  4. в `summary.md` снимка арифметика по джобе `halogen` — «44 своих + 4
     scrape/up», фактически в файле 43 имени `halogen:`/`llamacpp:` и 5
     служебных (`up`, `scrape_*`), всего те же 48;
  5. три имени живого скрейка 0.21.0 не описаны апстримом:
     `halogen:draft_list_misses_total`, `halogen:draft_list_tokens_total`,
     `halogen:strict_tool_requests_total` — в каталоге они помечены.
- **Что перепроверить живым `scripts/metrics-inventory.mjs` на Pi, до того как
  брать каталог в работу:** (а) весь список целиком — статус `подтв.` означает
  «лежало в VM на момент снимка b», а не «есть сейчас»; пин образа или состав
  целей с тех пор могли измениться; (б) состав `chip`/`sensor` у
  `halogen_hwmon_temp_celsius` — он зависит от того, какие драйверы живут на
  хосте: после смены ядра, перестановки Wi-Fi карты или добавления диска список
  серий изменится, и панель обязана переживать исчезновение `chip`, а не только
  его появление (§5.5); (в) `# TYPE` живого скрейка для типов, помеченных в §1 как выведенные
  по суффиксу; (г) состав лейблов `halogen:build_info`,
  `halogen_container_up{name=…}` и `halogen_hwmon_temp_celsius{chip,sensor}`.
  Прежние пункты этого списка про `halogen_authz_*`, `halogen_gpu_*`,
  `halogen_container_up` и `halogen_wg_peers_*` закрыты снимком b.
