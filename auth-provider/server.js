// halogen-stack internal-auth-provider — минимальная реализация (без зависимостей).
//
// Назначение: отвечать на forward_auth-запросы reverse-proxy (Caddy).
//   GET /authz  — 200, если ключ из Authorization: Bearer <k> или x-api-key: <k>
//                 присутствует в keys.acl; иначе 401.
//   GET /healthz — 200, для healthcheck.
//   GET /metrics — метрики Prometheus (text/plain; version=0.0.4), для скрейка
//                  коллектора; цель и разбор — monitoring/prometheus.yml.in.
//
// keys.acl: строки вида `имя:ключ`, `#` — комментарий. Файл примонтирован с
// хоста; перечитывается при изменении mtime (make key-add не требует рестарта).

const http = require("http");
const fs = require("fs");
const crypto = require("crypto");

const KEYS_FILE = process.env.KEYS_FILE || "/etc/auth-provider/keys.acl";
const PORT = Number(process.env.PORT || 9000);

let keys = [];
let mtimeMs = -1;

// Метрики Prometheus: только штатный node, зависимостей нет. Префикс
// halogen_authz_ — с двоеточием (halogen:, llamacpp:) уже пользуется сам движок
// (мониторинг: monitoring/alerts.yml, шапка), смешивать пространства нельзя.
const requestsTotal = { allow: 0, deny: 0 };
let keysReloads = 0;

function reload() {
  try {
    const st = fs.statSync(KEYS_FILE);
    if (st.mtimeMs === mtimeMs) return;
    mtimeMs = st.mtimeMs;
    keys = fs.readFileSync(KEYS_FILE, "utf8")
      .split("\n")
      .map(l => l.trim())
      .filter(l => l && !l.startsWith("#"))
      .map(l => l.slice(l.indexOf(":") + 1).trim())
      .filter(Boolean);
    keysReloads++;
    console.log(`keys.acl перечитан: ${keys.length} ключ(ей)`);
  } catch (e) {
    console.error(`не удалось прочитать ${KEYS_FILE}: ${e.message}`);
    keys = []; // fail-closed: нет файла — нет доступа
  }
}

function constantTimeEq(a, b) {
  const ab = Buffer.from(a), bb = Buffer.from(b);
  return ab.length === bb.length && crypto.timingSafeEqual(ab, bb);
}

function tokenFrom(req) {
  const auth = req.headers["authorization"] || "";
  if (auth.startsWith("Bearer ")) return auth.slice(7).trim();
  if (req.headers["x-api-key"]) return String(req.headers["x-api-key"]).trim();
  return "";
}

// Экспозиционный формат Prometheus 0.0.4, собран руками (зависимостей нет).
// Значение gauge'а ключей — то же, что считает reload(): строки `имя:ключ`
// без комментариев. reload() вызывается и здесь, иначе gauge отражал бы
// снимок последнего /authz, а не текущий keys.acl.
function metricsText() {
  reload();
  return [
    "# HELP halogen_authz_requests_total Решения авторизации на /authz.",
    "# TYPE halogen_authz_requests_total counter",
    `halogen_authz_requests_total{decision="allow"} ${requestsTotal.allow}`,
    `halogen_authz_requests_total{decision="deny"} ${requestsTotal.deny}`,
    "# HELP halogen_authz_keys_reloads_total Перечитываний keys.acl (изменился mtime).",
    "# TYPE halogen_authz_keys_reloads_total counter",
    `halogen_authz_keys_reloads_total ${keysReloads}`,
    "# HELP halogen_authz_keys_active Активных ключей в keys.acl; 0 при нечитаемом файле (fail-closed).",
    "# TYPE halogen_authz_keys_active gauge",
    `halogen_authz_keys_active ${keys.length}`,
    "# HELP halogen_authz_uptime_seconds Аптайм процесса, секунды.",
    "# TYPE halogen_authz_uptime_seconds gauge",
    `halogen_authz_uptime_seconds ${process.uptime()}`,
    "",
  ].join("\n");
}

const server = http.createServer((req, res) => {
  // forward_auth (Caddy) переписывает запрос на /authz, но query-строку
  // исходного запроса сохраняет: `POST /v1/messages?x=1` приходит сюда как
  // `GET /authz?x=1` (см. /docs/caddy/modules/caddyhttp/rewrite/rewrite.go:
  // RawQuery перезаписывается только если в uri есть '?').
  // Сравниваем поэтому только путь.
  const path = req.url.split("?", 1)[0];
  if (path === "/healthz") { res.writeHead(200); res.end("ok"); return; }
  if (path === "/metrics") {
    res.writeHead(200, { "content-type": "text/plain; version=0.0.4; charset=utf-8" });
    res.end(metricsText());
    return;
  }
  if (path !== "/authz") { res.writeHead(404); res.end(); return; }
  reload();
  const token = tokenFrom(req);
  const ok = Boolean(token) && keys.some(k => constantTimeEq(k, token));
  requestsTotal[ok ? "allow" : "deny"]++;
  res.writeHead(ok ? 200 : 401, { "content-type": "application/json" });
  res.end(JSON.stringify({ allowed: ok }));
});

server.listen(PORT, () => console.log(`internal-auth-provider на :${PORT}, файл ключей: ${KEYS_FILE}`));

// SIGTERM (его присылает `podman stop`): без обработчика процесс не завершался
// штатно, контейнер висел до 10-секундного таймаута остановки и убивался
// SIGKILL. close() перестаёт принимать новые соединения и ждёт активные;
// страховочный таймер гасит процесс через 5 с, если keep-alive-соединение от
// reverse-proxy не закрывается (unref — чтобы таймер не держал процесс, когда
// сервер уже закрылся раньше).
process.on("SIGTERM", () => {
  console.log("SIGTERM: останавливаюсь");
  const kill = setTimeout(() => process.exit(0), 5000);
  kill.unref();
  server.close(() => process.exit(0));
});
