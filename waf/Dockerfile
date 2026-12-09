# waf-firewall: Caddy 2 + Coraza (coraza-caddy) + правила OWASP CRS.
# Собирается НА СЕРВЕРЕ: make waf-build (сборке нужен доступ в интернет).
# АГЕНТОМ НЕ СОБИРАЛСЯ (в песочнице нет podman, а прокси песочницы не пускает
# к github — проверено 2026-12-09 CONNECT'ом: 403 на api.github.com и
# raw.githubusercontent.com), поэтому версии ниже — заявленные, не проверенные.
#
# ПИН ВЕРСИЙ. ARG ниже — единственное место, где версии задаются. Порядок
# подъёма после первой успешной сборки — docs/admin-waf-preflight.md §2;
# фактическое содержимое образа показывает `make waf-versions` (оно же лежит
# в /etc/coraza/BUILD.txt). Образ пинится по тегу, а не по digest: digest
# пинит только то, что тянется одним FROM, а здесь два разных источника
# (tarball CRS и Go-модуль), так что digest одного caddy:2 иллюзию
# воспроизводимости не даёт — фиксируем все четыре версии сразу.

# --- правила CRS ---
ARG ALPINE_IMAGE=docker.io/library/alpine:3.20
# Актуальные теги: https://github.com/coreruleset/coreruleset/tags
ARG CRS_VERSION=v4.4.0
FROM ${ALPINE_IMAGE} AS crs
ARG CRS_VERSION
RUN apk add --no-cache curl ca-certificates tar && \
    curl -fsSL "https://github.com/coreruleset/coreruleset/archive/refs/tags/${CRS_VERSION}.tar.gz" \
      | tar xz -C /opt && \
    mv /opt/coreruleset-* /opt/crs && \
    # пустой rules/ означал бы, что tarball распался не туда (смена имени
    # каталога или тегов — не гипотеза, а реальный способ тихо получить
    # WAF без правил). Проверка дешёвая и ловит это на сборке, а не в бою.
    ls /opt/crs/rules/*.conf >/dev/null

# --- бинарник Caddy с модулем Coraza ---
ARG CADDY_BUILDER_IMAGE=docker.io/library/caddy:2-builder
FROM ${CADDY_BUILDER_IMAGE} AS builder
# После первой успешной сборки заменить на конкретную версию coraza-caddy.
ARG CORAZA_CADDY_VERSION=latest
RUN xcaddy build --with github.com/corazawaf/coraza-caddy/v2@${CORAZA_CADDY_VERSION}

ARG CADDY_IMAGE=docker.io/library/caddy:2
FROM ${CADDY_IMAGE}
ARG CRS_VERSION
ARG CORAZA_CADDY_VERSION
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
# а не память администратора. `make waf-versions` печатает этот файл.
RUN { echo "caddy=$(caddy version)"; \
      echo "crs=${CRS_VERSION}"; \
      echo "coraza-caddy-arg=${CORAZA_CADDY_VERSION}"; \
      echo "built=$(date -u +%Y-%m-%dT%H:%M:%SZ)"; } > /etc/coraza/BUILD.txt
