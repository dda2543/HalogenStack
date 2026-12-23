# Архитектура halogen-stack

Каноническое описание архитектуры — только фактическое состояние, без разбора
решений (обоснования: `CLAUDE.md` §1.2 и доки `docs/admin-*.md`). Изменения
архитектуры — только через правку этого документа с одобрения человека.
Сверено с `compose.yaml`, `compose.public.yaml`, `compose.monitoring.yaml`,
`config/caddy/*`, `auth-provider/server.js` — 2026-12-20.

PlantUML-версия схем §1 и §6 — `architecture.puml` (для рендера в картинки;
ASCII ниже остаётся каноном для чтения в diff). При расхождении править оба места.

## 1. Схема

```
                        интернет
                           │ 443/tcp, TLS ai.dda2543.ru
                    ┌──────▼────────┐
                    │ waf-firewall  │  Caddy + Coraza (CRS) · сеть public
                    └──────┬────────┘
                           ▼
   агенты           ┌───────────────┐   forward-auth   ┌────────────────────┐
   (ноутбуки)       │ reverse-proxy │◀────────────────▶│ internal-auth-     │
     │              │  (Caddy)      │                  │ provider (node)    │
     │ WG-туннель   └───┬───────┬───┘                  └────────────────────┘
     │ 10.80.0.1:8731   │       │                  ключи — файлы хоста
     └─────────────────▶│       │
                        ▼       ▼
               ┌─────────────┐ ┌─────────┐ HTTP_PROXY  ┌──────────────┐
               │ halogen-    │ │ web-ui  │────────────▶│ egress-proxy │──▶ интернет
               │ flash-server│ └─────────┘             │   (squid)    │  whitelist + GET
               │   (GPU)     │                         └──────────────┘
               └─────────────┘
```

Слушатель `8731` один и он общий: по нему идёт и LLM API агентов (`/v1/*`,
с проверкой ключа), и web-ui (всё остальное). Наружу web-ui отдаётся только
через `waf-firewall`.

## 2. Сервисы

| Сервис | Образ | Сети | Порты на хосте |
|---|---|---|---|
| halogen-flash-server | `ghcr.io/peonist-ai/halogen-flash-server:0.21.0` | internal | — |
| reverse-proxy | `docker.io/library/caddy:2.11.9` | internal, public | `<LAN_IP>:8731` → `8080` |
| internal-auth-provider | своя сборка (`auth-provider/`, node) | internal | — |
| web-ui | `ghcr.io/open-webui/open-webui:v0.12.4` | internal, egress | — |
| egress-proxy | `docker.io/ubuntu/squid@sha256:6a097f68…` (6.6) | egress, wan | — |
| waf-firewall | своя сборка (`waf/`): Caddy `2.11.9` + `coraza-caddy v2.6.2`, CRS v4.25.0 вкомпилирована | public | `<PUBLIC_BIND_IP>:443` → `8443` |
| mon-node-exporter | `docker.io/prom/node-exporter:v1.13.1` | internal | — |
| mon-blackbox | `docker.io/prom/blackbox-exporter:v0.30.0` | monitoring | — |
| mon-collector | `docker.io/prom/prometheus:v3.17.0` | internal, monitoring | — |

Оба Caddy пинятся по версии (`2.11.9`), squid — по digest (тег Canonical
мутабилен), `prom/*` — по release-тегам.

## 3. Сети podman

| Сеть | internal (без шлюза) | Участники |
|---|---|---|
| `internal` | да | halogen-flash-server, reverse-proxy, internal-auth-provider, web-ui, mon-node-exporter, mon-collector |
| `egress` | да | web-ui, egress-proxy |
| `wan` | нет — шлюз наружу | egress-proxy |
| `public` | да | waf-firewall, reverse-proxy |
| `monitoring` | нет — шлюз наружу | mon-blackbox, mon-collector |

**Пробросов на хост ровно два:** `<LAN_IP>:8731` (reverse-proxy) и
`<PUBLIC_BIND_IP>:443` (waf-firewall). Оба параметризованы и не могут раскрыться
молча: `GUARD_LAN_IP` и `GUARD_PUBLIC_BIND_IP` в `Makefile` валят `make up` до
интерполяции, `${LAN_IP:?…}` и `${PUBLIC_BIND_IP:?…}` в compose закрывают запуск
в обход `make`. Публикация 443 из rootless требует на хосте
`net.ipv4.ip_unprivileged_port_start=443` (`/etc/sysctl.d/99-halogen-waf.conf`).
Фактический состав слушателей сверяет `scripts/check.sh` §B.

Порт `8443` внутри контейнера вместо 443 — чтобы Caddy не понадобился
`CAP_NET_BIND_SERVICE` и `cap_drop: ALL` остался в силе.

### 3.1 Внешняя сегментация

Хост стека отделён от основной LAN и не имеет в неё маршрута; путь агентов
шифруется. Два независимых механизма, они закрывают разные дыры:

- **VLAN на роутере (MikroTik)** — containment: сервер в `10.20.0.0/24`, доступ
  «сервер → LAN» запрещён финальным `drop in-interface=ether1-WAN1` на `input`
  и forward-правилами; из интернета проброшены `443` (WebUI) и `80` (окно для
  ACME по расписанию). Роутер из интернета не администрируется. Не шифрует
  ничего.
- **WireGuard на сервере** — путь агентов: `8731` биндится на туннельный адрес
  (`LAN_IP=10.80.0.1`), в LAN слушателя нет вовсе; персональные ключи едут
  внутри туннеля, а не открытым HTTP. Не изолирует скомпрометированный хост.

Порт `8731` наружу не публикуется. Два слоя учётных данных (ключ пира WG +
персональный ключ из `keys.acl`) — осознанно: отзыв доступа требует обоих шагов.
Конкретика: `docs/admin-router-mikrotik.md`, `docs/admin-server-ubuntu.md`,
`docs/admin-client-macos.md`.

**Стек биндит два адреса — `LAN_IP` (wg0) и `PUBLIC_BIND_IP` (VLAN 20), и оба
явно заданы.** Отсюда порядок любых переездов: адрес входит в клиентские URL
напрямую, поэтому смена `LAN_IP` — это пересоздание контейнеров
(`make halogen-up`) плюс перевод URL агентов, а смена `PUBLIC_BIND_IP` — ещё и
переезд DNS-статики роутера, цели публичной blackbox-пробы и порядка
dst-nat. Резервируются только исходящие (у squid, apt и certbot свой путь);
второй активный uplink резерва **входа** не даёт.

## 4. Пути запросов

1. **Агент → LLM API:** WireGuard → `http://<LAN_IP>:8731/v1/...` с
   `Authorization: Bearer <персональный ключ>` → reverse-proxy делает
   forward-auth к internal-auth-provider (тот сверяет ключ с `keys.acl`) → при
   200 → halogen-flash-server. Движок работает без собственного ключа
   (`HALOGEN_API_KEY` — roadmap), защита сетевая: доступен только reverse-proxy.
2. **Агент → web-ui:** тот же слушатель `8731`, всё кроме `/v1*` и `/healthz`
   уходит в `web-ui:8080` (catch-all в `config/caddy/Caddyfile`). WAF в этом
   пути нет — им правят то, что режут правила CRS на публичном пути.
3. **Внешний пользователь → web-ui (браузер):** `https://ai.dda2543.ru` →
   waf-firewall (TLS-терминация + CRS) → reverse-proxy → web-ui.
   Аутентификация — учётные записи Open WebUI.
4. **Внешний пользователь → API по ключу Open WebUI:** те же 443 и тот же waf,
   дальше — `/api/models`, `/api/chat/completions`, `/api/v1/messages*`.
   **forward-auth в этом пути не участвует**: матчер `@api` накрывает только
   `/v1`, а не `/api/...`, поэтому auth-provider про эти запросы ничего не знает.
   Границы держит Open WebUI: ключ пользователя, глобальный allow-list путей
   ключа и права на модель.
5. **WebUI → LLM:** web-ui → reverse-proxy с сервисным ключом (один из четырёх
   в `keys.acl`) → forward-auth → halogen-flash-server.
6. **WebUI → интернет:** только `HTTP_PROXY=http://egress-proxy:3128` → squid:
   GET, домены из whitelist, allowlist Content-Type (`text/html`, `text/plain`);
   медиа отсекается по Content-Type — эвристика. `NO_PROXY` перечисляет
   внутренние имена, чтобы путь к reverse-proxy не шёл через squid.
7. **Что наружу закрыто:** с публичного `Host` reverse-proxy отвечает `403` на
   `/v1*` и на `/healthz` (матчер `@public_halogen`) — LLM API и версия движка
   из интернета не читаются. С LAN-пути `/healthz` отдаёт 200 для диагностики.

### 4.1 WAF на публичном пути

`SecRuleEngine On`, CRS v4 из бинарника модуля. Тело запроса разбирается,
`SecRequestBodyLimit 20971520` с `Reject` — больше 20 MiB отклоняется до движка.
В «только детект» (`ctl:ruleEngine=DetectionOnly`) выведены пути, куда едет тело
разговора: `/api/chat/*`, `/api/v1/chats/*`, `/api/v1/messages*` — иначе штатные
сообщения с кодом, SQL, путями `../../` и base64 набирают критические правила и
отваливаются 403. Срабатывания продолжают писаться в лог Caddy
(`http.handlers.waf`). Вход, админка и загрузка файлов остаются строгими;
сохранение профиля со сквозным waf отрезано сознательно. Разбор и пороги —
`docs/admin-waf-preflight.md` §8.

## 5. Модель доверия

- **Поверхность хоста:** два слушателя (§3) + GPU-проброс. Контейнеры —
  `read_only`, `cap_drop: ALL`, `no-new-privileges`, tmpfs для записи; podman
  rootless, то есть uid 0 контейнера = uid пользователя `halogen`, а не root
  хоста.
- **Принятые ограничения изоляции (четыре):** проброс GPU-устройств
  (`/dev/kfd`, `/dev/dri`); `ipc: host` у halogen (общий IPC namespace,
  `shm_size` его не заменяет); IP клиента недоступен на waf (rootless-публикация
  переписывает источник до Caddy — фильтрация и атрибуция там, где адрес
  честный: address-list роутера и nft хоста); исходящий маршрут у `mon-collector`
  и `mon-blackbox`.
- **LLM API:** недоступен напрямую и из интернета; единственный путь —
  reverse-proxy после forward-auth. У auth-provider портов на хосте нет, его
  спрашивает только reverse-proxy.
- **Секреты:** персональные ключи (4) — `keys.acl` на хосте (0600, примонтирован
  только в auth-provider, перечитывается по изменению mtime — `make key-add` не
  требует рестарта); `WEBUI_SECRET_KEY` и сервисный ключ — в `.env`;
  сертификат — файлом с хоста (`make cert`, deploy-hook). Ключи пользователей
  Open WebUI, их allow-list путей и гранты моделей живут в БД внутри тома
  `webui_data`; для allow-listа путей в `compose.yaml` задан пол
  (`ENABLE_API_KEYS_ENDPOINT_RESTRICTIONS` + `API_KEYS_ALLOWED_ENDPOINTS`) — иначе
  новый том молча оставил бы выпущенные ключи без ограничений.
- **Наружу имеют маршрут три контейнера:** `egress-proxy` (web-ui → whitelist),
  `mon-collector` (`remote_write` приёмнику), `mon-blackbox` (пробы на адрес
  хоста). Остальные — в сетях без шлюза.
- **WebUI работает с `OFFLINE_MODE: "true"`:** эмбеддинги с HuggingFace не
  скачиваются, проверка версий выключена. RAG-встраивания при этом работают —
  `all-MiniLM-L6-v2` лежит в томе `webui_data` и грузится локально. Это
  незадокументированная апстримом зависимость: при пересоздании тома модель не
  восстановить, egress её не пропустит.

## 6. Метрики

Приёмник — чужой (`monitoring.dda.srv`, VictoriaMetrics, `/api/v1/write` на
8428), своё не поднимаем. Схема — push: входящих слушателей не добавлено,
«ровно два проброса» не тронуты.

```
  internal (без шлюза)                  monitoring (со шлюзом)
  ┌──────────────────────────────┐      ┌─────────────────┐
  │ halogen-flash-server:8731    │      │  mon-blackbox   │──▶ пробы на адрес
  │ internal-auth-provider:9000  │◀─────│  mon-collector  │    хоста (wg0, VLAN 20)
  │ mon-node-exporter:9100       │скрейп└────────┬────────┘
  └──────────────────────────────┘               │ remote_write
                                                 ▼
                                  monitoring.dda.srv:8428 (VictoriaMetrics)
```

Коллектор скрейпит цели внутри podman-сетей (`halogen`, `auth`, `node`,
`blackbox-lan`, себя) и сам отправляет данные приёмнику; публичная проба с
2026-12-23 живёт на их стороне (`docs/admin-monitoring.md` п. 7.8.3);
`external_labels.cluster = halogen`. Конфиг рендерит `make mon-render`
(`prometheus.rendered.yml`, вне git) — Prometheus `prom/*` сам `$VAR` в конфиге
не раскрывает. Хостовые метрики, которых нет в netns контейнеров (GPU, датчики,
`halogen_net_*`, WG-хендшейки), кладёт в textfile-каталог root-крон хоста.
Каталог метрик и пороги — `docs/metrics-catalog.md`; канон дашборда halogen живёт
в репозитории приёмника.

## 7. Что не проверено на сервере

- Приватный IPC + `shm_size` вместо `ipc: host` (принято как ограничение;
  апстрим утверждает, что подмены нет — пять размеров `shm_size` падают
  одинаково). Заодно — нужны ли `NET_RAW` / `NET_BIND_SERVICE`.
- `HALOGEN_API_KEY` на движке (defense-in-depth: ключ знает только
  reverse-proxy) — roadmap.
- Запись Coraza audit-лога в tmpfs: механизм описан в `Caddyfile.waf`, в бою
  аудит не включали (разбор срабатываний идёт по логгеру Caddy).
- Поведение при заполненном KV-пуле под нагрузкой от внешних пользователей:
  признак обреза — `was shortened` в логе движка, за ним следят по метрикам.
- Требуемая ФС для дискового prompt-кэша: halogen отвергает tmpfs и overlay,
  кэш должен лежать на разделе с direct I/O (`docs/admin-cache-disk.md`).

## 8. Состояние и roadmap

Поднято и работает: фаза 1 (LLM + web-ui + auth + reverse-proxy + egress),
путь агентов WG + VLAN-containment, публичный вход WebUI на 443 с боевым
сертификатом Let's Encrypt и продлением по расписанию, сбор и отправка метрик.
Vision-башня загружена (`HALOGEN_VISION_TOWER` из `.env`), дисковый prompt-кэш —
на выделенном разделе.

Подъём: `make up` — весь стек (три `-f` файла одним вызовом), `make halogen-up` —
только фаза 1, `make down` снимает pod целиком. Автоподъёма после перезагрузки
хоста нет — стек поднимается вручную.

Дальше — `CLAUDE.md` §9: `HALOGEN_API_KEY`, метрики Caddy и GPU, `vmalert`,
NPU для эмбеддингов/реранка, OIDC для Open WebUI.
