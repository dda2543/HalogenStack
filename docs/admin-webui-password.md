# Пароль администратора Open WebUI: где лежит, как сбросить, как отозвать сессию

Написана 2026-12-20 по исходникам пина `open-webui:v0.12.4` (`/docs/open-webui`).
**Статус: по исходникам; шаги сброса боевым прогоном ещё не проверялись** —
сброс не требовался (вход работает, пароль в связке ключей человека).

**Поправка к журналу s44 §4:** там записано, что смена пароля старые токены не
отзывает. На v0.12.4 это не так — смена пароля поворачивает `session_stamp` и
прежние JWT перестают приниматься (п. 2). Ниже всё по исходникам пина, а не по
той записи.

## 1. Где что лежит

| что | где | источник |
|---|---|---|
| БД | `/app/backend/data/webui.db` внутри контейнера = том `webui_data` (`/app/backend/data`) | `env.py` (`DATABASE_URL = sqlite:///{DATA_DIR}/webui.db`), `compose.yaml` |
| логин и хеш пароля | таблица `auth`: `email`, `password`, `active` (мягкое выключение учётки), `mfa`, `session_stamp` | `models/auths.py` |
| роль | таблица `user`, колонка `role` (`admin` / `user` / `pending`) | `models/users.py` |
| настройки UI, в т.ч. `ui.enable_signup` | таблица `config` | `models/config.py` |
| API-ключи пользователей | таблица `api_key` | `models/users.py` |
| сам пароль администратора | в связке ключей человека; в репозитории и в `.env` его нет | — |

Хеширование — **bcrypt напрямую** (`bcrypt.hashpw(pw, bcrypt.gensalt())`,
`utils/auth.py`), не passlib. Алгоритм задаёт `PASSWORD_HASH_ALGORITHM`
(по умолчанию `bcrypt`, `env.py`), при проверке распознаётся и `$argon2`-префикс.
Лимит — **72 байта**: новый пароль длиннее приложение отвергает
(`PASSWORD_BCRYPT_MAX_BYTES = 72` в `utils/auth.py`), а при проверке байты после
72 отбрасываются. Практика: фраза заметно короче 72 байт и без кириллицы — иначе
её легко пересечь по длине уже в байтах UTF-8.

## 2. Штатные способы (без SQL)

- **Отозвать сессии пользователя** — `POST /api/v1/users/{user_id}/sessions/revoke`
  с токеном администратора (`routers/users.py`). Внутри — ротация
  `auth.session_stamp` (`revoke_user_tokens` → `Auths.revoke_sessions_by_user_id`,
  `models/auths.py`). Защита: сессии первого зарегистрированного пользователя
  другой админ отозвать не может.
- **Сменить пароль** — `POST /api/v1/auths/update/password` (в UI: смена пароля
  учётной записи). На v0.12.4 это **одновременно отзыв всех прежних токенов**:
  `update_user_password_by_id` вызывает `update_mfa_by_id(..., revoke=True)`, а та
  ставит новый `session_stamp` (`models/auths.py`). `is_valid_token` сверяет
  `session_stamp` с токеном (`utils/auth.py`) — поэтому «показали JWT в чате»
  лечится и простой сменой пароля.
- **Отзыв всего сразу** — ротация `WEBUI_SECRET_KEY`: JWT подписывается именно им
  (`SESSION_SECRET = WEBUI_SECRET_KEY`, `utils/auth.py`; у нас значение
  обязательное из `.env` — `${WEBUI_SECRET_KEY:?…}` в `compose.yaml`). Мера
  крайняя: рядом ломаются ключи шифрования OAuth, которые по умолчанию берутся
  оттуда же (`OAUTH_*_ENCRYPTION_KEY`, `env.py`). Не отзывает API-ключи — они
  хранятся в таблице `api_key`.

Срок жизни JWT по умолчанию — **4 недели** (`JWT_EXPIRES_IN = '4w'`, `config.py`),
и это не «подождём месяц»: скомпрометированный токен отзывается сразу, ротацией
`session_stamp` (первые два пункта).

## 3. Сброс, если админ не входит

Порядок — канон; команды написаны так, чтобы пароль не попал в историю shell и в
`ps`. Правки — **по остановленному** контейнеру: SQLite на живой БД править
нельзя. Имя тома уточняем, а не предполагаем: `podman volume ls | grep webui_data`
(у podman-compose оно с префиксом проекта).

1. Остановить web-ui: `podman stop halogen-web-ui` (или `make halogen-down`, если
   фаза 1 тоже ни к чему — при полном стеке выборочное снятие фазы 1 отклоняет
   guard, см. `Makefile`).
2. Копия БД **вне репозитория** — `backups/` в `.gitignore` нет:

   ```bash
   mkdir -p ~/backups && podman cp halogen-web-ui:/app/backend/data/webui.db \
     ~/backups/webui-$(date +%F).db
   ```

3. Сгенерировать хеш тем же bcrypt из того же образа, пароль — по stdin
   (`read -rs` отдельной строкой: при вставке «всего блоком» `read` съедает
   следующую строку как пароль — журнал s44 §4):

   ```bash
   read -rs PW; echo
   printf '%s' "$PW" | podman run --rm -i --entrypoint python \
     ghcr.io/open-webui/open-webui:v0.12.4 -c \
     'import sys,bcrypt; print(bcrypt.hashpw(sys.stdin.buffer.read(), bcrypt.gensalt()).decode())'
   ```

4. Записать хеш и **тем же шагом повернуть `session_stamp`** (иначе прежние
   токены переживут сброс):

   ```bash
   V=$(podman volume ls -q --filter name=webui_data)
   read -r HASH                       # хеш из шага 3
   HASH="$HASH" podman run --rm -i -v "$V:/app/backend/data:z" --entrypoint python \
     ghcr.io/open-webui/open-webui:v0.12.4 - <<'PY'
   import os, sqlite3, uuid
   db = sqlite3.connect('/app/backend/data/webui.db')
   cur = db.execute(
       'update auth set password=?, session_stamp=? where lower(email)=?',
       (os.environ['HASH'], str(uuid.uuid4()), 'адрес-администратора'))
   db.commit()
   print('строк обновлено:', cur.rowcount)
   PY
   ```

   `sqlite3`-клиента на хосте может не быть — поэтому python из образа. Ждём
   `строк обновлено: 1`; ноль означает, что адрес в `auth.email` другой (регистр
   уже учтён `lower()`), и менять ничего не стали.
5. Поднять web-ui (`make up` или `podman start halogen-web-ui`), войти новым
   паролем и убедиться, что старый токен больше не принимается.

Тот же порядок — для любой другой учётки: меняется только адрес в `WHERE`.

## 4. Почему «включить регистрацию через compose» не работает

Первый зарегистрировавшийся становится `admin` и сам выключает регистрацию,
записывая `ui.enable_signup = False` в таблицу `config` (`routers/auths.py`,
`signup_handler`). Значения из таблицы **перебивают** окружение, потому что
`ENABLE_PERSISTENT_CONFIG` по умолчанию `True` (`config.py`). Значит
`ENABLE_SIGNUP: "false"` из `compose.yaml` после первого сапнапа — уже не
единственный источник правды. И даже с включённой регистрацией новичок получил бы
роль `pending` (`DEFAULT_USER_ROLE` по умолчанию `pending`, `config.py`) — роль
тоже правится не окружением.

## 5. Что здесь не проверено

- шаги п. 3 целиком (`podman cp`, `podman run -v … --entrypoint python` в бою не
  прогонялись);
- путь в интерфейсе для отзыва сессий — сверен только адрес эндпоинта;
- `active = false` как способ выключить учётку: колонка есть (`models/auths.py`),
  поведение в UI не смотрели.
