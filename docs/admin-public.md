# Публичный вход WebUI (фаза 2) — руководство администратора

Канон архитектуры: `docs/architecture.md`. Здесь — только порядок действий на
сервере и разбор типичных отказов.

Путь, который мы включаем: браузер → `https://ai.dda2543.ru` → `waf-firewall`
(TLS + Coraza/CRS) → `reverse-proxy` → `web-ui`. LLM API с публичной стороны
**не** доступен: reverse-proxy отбивает `/v1/*` с публичным `Host` (403), а
LAN-путь агентов через WAF не проходит и остаётся как был.

**Публикация пока не открыта** (входящие WAN закрыты, §6.9 `CLAUDE.md`), и почти
всё из этого дока проверяется до открытия портов — пошагово это описано в
`docs/admin-waf-preflight.md` (self-signed сертификат, bind на WG-адрес). Здесь —
целостная картина и отказы; там — порядок команд.

## 1. Предпосылки

1. **DNS.** `ai.dda2543.ru` → IP сервера. Без этого certbot не выпустит
   сертификат, а проверка `curl -resolve` будет врать.
2. **certbot на хосте** (`dnf install certbot` / `apt install certbot`).
3. **Порт 80 на хосте свободен И доступен из интернета.** Certbot работает в
   режиме `--standalone` и сам занимает :80 на время выпуска/продления; waf
   слушает только 443, поэтому конфликтов на хосте нет. Но HTTP-01 требует,
   чтобы :80 был проброшен с роутера — при закрытых входящих портах WAN
   (состояние на 2026-10-28) проверка не пройдёт, и `make cert` упадёт.
   Альтернатива — DNS-01 (нужен доступ к зоне у регистратора), тогда :80 не
   нужен вовсе.
4. **rootless podman и привилегированный порт хоста.** Публикация `443:8443`
   требует, чтобы не-root мог bind-ить порт <1024:

   ```bash
   sysctl net.ipv4.ip_unprivileged_port_start   # должно быть 0
   # если 1024:
   echo 'net.ipv4.ip_unprivileged_port_start=0' | sudo tee /etc/sysctl.d/99-halogen.conf
   sudo sysctl --system
   ```
5. **`.env`**: `PUBLIC_DOMAIN`, `CERTS_DIR` (см. `.env.example`).
6. **`PUBLIC_BIND_IP`** (в `.env`) — адрес хоста, на котором публикуется 443.
   Пусто = `0.0.0.0`: публичный вход доступен и из LAN. После настройки VLAN
   (§3.1 архитектуры) сюда ставят адрес VLAN 20 — на него роутер делает dst-nat,
   и слушателя 443 на прочих адресах хоста не остаётся.
   **Доступен ли 443 из LAN — вопрос не безопасности** (решение человека
   2026-12-19): forward-фильтр роутера дропает только «сервер → LAN», поэтому
   `LAN → адрес-VLAN:443` проходит, и идёт он сквозь тот же waf; обходного пути
   мимо фильтра нет. Задропить этот маршрут нельзя: split-DNS-статика
   `ai.dda2543.ru` ведёт ровно на этот адрес, и вместе с LAN отвалился бы и WG.
   Проверить фактический bind: `ss -ltnp | grep ':443\b'`.

## 2. Сборка и выпуск

```bash
make waf-build          # Caddy + Coraza + CRS (образ halogen-waf:local)
make waf-versions       # что реально собрано: caddy, CRS, coraza-caddy, id образа
make cert CERT_EMAIL=admin@example.org   # Let's Encrypt → ./secrets/certs
make public-up          # фаза 1 + waf-firewall
```

`make public-up` не поднимет waf без читаемого сертификата — `GUARD_CERTS` в
`Makefile` падает с внятным сообщением (боевой путь — `make cert`, предполётный
без WAN — `make waf-cert-selfsigned`, см. `docs/admin-waf-preflight.md`).
Тот же `Makefile` с 2026-12-15 требует и явный `PUBLIC_BIND_IP`
(`GUARD_PUBLIC_BIND_IP`, раньше стоял только в `up`): без него 443 опубликовался
бы на `0.0.0.0` молча.

`make cert` вызывает certbot с `--deploy-hook`, который копирует
`fullchain.pem`/`privkey.pem` в `CERTS_DIR` и назначает их владельцем
администратора хоста (`scripts/cert-deploy.sh`). Это нужно из-за rootless
podman: uid 0 внутри контейнера = uid администратора снаружи, поэтому файлов
`0600` хватает — без `chown` в контейнере и без флага монтирования `U`.

Проверка после запуска (`$W` — тот адрес, на который опубликован 443: адрес из
`PUBLIC_BIND_IP`; при пустом — `127.0.0.1` работает, потому что слушатель на
`0.0.0.0`):

```bash
make waf-validate     # = podman exec halogen-waf caddy validate --config /etc/caddy/Caddyfile
W=10.80.0.1
curl -k -v --resolve ai.dda2543.ru:443:$W https://ai.dda2543.ru/healthz
curl -k -v --resolve ai.dda2543.ru:443:$W https://ai.dda2543.ru/v1/models
#   ожидаем 403 — LLM API и версия движка снаружи закрыты
```

## 3. Продление сертификата

```bash
make cert-renew     # certbot renew + podman restart halogen-waf
```

Рестарт обязателен: Caddy читает файлы сертификата при загрузке конфига.
Штатный systemd-таймер certbot контейнер не перезапустит, поэтому либо
`make cert-renew` по своему cron/таймеру, либо продление вручную раз в ~60 дней.
**Открытый вопрос:** автоматизация рестарта из deploy-hook (hook работает от root,
контейнер — rootless) — намеренно не решена в каркасе.

## 4. Coraza: от «только смотреть» к блокировке

В `config/caddy/Caddyfile.waf` стоит `SecRuleEngine DetectionOnly`: правила
срабатывают и пишутся в лог, но запрос проходит. Разбор срабатываний, слепок
лога вместо follow-пайпа и уже собранные ложные срабатывания —
`docs/admin-waf-preflight.md` §8 (одно место на факт); здесь — только то, что
отличает наружный прогон.

**IP клиента на waf недоступен — принято как третье ограничение изоляции**
(после GPU-проброса и `ipc: host`; решение человека 2026-12-10, закрывает вопрос
7.6). В логе Coraza `[client "…"]` равен адресу самого контейнера waf в сети
`public` (замер 2026-12-10: waf `10.89.3.216`, reverse-proxy `10.89.3.217`),
потому что публикация портов в rootless podman переписывает источник соединения
до того, как его увидит Caddy: `ss` на хосте честно показывает пира, контейнер
видит себя. `X-Forwarded-For` и `server_trusted_proxies` не при чём — перед waf
никого нет, кто мог бы его поставить. Сетевой драйвер и способ публикации не
меняем: разбор альтернатив (pasta, rootful, `network_mode: host`, PROXY protocol)
и цена каждого — `/notes/questions.md` §7.6.

Что из этого следует и где вместо этого работать с адресом:

- лог waf не отвечает на «кто долбит», правил по подсети/гео на waf не построить,
  и **любая директива «по IP» здесь врёт**: весь мир выглядит как один адрес
  (`SecRule REMOTE_ADDR …`, allowlist по подсети, rate-limit по клиенту);
- **фильтрация по IP — там, где адрес честный, то есть до rootlessport**: на
  роутере (`/ip firewall address-list` + `action=add address-list=… timeout=` —
  динамический бан по признаку) и в `nftables` хоста в цепочке `prerouting`.
  Оба видят настоящий адрес клиента: `dst-nat` роутера источник не меняет, а
  masquerade по умолчанию висит на `out-interface=ether1-WAN` и на forward
  WAN→vlan20 не действует (проверить при открытии WAN: `ip firewall nat print`,
  `tool torch interface=vlan20` под `curl` снаружи);
- **атрибуция — хостовым nft-логом, включается по требованию** (правило volatile,
  юнит не заводим — автоподъёма нет по решению 2026-12-02):

  ```bash
  sudo nft add table inet waflog
  sudo nft add chain inet waflog pre '{ type filter hook prerouting priority -100; policy accept; }'
  sudo nft add rule inet waflog pre iifname "wg0" ct state new tcp dport 443 limit rate 20/second log prefix "WAF443 "
  journalctl -k -g WAF443
  ```

  Проверено 2026-12-10: `IN=wg0 SRC=10.80.0.2 … SYN`. Приоритет обязан быть
  **больше `-200`**: `-200` — это хук conntrack, и раньше него пакет ещё не
  классифицирован, поэтому `ct state new` не сработает никогда (матчится только
  `ct state invalid`). Даёт «кто и когда подключался», включая брутфорс логина
  Open WebUI; связка «запрос ↔ IP» — только корреляцией `SPT`/времени с `ts`
  лога waf. Для боевого пути `iifname` — интерфейс WAN/VLAN, а не `wg0`.
- **MFA в Open WebUI не включать, пока атрибуция слепая**: `routers/mfa.py`
  берёт `RateLimiter(limit=100, window=900)` по `request.client.host`, а он у
  всех публичных пользователей один — 100 попыток на 15 минут делят все, и
  оживший пользователь или перебор блокируют вход всем. Лимитер входа по паролю
  (`routers/auths.py`) привязан к email и от слепой атрибуции не страдает;
  constant-адрес виден и в аудит-логе Open WebUI (`utils/audit.py` пишет
  `source_ip=request.client.host`).

Порог тела запроса — 20 МБ (`SecRequestBodyLimit`): больше — отклоняется. Если
в WebUI нужны загрузки крупнее, поднять и здесь, и в ограничениях web-ui.

## 5. Откат

```bash
make public-down   # снимает и фазу 2, и фазу 1
make halogen-up    # вернуться к фазе 1 (без waf)
```

Снять только waf, оставив фазу 1: `podman stop halogen-waf`.

## 6. Что в каркасе ещё не проверено

Каркас писался без доступа к podman/интернету, поэтому первый прогон на сервере
обязателен (чек-лист §E.1, порядок — `docs/admin-waf-preflight.md`). Известные
точки риска — и то, чем каждая вскрывается:

- **Сборка образа.** Проверено 2026-12-10: сборка с пинами проходит
  (`caddy=v2.11.9`, `coraza-caddy=v2.6.2`), версии печатает `make waf-versions`
  из `BUILD.txt` — он пишется из go build info самого бинарника. Стадия,
  скачивавшая tarball CRS, снята: правила вкомпилированы в модуль, и версия CRS
  (`coraza-coreruleset/v4 v4.25.0` для нашего пина) в Dockerfile не пинится.
  Ловушка `FROM ${VAR}` в силе: podman-compose ломает параметризованный `FROM`
  (preflight §3).
- **Синтаксис `coraza_waf`** в Caddyfile — по README и исходникам модуля,
  проверен `caddy validate` 2026-12-10 («Valid configuration»). Прежний каркас с
  глобальным блоком `seclang` описывал несуществующую конфигурацию; внутри
  `directives` backtick'и невозможны — lexer закрывает строку по первому
  обратному кавычки, escape для таких строк не обрабатывается.
- **Резолв `.data`-файлов CRS** закрыт тем же `validate`: он провижинит конфиг, а
  провижининг модуля и есть сборка WAF с компиляцией правил. Правки путей не
  потребовалось — `@`-пути резолвятся из embedded-FS, а не из CWD процесса.
- **Куда Coraza пишет срабатывания.** Не проверено. Модуль прогоняет matched
  rules через zap-логгер Caddy, имя логгера — id модуля
  (`http.handlers.waf`), поэтому разбор ложных срабатываний опирается на stderr
  контейнера (`make public-logs | grep -iE 'waf|coraza'` — именно по `waf`, по
  `coraza` было бы пусто и при исправном логгере). Если там пусто — включать
  `SecAuditLog` и сразу в tmpfs (строки закомментированы в `Caddyfile.waf`);
  audit Coraza пишет сама, мимо логгера Caddy, в отличие от `SecDebugLogLevel`.
  Про SELinux здесь говорить нечего: на сервере его нет (§5 `CLAUDE.md`), метки
  не играют роли.
- **HTTP→HTTPS редиректа нет**: waf слушает только 443. Если нужен редирект с
  :80, придётся переводить certbot на webroot и решать «курицу и яйцо» первого
  выпуска (сертификата ещё нет, а Caddy с TLS уже не стартует).
