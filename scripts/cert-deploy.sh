#!/bin/sh
# deploy-hook certbot: копирует сертификат в каталог, который читает
# rootless-контейнер waf-firewall.
#
# Вызывается certbot'ом (т.е. от root) при выпуске и при каждом успешном
# продлении. Так как hook работает от root, файлы явно переназначаются
# администратору хоста: в rootless podman uid 0 контейнера = uid этого
# пользователя, поэтому 0600 хватает без chown в контейнере и без флага `U`.
#
# Использование: cert-deploy.sh <каталог-назначения> <владелец> [домен]
#
# Домен — третьим аргументом, а не только из CERTBOT_DOMAIN. Замер 2026-12-20:
# при `certonly --standalone` hook отработал с кодом 2 — CERTBOT_DOMAIN в его
# окружении не было, и сертификат оказался выпущен, но не разложен. Явный
# аргумент закрывает и выпуск, и ручной запуск; CERTBOT_DOMAIN остался запасным
# путём (`certbot renew` его экспортирует).
set -eu

dest="${1:?использование: cert-deploy.sh <каталог-назначения> <владелец> [домен]}"
owner="${2:-root}"
domain="${3:-${CERTBOT_DOMAIN:-}}"
if [ -z "$domain" ]; then
  echo "cert-deploy: домен не задан — ни третьим аргументом, ни CERTBOT_DOMAIN" >&2
  exit 2
fi
live="/etc/letsencrypt/live/${domain}"

install -d -m 700 "$dest"
install -m 600 "${live}/fullchain.pem" "${dest}/fullchain.pem"
install -m 600 "${live}/privkey.pem"   "${dest}/privkey.pem"
chown -R "${owner}" "$dest"
echo "cert-deploy: ${domain} → ${dest} (владелец ${owner})"
