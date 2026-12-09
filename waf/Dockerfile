# waf-firewall: Caddy 2 + Coraza (coraza-caddy) + правила OWASP CRS.
# Собирается НА СЕРВЕРЕ: make waf-build (сборке нужен доступ в интернет).
# АГЕНТОМ НЕ СОБИРАЛСЯ (в песочнице нет podman, а прокси песочницы не пускает
# к github — проверено 2026-12-09 CONNECT'ом: 403 на api.github.com и
# raw.githubusercontent.com).
#
# ПОЧЕМУ ТЕГИ ОБРАЗОВ — ЛИТЕРАЛЫ В `FROM`, А НЕ `${ARG}` (замерено на сервере
# 2026-12-09, первая же попытка сборки). podman-compose разбирает Dockerfile
# собственным парсером: в строки `FROM` он подставляет только те ARG, которые
# объявлены ДО первого `FROM`, а `FROM ${CADDY_BUILDER_IMAGE}` со stage-scoped
# ARG превращает в строку без `FROM`, и buildah падает с
# `determining starting point for build: no FROM statement found`. Версии
# пинятся правкой литерала в `FROM` (и так нагляднее: пин виден в diff), а ARG
# внутри стадии — только для версий, которые уходят в `RUN` (CRS, coraza-caddy).
#
# Пин по digest здесь сознательно не используется: digest пинит один `FROM`, а
# источников версии тут три (tarball CRS, Go-модуль coraza-caddy, базовый образ),
# так что один digest иллюзию воспроизводимости не даёт. Фиксируются все три;
# что реально собрано — показывает `make waf-versions` (файл /etc/coraza/BUILD.txt
# пишет сама сборка). Порядок фиксации — docs/admin-waf-preflight.md §2.

# --- правила CRS ---
# Тег alpine оставлен минорным: стадия нужна только чтобы скачать и распаковать
# tarball, в финальный образ от неё не попадает ничего кроме файлов правил.
FROM docker.io/library/alpine:3.20 AS crs
# Актуальные теги: https://github.com/coreruleset/coreruleset/tags
# Проверено 2026-12-09 на сервере: tarball этого тега скачивается, после
# распаковки и `mv` каталог rules/ содержит *.conf (проверка `ls` ниже прошла).
ARG CRS_VERSION=v4.4.0
# Пустой rules/ означал бы, что tarball распался не туда (смена имени каталога
# или тегов) — иначе это молча WAF без правил. Проверка дешёвая и ловит это на
# сборке, а не в бою.
RUN apk add --no-cache curl ca-certificates tar && \
    curl -fsSL "https://github.com/coreruleset/coreruleset/archive/refs/tags/${CRS_VERSION}.tar.gz" \
      | tar xz -C /opt && \
    mv /opt/coreruleset-* /opt/crs && \
    ls /opt/crs/rules/*.conf >/dev/null && \
    echo "crs=${CRS_VERSION}" > /opt/crs-build.txt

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
RUN xcaddy build --with github.com/corazawaf/coraza-caddy/v2@${CORAZA_CADDY_VERSION} && \
    echo "coraza-caddy=${CORAZA_CADDY_VERSION}" > /coraza-build.txt

# Та же версия, что и у builder'а (см. выше).
FROM docker.io/library/caddy:2.11.9
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
# Базовые директивы Coraza (SecDefaultAction и пр.) лежат внутри модуля и
# подключаются в Caddyfile как `Include @coraza.conf-recommended`.
#
# Копируется ВЕСЬ каталог rules/, а не только *.conf: в CRS v4 там же лежат
# .data-файлы, на которые правила ссылаются через @pmf. Если Coraza на
# `Include` сообщит о недоступном .data, дело в резолве пути (у tarball
# layout /opt/crs/rules, у нас /etc/coraza/rules) — лечится копированием в
# /opt/crs/rules, а не правкой правил; ловится `make waf-validate`.
COPY --from=crs /opt/crs/rules/ /etc/coraza/rules/
COPY --from=crs /opt/crs/crs-setup.conf.example /etc/coraza/crs-setup.conf

# Провенанс сборки: чтобы «какие версии у нас реально стоят» отвечал сам образ,
# а не память администратора. Версии приносят стадии (свои ARG видят только
# свои стадии), `caddy version` и дата добавляются здесь; промежуточные файлы
# удаляются, чтобы не плодить копии в образе.
COPY --from=crs /opt/crs-build.txt /etc/coraza/.BUILD.crs
COPY --from=builder /coraza-build.txt /etc/coraza/.BUILD.coraza
RUN { echo "caddy=$(caddy version)"; \
      cat /etc/coraza/.BUILD.crs /etc/coraza/.BUILD.coraza; \
      echo "built=$(date -u +%Y-%m-%dT%H:%M:%SZ)"; } > /etc/coraza/BUILD.txt && \
    rm /etc/coraza/.BUILD.crs /etc/coraza/.BUILD.coraza
