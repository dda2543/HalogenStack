# waf-firewall: Caddy 2 + модуль Coraza (coraza-caddy). Собирается НА СЕРВЕРЕ:
# make waf-build (сборке нужен доступ в интернет — Go тянет модули).
# АГЕНТОМ НЕ СОБИРАЛСЯ (в песочнице нет podman, а прокси песочницы не пускает
# к github — проверено 2026-12-09 CONNECT'ом: 403 на api.github.com и
# raw.githubusercontent.com).
#
# ПРАВИЛ OWASP CRS ЗДЕСЬ БОЛЬШЕ НЕТ ОТДЕЛЬНОЙ СТАДИИ (снята 2026-12-10).
# Прежний каркас скачивал tarball coreruleset v4.4.0 в /etc/coraza/rules, но
# working-конфиг эти файлы не читает: coraza-caddy v2 приносит CRS
# вкомпилированным (`load_owasp_crs` + `Include @owasp_crs/*.conf`), и копия с
# диска была бы вторым комплектом правил в образе — молча неиспользуемым.
# Фактическая версия CRS теперь читается из бинарника (см. go version -m ниже),
# а не переписывается сюда руками: для coraza-caddy v2.6.2 это
# coraza-coreruleset/v4 v4.25.0, и расхождение с записанным когда-то v4.4.0
# ровно то, ради чего версии берут из артефакта, а не из памяти.
#
# ПОЧЕМУ ТЕГИ ОБРАЗОВ — ЛИТЕРАЛЫ В `FROM`, А НЕ `${ARG}` (замерено на сервере
# 2026-12-09, первая же попытка сборки). podman-compose разбирает Dockerfile
# собственным парсером: в строки `FROM` он подставляет только те ARG, которые
# объявлены ДО первого `FROM`, а `FROM ${CADDY_BUILDER_IMAGE}` со stage-scoped
# ARG превращает в строку без `FROM`, и buildah падает с
# `determining starting point for build: no FROM statement found`. Версии
# пинятся правкой литерала в `FROM` (и так нагляднее: пин виден в diff), а ARG
# внутри стадии — только для версий, которые уходят в `RUN`.
#
# Пин по digest здесь сознательно не используется: digest пинит один `FROM`, а
# источников версии два (базовый образ и Go-модуль coraza-caddy, с которым
# транзитивно приходит CRS), так что один digest иллюзию воспроизводимости не
# даёт. Что реально собрано — показывает `make waf-versions` (файл
# /etc/coraza/BUILD.txt пишет сама сборка из go build info). Порядок фиксации —
# docs/admin-waf-preflight.md §3.

# --- бинарник Caddy с модулем Coraza ---
# Версии зафиксированы 2026-12-09 по первой успешной сборке (было: `2-builder`,
# `2` и `@latest`). `caddy:2` тогда разрешался в v2.11.9 — это показал
# `make waf-versions`, и его же подставил xcaddy (`go get … caddy/v2@v2.11.9`).
# Если тега `2.11.9-builder` в registry нет (проверяется ближайшей `make waf-build`),
# вернуть этой строки `2-builder` — на результат сборки это не влияет.
FROM docker.io/library/caddy:2.11.9-builder AS builder
# Резолв `@latest` в той сборке — v2.6.2, видно в логе сборки:
# `go: downloading github.com/corazawaf/coraza-caddy/v2 v2.6.2`. Рядом Go
# скачивал и `coraza-caddy` v1.2.2 — это транзитивная зависимость, а не второй
# подключённый модуль: в `go get` участвовал только `v2`.
ARG CORAZA_CADDY_VERSION=v2.6.2
# Провенанс берётся из самого бинарника: Go встраивает в него список модулей, и
# `go version -m` его печатает. Это единственное, что отвечает на «какая CRS у
# нас внутри», потому что в Dockerfile её больше нет — она приходит транзитивно
# с coraza-caddy. `test -s` рядом, потому что пустой файл иначе молча уехал бы в
# BUILD.txt и вопрос остался бы без ответа.
RUN xcaddy build --with github.com/corazawaf/coraza-caddy/v2@${CORAZA_CADDY_VERSION} && \
    go version -m /usr/bin/caddy \
      | awk '/corazawaf|coreruleset/ {sub("github.com/corazawaf/", "", $2); print $2 "=" $3}' \
      > /coraza-build.txt && \
    test -s /coraza-build.txt

# Та же версия, что и у builder'а (см. выше).
FROM docker.io/library/caddy:2.11.9
# Бинарник из builder-стадии переезжает НЕ как есть, а перезаписью содержимого.
# Причина (замер 2026-12-10): `xcaddy` оставляет /usr/bin/caddy с file-mandate
# `cap_net_bind_service=ep` (видно по `getcap /usr/bin/caddy`), а `COPY` такие
# xattrs переносит. С `cap_drop: [ALL]` в compose.public.yaml exec бинарника с
# мандатами даёт EPERM — контейнер уходит в restart-цикл, не доходя до разбора
# Caddyfile:
#   exec container process `/usr/bin/caddy`: Operation not permitted
# Триггер — именно `--user 0:0 --cap-drop ALL`, `no-new-privileges` к этому не
# при чём (проверено раздельно); сток-образ `caddy:2.11.9` тех же трёх флагов не
# боится, мандаты приносит builder.
# Лечится тем, что мандатный файл вообще не попадает в образ: содержимое
# бинарника из builder-стадии переливается в /usr/bin/caddy БАЗОВОГО образа,
# а он без мандатов (сток-`caddy:2.11.9` под теми же тремя флагами печатает
# версию). Файл-получатель определяет мандаты, а не файл-источник. На `setcap`
# не рассчитываем (утилита в образе есть, но полагаться на неё в сборке не
# хочется), поэтому `cat >` + проверка через `getcap` — она обязана быть пустой.
# `command -v getcap` отдельной проверкой: без утилиты `test -z "$(getcap …)"`
# прошёл бы молча, а это ровно та тихая дыра, из-за которой всё и проверяется.
# Целостность самого бинарника проверяет шаг BUILD.txt ниже: он вызывает
# `caddy version`.
COPY --from=builder /usr/bin/caddy /opt/caddy.built
RUN cat /opt/caddy.built > /usr/bin/caddy && rm /opt/caddy.built && chmod 755 /usr/bin/caddy && \
    command -v getcap >/dev/null && test -z "$(getcap /usr/bin/caddy)"

# Провенанс сборки: чтобы «какие версии у нас реально стоят» отвечал сам образ,
# а не память администратора. Строки о coraza/coreruleset приносит builder
# (go build info), `caddy version` и дата добавляются здесь.
COPY --from=builder /coraza-build.txt /etc/coraza/.BUILD.coraza
RUN { echo "caddy=$(caddy version)"; \
      cat /etc/coraza/.BUILD.coraza; \
      echo "built=$(date -u +%Y-%m-%dT%H:%M:%SZ)"; } > /etc/coraza/BUILD.txt && \
    rm /etc/coraza/.BUILD.coraza
