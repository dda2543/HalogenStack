# Мониторинг: коллектор на halogen-хосте и приёмник на monitoring.dda.srv

Каркас создан 2026-12-13 (решение человека о направлении — push, а не pull).
Сервер мониторинга появился в тот же день: `monitoring.dda.srv`, пока на
временном адресе, через неделю переезжает в VLAN мониторинга. `waf-firewall`
сюда не переезжает — остаётся на halogen-хосте.

**Статус: ни один контейнер этого файла ещё не поднимался.** Агент не проверял
ни сборки образов, ни поведения (в песочнице нет `podman` и нет сети, CLAUDE.md
§3). Раздел 7 — чек-лист первого прогона, он обязателен до того, как мониторинг
начнёт на что-то опираться.

**СТОП перед разделом 6 (2026-12-13).** На `monitoring.dda.srv` уже стоит свой
стек — VictoriaMetrics, VictoriaLogs, Grafana и blackbox-exporter (раздел 11).
Наш `compose.monitoring-host.yaml` занимает те же порты и заводит второй TSDB;
его подъём и `MON_PUSH_URL` из раздела 6 применять нельзя, пока не решён
**вопрос 7.10** (использовать существующее или ставить своё). Коллектор на
halogen-хосте (`compose.monitoring.yaml`) от решения не зависит — он поднимается
как есть, как только станет известен адрес приёмника.

## 1. Что это решает

До сих пор состояние сервера читалось двумя способами: глазами по логу
(`scripts/check.sh`, `scripts/diag-stall.sh`) и постфактум по выгрузкам. Из-за
этого два открытых решения упёрлись в отсутствие чисел:

- **7.2 (давить ли KV-пул)** — решение просили принимать по точному признаку
  обреза, а признак был только строкой в логе и обнулялся при пересоздании
  контейнера.
- **7.5 (лок весов)** — признак механизма (`gpu_queues_evicted`) тоже жил только
  в per-request строках.

У `halogen-flash-server` есть штатный `GET /metrics` в формате Prometheus,
«always on, no flag» (`/docs/halogen-flash-server/docs/api.md`, таблица метрик в
`/docs/halogen-flash-server/docs/codex.md`). Он и есть смысл всей конструкции:
остальное (хост, проб портов, WG) — фон, на котором эти числа читаются.

## 2. Топология: почему push

```
  halogen-хост (VLAN 20)                            monitoring.dda.srv
 ┌───────────────────────────────────────────┐     ┌─────────────────────────┐
 │ podman-сеть internal (без шлюза)          │     │                         │
 │   halogen-flash-server:8731  /metrics     │◄скрейк  mon-prometheus :9090 │
 │   (web-ui, auth-provider — тоже видны)    │     │   /api/v1/write         │
 │              ▲                            │     │   + alerts.yml          │
 │ podman-сеть monitoring (bridge, со шлюзом)│     │   mon-grafana    :3000  │
 │   mon-node-exporter :9100                 │     │                         │
 │   mon-blackbox      :9115                 │     └─────────────────────────┘
 │   mon-collector (prometheus) ─────────────┼──remote_write──► (только наружу)
 └───────────────────────────────────────────┘
      новых входящих слушателей на хосте НЕ добавлено
```

**Pull (Prometheus скрейпит halogen-хост) означал бы входящее соединение на
halogen-хост** — то есть третий-четвёртый опубликованный порт, против
зафиксированного «ровно два проброса» (CLAUDE.md §1.2). Push стоит дороже в
другом месте, и это надо называть прямо:

- `mon-collector` — **второй контейнер в стеке с исходящим маршрутом** (первый —
  `egress-proxy`), и он же сидит в `internal`, то есть видит `halogen`,
  `web-ui` и `internal-auth-provider` как соседи.
- Ограничение «только до monitoring.dda.srv» подменой адреса в `.env` не
  достигается: у bridge-сети общий NAT через хост. **Решение человека от
  2026-12-13 (вопрос 7.8): принимается как есть** — четвёртое принятое
  ограничение изоляции после GPU-проброса, `ipc: host` и потерянного IP клиента
  на waf. Сузить потом, если понадобится, — правилом на хосте (`nft` по подсети
  коллектора, подбирать по `nft list ruleset` под нагрузкой) или на роутере.
- То, что уходит наружу — только сами метрики: числа, имена томов, версии,
  имена хостов. Содержимого разговоров в этих метриках нет.

## 3. Состав

| Файл | Где выполняется | Что |
|---|---|---|
| `compose.monitoring.yaml` | halogen-хост | `mon-node-exporter`, `mon-blackbox`, `mon-collector`; поднимается вместе с фазой 1 (`name: halogen-stack`) |
| `monitoring/prometheus.yml` | halogen-хост | цели скрейка + `remote_write`; адрес и пароль приходят из окружения (`$MON_PUSH_URL`), в файле их нет |
| `monitoring/blackbox.yml` | halogen-хост | модули проб: LAN-путь 8731 и публичный 443 |
| `scripts/mon-wg-textfile.sh` | halogen-хост, **root-крон** | WG-хендшейки в textfile-каталог node-exporter |
| `compose.monitoring-host.yaml` | monitoring.dda.srv | `mon-prometheus` (приёмник) + `mon-grafana` |
| `monitoring/host/prometheus.yml` | monitoring.dda.srv | конфиг приёмника: чужих скрейков нет, только `rule_files` |
| `monitoring/host/alerts.yml` | monitoring.dda.srv | правила; живут там, где данные хранятся 30 суток |
| `monitoring/host/grafana/provisioning/` | monitoring.dda.srv | источник данных Grafana |
| `monitoring/host/web-config.yml.example` | monitoring.dda.srv | заготовка basic auth + TLS (не подключена) |

Цели `make`: `mon-up`, `mon-down`, `mon-ps`, `mon-logs`, `mon-check`,
`mon-versions` — на halogen-хосте; `mon-host-up`, `mon-host-down`,
`mon-host-ps`, `mon-host-check` — на monitoring.dda.srv.

## 4. Что мониторится и на что это отвечает

| Источник | Метрика | Зачем |
|---|---|---|
| halogen `/metrics` | `halogen:kv_pool_waiting_for_room`, `llamacpp:kv_cache_usage_ratio` | вопрос 7.2: ждать места или нет |
| halogen `/metrics` | `halogen:cache_disk_enabled`, `cache_disk_bytes`, `cache_disk_budget_bytes` | единственный надёжный признак, что дисковый слой принят движком (отвергнутая ФС без direct I/O молча остаётся в RAM — CLAUDE.md §5) |
| halogen `/metrics` | `halogen:cache_evicted_total`, `cache_stats_age_seconds` | вытеснения и устаревание отчёта кэша |
| halogen `/metrics` | `halogen:gpu_queues_evicted_seconds_total` | вопрос 7.5 (лок весов) |
| halogen `/metrics` | `halogen:engine_up`, `queue_wait_longest_seconds`, `queue_gave_up_total` | жив ли движок, а не только front end |
| node-exporter | `node_memory_MemAvailable_bytes`, `node_filesystem_avail_bytes` | запас под рост KV-пула; `/srv/halogen-cache` и `/` |
| node-exporter (textfile) | `halogen_wg_peers_stale` | путь агентов мёртв раньше, чем это заметят пользователи |
| blackbox | `probe_success`, `probe_status_code` | 8731 с LAN/WG-пути (`/healthz` = 200) и 443 публичным `Host` |
| blackbox | `probe_ssl_earliest_cert_expiry` | срок сертификата (сейчас там self-signed предполёта — алерт загорится сразу) |
| сам коллектор | `prometheus_remote_storage_samples_pending` | monitoring.dda.srv лёг, и метрики начинают теряться |

Единицы `llamacpp:kv_cache_usage_ratio` (0…1 или 0…100) справочник не говорит —
проверить первым прогоном, п. 7.5 ниже, иначе порог алерта бессмысленный.

## 5. Пин образов — обязательный шаг перед боем

В обоих compose-файлах образы указаны как `latest`, и это осознанная
незавершённость каркаса: агент теги не проверял (сети нет), а сочинять версии
«по памяти» в этом репозитории не принято.

**Digest здесь неудобен, и вот почему.** Хосты разноархитектурные: halogen-хост —
amd64, monitoring.dda.srv — Raspberry Pi (arm64). `podman images --format
'{{.Digest}}'` печатает digest **разрешённого под данную архитектуру** манифеста,
то есть на двух хостах он разный, и пин по нему работал бы только на том хосте,
где его сняли (цель `make mon-versions` digest сознательно не показывает —
только тег, id и архитектуру хоста). Если всё же нужен digest — пинить надо digest
манифеста-списка, проще всего так:

```
skopeo inspect --raw docker://docker.io/prom/prometheus:latest | sha256sum
```

Практический выбор для этого стека — **release-тег, а не digest**: `prom/*` и
`grafana/grafana` не пересобирают выпущенные теги (в отличие от мутабельного
`6.6-24.04_beta` у squid, где digest и нужен). Порядок:

1. `make mon-versions` на обеих машинах — какие версии реально подтянулись и
   что они существуют под arm64 (у `prom/*` и `grafana/grafana` multi-arch есть,
   но убедиться надо на первом pull; цель печатает и архитектуру хоста);
2. заменить `latest` на release-тег в `compose.monitoring.yaml` и
   `compose.monitoring-host.yaml` — одним коммитом, чтобы на обеих машинах
   оказался один и тот же набор;
3. прогнать раздел 7 заново после пина.

Отдельно: `--web.enable-remote-write-receiver` есть и в 2.x, и в 3.x линейки
Prometheus, но при пине на 3.x стоит убедиться флагом `mon-host-check` — он
печатает флаги из API самого приёмника.

## 6. Развёртывание

**Сначала приёмник, потом коллектор** — иначе `remote_write` упирается в
недоступный адрес и коллектор стартует с ошибками.

На monitoring.dda.srv:

1. клон репозитория, `cp .env.example .env`, заполнить `MON_BIND_IP` (адрес
   этого хоста в сети, откуда до него есть путь с halogen-хоста) и
   `GRAFANA_ADMIN_PASSWORD`;
2. `make mon-host-up`, затем `make mon-host-check`;
3. правила роутера: halogen-хост → `MON_BIND_IP:9090`. Обратного направления не
   нужно — это push.

На halogen-хосте:

1. в `.env` — `MON_PUSH_URL` (только именем, см. раздел 8) и, если нужен
   WG-график, `MON_TEXTFILE_DIR`;
2. `getent hosts monitoring.dda.srv` — имя обязано разлагаться **с хоста**:
   контейнеры наследуют резолвер хоста. `.srv` — зарезервированная зона
   (RFC 6761), публичные резолверы её не отдадут, поэтому источник имени —
   внутренний DNS роутера (тот же приём, что `halogen-server.local`, вопрос 7.4
   CLAUDE.md) или запись в `/etc/hosts`;
3. `make mon-up` (поднимает и фазу 1: это тот же compose-проект;
   пересоздаются только контейнеры с изменившейся конфигурацией), затем
   `make mon-check`;
4. WG-хендшейки (опционально): создать каталог и root-крон — шапка
   `scripts/mon-wg-textfile.sh`.

### 6.1 Про сами машины (замеры 2026-12-13)

- **monitoring.dda.srv — Raspberry Pi**, rootless podman под пользователем
  `podman-monitoring`. Отсюда три следствия: образы обязаны быть multi-arch
  (arm64 — см. п. 5), `MON_BIND_IP` здесь — адрес интерфейса Pi, и **том TSDB на
  SD-карте** это расходник: compaction Prometheus пишет много. Если внешнего
  носителя нет — меньше ретенция (`--storage.tsdb.retention.time`), а не тихая
  деградация карты через полгода.
- **halogen-хост**: `default via 10.20.0.1 dev enp195s0`, сам хост — `10.20.0.10`
  (VLAN 20) + `10.80.0.1` (wg0). Пути до сети Pi в таблице нет — маршрут и
  меж-VLAN-фильтрацию решает роутер, поэтому путь проверяется до всякого
  поднимания контейнеров: `curl -m 5 http://<MON_IP>:9090/-/ready` с halogen-хоста.
- Rootless-контейнеру для исходящего `remote_write` нужен `ip_forward=1` на
  хосте. На этом хосте он включён (кто включил — не установлено, кандидат
  `dockerd`, см. журнал), но после ребута это стоит проверить, иначе единственное
  проявление — растущий `prometheus_remote_storage_samples_pending`.

## 7. Проверка первого прогона

1. `make mon-host-ps` — `mon-prometheus` и `mon-grafana` в `Up`;
2. `make mon-host-check` — `/-/ready` без ошибки и в флагах
   `enable-remote-write-receiver: true`;
3. Grafana (`http://MON_BIND_IP:3000`) — источник данных Prometheus проверен,
   `Explore` отдаёт `up`;
4. `make mon-check` на halogen-хосте — в ответе `query?query=up` все четыре
   цели равны `1` (`halogen`, `node`, `blackbox-*`, `collector`);
4.1. `podman logs halogen-mon-node | grep -i error` — часть коллекторов в
   rootless-контейнере отваливается по правам (температуры, SMART мы отключили
   заранее, остальное видно здесь). Это не авария, но список нужно увидеть один
   раз, чтобы потом не путать его с регрессией;
5. единицы: `podman exec halogen-mon-collector wget -qO-
   'http://localhost:9090/api/v1/query?query=llamacpp:kv_cache_usage_ratio'` —
   если значение больше 1, поправить порог `KVPoolNearFull` в
   `monitoring/host/alerts.yml`;
6. дисковый слой: `halogen:cache_disk_enabled == 1` (иначе алерт
   `CacheDiskTierOff` — и это правда, а не ложняк);
7. правила на приёмнике: `…/api/v1/rules` перечисляет группы
   `halogen-engine`, `kv-pool-and-cache`, `prompt-cache-disk`, `host`,
   `probes-and-shipping`;
8. `probe_success == 1` по обеим пробам; `probe_status_code` на публичной —
   200/302, а не 403 (403 здесь означал бы, что проба пришла с неправильным
   `Host`);
9. Grafana на `read_only` не упала (в `compose.monitoring-host.yaml` это
   помечено как непроверенное);
10. выключить приёмник (`make mon-host-down`), подождать 20 минут, включить —
    `RemoteWriteBacklog` должен был загореться и погаснуть, а пропущенные
    метрики доехать до приёмника.

## 8. Переезд адреса monitoring.dda.srv

Адрес хоста в репозитории отсутствует намеренно — везде имя. При переезде в
VLAN мониторинга меняются только: DNS-запись (или `/etc/hosts` там, где имя
берётся оттуда) и, если меняется интерфейс приёмника, `MON_BIND_IP` в `.env`
monitoring-хоста. Проверка после переезда: `getent hosts monitoring.dda.srv` с
halogen-хоста, `make mon-check` — `prometheus_remote_storage_samples_pending`
падает до нуля.

## 9. Что сознательно не сделано

- **Метрики Caddy (waf и reverse-proxy).** У Caddy `/metrics` висит на admin API
  (`admin.api.metrics`, `/docs/caddy/modules/metrics/adminmetrics.go`), а admin
  по умолчанию слушает `localhost:2019` **внутри** контейнера
  (`/docs/caddy/admin.go`). Наружу его выводить нельзя: там же `/config`,
  `/load` и `/stop`. Правильный путь — модуль `http.handlers.metrics`
  (`/docs/caddy/modules/metrics/metrics.go`) отдельным листенером в Caddyfile,
  но это правка проверенного `config/caddy/Caddyfile.waf` → отдельное решение и
  отдельный прогон, а не приложение к мониторингу.
- **Alertmanager — и алертов пока нет вовсе** (решение человека 2026-12-13,
  вопрос 7.9). Правила в `monitoring/host/alerts.yml` остаются: они бесплатны и
  показывают состояние в веб-UI Prometheus и Grafana, но никуда не доставляются.
  Возврат к вопросу — когда накопится то, о чём надо знать без просмотра панелей.
- **auth и TLS приёмника.** Заготовка — `monitoring/host/web-config.yml.example`.
  До неё приёмник закрыт только `MON_BIND_IP` и правилами роутера.
- **Метрики GPU и NPU** (`amdgpu_exporter`, ROCm SMI) — это третий проброс
  хостовых устройств в контейнер, то есть ещё одно принятое ограничение
  изоляции; не решено.
- **Автоподъём.** Юнитов systemd не заводим — решение 2026-12-02 (CLAUDE.md
  §1.2) распространяется и на мониторинг: всё поднимается `make`'ом вручную.

## 10. Вопросы человека по этому разделу

Полные формулировки и варианты — `/notes/questions.md`:

- **7.8 — ЗАКРЫТ 2026-12-13**: `mon-collector` с исходящим маршрутом внутри
  `internal` принят как четвёртое ограничение изоляции (п. 2 выше);
- **7.9 — ЗАКРЫТ 2026-12-13**: доставки алертов пока нет, правила остаются для
  просмотра (п. 9 выше);
- рядом: через неделю после подъёма вернуться к **7.2** и **7.5** — теперь они
  измеримы, и решение просили принимать по числам, а не по строкам лога;
- **7.10 — ОТКРЫТ с 2026-12-13**: использовать существующий стек Pi или ставить
  свой Prometheus + Grafana (раздел 11).

## 11. Что обнаружилось на monitoring.dda.srv (замеры 2026-12-13)

`podman ps` под `podman-monitoring@raspberrypi` (это **Raspberry Pi**, arm64):

| Контейнер | Образ | Порт хоста |
|---|---|---|
| `victoria-metrics` | `victoriametrics/victoria-metrics@sha256:7fa2cb7f…` | `0.0.0.0:8428` |
| `victoria-logs` | `victoriametrics/victoria-logs@sha256:f23fd375…` | не опубликован (`9428/tcp`) |
| `blackbox` | `prom/blackbox-exporter@sha256:11815421…` | не опубликован (`9115/tcp`) |
| `grafana` | `grafana/grafana@sha256:29478ca8…` | `0.0.0.0:3000` |

Что из этого следует:

- **порт 3000 занят**, а приёмник метрик там уже есть — VictoriaMetrics. Наш
  `compose.monitoring-host.yaml` (mon-prometheus:9090 + mon-grafana:3000) в лоб
  не встаёт: это второй TSDB и вторая панель в том же хосте. Вопрос «переиспользовать
  или ставить своё» — **7.10**, он же блокирует раздел 6;
- **`~/monitoring` на Pi — отдельный репозиторий человека**, а не клон
  halogen-stack: отсюда «No rule to make target 'mon-versions'». При варианте (а)
  из 7.10 клонировать туда может и не потребоваться — весь наш код тогда живёт на
  halogen-хосте, а на Pi добавляется только источник данных в существующей Grafana;
- **путь halogen-хост → Pi закрыт**: `curl -m 5 http://<MON_IP>:9090/-/ready` →
  таймаут 5 с, а не `connection refused`. Таймаут означает «пакет не доходит», то
  есть меж-VLAN-политика роутера (VLAN 20 → 192.168.100.0/24) или файрвол Pi.
  Различать так: пробовать порты, которые точно слушают (`:3000`, `:8428`) — если
  и там таймаут, дело в сети, а не в том, что сервис не запущен;
- **наш `mon-blackbox` от решения не зависит**: пробы к `10.80.0.1:8731/healthz`
  и `:443` с Pi сделать нельзя в принципе — оба слушателя торчат только на
  туннельном адресе WG. Существующий blackbox на Pi пробует своё;
- **путь remote_write у VictoriaMetrics, совместимость Grafana с VM и чем читать
  `monitoring/host/alerts.yml`** (у VM правила читает `vmalert`, Prometheus в
  той связке нет) — здесь НЕ проверены: справочников по VictoriaMetrics в
  песочнице нет и сети нет. Проверять живыми запросами на Pi, не верой.

Про пин образов, попутно подтверждённое: `skopeo inspect --raw
docker://docker.io/prom/prometheus:latest` отдаёт **OCI index** с платформами
amd64 / arm64 / arm-v7 / ppc64le / riscv64 / s390x и по одному
attestation-манифесту на платформу. Значит один и тот же release-тег годится и
для amd64, и для Pi, а `sha256sum` от `--raw` — это digest индекса (то, что нужно
для кросс-архитектурного пина), в отличие от digest'ов отдельных платформ из
того же вывода.
