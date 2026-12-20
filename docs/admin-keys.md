# Управление ключами пользователей

Все ключи LLM API владеет `internal-auth-provider`. Файл ключей живёт на
хосте (`secrets/keys.acl`), примонтирован в контейнер только на чтение.
UI нет — всё через `make` на хостовой машине.

## Формат `secrets/keys.acl`

Один ключ на строку: `имя:ключ`. Строки с `#` — комментарии.
Права `600`, файл в git не попадает (`.gitignore`).

## Права на файл (rootless podman)

`keys.acl` на хосте принадлежит администратору, права `600`. Контейнер
`internal-auth-provider` читает его, запускаясь от uid 0 (`user: "0:0"` в
compose): при rootless podman uid 0 внутри контейнера — это uid администратора
хоста, поэтому файл читается без chown и без флага монтирования `U`. Файл
остаётся вашим: `make` и редактирование — от обычного пользователя, `podman
unshare` не нужен. (Ранее стоял флаг `U`, переставлявший владельца файла на
подuid — из-за чего ключ переставал принадлежать админу. Это снято.)

## Операции

```bash
make init                       # создать пустой secrets/keys.acl и .env из примеров
make key-add NAME=agent-lap1    # добавить ключ (значение покажется ОДИН раз)
make key-rotate NAME=agent-lap1 # перевыпустить значение существующего ключа
make key-list                   # имена ключей без значений
make key-rm NAME=agent-lap1     # удалить ключ (отзыв)
```

`key-add` на существующее имя не срабатывает и подсказывает `key-rotate` — так
значение не дублируется. `key-rm` на несуществующее имя **отказывает** и печатает
фактический состав `keys.acl` (добавлено 2026-12-20): `grep -v` не находит
совпадений и для чужого имени, прежний рецепт переписывал файл без изменений и
всё равно печатал «удалён» — опечатка в `NAME` оставляла ключ живым, а отзыв не
наступал. После `key-add`/`key-rotate`/`key-rm` ничего
перезапускать не нужно: auth-provider перечитывает файл при изменении mtime
(секунды). Отзыв: следующий запрос со старым/удалённым ключом получает 401.

**Внимание: ключ `webui` — исключение из «ничего перезапускать не нужно».**
Его значение живёт в **трёх** местах: `keys.acl`, `.env` (`WEBUI_SERVICE_KEY`)
и таблица `config` в БД Open WebUI (том `webui_data`, файл
`/app/backend/data/webui.db`, ключ `openai.api_keys`). Перевыпуск или отзыв
ломают web-ui: auth-provider старый ключ уже не принимает, а web-ui продолжает
слать свой и получает 401 на каждый запрос к LLM.

## Сервисный ключ web-ui

```bash
make key-rotate NAME=webui     # новое значение V (показывается один раз)
# 1) .env: WEBUI_SERVICE_KEY=V   — seed для ЧИСТОГО тома
# 2) БД: значение в админке (Admin → Settings → External Connections)
#    или командой ниже
make halogen-up                # пересоздать web-ui
```

Почему нужен шаг 2: Open WebUI при старте дописывает в БД только **отсутствующие**
ключи — «Existing DB values take precedence over defaults»
(`open_webui/models/config.py`, `seed_defaults`), а читает через `Config.get_many`:
строка БД, и лишь если её нет — значение из env (`ENABLE_PERSISTENT_CONFIG`
по умолчанию `True`, `open_webui/config.py`). Пока строка `openai.api_keys` в БД
есть, правка `.env` на боевой ключ **не влияет**: `.env` определяет только то,
что попадёт в БД при первом старте на пустом томе. Проверено 2026-12-10: в `.env`
лежало одно значение, в БД — другое, работал вариант из БД. Отсюда же мина:
пересоздание тома `webui_data` молча вернёт ключ из `.env`.

Обновить значение в БД, не открывая админку (ведущий пробел — чтобы значение не
ушло в history shell'а):

```bash
 podman exec -e NEWKEY="<V>" halogen-web-ui python -c 'import os,json,sqlite3;c=sqlite3.connect("/app/backend/data/webui.db");c.execute("update config set value=? where key=?",(json.dumps([os.environ["NEWKEY"]]),"openai.api_keys"));c.commit();print("ok")'
```

Проверка после перевыпуска: чат отвечает; `make logs` у web-ui без 401 на
обращениях к LLM; запрос со старым ключом → 401.

`WEBUI_SECRET_KEY` (подпись JWT сессий Open WebUI) не должен попадать ни в
`keys.acl`, ни в `openai.api_keys`. Случай 2026-12-10: в БД в `openai.api_keys`
оказалось значение `WEBUI_SECRET_KEY`, и auth-provider его принимал — то есть
секрет подписи сессий играл роль ключа LLM, а утечка «ключа для чата» дала бы
подделку сессий WebUI, включая админские. При смене `WEBUI_SECRET_KEY` все
активные сессии Open WebUI протухают (разлогинивает всех).

## Выдача ключа агенту (ноутбук через WireGuard)

Точка входа: `http://LAN_IP:8731/v1`, где `LAN_IP` — **туннельный** адрес сервера
в WireGuard (`10.80.0.1`), а не адрес LAN-интерфейса: в LAN слушателя нет. Канон
пути — `CLAUDE.md` §1.2 и `docs/architecture.md` §3.1.

- **Anthropic-совместимый вход (Claude Code):**
  `ANTHROPIC_BASE_URL=http://LAN_IP:8731` + `ANTHROPIC_API_KEY=<ключ>`
  (клиент шлёт `x-api-key`).
- **OpenAI-совместимый вход (SDK, Codex, curl):**
  `OPENAI_BASE_URL=http://LAN_IP:8731/v1` + `OPENAI_API_KEY=<ключ>`
  (`Authorization: Bearer`).

Проверка с ноутбука (из туннеля):

```bash
curl -s http://LAN_IP:8731/v1/models -H "Authorization: Bearer <ключ>"   # 200 + список моделей
curl -s -o /dev/null -w '%{http_code}\n' http://LAN_IP:8731/v1/models     # 401 без ключа
```

## Безопасность (принятые ограничения MVP)

- Ключи ходят открытым HTTP **внутри туннеля WireGuard**: сниффер по ту сторону
  туннеля их увидит, но в LAN прямого доступа к `8731` нет по построению.
  Self-signed TLS отменён переходом на WG (решение 2026-10-26, `CLAUDE.md` §1.2) —
  в roadmap §9 его нет.
- 4 ключа: 3 агентских + 1 сервисный (`webui`). Имена — только для людей,
  в логах squid/auth-provider ключ не светится (auth-provider печатает только
  количество).
