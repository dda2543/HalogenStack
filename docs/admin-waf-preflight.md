# Предполётная проверка waf-firewall при закрытых WAN — порядок на сервере

Публичный вход по канону (`docs/architecture.md`, `docs/admin-public.md`) выглядит
так: интернет:443 → `waf-firewall` (TLS + Coraza/CRS) → `reverse-proxy` → `web-ui`.
Открыть его нельзя, пока на роутере закрыты входящие порты WAN (§6.9 `CLAUDE.md`),
а `make cert` в режиме `--standalone` требует, чтобы Let's Encrypt достучался до
:80. Но от закрытых WAN зависит только малая часть проверок: TLS-стек, Coraza с
CRS, маршрутизация, запрет LLM API с публичного `Host`, SSE и отсутствие
маршрута наружу у waf — всё это проверяется локально. Прогонять это нужно сейчас,
а не в день, когда WAN открыли.

Отличия от боевого прогона ровно два, и оба — аргументы `make`, а не правка `.env`:

- сертификат self-signed (выпуск Let's Encrypt требует WAN);
- `PUBLIC_BIND_IP=10.80.0.1` — 443 публикуется на туннельном адресе WireGuard,
  а не на `0.0.0.0`. Тот же механизм публикации, что у `8731` на `10.80.0.1`
  (`LAN_IP` в `.env`), который работает с 2026-11-15.

## 0. Что прогон закрывает

| Проверяется здесь | Остаётся на момент открытия WAN |
|---|---|
| сборка образа и фиксация версий Caddy/Coraza/CRS | выпуск сертификата Let's Encrypt (`make cert`, HTTP-01) |
| синтаксис Caddyfile + seclang + читаемость CRS | проверка «снаружи»: `https://ai.dda2543.ru/` → 200 |
| TLS-handshake, SNI, совпадение SAN с доменом | проверка «снаружи»: `/v1/*` и `/healthz` → 403 |
| 403 на `/v1/*` и `/healthz` с публичным `Host` | продление `make cert-renew` (нужен живой сертификат) |
| web-ui отвечает сквозь WAF, SSE идёт чанками | боевое значение `PUBLIC_BIND_IP` (адрес WAN-интерфейса) |
| LAN-путь агентов не пострадал | |
| у waf нет маршрута наружу, bind ровно там, где задано | |
| ложные срабатывания CRS разобраны, `SecRuleEngine` переключён в `On` | |

Три вещи в каркасе не проверены ни разу (он написан 2026-10-26 без podman и без
справочника по `coraza-caddy`), и все три вскрываются шагами 3–5 этого прогона:
синтаксис блока `seclang` и `Include @coraza.conf-recommended`; резолв `.data`-
файлов CRS из `/etc/coraza/rules`; куда Coraza пишет срабатывания при
`read_only` rootfs. Перечислены они и в комментарии самого `Caddyfile.waf`.

Уже проверено на сервере 2026-12-09 (первая попытка `make waf-build`): стадия CRS
— скачивание tarball `v4.4.0`, распаковка и наличие `rules/*.conf`. Сборка тогда
встала раньше стадии Caddy на ловушке `FROM ${VAR}`, она разобрана в §3.

## 1. Как передавать `CERTS_DIR` и `PUBLIC_BIND_IP`

**Не через `.env`.** Причина — разное поведение двух потребителей одного имени:

- `make` не читает `.env`, поэтому `$(CERTS_DIR)` в рецептах = значение из
  командной строки либо дефолт `./secrets/certs` (`CERTS_DIR ?=` в `Makefile`);
- `podman-compose` при интерполяции compose-файлов читает `.env` **и**
  окружение, причём окружение сильнее (тот же эффект, из-за которого пустой
  `LAN_IP` из окружения перебивает валидный `.env` — §5 `CLAUDE.md`).

Отсюда ловушка: вписанный в `.env` `CERTS_DIR` меняет, откуда контейнер берёт
сертификат, но **не** меняет, куда его кладёт `make cert`. Расхождение
выглядит как «сертификат выпустился, а Caddy его не видит». Поэтому все
эксперименты фазы 2 передаются в командной строке: `make` экспортирует
команднострочные `VAR=` в окружение рецептов, и их видит `podman-compose`.

## 2. Предпосылки

```bash
sysctl net.ipv4.ip_unprivileged_port_start          # должно быть 0, иначе bind 443 не поднимется
ip -4 addr show | grep -F '10.80.0.1'              # WG-туннель поднят, адрес есть
ip route get 1.1.1.1 >/dev/null && echo "интернет на сервере есть"   # нужен для сборки образа
```

Плюс: фаза 1 поднята и разделы A–C чек-листа зелёные (`make ps`, `bash
scripts/check.sh`). Прогон ничего в фазе 1 не меняет — `public-up` поднимает тот
же проект, добавив один контейнер.

## 3. Сборка образа и фиксация версий

```bash
make waf-build 2>&1 | tee /tmp/waf-build.log
make waf-versions
```

`make waf-versions` печатает `/etc/coraza/BUILD.txt` из самого образа (версия
Caddy, версия CRS, значение ARG для `coraza-caddy`, дата сборки) и id образа.
Резолвнутую версию модуля ищите в логе сборки — Go печатает её при загрузке
зависимости (`go: downloading github.com/corazawaf/coraza-caddy/v2 v…`):

```bash
grep -i 'coraza-caddy' /tmp/waf-build.log | head
```

Если такой строки в логе нет (поведение `xcaddy` здесь не проверено), версию
фиксируют по тегу upstream — `latest` в ARG означает «то, что было последним на
момент сборки», и без записи в Dockerfile это невоспроизводимо.

Что зафиксировать после успешной сборки: **литералы в трёх `FROM`**
(`alpine:3.20`, `caddy:2-builder`, `caddy:2`) и **два ARG** — `CRS_VERSION`
(сейчас `v4.4.0`) и `CORAZA_CADDY_VERSION` (сейчас `latest`). Пин по digest
сознательно не используется: digest пинит один `FROM`, а источников версии тут
три (tarball CRS, Go-модуль, базовый образ), и один digest иллюзию
воспроизводимости не даёт. После фиксации — пересобрать и убедиться, что сборка
проходит с проставленными значениями:

```bash
make waf-build 2>&1 | tail -5
```

Если `xcaddy` падает на загрузке модуля — версию `CORAZA_CADDY_VERSION` надо
взять существующий тег (`…/releases` в `corazawaf/coraza-caddy`), а не `latest`:
`latest` в `xcaddy build --with …@latest` нигде не проверялся.

**Ловушка `FROM ${VAR}` (замерено 2026-12-09, первая же попытка сборки).**
podman-compose разбирает `Dockerfile` собственным парсером и подставляет в
строки `FROM` только ARG, объявленные **до первого** `FROM`. `FROM
${CADDY_BUILDER_IMAGE}` со stage-scoped ARG он превращает в строку без `FROM`, и
сборка падает так:

```
Error: determining starting point for build: no FROM statement found
```

При этом строки `STEP N/M` в логе показывают **исправленный** Dockerfile, а не
файл с диска — по ним и видно подстановку. Поэтому `FROM` здесь всегда литералы,
а ARG живут внутри стадий. Правка «проверить, что `FROM` без `${`» — единственная
защита; статической проверки на это нет.

## 4. Сертификат: self-signed, в отдельный каталог

```bash
make waf-cert-selfsigned CERTS_DIR=./secrets/certs.local
openssl x509 -in ./secrets/certs.local/fullchain.pem -noout -subject -enddate -ext subjectAltName
```

Каталог отдельный от боевого `./secrets/certs` намеренно: боевой сертификат
кладёт `make cert` через deploy-hook, и смешивать их нельзя — иначе потом
непонятно, какой файл стоит сейчас. SAN уже выставлен в `PUBLIC_DOMAIN`,
поэтому имя в сертификате совпадает с запрошенным (проверка имени работает,
недоверен только издатель — отсюда `-k` в `curl`). Срок — 7 дней по умолчанию,
`DAYS=` переопределяет. Файлы в `secrets/` и `*.pem` в git не попадают
(`.gitignore`).

## 5. Подъём и базовые проверки

```bash
make public-up CERTS_DIR=./secrets/certs.local PUBLIC_BIND_IP=10.80.0.1
make public-ps                                       # 6 контейнеров, halogen-waf Up
ss -ltnp | grep ':443\b'                             # bind 10.80.0.1:443, не 0.0.0.0
make waf-validate                                    # caddy validate внутри контейнера
podman exec halogen-waf cat /proc/net/route          # нет строки 0.0.0.0 — маршрута наружу нет
```

`make waf-validate` — самая дешёвая проверка из всех: `caddy validate` грузит и
провижинит конфиг целиком, то есть заодно парсит seclang-блок, включает CRS и
читает файлы сертификата (`/docs/caddy/cmd/commands.go`, определение `validate`
— «loads and provisions the provided config»). Падение здесь = одна из трёх
непроверенных точек; текст ошибки указывает на конкретную директиву.

Если `halogen-waf` в `restart` — сначала `podman logs halogen-waf | head -30`:
причина почти всегда в отсутствующем/нечитаемом сертификате (guard в `Makefile`
ловает это до подъёма, но только если `CERTS_DIR` передан туда же, куда и
контейнеру).

## 6. Матчинг маршрутов: ожидаемые коды

С сервера (или с WG-пира, подставив адрес в `-resolve`):

```bash
D=ai.dda2543.ru; W=10.80.0.1
curl -k -s -o /dev/null -w '%{http_code}\n' --resolve $D:443:$W https://$D/
curl -k -s -o /dev/null -w '%{http_code}\n' --resolve $D:443:$W https://$D/healthz
curl -k -s -o /dev/null -w '%{http_code}\n' --resolve $D:443:$W https://$D/v1/models
curl -s  -o /dev/null -w '%{http_code}\n' http://$D/ --resolve $D:80:$W
```

| Запрос сквозь WAF | Ожидание | Почему |
|---|---|---|
| `GET /` | 200 | web-ui; сертификат принят с `-k`, SAN совпадает |
| `GET /healthz` | **403** | матчер `@public_halogen` в `config/caddy/Caddyfile` — версия движка наружу не читается |
| `GET /v1/models` (даже с валидным ключом) | **403** | LLM API с публичной стороны недоступен; 401 был бы хуже — значит маршрут жив |
| `GET http://…/` | соединение отклонено | waf слушает только 443, редиректа HTTP→HTTPS нет (осознанно) |

Рядом — LAN-путь, он не должен измениться:

```bash
curl -s http://10.80.0.1:8731/healthz                       # 200 — диагностика с LAN остаётся
curl -s -H "Authorization: Bearer <ключ>" http://10.80.0.1:8731/v1/models   # 200
```

## 7. SSE сквозь WAF

Причина проверки: `SecResponseBodyAccess Off` в `Caddyfile.waf` и
`flush_interval -1` в обоих прокси. Если что-то из них собьётся, чат начнёт
отдавать ответ пачкой в конце — при полностью зелёных кодах выше.

Проверяется с WG-пира в браузере: запись `10.80.0.1 ai.dda2543.ru` в hosts,
открыть `https://ai.dda2543.ru`, задать вопрос, в DevTools (Network → ответ с
`text/event-stream`) убедиться, что чанки приходят постепенно. Быстрая версия
без браузера — `curl -N` к тому же URL с авторизационным заголовком WebUI;
главный признак — время между первыми чанками не равно времени до конца ответа.

## 8. Coraza: от «только смотреть» к блокировке

В `config/caddy/Caddyfile.waf` стоит `SecRuleEngine DetectionOnly`: правила
срабатывают и пишутся в лог, запрос проходит. Порядок:

```bash
make public-logs | grep -i coraza          # на реальном прогоне: вход, чат, загрузка файла
```

Собрать срабатывания именно на наших сценариях (вход в WebUI, длинный чат с
JSON-телом, загрузка файла, SSE), выписать id правил. Типовые ложные
срабатывания здесь — большие JSON-тела и заголовки WebUI. Отключают точечно,
в блоке `seclang` **после** `Include /etc/coraza/rules/*.conf`:

```
SecRuleRemoveById 920270 941100
```

Только после этого менять `DetectionOnly` → `On`, переподнимать
(`make public-up …` теми же аргументами) и заново проверить вход, чат и загрузку
файла. Порог тела — 20 МБ (`SecRequestBodyLimit`), выше — отклонение; если в
WebUI нужны загрузки крупнее, поднимать и здесь, и в ограничениях web-ui.

Если `grep` даёт пусто при заведомо отрезанном запросе — аудит не пишется в
stderr контейнера; тогда включать `SecAuditLog` и сразу в tmpfs (строки
закомментированы в `Caddyfile.waf`, каталог добавить в `tmpfs` у сервиса).

## 9. Откат

```bash
make public-down                 # снимает и фазу 2, и фазу 1
make up                          # вернуться к фазе 1 (без waf)
rm -rf ./secrets/certs.local     # self-signed не должен пережить проверку
ss -ltnp | grep ':443\b' || echo "443 свободен"
```

Снять только waf, оставив фазу 1: `podman stop halogen-waf`.

## 10. Что делать после открытия WAN

1. Боевой сертификат: `make cert CERT_EMAIL=…` (в `./secrets/certs`, не в
   `certs.local`), затем `make public-up` **без** `CERTS_DIR=` — чтобы
   вернулся дефолт.
2. `PUBLIC_BIND_IP` — адрес WAN/VLAN-интерфейса (см. `docs/admin-public.md` §1.6),
   и проверить, что из LAN в 443 напрямую не попасть.
3. Наружная часть чек-листа — §E.2 (`docs/server-test-checklist.md`).
4. `make cert-renew` раз в ~60 дней (или свой cron/таймер): рестарт waf обязателен,
   Caddy читает сертификат при загрузке конфига.
