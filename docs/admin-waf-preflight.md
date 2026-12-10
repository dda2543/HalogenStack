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

Что вскрылось на самом деле (смена 24, 2026-12-10 — подробности в журнале
`/notes/journal/2026-12-10-s24.md`). Из трёх «непроверенных точек», перечисленных
в прежнем каркасе, первая оказалась выдуманным синтаксисом, вторая решилась сама,
третья живёт до подъёма:

- **глобального блока `seclang` в `coraza-caddy` v2 нет** — `caddy list-modules`
  по собранному образу не показывает ни одного `caddy.global_options.*`, Coraza
  зарегистрирована только как `http.handlers.waf`. Канон: директива `coraza_waf`
  в сайте, seclang внутри `directives` backtick-строкой, обязательный
  `order coraza_waf first`. **Внутри `directives` backtick'и невозможны**:
  `caddyconfig/caddyfile/lexer.go` закрывает токен по первому обратному кавычки,
  escape для таких строк не обрабатывается — комментарий с backtick'ом даёт
  невнятное `unexpected EOF` в конце файла.
- **CRS вкомпилирована в бинарник** (`load_owasp_crs`, `Include @owasp_crs/*.conf`),
  файлы с диска не читаются; для пина `coraza-caddy=v2.6.2` это
  `coraza-coreruleset/v4 v4.25.0`. Относительные `@pmFromFile iis-errors.data`
  резолвятся из embedded-FS, а не из CWD процесса (`/srv`) — отдельной проверки
  резолва не требуется, его покрывает `validate`.
- **осталось непроверенным**: куда пишутся срабатывания при `read_only` rootfs
  (§8) и ложные срабатывания CRS на наших сценариях.

Рядом два дефекта, которых в этом документе не было и которые стоили по прогону:

- **`net.ipv4.ip_unprivileged_port_start` на хосте был 1024** — публикация 443 в
  rootless podman невозможна в принципе (`rootlessport cannot expose privileged
  port 443`). Выставлено 443 (не 0) и закреплено в
  `/etc/sysctl.d/99-halogen-waf.conf`; порт 80 остаётся привилегированным, `make
  cert` под sudo не затрагивается.
- **бинарник из `xcaddy` приходит с `cap_net_bind_service=ep`**, а `cap_drop: [ALL]`
  делает exec такого бинарника EPERM (`Operation not permitted`) — контейнер в
  restart-цикле, `exec` и `waf-validate` при этом дают `container state improper`.
  `no-new-privileges` ни при чём (проверено раздельно). Лечится в `waf/Dockerfile`:
  содержимое бинарника переливается в cap-free файл базового образа.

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
sysctl net.ipv4.ip_unprivileged_port_start          # 0 или 443; на сервере с 2026-12-10 = 443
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

Что зафиксировано: **литералы в двух `FROM`** (`caddy:2.11.9-builder`,
`caddy:2.11.9`) и **один ARG** (`CORAZA_CADDY_VERSION=v2.6.2`). Стадия,
скачивавшая tarball CRS, снята 2026-12-10: `coraza-caddy` v2 приносит правила
вкомпилированными, и копия с диска была бы вторым комплектом в образе. Поэтому
версия CRS больше не пинится здесь — её **читают из бинарника**: Go встраивает в
него список модулей, builder вытаскивает его `go version -m` и кладёт в
`BUILD.txt`, который печатает `make waf-versions`. Для `coraza-caddy=v2.6.2`
это `coraza-coreruleset/v4 v4.25.0` — заметим, не `v4.4.0`, как значилось в
прежнем Dockerfile: расхождение ровно то, ради чего версии берут из артефакта.
Сверять версии надо по **тегу**, а не по свежему чекауту репозитория модуля: в
чекауте новее уже `v4.30.0` и заметки «since v2.7.0».

Пин проверяется пересборкой: если тега `2.11.9-builder` в registry не окажется,
вернуть `2-builder` — на содержимое образа это не влияет. Пин по digest
сознательно не используется: digest пинит один `FROM`, а источников версии два
(базовый образ и Go-модуль coraza-caddy, с которым транзитивно приходит CRS), и
один digest иллюзию воспроизводимости не даёт. После фиксации — пересобрать и
убедиться, что сборка проходит с проставленными значениями:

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

Слепок лога **обязателен**: `make public-logs` = `podman logs --tail=100 -f`
(follow, не завершается), и любой пайп через `sort`/`uniq` висит на нём вечно,
потому что те ждут EOF. Поймано 2026-12-10 на живой проверке.

```bash
podman logs --since 20m halogen-waf > /tmp/waf-now.log 2>&1

# какие правила били (кавычки в JSON экранированы: [id "930100"] не ищется)
grep -a 'Coraza: Warning' /tmp/waf-now.log \
  | sed -E 's/.*\[id \\"([0-9]+)\\".*\[msg \\"([^\\]*).*/\1 \2/' | sort | uniq -c | sort -rn

# что было бы ОТКЛОНЕНО при On — только это и считается (порог CRS = 5, очку
# дают только critical-правила; 90010/90011/90020 — notice, 0 очков)
grep -a '949110' /tmp/waf-now.log | grep -oE '\[uri \\"[^\\]*' | sort | uniq -c

# по каким аргументам матчилось — имена полей и значения
grep -aoE '\[data \\"[^\\]*' /tmp/waf-now.log | sort | uniq -c | sort -rn | head
```

Все грепы по логу waf — с **`-a`**: GNU grep считает файл бинарным (в теле
запроса бывают NUL/нечитаемое, например из загруженного файла) и без `-a` с `-o`
молчит, хотя `file` честно скажет «UTF-8 text» — он сэмплирует начало.

Грепать надо по **`Coraza: Warning`** / по `waf`, а не по `coraza`: модуль
прогоняет срабатывания через zap-логгер Caddy, имя логгера — id модуля, то есть
в JSON-логе это `http.handlers.waf` (исходники `coraza-caddy`, `coraza.go`).
Рядом: `SecDebugLogLevel` без `log { level DEBUG }` в глобальном блоке молчит
(уровень Coraza режется логи Caddy), а audit-лог Coraza пишет сама, мимо
логгера. Шум `key not found in collection, returning the original text`
(3 `warn` на каждый запрос, `ARGS:_charset_` и `TX:943110/943120_matched_var_name`)
безвреден; уровень логгера на ERROR не поднимать — вместе с шумом уедет `949110`.

Собранное на живом трафике 2026-12-10 (вход + чат + админка WebUI): **у самого
чата срабатываний нет**, падают только админ-вызовы.

| что | правило | почему |
|---|---|---|
| `POST /openai/verify`, `/openai/config/update` | 930120 «OS File Access Attempt» | имя поля `forward_cookies` содержит `.forward` (файл пересылки почты `~/.forward` из `restricted-files.data`); точка в JSON-пути — разделитель, поэтому `json.config.forward_cookies` содержит подстроку `.forward`. Матчится **имя** (`ARGS_NAMES`), не значение; поле дефолтное (`open_webui/routers/configs.py`, `forward_cookies: bool = False`) и едет в каждом сохранении соединения → FP структурный |
| `POST /openai/verify` с IP в поле URL | 931100 «RFI: URL Parameter using IP Address» | `ARGS:json.url = http://<адрес>:8731/v1`. Боевой URL соединения — `http://reverse-proxy:8080/v1`, IP в штатной конфигурации там неоткуда → правило не трогать |
| `POST /api/v1/auths/signup/user/update` | 932235, 932260, 930120, 934170, 941130, 941170 (score 30) | `ARGS:json.profile_image_url = data:image/png;base64,…`; дефолтный аватар тоже base64 → при `On` падает любое сохранение профиля. Из шести `930120` матчится по **имени** поля (`.profile`), остальные пять — по **значению** |

Лечить **снятием цели, а не правила**: с `SecRuleRemoveById 930120` уедет детект
path traversal на публичном чате, ради которого CRS тут и стоит. В блоке
`directives` **после** `Include` CRS — шесть рабочих директив (с комментариями
они живут в `config/caddy/Caddyfile.waf`, здесь только список; седьмая, на
`profile_image_url` для `930120`, закомментирована — не работает, см. ниже):

```
SecRuleUpdateTargetById 930120 "!ARGS_NAMES:/(^|\.)forward_cookies$/"
SecRuleUpdateTargetById 932235 "!ARGS:json.profile_image_url"
SecRuleUpdateTargetById 932260 "!ARGS:json.profile_image_url"
SecRuleUpdateTargetById 934170 "!ARGS:json.profile_image_url"
SecRuleUpdateTargetById 941130 "!ARGS:json.profile_image_url"
SecRuleUpdateTargetById 941170 "!ARGS:json.profile_image_url"
```

Поддержка `SecRuleUpdateTargetById` в coraza-caddy v2.6.2 **проверена
2026-12-10**: `make waf-validate` её принимает (а `validate` провижинит конфиг,
то есть seclang читает живой Coraza), регулярка в спецификации переменной
работает, и снимается ровно одно имя поля.

Проверять не живым кликом, а пробами `curl` (A…F): Coraza разбирает тело в фазе 2
(`SecRequestBodyAccess On`) до похода наверх, поэтому код ответа приложения
(401 без сессии админки) не важен; URI — тоже, директивы глобальны и реагируют на
тело. **Окно слепка обязано быть по абсолютной метке времени**: вариант с
`--since 5s` после `sleep 1` дотягивается до предыдущей пробы, счётчики выходят
накопительными и читаются ровно наоборот (поймано 2026-12-10 на первом прогоне —
он дал «ничего не работает» там, где всё работало).

```bash
B64=$(head -c 600 /dev/urandom | base64 | tr -d '\n')
URI=https://ai.dda2543.ru/api/v1/auths/signup/user/update
probe() {
  local t0; t0=$(date -u +%Y-%m-%dT%H:%M:%S)
  curl -k -s -o /dev/null --resolve ai.dda2543.ru:443:10.80.0.1 -X POST \
    -H 'Content-Type: application/json' --data "$2" "$URI"
  sleep 2
  printf '%-24s ' "$1"
  podman logs --since "$t0" halogen-waf 2>&1 \
    | grep -a -oE '\[id \\"[0-9]+\\"' | grep -oE '[0-9]+' | sort | uniq -c | tr '\n' ' '
  echo
}
probe "A forward_cookies"   '{"forward_cookies":true}'
probe "B forward_probe"     '{"forward_probe":true}'
probe "C profile_probe"     "{\"profile_image_probe\":\"data:image/png;base64,$B64\"}"
probe "D profile_image_url" "{\"profile_image_url\":\"data:image/png;base64,$B64\"}"
probe "E имя с точкой"      '{"profile_x":true}'
probe "F base64 без точки"  "{\"zz_image_probe\":\"data:image/png;base64,$B64\"}"
```

| проба | что проверяет | замер 2026-12-10 |
|---|---|---|
| A `forward_cookies` | исключение по имени работает и не затёрто второй директивой на том же id | **пусто** |
| B `forward_probe` | `930120` живо в целом — мы его не оглушили целиком | `930120` + `949110` |
| C `profile_image_probe` + base64 | нагрузка вообще способна бить правила профиля, иначе D молчит по неверной причине | пять правил профиля + `930120` + `949110` |
| D `profile_image_url` + base64 | исключения по этому полю | пять правил профиля **молчат**, `930120` + `949110` остались — см. выводы ниже |
| E `{"profile_x":true}` | у `930120` матч по **имени**, а не по значению: имя с `.profile` бьёт и без base64 | не снято, добавлено после A–D |
| F base64 под именем без точки | сам value `930120` не волнует | не снято, добавлено после A–D |

B, C и пара E/F — негативный контроль: **пусто само по себе ничего не значит**,
сначала надо доказать, что конвейер способен выдать id (тот же контроль —
заведомо грязный query `?probe=%3Cscript%3Ealert(1)%3C%2Fscript%3E`, на нём
штатно бьёт `941100/941110/941160/941390` + `949110`). Если C пусто — нагрузка
слишком короткая, увеличить `B64` и повторить: без C результат D нечитаем.

Что показал прогон и что нельзя было угадать:

- **На одном id действует только первая `SecRuleUpdateTargetById`.** Проверено
  двумя попытками снять `930120` под профиль — сначала `!ARGS:json.profile_image_url`,
  затем `!ARGS_NAMES:/profile_image_url$/`: в обеих D продолжала бить, хотя по
  точно такой же спецификации пять других исключений работали. A при этом
  оставалась чистой, то есть первая цель не затирается — **вторая на том же id
  молча игнорируется**. Следствие: несколько целей одного правила обязаны быть
  **одной** директивой; форма объединения (две спецификации через пробел в одних
  кавычках либо одна регулярка на два имени) ещё не проверена — до неё сохранение
  профиля под `On` по-прежнему набирает балл.
- **Коллекция обязана совпадать с тем, где матч** — иначе директива зелёная и
  бесполезная: ни `validate`, ни код ответа промах не показывают, видно только по
  нулю/нелюлю в логе. Пять правил профиля матчат по **значению** (base64 в
  data:URI), им хватило `!ARGS:`. Чем матчится `930120` у профиля — именем
  (`json.profile_image_url` содержит `.profile`, имя файла из
  `restricted-files.data`, тот же механизм, что `.forward`) или значением, —
  **не установлено**: пробы E/F как раз для этого и добавлены, но ещё не сняты.
- Побочный вывод про балл: одного critical-правила хватает ровно до порога 5,
  поэтому «в пробе нет `949110`» = балл больше ниоткуда.

`SecRuleRemoveById` остаётся крайним средством для случаев, где аргумент не
опознаётся. Живой клик Verify и сохранение профиля всё равно нужны, но уже как
галочка §E.1 перед `On`: они покрывают остальное тело реальных запросов, а не
только имена полей.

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
