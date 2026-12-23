# halogen-stack — управление со стороны сервера-хоста (podman + podman-compose).
PODMAN  ?= podman
COMPOSE ?= podman-compose
# Pod проекта: podman-compose заводит pod на имя проекта, и в него попадают
# контейнеры ВСЕХ трёх compose-файлов — фаза 1, waf и мониторинг вместе.
POD     ?= pod_halogen-stack
# Весь стек = все три файла ОДНИМ вызовом compose. Именно одним, а не цепочкой
# `halogen-up; public-up; mon-up`: смена набора `-f` пересоздаёт фазу 1 целиком
# (замер 2026-12-13, журнал s36 прогон 4 — остановлены и созданы заново все пять
# контейнеров, включая движок), поэтому цепочка поднимала бы движок вслепую
# трижды. Симметрия с `down`, который снимает весь pod.
ALL_COMPOSE := -f compose.yaml -f compose.public.yaml -f compose.monitoring.yaml
SECRETS_DIR ?= ./secrets
KEYS      := $(SECRETS_DIR)/keys.acl
WHITELIST := config/squid/whitelist.txt

# Пустой LAN_IP в интерполяции даёт ":8731:8080" — публикацию LLM-порта на
# 0.0.0.0. Проверка падает до всякой интерполяции и различает два случая:
# LAN_IP передан пустым через окружение (podman-compose берёт окружение даже
# при значении в .env — именно так в 2026-10-28 получили `invalid port number`)
# и LAN_IP пуст/отсутствует в .env.
# Шаблон поиска в .env терпим к вариантам записи (export LAN_IP=…, пробелы
# вокруг `=`) — их podman-compose понимает, а узкий `^LAN_IP=` их бы не нашёл
# и отклонил бы валидный запуск.
GUARD_LAN_IP = if [ -n "$${LAN_IP+x}" ]; then test -n "$$LAN_IP" || { echo "LAN_IP передан пустым окружением — порт 8731 опубликовался бы на 0.0.0.0"; exit 1; }; else grep -qE '^[[:space:]]*(export[[:space:]]+)?LAN_IP[[:space:]]*=[[:space:]]*[^[:space:]]' .env 2>/dev/null || { echo "LAN_IP не задан ни в окружении, ни в .env — порт 8731 опубликовался бы на 0.0.0.0"; exit 1; }; fi

# Дисковый prompt-кэш (решение 2026-11-12) обязан лежать на выделенном диске:
# в 2026-10-28 он съел 42 GiB на / и чуть не убил раздел. Проверки три, по
# образцу GUARD_LAN_IP:
#   1) HALOGEN_CACHE_DIR_HOST задан (пустое значение из окружения — отдельное
#      сообщение: оно перебивает .env так же, как у LAN_IP);
#   2) путь сам является точкой монтирования ИЛИ его родитель является — то
#      есть под ним реально примонтирован диск, а не каталог на /;
#   3) устройство этого пути ОТЛИЧАЕТСЯ от устройства /: иначе «каталог прямо в
#      /» (например /cache) проходил бы по проверке 2 — / тоже точка монтирования.
# Канон: диск смонтирован в /srv/halogen-cache, кэш в /srv/halogen-cache/
# prompt-cache. Сам prompt-cache существует только на новом диске, поэтому без
# монтирования podman не смог бы его создать (родитель принадлежит root, 0755) —
# guard лишь даёт внятное сообщение вместо этой ошибки. Разметка диска:
# docs/admin-cache-disk.md.
GUARD_CACHE_DIR = if [ -n "$${HALOGEN_CACHE_DIR_HOST+x}" ]; then test -n "$$HALOGEN_CACHE_DIR_HOST" || { echo "HALOGEN_CACHE_DIR_HOST передан пустым окружением — кэш уехал бы на корневой раздел"; exit 1; }; d="$$HALOGEN_CACHE_DIR_HOST"; else d=$$(grep -E '^[[:space:]]*(export[[:space:]]+)?HALOGEN_CACHE_DIR_HOST[[:space:]]*=' .env 2>/dev/null | tail -n 1 | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]+$$//; s/^"(.*)"$$/\1/'); if [ -z "$$d" ]; then echo "HALOGEN_CACHE_DIR_HOST не задан ни в окружении, ни в .env — кэш уехал бы на корневой раздел"; exit 1; fi; fi; p="$$d"; mountpoint -q "$$p" 2>/dev/null || p="$$(dirname "$$d")"; if ! mountpoint -q "$$p" 2>/dev/null; then echo "каталог кэша $$d не на примонтированном устройстве ($$p — не точка монтирования): поднимите диск, см. docs/admin-cache-disk.md"; exit 1; fi; r=$$(df -P / 2>/dev/null | awk 'NR==2 {print $$1}'); c=$$(df -P "$$p" 2>/dev/null | awk 'NR==2 {print $$1}'); if [ -z "$$r" ] || [ -z "$$c" ] || [ "$$r" = "$$c" ]; then echo "каталог кэша $$d лежит на том же устройстве, что и / ($${c:-неизвестно}) — нужен выделенный диск, иначе повторится сценарий 2026-10-28"; exit 1; fi

# Порт 443 у waf публикуется как `${PUBLIC_BIND_IP:-0.0.0.0}:443:8443`, то есть
# пустое значение = слушатель на ВСЕХ адресах хоста. Значение обязано быть
# явным: адрес туннеля для предполёта, адрес WAN/VLAN-интерфейса при открытом
# входе (docs/admin-waf-preflight.md, docs/admin-public.md). Тот же принцип,
# что у GUARD_LAN_IP выше: страховка не может раскрыться молча.
GUARD_PUBLIC_BIND_IP = if [ -n "$${PUBLIC_BIND_IP+x}" ]; then test -n "$$PUBLIC_BIND_IP" || { echo "PUBLIC_BIND_IP передан пустым окружением — 443 waf опубликовался бы на 0.0.0.0"; exit 1; }; else grep -qE '^[[:space:]]*(export[[:space:]]+)?PUBLIC_BIND_IP[[:space:]]*=[[:space:]]*[^[:space:]]' .env 2>/dev/null || { echo "PUBLIC_BIND_IP не задан ни в окружении, ни в .env — 443 waf опубликовался бы на 0.0.0.0; задайте аргументом (make up PUBLIC_BIND_IP=10.80.0.1) или в .env"; exit 1; }; fi

# Vision-башня (вопрос §7.1 CLAUDE.md) выключена пустым HALOGEN_VISION_TOWER;
# включается `1` (sidecar рядом с чекпойнтом) или абсолютным путём внутри
# контейнера. Guard печатает состояние ДО старта и сверяет файл на хосте: при
# включённой башне и отсутствующем sidecar'е entrypoint выходит кодом 1, и «стек
# не поднялся» выглядел бы поломкой стека, а не пропущенным файлом. Относительный
# путь не принимаем: entrypoint проверяет его от CWD контейнера, а не от /models.
# Значение читается как у прочих guard'ов: окружение перебивает .env; чтение из
# .env идёт с `tr -d '\r'`, иначе файл с CRLF дал бы «не понимаю» вместо ошибки.
# ДВЕ ЛОВУШКИ самой строки (случай 2026-12-16, «/bin/sh: Syntax error:
# Unterminated quoted string» на make up и make halogen-up):
#   1) здесь НЕЛЬЗЯ `#` — make считает его началом комментария и обрезает
#      значение посреди строки, в shell уезжает оборванный код (`${v#/models/}`
#      стоил смены: падало до всякого compose). Префикс снимаем `sed` с `|` как
#      разделителем;
#   2) рецепты идут под /bin/sh (на Ubuntu — dash), поэтому только POSIX-shell:
#      без `[[`, без `${x,,}`, без массивов.
# Обе проверяет /notes/tools/guard-vision-selftest.sh (он эмулирует обрезку по `#`
# и прогоняет guard через dash).
GUARD_VISION = if [ -n "$${HALOGEN_VISION_TOWER+x}" ]; then v="$$HALOGEN_VISION_TOWER"; else v=$$(grep -E '^[[:space:]]*(export[[:space:]]+)?HALOGEN_VISION_TOWER[[:space:]]*=' .env 2>/dev/null | tail -n 1 | tr -d '\r' | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]+$$//; s/^"(.*)"$$/\1/'); fi; case "$${v:-}" in ""|0|no|false|off) echo "vision: выключен (HALOGEN_VISION_TOWER='$${v:-}') — запрос с картинкой даст 400"; ;; 1|auto|yes|true) $(MODELS_DIR_SH); f="$$d/$(VISION_FILE)"; if [ ! -f "$$f" ]; then echo "vision включён (HALOGEN_VISION_TOWER=$$v), а файла нет: $$f — entrypoint выйдет кодом 1; положить: make model-update ONLY=$(VISION_FILE)"; exit 1; fi; echo "vision: включён, $$f ($$(du -h "$$f" | cut -f1)) — после подъёма прочесть строку 'kv pool:' в логе старта, docs/admin-vision.md"; ;; /*) $(MODELS_DIR_SH); hp=; case "$$v" in /models/*) hp="$$d/$$(printf '%s' "$$v" | sed 's|^/models/||')";; esac; if [ -n "$$hp" ] && [ ! -f "$$hp" ]; then echo "vision включён, а файла на хосте нет: HALOGEN_VISION_TOWER=$$v соответствует $$hp — положить: make model-update ONLY=$(VISION_FILE)"; exit 1; fi; if [ -n "$$hp" ]; then echo "vision: включён, $$v (на хосте $$hp, $$(du -h "$$hp" | cut -f1)) — после подъёма прочесть строку 'kv pool:' в логе старта, docs/admin-vision.md"; else echo "vision: включён, путь $$v вне /models — его существование сверяет только entrypoint"; fi ;; *) echo "HALOGEN_VISION_TOWER='$${v:-}' не понимаю: нужно пусто или 0 (выключено), 1 (файл рядом с чекпойнтом) либо абсолютный путь внутри контейнера (/models/...)"; exit 1 ;; esac

.PHONY: init up halogen-up halogen-down down build logs halogen-logs ps halogen-ps cache-info key-add key-rotate key-rm key-list whitelist-add whitelist-rm whitelist-list

init: ## создать пустой secrets/keys.acl и .env из примеров
	@test -f $(KEYS) || (install -m 600 secrets/keys.acl.example $(KEYS) && echo "создан $(KEYS) (пустой): добавьте ключи — make key-add NAME=...")
	@test -f .env || (cp .env.example .env && echo "создан .env: заполните LAN_IP, каталоги, ключи")

up: mon-render ## весь стек: фаза 1 + waf + коллектор (снимается так же целиком — `down`)
	@$(GUARD_LAN_IP)
	@$(GUARD_CACHE_DIR)
	@$(GUARD_CERTS)
	@$(GUARD_PUBLIC_BIND_IP)
	@$(GUARD_VISION)
	$(COMPOSE) $(ALL_COMPOSE) up -d --build
halogen-up: ## только фаза 1: LLM, web-ui, auth-provider, reverse-proxy, egress
	@$(GUARD_LAN_IP)
	@$(GUARD_CACHE_DIR)
	@$(GUARD_VISION)
	$(COMPOSE) -f compose.yaml up -d --build
# podman-compose стек НЕ разбирает: podman не даёт удалить контейнер, пока на
# него есть ссылка `--requires` (она же `depends_on`), а порядок снятия compose
# не соблюдает. Замер 2026-12-13: `make down` и `make public-down` обе падали с
# «has dependent containers which must be removed before it», следом шло
# «cannot remove … as it is running» и «network is being used», и разбиралось
# только цепочкой down → public-down → mon-down → `podman rm -f` остатков
# (журнал s36). Поэтому после штатного down остатки снимаются принудительно по
# pod'у проекта. Если compose отработал сам, pod уже удалён — проверка молчит.
#
# Второй замер 2026-12-13 (журнал s36, прогон 5): `podman pod rm -f` делает
# своё дело — `podman ps -a` пуст — но выходит кодом 125, потому что rootless на
# последнем контейнере сети печатает «kill network process: permission denied»,
# и пустой pod остаётся висеть. Значит код возврата `pod rm` смотреть нельзя
# (из-за конвейера с `sed` его и так задаёт `sed`), а проверять надо результат:
# pod обязан исчезнуть. Второй заход нужен именно за этим — контейнеров к нему
# уже нет, и pod снимается чисто.
CLEAN_POD = if $(PODMAN) pod exists $(POD) 2>/dev/null; then \
    echo "остатки: разбираю pod $(POD)"; \
    $(PODMAN) pod rm -f $(POD) 2>&1 | sed 's/^/  /'; \
    fi; \
    if $(PODMAN) pod exists $(POD) 2>/dev/null; then \
    echo "pod всё ещё есть — второй заход"; \
    $(PODMAN) pod rm -f $(POD) 2>&1 | sed 's/^/  /'; \
    fi; \
    if $(PODMAN) pod exists $(POD) 2>/dev/null; then \
    echo "pod $(POD) не снят: смотреть вручную (podman pod ps, podman ps -a)"; \
    exit 1; \
    fi

down: ## остановить стек (весь pod проекта: в нём и waf, и мониторинг)
	-$(COMPOSE) -f compose.yaml down
	@$(CLEAN_POD)

# Выборочно снять фазу 1 можно только когда в pod'е больше ничего нет: waf и
# контейнеры коллектора привязаны к ней через depends_on, а в podman это
# транзитивное `--requires` — удаление требуемого контейнера не проходит
# («has dependent containers», прогон 2026-12-15 на 9 контейнерах). Поэтому при
# полном стеке guard отказывает, и единственный честный путь — `make down`.
GUARD_ONLY_PHASE1 = extra=$$($(PODMAN) ps -a --format '{{.Names}}' 2>/dev/null | grep -E '^halogen-(waf|mon-)' | paste -sd' ' -); if [ -n "$$extra" ]; then echo "в pod'е есть $$extra — они привязаны к фазе 1 через depends_on, снять фазу 1 выборочно нельзя: make down"; exit 1; fi

halogen-down: ## снять только фазу 1 (парная к halogen-up); при полном стеке — make down
	@$(GUARD_ONLY_PHASE1)
	-$(COMPOSE) -f compose.yaml down
	@$(CLEAN_POD)
build: ## собрать образы
	$(COMPOSE) -f compose.yaml build
logs: ## логи всего стека (все три файла; фаза 1 — `halogen-logs`)
	$(COMPOSE) $(ALL_COMPOSE) logs -f --tail=100
ps: ## статус контейнеров всего стека (фаза 1 — `halogen-ps`)
	$(COMPOSE) $(ALL_COMPOSE) ps
halogen-logs: ## логи только фазы 1
	$(COMPOSE) -f compose.yaml logs -f --tail=100
halogen-ps: ## статус контейнеров только фазы 1
	$(COMPOSE) -f compose.yaml ps

# Переменная d остаётся заданной в этом же шелле: рецепт — одна команда.
cache-info: ## состояние дискового prompt-кэша (устройство, занято, размер каталога)
	@$(GUARD_CACHE_DIR); \
	echo "каталог кэша: $$d"; \
	mountpoint "$$d" 2>/dev/null || mountpoint "$$(dirname "$$d")"; \
	df -h "$$d" 2>/dev/null | tail -n 2; \
	printf 'размер каталога: '; du -sh "$$d" 2>/dev/null | cut -f1

# --- Служебные файлы модели -------------------------------------------------
# HALOGEN_DOWNLOAD в стеке выключен намеренно: /models смонтирован `:ro`, и у
# контейнера нет маршрута наружу (цель 6). Значит новые служебные файлы движка
# докладываются руками с хоста — от того же пользователя, которому принадлежит
# каталог моделей (на сервере это `halogen`).
#
# Draft head — файл 0.20.6 и новее: +4…6% к генерации, содержимое ответов не
# меняет (reference docs/FLAGS.md, строка HALOGEN_CK_OVERLAY). Если файла нет,
# entrypoint молча оставляет родную голову чекпойнта и печатает `draft head: the
# checkpoint's own` — то есть апгрейд без файла выглядит как потеря скорости.
# Имя файла — из образа: reference deploy/entrypoint.sh (DRAFTER_NAME). Для пина
# 0.20.6 имя другое: …-drafter-r2.hgn. Рядом с файлом движок терпит и прежнюю
# голову; своя голова чекпойнта возвращается явным HALOGEN_CK_OVERLAY=none.
#
# Про размер — на нём я обжёгся (2026-12-02, первый прогон на сервере). В образе
# DRAFTER_BYTES=1488500000 — это ОКРУГЛЁННАЯ ВВЕРХ оценка, которой entrypoint
# проверяет свободное место, а не точный размер файла. Фактический размер раздачи
# — 1 488 276 864 байта (проверено загрузкой на сервере: докачка запросила с конца
# и CDN отдал 0 байт). Сличать локальный файл с числом из образа нельзя:
# отвергается хороший файл. Поэтому цель спрашивает размер у самой раздачи (HEAD,
# последний Content-Length после редиректов), а DRAFTER_BYTES — только запасное
# значение, когда HEAD недоступен.
#
# Про sha256 — там ловушка того же рода. Репозиторий лежит на Xet, поэтому
# привычного `x-repo-lfs-oid` раздача НЕ шлёт (проверено 2026-12-02 живыми
# заголовками). Хеш файла приходит в `x-linked-etag`: он в кавычках и он же
# равен sha256 байтов файла (замер на сервере: sha256sum целого файла =
# 6feed319… = x-linked-etag). НЕ путать с `x-xet-hash` и с `etag` финального
# ответа CDN (2fc096ee…) — это хеш реконструкции Xet, к байтам файла он не
# относится, и сверка по нему отвергла бы хороший файл. Формат проверяется
# регэкспом: etag вида «abc-2» (multipart) хешем не считается.
HF_REPO       ?= peonist-ai/halogen-qwen3.8-flash-next
DRAFTER_FILE  ?= qwen38-flash-next-drafter-r2-ht4.hgn
DRAFTER_BYTES ?= 1488276864
# Имя vision sidecar'а для НАШЕЙ геометрии (flash_next): его ищет entrypoint при
# HALOGEN_VISION_TOWER=1 (reference deploy/entrypoint.sh, vision_name()). У другой
# геометрии другое имя — при смене чекпойнта менять здесь, GUARD_VISION и
# MODEL_FILES берут значение отсюда.
VISION_FILE   ?= qwen38-flash-next-vision.hgn

# Что считаем «файлами модели»: чекпойнт, n-gram-таблица, vision sidecar, draft
# head и прежняя голова (последняя — только чтобы показать её в model-info;
# model-update её не трогает, если её нет). Имена — из entrypoint образа и из
# CHANGELOG пина; источник расхождения «нет в раздаче» — тоже этот список.
MODEL_FILES    ?= qwen38-flash-next-v2.hgn qwen38-flash-next-ngram.hgn $(VISION_FILE) $(DRAFTER_FILE) qwen38-flash-next-drafter-r2.hgn

# Пороги стоимости, в GiB. Замер на сервере 2026-12-02: sha256sum таблицы 47.68
# GiB — 1m33s, то есть ≈0.52 GiB/с; чекпойнт 62.11 GiB — ещё ≈2 минуты. Полная
# хеш-сверка каталога поэтому ≈3.5 минуты чтения, и по умолчанию хеш считается
# только у маленьких служебных файлов (vision 0.84 GiB, draft head 1.39 GiB —
# оба за секунды). HASH=1 — признак устаревания именно по хешу: считать у всех,
# включая гигантов (именно он нужен, если апстрим подменил файл, не изменив
# размера). model-update молча не качает файлы больше UPDATE_MAX_GIB (на это есть
# явный ONLY=<файл>); 0 = без ограничения. NO_NET=1 — раздачу не спрашивать.
HASH_MAX_GIB   ?= 8
UPDATE_MAX_GIB ?= 8

# Один HEAD на файл: code (последный статус после редиректов), want (размер,
# 0 = раздача не ответила или отвечала не 200) и want_sha (64 hex или пусто).
# Форму заголовков см. выше: x-repo-lfs-oid → x-linked-etag, x-xet-hash не
# читается. 404 отличается от сетевого отказа: файла в раздаче просто нет.
#
# Про `sub(/\r$/, "")` в разборе хеша. Вывод живого `curl -sIL` — это сырые
# заголовки HTTP/1.1, то есть каждая строка кончается CRLF. Размер от этого не
# ломается (там gsub по «не цифры»), а хеш ломался: к etag дописывался невидимый
# CR, и проверка формы `^[0-9a-f]{64}$` отбрасывала значение как мусор. Первый
# живой прогон на сервере (2026-12-02) дал «раздача хеш не сообщила» ровно у всех
# пяти файлов — при том что размер считался. Заглушка харнесса CR не печатала,
# поэтому тесты этого не видели; теперь печатает (STUB_LF=1 — старый вид).
MODEL_HEAD_SH = hdr=$$(curl -sIL --proto '=https' --retry 3 --retry-delay 2 --connect-timeout 20 "$$url" 2>/dev/null); code=$$(printf '%s\n' "$$hdr" | awk 'toupper($$0) ~ /^HTTP\// {c=$$2} END {print c+0}'); want=$$(printf '%s\n' "$$hdr" | awk 'tolower($$0) ~ /^content-length/ {n=$$0; sub(/^[^0-9]+/,"",n); gsub(/[^0-9]/,"",n); if (n+0>0) v=n+0} END {print v+0}'); want_sha=$$(printf '%s\n' "$$hdr" | awk '{ sub(/\r$$/, "") } tolower($$0) ~ /^x-repo-lfs-oid[ \t]*:/ { s=$$0; sub(/^[^:]*:[ \t]*/,"",s); if (s ~ /^sha256:/) { sub(/^sha256:/,"",s); oid=tolower(s) } } tolower($$0) ~ /^x-linked-etag[ \t]*:/ { s=$$0; sub(/^[^:]*:[ \t]*/,"",s); gsub(/[" \t]/,"",s); et=tolower(s) } END { print (oid!="" ? oid : et) }'); printf '%s' "$$want_sha" | grep -Eq '^[0-9a-f]{64}$$' || want_sha=; if [ "$$code" != 200 ]; then want=0; want_sha=; fi

# Каталог моделей: окружение, иначе .env — по образцу GUARD_CACHE_DIR (пустое
# значение из окружения перебивает .env). Проверка на запись — только там, где
# она нужна: каталог на / здесь нормален, в контейнер он едет :ro.
MODELS_DIR_SH = if [ -n "$${HALOGEN_MODELS_DIR+x}" ]; then test -n "$$HALOGEN_MODELS_DIR" || { echo "HALOGEN_MODELS_DIR передан пустым окружением"; exit 1; }; d="$$HALOGEN_MODELS_DIR"; else d=$$(grep -E '^[[:space:]]*(export[[:space:]]+)?HALOGEN_MODELS_DIR[[:space:]]*=' .env 2>/dev/null | tail -n 1 | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]+$$//; s/^"(.*)"$$/\1/'); if [ -z "$$d" ]; then echo "HALOGEN_MODELS_DIR не задан ни в окружении, ни в .env"; exit 1; fi; fi; test -d "$$d" || { echo "каталога моделей $$d нет"; exit 1; }

.PHONY: model-drafter model-info model-update

model-drafter: ## скачать draft head в каталог моделей (FORCE=1 — перескачать)
	@$(MODELS_DIR_SH); \
	test -w "$$d" || { echo "каталог моделей $$d недоступен на запись — файлы кладёт пользователь, от которого поднят стек (на сервере halogen)"; exit 1; }; \
	command -v curl >/dev/null 2>&1 || { echo "нужен curl"; exit 1; }; \
	url="https://huggingface.co/$(HF_REPO)/resolve/main/$(DRAFTER_FILE)"; \
	t="$$d/$(DRAFTER_FILE)"; p="$$t.part"; \
	$(MODEL_HEAD_SH); \
	if [ "$$code" = 404 ]; then echo "раздача не знает файла $(DRAFTER_FILE) (HTTP 404) — имя берётся из entrypoint образа (DRAFTER_NAME), сверяйте с пином"; exit 1; fi; \
	if [ "$${want:-0}" -gt 0 ]; then \
	  echo "размер раздачи: $$want байт"; \
	  if [ "$$want" != "$(DRAFTER_BYTES)" ]; then echo "  в Makefile DRAFTER_BYTES=$(DRAFTER_BYTES) — устарел, поправьте"; fi; \
	else want=$(DRAFTER_BYTES); echo "HEAD раздачи не ответил (код $$code) — беру размер из Makefile: $$want"; fi; \
	if [ -f "$$t" ] && [ "$$(stat -c %s "$$t")" = "$$want" ] && [ -z "$(FORCE)" ]; then \
	  echo "$(DRAFTER_FILE) уже на месте: $$t ($$want байт)"; \
	  echo "перескачать: make model-drafter FORCE=1"; exit 0; \
	fi; \
	need=3145728; free=$$(df -Pk "$$d" | awk 'NR==2 {print $$4}'); \
	if [ "$$free" -lt "$$need" ]; then \
	  echo "на разделе $$d свободно $$free KiB — нужно не меньше 3 GiB (файл и докачка в .part); качать на / против правил 2026-10-28"; exit 1; \
	fi; \
	if [ -f "$$p" ]; then \
	  s=$$(stat -c %s "$$p"); \
	  if [ "$$s" -gt "$$want" ]; then echo "докачка $$p больше файла раздачи ($$s > $$want) — перескачиваю с нуля"; rm -f "$$p"; \
	  elif [ "$$s" = "$$want" ]; then echo "готовая докачка $$p ($$s байт) — проверяю и укладываю"; \
	  else echo "неполная докачка $$p ($$s байт) — продолжаю с этого места"; fi; \
	else echo "качаю $$url"; fi; \
	if [ ! -f "$$p" ] || [ "$$(stat -c %s "$$p")" != "$$want" ]; then \
	  curl -fL --proto '=https' --retry 3 --retry-delay 2 --connect-timeout 20 -C - -o "$$p" "$$url" \
	    || { echo "качалка не завершилась; $$p оставлен — перезапустите make model-drafter, докачка продолжится"; exit 1; }; \
	fi; \
	s=$$(stat -c %s "$$p"); \
	if [ "$$s" != "$$want" ]; then \
	  echo "размер $$s != $$want — файл НЕ уложен, $$p оставлен для докачки"; exit 1; \
	fi; \
	m=$$(head -c 4 "$$p"); \
	if [ "$$m" != "HGN1" ]; then \
	  echo "первые байты не HGN1 (получено '$$m') — это не файл движка, скорее всего страница ошибки; файл НЕ уложен"; \
	  rm -f "$$p"; exit 1; \
	fi; \
	if [ -n "$$want_sha" ]; then \
	  got_sha=$$(sha256sum "$$p" | cut -d' ' -f1); \
	  if [ "$$want_sha" != "$$got_sha" ]; then \
	    echo "sha256 не совпал с раздачи: $$got_sha != $$want_sha — файл НЕ уложен"; rm -f "$$p"; exit 1; \
	  fi; echo "sha256 сверен с раздачи: $$got_sha"; \
	else echo "раздача sha256 не сообщила — проверены только размер и HGN1"; fi; \
	mv "$$p" "$$t"; \
	echo "Уложен: $$t ($$s байт)"; \
	echo "Применится со следующего старта halogen. Проверка: в логе старта строка"; \
	echo "  halogen: draft head $(DRAFTER_FILE)"; \
	echo "вместо «draft head: the checkpoint's own»."

# Сверка с раздачей. Дешевле размера — только HEAD: размер и ожидаемый sha256.
# Хеш локального файла считаем, только если он не гигант (см. HASH_MAX_GIB):
# sha256 чекпойнта — это ≈2 минуты чтения на каждый вызов (замер 2026-12-02:
# таблица 47.68 GiB за 1m33s, то есть ≈0.52 GiB/с).
# HEAD_DUMP=1 — печатать сырые заголовки раздачи (cat -v, чтобы видеть CR):
# именно этого не хватило 2026-12-02, когда «раздача хеш не сообщила» у всех
# файлов выглядела как свойство раздачи, а не как наш собственный сбой на CRLF.
model-info: ## что лежит в каталоге моделей + сверка с раздачей (HASH=1 — sha256 у всех, NO_NET=1 — без сети, HEAD_DUMP=1 — сырые заголовки)
	@$(MODELS_DIR_SH); \
	echo "каталог: $$d"; df -h "$$d" | tail -n 1; \
	if [ -n "$(NO_NET)" ]; then echo "раздачу не спрашивал (NO_NET=1)"; else echo "раздача: $(HF_REPO), HEAD на каждый файл"; fi; \
	stale=0; \
	for f in $(MODEL_FILES); do \
	  p="$$d/$$f"; sz=""; code=0; want=0; want_sha=; \
	  if [ -f "$$p" ]; then sz=$$(stat -c %s "$$p"); fi; \
	  if [ -n "$$sz" ]; then hum=$$(printf '%s' "$$sz" | awk '{printf "%.2f GiB", $$1/1073741824}'); else hum="нет"; fi; \
	  if [ -z "$(NO_NET)" ]; then url="https://huggingface.co/$(HF_REPO)/resolve/main/$$f"; $(MODEL_HEAD_SH); fi; \
	  if [ -n "$(HEAD_DUMP)" ] && [ -n "$$hdr" ]; then \
	    echo "  --- сырые заголовки $$f (cat -v: CR виден как ^M) ---"; printf '%s\n' "$$hdr" | cat -v; \
	  fi; \
	  if [ -n "$(NO_NET)" ]; then \
	    if [ -n "$$sz" ]; then v="размер $$sz, раздача не спрашивалась"; else v="локально нет"; fi; \
	  elif [ "$$code" = 404 ]; then \
	    if [ -n "$$sz" ]; then v="локально есть, в раздаче такого файла нет (404)"; else v="нет ни локально, ни в раздаче (404)"; fi; \
	  elif [ "$$code" != 200 ]; then v="раздача не ответила (код $$code)"; \
	  elif [ -z "$$sz" ]; then v="в раздаче есть ($$want байт), локально нет — make model-update ONLY=$$f"; \
	  elif [ "$$sz" != "$$want" ]; then v="РАЗМЕР НЕ ТОТ: $$sz, раздача отдаёт $$want"; stale=$$((stale+1)); \
	  elif [ -n "$$want_sha" ] && { [ "$$sz" -le $$(($(HASH_MAX_GIB) * 1073741824)) ] || [ -n "$(HASH)" ]; }; then \
	    got=$$(sha256sum "$$p" | cut -d' ' -f1); \
	    if [ "$$got" = "$$want_sha" ]; then v="sha256 совпал ($$(printf '%.12s' "$$got")…)"; \
	    else v="SHA256 НЕ СОВПАЛ: $$got, раздача отдаёт $$want_sha"; stale=$$((stale+1)); fi; \
	  elif [ -n "$$want_sha" ]; then v="размер совпал, sha256 не считали (больше $(HASH_MAX_GIB) GiB — HASH=1)"; \
	  else v="размер совпал, раздача хеш не сообщила"; fi; \
	  if [ -f "$$p.part" ]; then v="$$v; есть докачка $$(stat -c %s "$$p.part") байт"; fi; \
	  printf '  %-40s %10s  %s\n' "$$f" "$$hum" "$$v"; \
	done; \
	echo; \
	if [ "$$stale" -gt 0 ]; then echo "расхождений с раздачей: $$stale — make model-update"; else echo "расхождений с раздачей нет"; fi

# Только подмена устаревшего. Отсутствующий файл НЕ качается: vision sidecar или
# прежняя голова могут отсутствовать намеренно (вопрос 7.1, пин), поэтому чужое
# молча не приносим — только явным ONLY=<файл>. Признак устаревания для гигантов
# — только размер (их sha256 не считаем, см. HASH_MAX_GIB).
model-update: ## подменить устаревшие файлы (HASH=1 — признак по sha256 у всех; ONLY=<файл> — и отсутствующий, и крупный)
	@$(MODELS_DIR_SH); \
	test -w "$$d" || { echo "каталог моделей $$d недоступен на запись — файлы кладёт пользователь, от которого поднят стек (на сервере halogen)"; exit 1; }; \
	command -v curl >/dev/null 2>&1 || { echo "нужен curl"; exit 1; }; \
	list="$(ONLY)"; if [ -z "$$list" ]; then list="$(MODEL_FILES)"; fi; \
	rc=0; did=0; skip=0; \
	for f in $$list; do \
	  url="https://huggingface.co/$(HF_REPO)/resolve/main/$$f"; p="$$d/$$f"; pp="$$p.part"; \
	  $(MODEL_HEAD_SH); \
	  if [ "$$code" = 404 ]; then echo "  $$f: в раздаче такого файла нет (404) — пропускаю"; skip=$$((skip+1)); continue; fi; \
	  if [ "$$want" = 0 ]; then echo "  $$f: раздача не ответила (код $$code) — пропускаю"; rc=1; skip=$$((skip+1)); continue; fi; \
	  sz=0; if [ -f "$$p" ]; then sz=$$(stat -c %s "$$p"); fi; \
	  hum=$$(printf '%s' "$$sz" | awk '{printf "%.1f GiB", $$1/1073741824}'); \
	  why=; how="по размеру"; \
	  if [ "$$sz" = 0 ] && [ -z "$(ONLY)" ]; then \
	    echo "  $$f: локально нет (в раздаче $$want байт) — молча не качаю, только явно: make model-update ONLY=$$f"; \
	    skip=$$((skip+1)); continue; \
	  elif [ "$$sz" = 0 ]; then why="локально нет"; \
	  elif [ "$$sz" != "$$want" ]; then why="размер $$sz != раздачи $$want"; \
	  elif [ -n "$$want_sha" ] && { [ "$$sz" -le $$(($(HASH_MAX_GIB) * 1073741824)) ] || [ -n "$(HASH)" ]; }; then \
	    how="по sha256"; \
	    if [ "$$sz" -gt $$(($(HASH_MAX_GIB) * 1073741824)) ]; then \
	      echo "  $$f: HASH=1 — считаю sha256 у $$hum, это ≈$$((sz / 536870912)) с (≈0.5 GiB/с)"; \
	    fi; \
	    got=$$(sha256sum "$$p" | cut -d' ' -f1); \
	    [ "$$got" = "$$want_sha" ] || why="sha256 не совпал: $$(printf '%.12s' "$$got")… != $$(printf '%.12s' "$$want_sha")…"; \
	  else how="по размеру, sha256 не считали (больше $(HASH_MAX_GIB) GiB — HASH=1)"; fi; \
	  if [ -n "$(FORCE)" ] && [ -z "$$why" ]; then why="FORCE=1"; fi; \
	  if [ -z "$$why" ]; then echo "  $$f: актуален ($$sz байт, $$how)"; continue; fi; \
	  cap=$$(($(UPDATE_MAX_GIB) * 1073741824)); \
	  if [ $(UPDATE_MAX_GIB) -gt 0 ] && [ "$$want" -gt $$cap ] && [ -z "$(ONLY)" ]; then \
	    echo "  $$f: устарел ($$why), но $$want байт — больше UPDATE_MAX_GIB=$(UPDATE_MAX_GIB); качать сознательно: make model-update ONLY=$$f"; \
	    skip=$$((skip+1)); continue; \
	  fi; \
	  need=$$(( (want + sz) / 1024 + 1048576 )); free=$$(df -Pk "$$d" | awk 'NR==2 {print $$4}'); \
	  if [ "$$free" -lt "$$need" ]; then \
	    echo "  $$f: нужно $$need KiB свободно (новый файл + старый + 1 GiB), на разделе $$d свободно $$free — НЕ качаю"; \
	    rc=1; continue; \
	  fi; \
	  if [ -f "$$pp" ] && [ "$$(stat -c %s "$$pp")" -gt "$$want" ]; then echo "  $$f: докачка больше файла раздачи — перескачиваю с нуля"; rm -f "$$pp"; fi; \
	  if [ -f "$$pp" ] && [ "$$(stat -c %s "$$pp")" = "$$want" ]; then \
	    echo "  $$f: укладываю готовую докачку ($$want байт) — $$why"; \
	  else \
	    echo "  $$f: качаю ($$why)"; \
	    curl -fL --proto '=https' --retry 3 --retry-delay 2 --connect-timeout 20 -C - -o "$$pp" "$$url" \
	      || { echo "  $$f: качалка не завершилась, $$pp оставлен — перезапустите make model-update"; rc=1; continue; }; \
	  fi; \
	  s=$$(stat -c %s "$$pp"); \
	  if [ "$$s" != "$$want" ]; then echo "  $$f: размер $$s != $$want — НЕ уложен, $$pp оставлен для докачки"; rc=1; continue; fi; \
	  m=$$(head -c 4 "$$pp"); \
	  if [ "$$m" != "HGN1" ]; then echo "  $$f: первые байты не HGN1 ('$$m') — НЕ уложен, докачка удалена"; rm -f "$$pp"; rc=1; continue; fi; \
	  if [ -n "$$want_sha" ]; then \
	    got=$$(sha256sum "$$pp" | cut -d' ' -f1); \
	    if [ "$$got" != "$$want_sha" ]; then echo "  $$f: sha256 скачанного не совпал ($$got) — НЕ уложен, докачка удалена"; rm -f "$$pp"; rc=1; continue; fi; \
	  fi; \
	  mv "$$pp" "$$p"; echo "  $$f: уложен ($$s байт)"; did=$$((did+1)); \
	done; \
	echo; echo "обновлено: $$did, пропущено: $$skip"; \
	if [ "$$did" -gt 0 ]; then echo "применится со следующего старта halogen: make down && make up"; fi; \
	exit $$rc

# --- Ключи пользователей (auth-provider перечитывает keys.acl по mtime) ---

key-add: ## make key-add NAME=agent1 (новая запись; для смены значения — key-rotate)
	@test -n "$(NAME)" || { echo "использование: make key-add NAME=<имя>"; exit 1; }
	@if grep -q '^$(NAME):' $(KEYS) 2>/dev/null; then \
	  echo "ключ '$(NAME)' уже есть — новое значение: make key-rotate NAME=$(NAME)"; exit 1; \
	fi
	@KEY=$$(openssl rand -hex 32); \
	printf '%s:%s\n' "$(NAME)" "$$KEY" >> $(KEYS); chmod 600 $(KEYS); \
	echo "Добавлен ключ '$(NAME)' (показывается один раз): $$KEY"

key-rotate: ## make key-rotate NAME=agent1 (перевыпустить значение существующего ключа)
	@test -n "$(NAME)" || { echo "использование: make key-rotate NAME=<имя>"; exit 1; }
	@grep -q '^$(NAME):' $(KEYS) 2>/dev/null || { echo "ключа '$(NAME)' нет — добавьте: make key-add NAME=$(NAME)"; exit 1; }
	@KEY=$$(openssl rand -hex 32); \
	grep -v '^$(NAME):' $(KEYS) > $(KEYS).tmp && \
	printf '%s:%s\n' "$(NAME)" "$$KEY" >> $(KEYS).tmp && \
	mv $(KEYS).tmp $(KEYS) && chmod 600 $(KEYS); \
	echo "Ключ '$(NAME)' перевыпущен (показывается один раз): $$KEY"

# `key-rm` сверяет имя до удаления (добавлено 2026-12-20). `grep -v` не находит
# совпадений и для несуществующего имени, поэтому прежний рецепт печатал «удалён»
# в любом случае: опечатка в NAME оставляла ключ живым и отзыв не наступал.
# Та же грабля, что была у whitelist-add (комментарий у guard'ов whitelist).
key-rm: ## make key-rm NAME=agent1
	@test -n "$(NAME)" || { echo "использование: make key-rm NAME=<имя>"; exit 1; }
	@grep -q '^$(NAME):' $(KEYS) 2>/dev/null || { echo "ключа '$(NAME)' нет в $(KEYS) — удалять нечего; сейчас: $$(grep -v '^#' $(KEYS) 2>/dev/null | cut -d: -f1 | tr '\n' ' ')"; exit 1; }
	@grep -v '^$(NAME):' $(KEYS) > $(KEYS).tmp && mv $(KEYS).tmp $(KEYS)
	@echo "Ключ '$(NAME)' удалён (отзыв действует после перечитывания auth-provider)"

key-list: ## имена ключей (без значений)
	@grep -v '^#' $(KEYS) 2>/dev/null | cut -d: -f1 | grep . || echo "(пусто)"

# --- Whitelist сайтов для web-ui (make редактирует файл + squid reconfigure) ---
# Guard'ы сравнивают ТОЛЬКО незакомментированные строки: в config/squid/whitelist.txt
# есть пример «# .php.net», и прежний `grep -qF` находил `.php.net` внутри него —
# add молча ничего не добавлял, но печатал «Разрешён домен» (случай 2026-12-10).
# whitelist-rm пишет в ту же ноду (`cat > file`, а не `mv`): whitelist.txt
# примонтирован в контейнер как отдельный файл, и замена ноды оставила бы
# squid работать со старым списком — отозванный домен остался бы разрешённым.
# Последний шаг каждого target'а читает файл ВНУТРИ контейнера: bind-mount одного
# файла привязан к ноде, а не к пути, и после замены файла на хосте (git checkout,
# mv, редактор) squid продолжает видеть старый список. На сервере это подтверждено
# 2026-12-10: на хосте домен есть, в контейнере его нет. Лечится
# `podman restart halogen-egress-proxy` (squid stateless).

whitelist-add: ## make whitelist-add DOMAIN=php.net
	@test -n "$(DOMAIN)" || { echo "использование: make whitelist-add DOMAIN=php.net"; exit 1; }
	@grep -v '^[[:space:]]*#' $(WHITELIST) 2>/dev/null | grep -qxF '.$(DOMAIN)' || echo '.$(DOMAIN)' >> $(WHITELIST)
	@if ! grep -v '^[[:space:]]*#' $(WHITELIST) | grep -qxF '.$(DOMAIN)'; then echo "не записано: .$(DOMAIN)"; exit 1; fi
	@$(PODMAN) exec halogen-egress-proxy squid -k reconfigure
	@if ! $(PODMAN) exec halogen-egress-proxy grep -qxF '.$(DOMAIN)' /etc/squid/whitelist.txt; then echo "squid не видит .$(DOMAIN): файл в контейнере отличается от хостового — podman restart halogen-egress-proxy"; exit 1; fi
	@echo "Разрешён домен '.$(DOMAIN)' (и поддомены)"

whitelist-rm: ## make whitelist-rm DOMAIN=php.net
	@test -n "$(DOMAIN)" || { echo "использование: make whitelist-rm DOMAIN=php.net"; exit 1; }
	@grep -v '^\.$(DOMAIN)$$' $(WHITELIST) > $(WHITELIST).tmp && cat $(WHITELIST).tmp > $(WHITELIST) && rm -f $(WHITELIST).tmp
	@if grep -v '^[[:space:]]*#' $(WHITELIST) | grep -qxF '.$(DOMAIN)'; then echo "не убрано: .$(DOMAIN)"; exit 1; fi
	@$(PODMAN) exec halogen-egress-proxy squid -k reconfigure
	@if $(PODMAN) exec halogen-egress-proxy grep -qxF '.$(DOMAIN)' /etc/squid/whitelist.txt; then echo "squid по-прежнему видит .$(DOMAIN): файл в контейнере отличается от хостового — podman restart halogen-egress-proxy"; exit 1; fi
	@echo "Домен '.$(DOMAIN)' убран из whitelist"

whitelist-list: ## активные записи whitelist
	@grep -v '^#' $(WHITELIST) | grep . || echo "(пусто — наружу нельзя никуда)"

# --- Фаза 2: публичный вход WebUI (waf-firewall, TLS) ---
# Подробности: docs/admin-public.md; предполётная проверка при закрытых WAN —
# docs/admin-waf-preflight.md (self-signed сертификат, bind на WG-адрес).

PUBLIC_COMPOSE := -f compose.yaml -f compose.public.yaml
PUBLIC_DOMAIN  ?= ai.dda2543.ru
CERTS_DIR      ?= ./secrets/certs
# Владелец раскладки сертификата — пользователь стека (rootless podman), а НЕ тот,
# кто вводит sudo: выпуск обязан делать администратор хоста, а deploy-hook
# исполняется от root и chown'ит каталог 0700. Прежний `$(shell id -un)` подставлял
# запускающего — из сессии администратора сертификаты доставались ему, и rootless
# waf их не прочитал бы (замер 2026-12-20, docs/admin-waf-preflight.md §10.2).
CERT_OWNER     ?= halogen
# Имя образа — то же, что `image:` у waf-firewall в compose.public.yaml.
# Переменная, а не литерал в рецептах: харнесс make-dash-check.sh ищет
# bashism по слову `local`, и тег `halogen-waf:local` попадался ему как builtin.
WAF_IMAGE      := halogen-waf:local

# Root-owned обёртка продления (scripts/cert-renew-root.sh.in -> этот путь).
# Причина появления — замер 2026-12-20: правило sudoers обязано покрыть ВСЮ строку
# аргументов, поэтому под `NOPASSWD: /usr/bin/certbot renew` вызов
# `certbot renew --deploy-hook …` уже запрещён (exit 1), а без hook сертификат не
# разложить. Широкое правило (`/usr/bin/certbot` с любыми аргументами) — это root,
# поскольку hook исполняется от root; узкое и рабочее одновременно — только
# фиксированный root-owned файл. Отсюда и требование к содержимому обёртки: она не
# имеет права вызывать scripts/cert-deploy.sh, который пишет halogen.
CERT_RENEW_ROOT      ?= /usr/local/sbin/halogen-cert-renew
CERT_RENEW_TEMPLATE  := scripts/cert-renew-root.sh.in
CERT_RENEW_RENDERED  := scripts/cert-renew-root.rendered.sh

# Caddy не поднимается без сертификата, а ошибка невнятная (контейнер в restart,
# причина — в логе). Guard проверяет читаемость обоих файлов до интерполяции —
# по образцу GUARD_LAN_IP.
#
# Про значение: make НЕ читает .env, поэтому $(CERTS_DIR) здесь = значение из
# командной строки либо дефолт выше, а podman-compose для интерполяции compose-
# файлов читает .env и окружение (окружение сильнее). Отсюда ловушка: правка
# CERTS_DIR в .env меняет откуда сертификат берёт контейнер, но НЕ меняет куда
# его кладёт `make cert`. Расхождение лечится передачей в командной строке
# (`make public-up CERTS_DIR=...`), а не правкой .env — так работает и предполётный
# прогон без WAN: docs/admin-waf-preflight.md.
# Проверка срока добавлена 2026-12-19 после замера: в боевом CERTS_DIR лежала
# самоподпись, просроченная двумя днями ранее, а читаемость её не выдавала
# (журнал s45). Издателя guard НЕ сверяет намеренно: предполётный прогон без WAN
# работает на self-signed, происхождение боевого сертификата проверяет человек
# после `make cert` (docs/admin-waf-preflight.md §10 п. 1).
GUARD_CERTS = d="$(CERTS_DIR)"; for f in fullchain.pem privkey.pem; do if [ ! -r "$$d/$$f" ]; then echo "нет $$d/$$f — Caddy не стартует (боевой: make cert; предполётная проверка без WAN: make waf-cert-selfsigned)"; exit 1; fi; done; if ! openssl x509 -in "$$d/fullchain.pem" -checkend 0 -noout >/dev/null 2>&1; then echo "срок $$d/fullchain.pem истёк — waf крутил бы просрочку молча, а браузеры отказывали бы. Сверить: openssl x509 -in $$d/fullchain.pem -noout -enddate -issuer; боевой: make cert; предполёт: make waf-cert-selfsigned DAYS=14 FORCE=1"; exit 1; fi

# Обёртка продления: единственный путь, которым halogen получает root (sudoers
# покрывает ровно этот путь и нуль аргументов). Зачем она, а не `sudo certbot
# renew` в рецепте — комментарий у CERT_RENEW_ROOT ниже и docs/admin-public.md §3.2.
# Guard обязателен: продление стоит на кроне 1-го и 15-го, а живой прогон крона
# отложен до 2027-01-01 (решение человека 2026-12-20), значит падение должно быть
# громким здесь, а не строкой в $HOME/cert-renew.log через пять дней.
# Проверки: файл есть и root-owned (иначе «узкий» sudoers = root для владельца
# файла), ни файл, ни его каталог не доступны на запись кому-либо кроме root, и
# sudoers действительно разрешает команду без пароля. Последняя пропускается,
# если `sudo -n -l` сам требует пароль — так выглядит интерактивный запуск от
# администратора хоста, где NOPASSWD-строки halogen не касается.
GUARD_CERT_RENEW_ROOT = f="$(CERT_RENEW_ROOT)"; if [ ! -x "$$f" ]; then echo "нет $$f — продлению нечем исполняться: make cert-renew-render, затем sudo install от администратора хоста (docs/admin-public.md §3.2)"; exit 1; fi; o=$$(stat -c %U "$$f" 2>/dev/null); if [ "$$o" != root ]; then echo "$$f принадлежит не root ($${o:-неизвестно}) — sudoers-правило эквивалентно root для того, кто правит файл"; exit 1; fi; for p in "$$f" "$$(dirname "$$f")"; do m=$$(stat -c %a "$$p" 2>/dev/null); case "$$m" in *[2367]) echo "$$p доступен на запись не только root (mode $$m) — а по sudoers владелец записи и есть root"; exit 1;; esac; done; if sudo -n -l >/dev/null 2>&1; then sudo -n -l 2>/dev/null | grep -qF "$$f" || { echo "в sudoers нет NOPASSWD-строки для $$f — cron упадёт в лог, а сертификат умрёт молча (срок 2027-03-20)"; exit 1; }; else echo "замок: sudo -n -l требует пароль, проверку sudoers пропускаю (из крона от halogen она обязательна)"; fi

.PHONY: waf-build waf-versions waf-validate waf-cert-selfsigned public-up public-down public-ps public-logs cert cert-renew cert-renew-render

waf-build: ## собрать образ waf-firewall (Caddy + Coraza + CRS; нужен интернет)
	$(COMPOSE) $(PUBLIC_COMPOSE) build waf-firewall

waf-versions: ## что реально собрано в образе waf (caddy, CRS, coraza-caddy, id образа)
	@$(PODMAN) run --rm --entrypoint sh $(WAF_IMAGE) -c 'cat /etc/coraza/BUILD.txt'
	@$(PODMAN) images --format 'image={{.Repository}}:{{.Tag}} id={{.ID}} created={{.Created}}' $(WAF_IMAGE)

waf-validate: ## caddy validate внутри waf: синтаксис + seclang + CRS + читаемость сертификата
	$(PODMAN) exec halogen-waf caddy validate --config /etc/caddy/Caddyfile

# Только для предполётной проверки при закрытых WAN-портах (§6.9 CLAUDE.md):
# HTTP-01 недоступен, а TLS-путь проверить надо. Боевой сертификат — make cert.
waf-cert-selfsigned: ## make waf-cert-selfsigned [DAYS=7] [FORCE=1] — self-signed cert, НЕ для боя
	@test -n "$(FORCE)" || { [ -e $(CERTS_DIR)/privkey.pem ] && { echo "уже есть $(CERTS_DIR)/privkey.pem — не перезаписываю (FORCE=1 если это ваш файл)"; exit 1; } || true; }
	@mkdir -p $(CERTS_DIR) && chmod 700 $(CERTS_DIR)
	@openssl req -x509 -newkey rsa:2048 -nodes -days $(or $(DAYS),7) \
	  -keyout $(CERTS_DIR)/privkey.pem -out $(CERTS_DIR)/fullchain.pem \
	  -subj "/CN=$(PUBLIC_DOMAIN)" -addext "subjectAltName=DNS:$(PUBLIC_DOMAIN)" 2>/dev/null
	@chmod 600 $(CERTS_DIR)/privkey.pem $(CERTS_DIR)/fullchain.pem
	@echo "self-signed для $(PUBLIC_DOMAIN) в $(CERTS_DIR) — только проверка без WAN, см. docs/admin-waf-preflight.md"

public-up: ## фаза 1 + waf-firewall (публичный вход)
	@$(GUARD_LAN_IP)
	@$(GUARD_CACHE_DIR)
	@$(GUARD_CERTS)
	@$(GUARD_PUBLIC_BIND_IP)
	$(COMPOSE) $(PUBLIC_COMPOSE) up -d --build

public-down: ## снять всё вместе с фазой 2 (остатки — принудительно по pod'у, см. `down`)
	-$(COMPOSE) $(PUBLIC_COMPOSE) down
	@$(CLEAN_POD)

public-ps: ## статус фазы 1 + waf без контейнеров мониторинга (`ps` показывает весь стек)
	$(COMPOSE) $(PUBLIC_COMPOSE) ps

public-logs: ## логи waf-firewall
	$(PODMAN) logs --tail=100 -f halogen-waf

cert: ## make cert CERT_EMAIL=admin@... — выпуск сертификата (нужен DNS и свободный :80)
	@test -n "$(CERT_EMAIL)" || { echo "использование: make cert CERT_EMAIL=admin@$(PUBLIC_DOMAIN)"; exit 1; }
	# Владелец раскладки проверяется до обращения к LE: несуществующий пользователь
	# дал бы chown -R с кодом 1 уже внутри hook'а, а сертификат к тому моменту
	# выпущен (тот же класс отказа, что с пропавшим CERTBOT_DOMAIN).
	@id -u $(CERT_OWNER) >/dev/null 2>&1 || { echo "пользователя $(CERT_OWNER) на хосте нет — раскладка досталась бы никому: CERT_OWNER=<пользователь стека>"; exit 1; }
	@echo "Требования: DNS $(PUBLIC_DOMAIN) → IP сервера; порт 80 на хосте свободен (waf слушает 443)."
	@echo "Сертификат поедет в $(abspath $(CERTS_DIR)); контейнер читает CERTS_DIR из .env/окружения — сверьте (см. комментарий у GUARD_CERTS)."
	@echo "Владелец раскладки — $(CERT_OWNER) (переопределяется: make cert CERT_OWNER=...)."
	sudo certbot certonly --standalone --agree-tos -m $(CERT_EMAIL) -d $(PUBLIC_DOMAIN) \
	  --deploy-hook 'sh $(CURDIR)/scripts/cert-deploy.sh $(abspath $(CERTS_DIR)) $(CERT_OWNER) $(PUBLIC_DOMAIN)'

cert-renew: ## продлить сертификат (root-owned обёртка) и перезапустить waf
	@$(GUARD_CERT_RENEW_ROOT)
	# Обёртка вызывает `certbot renew` с явным hook'ом — как и прежняя строка здесь,
	# и по той же причине: hook не должен зависеть от того, что certbot записал в
	# /etc/letsencrypt/renewal/*.conf. Но сама обёртка обязана быть root-owned и не
	# звать ничего из репозитория, иначе «узкий» sudoers снова даёт root (комментарий
	# у CERT_RENEW_ROOT). Рестарт waf остаётся здесь: podman rootless, и из-под root
	# он увидел бы другой pod.
	sudo $(CERT_RENEW_ROOT)
	-$(PODMAN) restart halogen-waf

cert-renew-render: ## собрать root-owned обёртку продления (значения пекутся здесь)
	# Значения берёт make, а не рантайм: `.env` пишет halogen, и читать из него
	# каталог назначения означало бы отдать halogen выбор, куда root положит
	# приватный ключ. Приоритет окружения над .env сохранён так же, как в mon-render.
	@esc() { printf '%s' "$$1" | sed -e 's/[\\&|]/\\&/g'; }; \
	dest=$$(esc "$(abspath $(CERTS_DIR))"); \
	dom=$$(esc "$(PUBLIC_DOMAIN)"); \
	tmp=$(CERT_RENEW_RENDERED).tmp; \
	sed -e "s|[$$]HALOGEN_CERT_DEST|$$dest|g" -e "s|[$$]HALOGEN_CERT_DOMAIN|$$dom|g" \
	    $(CERT_RENEW_TEMPLATE) > $$tmp || { rm -f $$tmp; exit 1; }; \
	left=$$(grep -c '[$$]HALOGEN_CERT_' $$tmp || true); \
	if [ "$$left" != 0 ]; then echo "в шаблоне остались нераскрытые плейсхолдеры ($$left строк) — make cert-renew-render их не знает, обёртка была бы битой"; rm -f $$tmp; exit 1; fi; \
	mv $$tmp $(CERT_RENEW_RENDERED); \
	echo "готово: $(CERT_RENEW_RENDERED) — назначения $$dest, домен $$dom (в git не ездит)"; \
	echo "установить от администратора хоста: sudo install -m 755 -o root -g root $(abspath $(CERT_RENEW_RENDERED)) $(CERT_RENEW_ROOT)"

# --- Фаза 3: мониторинг ------------------------------------------------------
# Коллектор живёт на ЭТОМ хосте и поднимается тем же проектом, что и стек
# (compose.monitoring.yaml объявляет `name: halogen-stack`, как compose.public.yaml).
# Значит `mon-up` поднимает и фазу 1: podman-compose пересоздаёт только то, у чего
# изменилась конфигурация. Разбор «почему push, а не pull» и цена решения —
# docs/admin-monitoring.md.
#
# Приёмника в этом Makefile нет, и это решение человека от 2026-12-13 (вопрос 7.10):
# метрики принимает существующая VictoriaMetrics на monitoring.dda.srv (порт 8428,
# репозиторий `dda2543/monitoring`, Quadlet — не наш compose). Отсюда `make mon-host-*`
# и GUARD_MON_BIND из файла убраны: на Pi мы не разворачиваем ничего, только шлём.
MON_COMPOSE      := -f compose.yaml -f compose.monitoring.yaml

# Ответ /api/v1/query — один JSON в строку, и `head -c` по нему значения не
# показывает: длинные лейблы съедают лимит (проверено 2026-12-13 на
# prometheus_remote_storage_* — значение отрезалось на 220-м байте). Поэтому
# сначала режем JSON на серии, потом печатаем «instance = значение».
# `; echo` в конце обязательно: busybox wget (образ prom/*) отдаёт JSON без
# завершающего \n, а GNU sed на последней строке его не добавляет — без эха
# вывод склеивается со следующим блоком (прогон 2026-12-13: `…= 1# up у
# blackbox-джобов…`). Все три обращения к MON_PRETTY — в конце строки рецепта.
MON_PRETTY = sed 's/},{/}\n{/g' | sed -n 's/.*"instance":"\([^"]*\)".*"value":\[[^,]*,"\([0-9.e+]*\)".*/  \1 = \2/p'; echo
# То же для запросов без лейблов (sum(...)) — только значение.
MON_VALUE  = sed -n 's/.*"value":\[[^,]*,"\([0-9.e+]*\)".*/\1/p'

# Пустой MON_PUSH_URL — это Prometheus, который либо не стартует с невнятной
# ошибкой remote_write, либо молча копит метрики локально. Проверка — по образцу
# GUARD_LAN_IP: различает «передан пустым из окружения» и «нет в .env».
GUARD_MON_PUSH = if [ -n "$${MON_PUSH_URL+x}" ]; then test -n "$$MON_PUSH_URL" || { echo "MON_PUSH_URL передан пустым окружением — метрики некуда слать"; exit 1; }; else grep -qE '^[[:space:]]*(export[[:space:]]+)?MON_PUSH_URL[[:space:]]*=[[:space:]]*[^[:space:]]' .env 2>/dev/null || { echo "MON_PUSH_URL не задан ни в окружении, ни в .env — метрики некуда слать"; exit 1; }; fi

MON_TEMPLATE := monitoring/prometheus.yml.in
MON_RENDERED := monitoring/prometheus.rendered.yml

.PHONY: mon-up mon-down mon-ps mon-logs mon-check mon-versions mon-receiver-check mon-render

# Рендер конфига обязателен: prom/* НЕ раскрывает `$VAR` в своём конфиге (замер
# 2026-12-13 — remote_write уходил строкой `$MON_PUSH_URL`), а podman на
# несуществующем источнике bind-монтирования создаёт каталог, и prometheus падал
# бы с «config file is a directory». Поэтому mon-up зависит от mon-render, а не
# надеется на порядок действий человека.
#
# Два камня, оба наступили 2026-12-13 на первом же прогоне цели:
#
#  1. В рецепте `$` удваивают и перед знаковой пунктуацией: GNU make читает
#     `$` + любой одиночный символ как ссылку на переменную. Прежняя sed-программа
#     `s|[$]LAN_IP|…` теряла `$]` ещё до оболочки: sed получал `s|[LAN_IP|…`,
#     незакрытый `[` съедал разделители, и ответ был «-e expression #1, char 21:
#     unterminated `s' command» при полностью исправном шаблоне. Канон — `[$$]`.
#  2. Значения из .env читает shell-функция ВНУТРИ рецепта, а не make: подставленное
#     в командную строку значение — это код оболочки. Замер на подставных значениях:
#     `"` → «Unterminated quoted string», обратный апостроф → исполнение
#     произвольного кода, `$` в пароле → PID вместо символа. Внутри `${VAR:-…}`
#     значение остаётся данными; приоритет окружения над .env сохранён.
#
# PUBLIC_DOMAIN (добавлено 2026-12-23) — цель публичной blackbox-пробы: проба
# обязана идти по имени, потому что Caddy подбирает сертификат по SNI, а SNI
# берётся из имени цели (разбор — monitoring/prometheus.yml.in, job
# blackbox-public). Фолбэк — дефолт PUBLIC_DOMAIN выше по файлу: приоритет
# «окружение → .env → дефолт make», тот же, что у LAN_IP.
#
# PUBLIC_BIND_IP из рендера УБРАН 2026-12-23: адрес публичной пробы больше не
# входит в конфиг коллектора, он закрепляет имя в `extra_hosts` у mon-blackbox
# (compose.monitoring.yaml, берёт значение из .env напрямую). Пустое значение там
# не проходит через ${PUBLIC_BIND_IP:?…} — молча «имя:» в /etc/hosts не бывает.
mon-render: ## собрать monitoring/prometheus.rendered.yml из шаблона и .env
	@$(GUARD_LAN_IP)
	@$(GUARD_MON_PUSH)
	@envval() { grep -E "^[[:space:]]*(export[[:space:]]+)?$$1[[:space:]]*=" .env 2>/dev/null | tail -n 1 | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]+$$//; s/^"(.*)"$$/\1/'; }; \
	esc() { printf '%s' "$$1" | sed -e 's/[\\&|]/\\&/g'; }; \
	lan=$${LAN_IP:-$$(envval LAN_IP)}; \
	dom=$${PUBLIC_DOMAIN:-$$(envval PUBLIC_DOMAIN)}; \
	[ -n "$$dom" ] || dom="$(PUBLIC_DOMAIN)"; \
	push=$${MON_PUSH_URL:-$$(envval MON_PUSH_URL)}; \
	user=$${MON_PUSH_USER:-$$(envval MON_PUSH_USER)}; \
	pass=$${MON_PUSH_PASS:-$$(envval MON_PUSH_PASS)}; \
	tmp=$(MON_RENDERED).tmp; \
	sed -e "s|[$$]LAN_IP|$$(esc "$$lan")|g" \
	    -e "s|[$$]PUBLIC_DOMAIN|$$(esc "$$dom")|g" \
	    -e "s|[$$]MON_PUSH_URL|$$(esc "$$push")|g" \
	    -e "s|[$$]MON_PUSH_USER|$$(esc "$$user")|g" \
	    -e "s|[$$]MON_PUSH_PASS|$$(esc "$$pass")|g" \
	    $(MON_TEMPLATE) > $$tmp || { rm -f $$tmp; exit 1; }; \
	left=$$(grep -v '^[[:space:]]*#' $$tmp | grep -c '[$$][A-Z_]' || true); \
	if [ "$$left" != 0 ]; then echo "в шаблоне остались нераскрытые плейсхолдеры ($$left строк) — mon-render их не знает, конфиг был бы битым"; rm -f $$tmp; exit 1; fi; \
	mv $$tmp $(MON_RENDERED); \
	echo "готово: $(MON_RENDERED) — значения из .env, в git не ездит (публичная проба на https://$$dom/, адрес цели задаёт extra_hosts у mon-blackbox)"

# Имена сервисов в `up` обязательны. Без них podman-compose прогоняет up по всему
# проекту (у MON_COMPOSE два файла, то есть вся фаза 1): проверено 2026-12-13 на
# первом подъёме — halogen-flash-server, auth-provider, reverse-proxy, web-ui и
# squid были остановлены и подняты заново, причём остановка squid и
# auth-provider дошла до SIGKILL по таймауту stop_signal. `halogen-waf` не тронут
# только потому, что его в этих двух файлах нет. mon-down уже работает по именам.
mon-up: mon-render ## фаза 3: коллектор метрик на этом хосте (node + blackbox + prometheus → monitoring.dda.srv)
	@$(GUARD_LAN_IP)
	@$(GUARD_MON_PUSH)
	$(COMPOSE) $(MON_COMPOSE) up -d mon-node-exporter mon-blackbox mon-collector

mon-down: ## остановить только коллектор (стек и waf остаются; `down` без имён снял бы весь проект)
	$(COMPOSE) $(MON_COMPOSE) stop mon-node-exporter mon-blackbox mon-collector

mon-ps: ## состояние контейнеров коллектора
	$(COMPOSE) $(MON_COMPOSE) ps

mon-logs: ## логи коллектора (follow)
	$(COMPOSE) $(MON_COMPOSE) logs -f --tail=100

# wget в рецептах — busybox'овский, он есть в образах prom/*; если его когда-нибудь
# уберут, замена — `podman run --rm --network halogen-stack_monitoring ...`.
mon-check: ## готов ли коллектор, что видят скрейки и доходит ли remote_write
	@$(PODMAN) exec halogen-mon-collector wget -qO- http://localhost:9090/-/ready || echo "коллектор не отвечает на /-/ready"
	# Сколько коллектор жив. Без этой строки «проверка через секунды после `up`»
	# неотличима от «метрики не едут»: instant-запрос `up` отдаёт последнюю точку в
	# 5-минутном lookback, а свежая цель ещё не скрейпнута. Ловушка подтверждена
	# дважды 2026-12-13: на старом томе lookback показывал мёртвые серии прошлого
	# процесса (инстанс — нераскрытый плейсхолдер, `up = 1` при `probe_success = 0`),
	# на чистом томе молчало blackbox-public, которого ещё не случилось. `systime()`
	# не используем: на хосте mawk, а он её не знает, время приходит от `date`.
	# Селектор `job="collector"` обязателен: без него sum() складывает старты ВСЕХ
	# скрейкаемых процессов, а `process_start_time_seconds` есть и у node-exporter.
	# Замер 2026-12-13: две серии → s = 2n → ответ ровно `−n`, то есть
	# `−1797187732 с` (минус текущий epoch), и «рано» печаталось поверх
	# проработавшего сутках коллектора. Скобки и кавычки в URL — percent-encoded,
	# как в mon-receiver-check.
	@v=$$($(PODMAN) exec halogen-mon-collector wget -qO- 'http://localhost:9090/api/v1/query?query=sum(process_start_time_seconds%7Bjob%3D%22collector%22%7D)' | $(MON_VALUE) | head -1); \
	if [ -z "$$v" ]; then echo "аптайм не прочитать: коллектор не отвечает на запрос ИЛИ job=collector ещё не скрейпнут (первый скрейк — до 30 с)"; else \
	  up=$$(awk -v n="$$(date +%s)" -v s="$$v" 'BEGIN { printf "%d", n - s }'); \
	  printf 'коллектор жив: %s с\n' "$$up"; \
	  if [ "$$up" -lt 60 ]; then echo "рано: меньше минуты — lookback может показывать серии прошлого процесса, а не все скрейки успели; probe_* и очереди не верить"; fi; \
	fi
	# Что процесс реально читает как конфиг, а не что лежит на диске: mount указывает
	# на конкретный файл, и «я отрендерил» — не то же самое, что «я это загружаю».
	# Рядом цели: они отвечают на «а адрес подставился?» без чтения TSDB.
	@$(PODMAN) exec halogen-mon-collector wget -qO- http://localhost:9090/api/v1/status/config | grep -o 'url: [^\\]*' || echo "remote_write.url из эффективного конфига не прочитать"
	@printf 'цели (что видит процесс):\n'; $(PODMAN) exec halogen-mon-collector wget -qO- 'http://localhost:9090/api/v1/targets' | grep -o '"instance":"[^"]*"' | sed 's/^"instance":"//; s/"$$//' | sort -u
	# Куда цель публичной пробы резолвится на самом деле. С 2026-12-23 цель — имя,
	# а адрес закреплён в extra_hosts контейнера, поэтому залипший прежний адрес
	# выглядит как «проба красная при исправном waf» и лечится пересозданием
	# mon-blackbox, а не правкой рендера.
	@printf 'extra_hosts mon-blackbox: '; $(PODMAN) inspect --format '{{.HostConfig.ExtraHosts}}' halogen-mon-blackbox 2>/dev/null || echo "не прочитать"
	# Причина отказа пробы печатается в логе пробера, в метрике её нет. Строка
	# `x509: certificate signed by unknown authority` означает «в образе нет
	# CA-корней» (тогда insecure_skip_verify из blackbox.yml убирать нельзя), а не
	# «сертификат плохой»; `no such host` — extra_hosts не применился.
	@log=$$($(PODMAN) logs --since 15m halogen-mon-blackbox 2>&1 | grep -iE 'x509|handshake|no such host|refused|timeout|context deadline' | tail -n 10 || true); \
	if [ -n "$$log" ]; then printf 'отказы проб за 15 минут:\n%s\n' "$$log"; else echo "за 15 минут отказов проб в логе mon-blackbox нет"; fi
	@printf 'up:\n'; $(PODMAN) exec halogen-mon-collector wget -qO- 'http://localhost:9090/api/v1/query?query=up' | $(MON_PRETTY)
	# up у blackbox-джобов означает «blackbox ответил», а НЕ «проба успешна»:
	# провалившаяся проба — это HTTP 200 с probe_success=0. Без этой строки
	# мёртвая цель выглядит зелёной (ловушка подтверждена 2026-12-13).
	@printf 'probe_success:\n'; $(PODMAN) exec halogen-mon-collector wget -qO- 'http://localhost:9090/api/v1/query?query=probe_success' | $(MON_PRETTY)
	# Очередь remote_write числами, а не только грепом по логу. Ловушка 2026-12-13:
	# failed_total = 0 НЕ означает «всё доставляется» — ретраи его не двигают, он
	# растёт только на безвозвратно отброшенном. Ранний признак беды — растущий
	# pending и WARN «Failed to send batch, retrying» в логе (последняя строка).
	# sum(...) — чтобы серия пришла без лейблов: url=... длиннее любого разумного
	# лимита вывода, и значение в сыром JSON до него не доезжает.
	# Пять имён — не догадка, перечисление живого 3.17.0 (запрос
	# `{__name__=~"prometheus_remote_storage_samples_.+"}`, 2026-12-13), и `…_sent_total`
	# в нём НЕТ: отправленное считается в `samples_total`. Отсюда тождество замера —
	# `in_total − samples_total = pending` ровно (192530 − 190971 = 1559 при
	# `retried_total = failed_total = 0`, и `pending` не изменился за 37 минут между
	# прогонами). То есть одинокий `pending` про беду не говорит: это неотправленный
	# остаток, и расти он начинает, когда приёмник лежит (тогда вверх пойдут и
	# `retried_total`, и WARN в логе).
	@for q in prometheus_remote_storage_samples_in_total prometheus_remote_storage_samples_total prometheus_remote_storage_samples_pending prometheus_remote_storage_samples_retried_total prometheus_remote_storage_samples_failed_total; do \
	  v=$$($(PODMAN) exec halogen-mon-collector wget -qO- "http://localhost:9090/api/v1/query?query=sum($$q)" | $(MON_VALUE) | head -1); \
	  printf '%s = %s\n' "$$q" "$${v:-нет серии}"; \
	done
	# «ошибок нет» проверяем сами, а не кодом возврата: у пайплайна его задаёт
	# последний командный сегмент, `tail` всегда возвращает 0, и прежний `|| echo`
	# не печатался никогда (замер 2026-12-13 — при пустом логе цель молчала).
	# `failed to send|retrying` добавлены специально: строка ретрая удалённого
	# приёма — WARN, и слова `error` в ней нет (в тексте err — «Post …: dial tcp
	# …», «server misbehaving»), то есть прежний набор её не ловил, хотя абзац
	# выше обещает ровно её. Уровень в справочниках по Prometheus не сверяли —
	# паттерн на него и не опирается.
	@log=$$($(PODMAN) logs --since 15m halogen-mon-collector 2>&1 | grep -iE 'error|context deadline|remote write|failed to send|retrying' | tail -n 20 || true); \
	if [ -n "$$log" ]; then printf '%s\n' "$$log"; else echo "за 15 минут ошибок и ретраев remote_write в логе коллектора нет"; fi

# `podman images` принимает ровно ОДИН фильтр имени (проверено на сервере
# 2026-12-13: три имени → «accepts at most 1 arg(s), received 3», exit 125),
# поэтому цикл, а не список. Архитектура печатается рядом намеренно: halogen-хост
# amd64, monitoring.dda.srv — Raspberry Pi (arm64), и digest из `podman images`
# здесь arch-specific — пинить по нему нельзя (docs/admin-monitoring.md п. 5).
# grafana/grafana в списке нет с 2026-12-13: панель и приёмник живут на Pi в чужом
# репозитории и запинены там (вопрос 7.10), здесь только коллектор.
mon-versions: ## образы мониторинга: тег, id, дата + архитектура этого хоста
	@for i in prom/prometheus prom/node-exporter prom/blackbox-exporter; do \
	  $(PODMAN) images --format 'name={{.Repository}}:{{.Tag}} id={{.ID}} created={{.Created}}' $$i; \
	done
	@$(PODMAN) info --format '{{.Host.Arch}}' | sed 's/^/архитектура хоста: /'

# Приёмник с 2026-12-13 (вопрос 7.10) — существующая VictoriaMetrics на
# monitoring.dda.srv, порт 8428; на Pi мы ничего не разворачиваем. Поэтому проверка
# идёт ИЗ КОНТЕЙНЕРА коллектора: у него есть маршрут до Pi (сеть `monitoring`) и
# MON_PUSH_URL в окружении, значит запрос идёт по тому же пути, которым едут
# метрики, и не нужен ни curl на хосте, ни доступ к самой Pi.
# base = MON_PUSH_URL без хвоста /api/v1/write.
mon-receiver-check: ## жив ли приёмник (VictoriaMetrics) и видны ли в нём наши метрики
	@$(PODMAN) exec halogen-mon-collector sh -c 'base=$${MON_PUSH_URL%%/api/v1/write}; \
	echo "приёмник: $$base"; \
	wget -qO- "$$base/-/healthy" || echo "не отвечает /-/healthy: проверять путь halogen-хост → monitoring.dda.srv (docs/admin-monitoring.md п. 6), таймаут и refused — разные причины"; echo'
	# Главный признак, что remote_write действительно едет: наши серии по
	# external_labels.cluster. Пусто = приёмник жив, а метрик от нас нет. Запрос
	# без фильтра возвращает чужие серии стенда и создаёт видимость успеха —
	# первый прогон 2026-12-13 показал ровно это. Пусто сразу после подъёма — ещё не
	# приговор: первая отправка идёт не раньше первого скрейка, аптайм смотри рядом в
	# `mon-check`. Кавычки percent-encoded: вложенность кавычек внутри sh -c в
	# рецепте не читается.
	@printf 'наши up в приёмнике:\n'
	@$(PODMAN) exec halogen-mon-collector sh -c 'wget -qO- "$${MON_PUSH_URL%%/api/v1/write}/api/v1/query?query=up%7Bcluster%3D%22halogen%22%7D"' | $(MON_PRETTY)
	@printf 'свои серии приёмника (что запрос вообще прошёл): '; $(PODMAN) exec halogen-mon-collector sh -c 'wget -qO- "$${MON_PUSH_URL%%/api/v1/write}/api/v1/query?query=count%20by%20(job)%20(up)"' | head -c 300; echo

# Список строится из `##`-комментариев у целей, поэтому он не устаревает: цель без
# комментария сюда не попадёт. Регулярки — без ленивых квантификаторов: на сервере
# awk это mawk, а не gawk.
help: ## этот список
	@echo 'Цели ниже выполняются НА СЕРВЕРЕ-ХОСТЕ (podman + podman-compose), не в песочнице агента.'
	@echo 'LAN_IP и HALOGEN_CACHE_DIR_HOST берутся из .env; без них up/public-up падают намеренно.'
	@echo 'up = весь стек (фаза 1 + waf + коллектор), и он же требует сертификаты и'
	@echo 'PUBLIC_BIND_IP; фаза 1 отдельно — halogen-up, статус — ps / halogen-ps.'
	@echo 'mon-*: MON_PUSH_URL обязателен; приёмник (VictoriaMetrics на monitoring.dda.srv)'
	@echo 'нами не поднимается — только mon-receiver-check из контейнера коллектора.'
	@echo 'model-*: ONLY=<файл> — один файл, HASH=1 — считать sha256 у всех, NO_NET=1 — без'
	@echo 'раздачи, FORCE=1 — перескачать даже совпавший, HASH_MAX_GIB/UPDATE_MAX_GIB — пороги.'
	@echo
	@awk 'BEGIN {FS = ":.*## "} /^[A-Za-z0-9_.-]+:.*## / {sub(/^ +/, "", $$2); printf "  %-15s %s\n", $$1, $$2}' $(MAKEFILE_LIST)
