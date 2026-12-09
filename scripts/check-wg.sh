#!/usr/bin/env bash
# halogen-stack — состояние WireGuard-пути агентов (шаг «VLAN → WG → кат-овер»).
#
# Отвечает на четыре вопроса одной командой: туннель поднят? пиры живые? стек
# переведён на туннельный адрес? не светится ли 8731 где-то ещё?
#
# Ничего не меняет: только читает состояние. Права: `wg show` на Ubuntu доступен
# только root (сокет в /var/run/wireguard), поэтому либо запускать через sudo,
# либо сохранить вывод заранее и передать файлом:
#   sudo wg show wg0 > /tmp/wg.txt && bash scripts/check-wg.sh --wg-file /tmp/wg.txt
#
# Запуск — на сервере, из каталога проекта:
#   bash scripts/check-wg.sh                       # все секции, интерфейс wg0
#   bash scripts/check-wg.sh --peer 10.80.0.2 --peer 10.80.0.3
#   bash scripts/check-wg.sh --peers 2             # сколько пиров ожидаем
#   bash scripts/check-wg.sh --wg-file /tmp/wg.txt # разбор сохранённого вывода
#   bash scripts/check-wg.sh --no-stack            # не трогать bind и HTTP
#   bash scripts/check-wg.sh --self-test           # самопроверка парсеров, без сети
#
# Ожидаемый адрес сервера в туннеле — по умолчанию 10.80.0.1/24 (CLAUDE.md §1.2,
# docs/architecture.md §3.1); переопределяется --tunnel. LAN_IP и PUBLIC_BIND_IP
# читаются из окружения и .env — как их читает podman-compose.
#
# Выход: 0 — всё сошлось, 1 — есть FAIL, 2 — не хватает инструментов/аргументов.

set -uo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
cd -- "$ROOT" || exit 1

# --- опции -------------------------------------------------------------------
IFACE="wg0"
TUNNEL="10.80.0.1/24"
PEERS=""                 # список ожидаемых адресов пиров (через пробел)
EXPECT_PEERS=""          # ожидаемое число пиров (пусто = не проверять)
STALE=180                # сек; старше — «пир молчит» (info, не FAIL)
WG_FILE=""
NO_STACK=0
ENV_FILE=".env"
SELFTEST=0

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --iface)     IFACE=${2:?нужно имя интерфейса}; shift 2 ;;
    --tunnel)    TUNNEL=${2:?нужен CIDR вида 10.80.0.1/24}; shift 2 ;;
    --peer)      PEERS="$PEERS ${2:?нужен адрес пира}"; shift 2 ;;
    --peers)     EXPECT_PEERS=${2:?нужно число}; shift 2 ;;
    --stale)     STALE=${2:?нужно число секунд}; shift 2 ;;
    --wg-file)   WG_FILE=${2:?нужен путь к сохранённому выводу wg show}; shift 2 ;;
    --no-stack)  NO_STACK=1; shift ;;
    --self-test) SELFTEST=1; shift ;;
    -h|--help)   usage; exit 0 ;;
    *) echo "неизвестный аргумент: $1 (--help)" >&2; exit 2 ;;
  esac
done
PEERS=$(printf '%s' "$PEERS" | sed 's/^ *//')

# --- вывод (те же цвета и счётчики, что в check.sh) --------------------------
if [ -t 1 ]; then
  C_G=$'\033[32m'; C_R=$'\033[31m'; C_Y=$'\033[33m'; C_B=$'\033[1m'; C_0=$'\033[0m'
else
  C_G=""; C_R=""; C_Y=""; C_B=""; C_0=""
fi

N_PASS=0; N_FAIL=0; N_SKIP=0
section() { printf '\n%s%s%s\n' "$C_B" "$1" "$C_0"; }
pass()  { N_PASS=$((N_PASS+1)); printf '  %sPASS%s %s\n' "$C_G" "$C_0" "$1"; }
fail()  { N_FAIL=$((N_FAIL+1)); printf '  %sFAIL%s %s\n' "$C_R" "$C_0" "$1"; }
skip()  { N_SKIP=$((N_SKIP+1)); printf '  %sSKIP%s %s\n' "$C_Y" "$C_0" "$1"; }
info()  { printf '  ·    %s\n' "$1"; }
note()  { printf '       %s\n' "$1"; }

# --- чтение конфигурации (как в check.sh: окружение побеждает .env) ----------
dotenv_get() { # $1=имя
  [ -f "$ENV_FILE" ] || return 1
  sed -n -E "s/^[[:space:]]*(export[[:space:]]+)?$1[[:space:]]*=[[:space:]]*//p" "$ENV_FILE" \
    | tail -n 1 \
    | tr -d '\r' \
    | sed -E 's/[[:space:]]+$//' \
    | sed -E 's/^"(.*)"$/\1/' \
    | sed -E "s/^'(.*)'\$/\1/"
}

cfg_get() { # $1=имя
  local v=${!1-}
  if [ -n "$v" ]; then printf '%s' "$v"; return 0; fi
  dotenv_get "$1" || true
}

# --- хелперы над выводом `wg show` -------------------------------------------
# Разбор человекочитаемого вывода `wg show <iface>`: по строке на пира,
# табуляция-разделитель:
#   pubkey  allowed_ips  endpoint  handshake_sec  handshake_raw  transfer
# handshake_sec = -1 если «never». Публичный ключ печатается не полностью.
wg_parse() { # stdin = вывод wg show
  awk '
    function hs2sec(s,   t, parts, total, i, n) {
      if (s == "" || s ~ /never/) return -1
      t = s; sub(/[[:space:]]*ago[[:space:]]*$/, "", t)
      split(t, parts, /, ?/)
      total = 0
      for (i = 1; i in parts; i++) {
        n = parts[i] + 0
        if      (parts[i] ~ /day/)    total += n * 86400
        else if (parts[i] ~ /hour/)   total += n * 3600
        else if (parts[i] ~ /minute/) total += n * 60
        else if (parts[i] ~ /second/) total += n
      }
      return total
    }
    function flush() {
      if (pub != "") printf "%s\t%s\t%s\t%d\t%s\t%s\n", pub, ips, ep, hs, hsraw, xfer
      pub=""; ips=""; ep="off"; hs=-1; hsraw=""; xfer=""
    }
    /^peer[[:space:]]*:/ { flush(); pub = $2; next }
    /^[[:space:]]+endpoint:/          { ep = $2; next }
    /^[[:space:]]+allowed[[:space:]]+ips:/ { ips = $NF; next }
    /^[[:space:]]+latest[[:space:]]+handshake:/ {
      hsraw = $0; sub(/^[^:]*:[[:space:]]*/, "", hsraw); hs = hs2sec(hsraw); next }
    /^[[:space:]]+transfer:/ { xfer = $0; sub(/^[^:]*:[[:space:]]*/, "", xfer); next }
    END { flush() }
  '
}

# «входит ли IPv4 в CIDR» — 0 да, 1 нет, 2 не разобрали
ip_in_cidr() { # $1=адрес $2=cidr
  awk -v ip="$1" -v cidr="$2" 'BEGIN {
    n = split(cidr, c, "/"); if (n != 2) exit 2
    split(ip, a, "."); split(c[1], b, ".")
    if (length(a) != 4 || length(b) != 4) exit 2
    if (c[2] < 0 || c[2] > 32) exit 2
    ipi = ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4]
    bci = ((b[1] * 256 + b[2]) * 256 + b[3]) * 256 + b[4]
    if (c[2] == 0) exit 0
    # сравнение по префиксу, целочисленно: mawk не умеет побитовых операций,
    # а деление на 2^(32-n) даёт ровно старшие n бит
    hi = int(ipi / (2 ^ (32 - c[2]))); hb = int(bci / (2 ^ (32 - c[2])))
    exit (hi == hb) ? 0 : 1
  }' </dev/null
}

# --- W. интерфейс ------------------------------------------------------------
sec_iface() {
  section "W. Интерфейс $IFACE"
  local tunnel_ip=${TUNNEL%/*}

  if ! command -v ip >/dev/null 2>&1; then
    skip "нет ip — секция недоступна"
    return
  fi
  if ip link show "$IFACE" >/dev/null 2>&1; then
    pass "интерфейс $IFACE существует"
  else
    fail "интерфейса $IFACE нет — поднять: systemctl enable --now wg-quick@$IFACE"
    return
  fi

  if ip -4 addr show dev "$IFACE" 2>/dev/null | grep -qE "\b${tunnel_ip//./\\.}\b"; then
    pass "$IFACE держит туннельный адрес $tunnel_ip"
  else
    fail "$IFACE без ожидаемого адреса $tunnel_ip — вот что там реально: $(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{printf "%s ", $4}')"
  fi

  if command -v systemctl >/dev/null 2>&1; then
    case "$(systemctl is-enabled "wg-quick@$IFACE" 2>/dev/null)" in
      enabled|enabled-runtime|static) pass "wg-quick@$IFACE включён (переживёт перезагрузку)" ;;
      masked) fail "wg-quick@$IFACE замаскирован — туннеля после ребута не будет" ;;
      generated) pass "wg-quick@$IFACE активен (сгенерирован wg-quick)" ;;
      *) info "wg-quick@$IFACE: $(systemctl is-enabled "wg-quick@$IFACE" 2>/dev/null || echo 'неизвестно') — после перезагрузки туннель сам не поднимется, а без него bind ${LAN_IP:-LAN_IP}:8731 не удастся" ;;
    esac
    if [ "$(systemctl is-active "wg-quick@$IFACE" 2>/dev/null)" = "active" ]; then
      pass "wg-quick@$IFACE активен"
    else
      fail "wg-quick@$IFACE не активен (is-active=$(systemctl is-active "wg-quick@$IFACE" 2>/dev/null))"
    fi
  else
    skip "нет systemctl — состояние юнита не проверить"
  fi

  # приватный ключ: файл 0600 и не world-readable
  if [ -r /etc/wireguard ]; then
    local conf="/etc/wireguard/$IFACE.conf"
    if [ -f "$conf" ]; then
      local mode; mode=$(stat -c '%a' "$conf" 2>/dev/null || echo '?')
      if [ "$mode" = "600" ] || [ "$mode" = "400" ]; then
        pass "$conf права $mode"
      else
        fail "$conf права $mode — нужен 0600 (в файле может лежать приватный ключ)"
      fi
      if grep -qE '^[[:space:]]*PrivateKey[[:space:]]*=[[:space:]]*[^[:space:]]' "$conf" 2>/dev/null; then
        info "в $conf приватный ключ вписан прямо; PrivateKeyCommand безопаснее (ключ не попадает в бэкапы)"
      fi
    else
      info "/etc/wireguard/$IFACE.conf не читается или отсутствует (для проверки от root: sudo stat -c %a $conf)"
    fi
  else
    skip "/etc/wireguard не читается от этого пользователя — права на wg0.conf проверить через sudo"
  fi

  local mtu; mtu=$(ip -o link show dev "$IFACE" 2>/dev/null | sed -n 's/.*mtu \([0-9]*\).*/\1/p')
  [ -n "$mtu" ] && info "MTU $IFACE = $mtu (у WireGuard по умолчанию 1420)"
}

# --- P. пиры -----------------------------------------------------------------
sec_peers() {
  section "P. Пиры"
  local data=""

  if [ -n "$WG_FILE" ]; then
    if [ -r "$WG_FILE" ]; then data=$(cat "$WG_FILE"); else
      skip "файл $WG_FILE не читается"; return
    fi
  else
    if ! command -v wg >/dev/null 2>&1; then
      skip "нет wg — установить: sudo apt install wireguard-tools"
      return
    fi
    data=$(wg show "$IFACE" 2>/dev/null)
    if [ -z "$data" ]; then
      skip "wg show $IFACE не удался от этого пользователя (сокет /var/run/wireguard доступен только root) — запусти через sudo или передай --wg-file"
      return
    fi
  fi

  local rows; rows=$(printf '%s\n' "$data" | wg_parse)
  local n; n=$(printf '%s' "$rows" | grep -c . || true)

  if [ "$n" = "0" ]; then
    fail "в конфиге $IFACE нет ни одного [Peer] — туннель поднят, но ходить по нему некому"
    return
  fi
  if [ -n "$EXPECT_PEERS" ] && [ "$n" != "$EXPECT_PEERS" ]; then
    fail "пиров $n, ожидалось $EXPECT_PEERS"
  else
    pass "пиров: $n${EXPECT_PEERS:+ (ожидалось $EXPECT_PEERS)}"
  fi

  local now_allowed=""
  while IFS=$'\t' read -r pub ips ep hs hsraw xfer; do
    [ -n "$pub" ] || continue
    now_allowed="$now_allowed $ips"
    local label="peer ${pub:0:8}…"
    if [ "$hs" = "-1" ] || [ -z "$hs" ]; then
      fail "$label: handshake never — пир ни разу не стучался (Endpoint у клиента, UDP 51820 через роутер)"
    elif [ "$hs" -gt "$STALE" ]; then
      info "$label: handshake $hsraw — тишина больше ${STALE}s; дёрни с ноутбука curl http://${TUNNEL%/*}:8731/healthz"
    else
      pass "$label: handshake $hsraw, endpoint $ep"
    fi
    if [ -n "$PEERS" ]; then
      case " $PEERS " in
        *" ${ips%%/*} "*) : ;;
        *) info "$label: allowed-ips $ips нет в списке --peer (адрес пира выдаёт администратор)" ;;
      esac
    fi
    [ -n "$xfer" ] && note "$xfer"
  done <<EOF
$rows
EOF

  # каждый ожидаемый адрес пира обязан встретиться в allowed-ips
  local p
  for p in $PEERS; do
    case "$now_allowed" in
      *"$p/32"*) pass "адрес пира $p объявлен в allowed-ips" ;;
      *) fail "адрес пира $p не объявлен ни в одном allowed-ips — $IFACE не пустит этот ноутбук" ;;
    esac
  done
}

# --- N. маршруты и коллизии --------------------------------------------------
sec_routes() {
  section "N. Маршруты и коллизии подсетей"
  if ! command -v ip >/dev/null 2>&1; then skip "нет ip"; return; fi
  local tunnel_ip=${TUNNEL%/*}

  # 1) другой интерфейс в подсети туннеля = туннель работает криво или молча
  #    не поднимется (ядро пошлёт трафик не на wg0)
  local clash="" line dev addr cidr
  while read -r dev cidr; do
    [ -n "$dev" ] || continue
    [ "$dev" = "$IFACE" ] && continue
    addr=${cidr%/*}
    [ -n "$addr" ] || continue
    if ip_in_cidr "$addr" "$TUNNEL"; then clash="$clash $dev($cidr)"; fi
  done <<EOF
$(ip -o -4 addr show 2>/dev/null | awk '{print $2, $4}')
EOF
  if [ -n "$clash" ]; then
    fail "адрес из туннельной подсети ($TUNNEL) назначен ещё и на:$clash — пересечение с WireGuard убивает туннель молча"
  else
    pass "адресов туннельной подсети ($TUNNEL) больше ни на одном интерфейсе нет"
  fi

  # 2) маршрут до пира обязан идти через туннель
  local p
  for p in $PEERS; do
    local r; r=$(ip route get "$p" 2>/dev/null | head -n 1)
    if [ -z "$r" ]; then info "ip route get $p не сработал"; continue; fi
    case "$r" in
      *"dev $IFACE"*) pass "маршрут к $p идёт через $IFACE" ;;
      *) fail "маршрут к $p идёт не через $IFACE: $r" ;;
    esac
  done

  # 3) default через туннель = AllowedIPs на клиенте задан слишком широко
  if ip route show default 2>/dev/null | grep -q "dev $IFACE"; then
    fail "через $IFACE уходит маршрут по умолчанию — AllowedIPs должен быть /32 по пиру, а не 0.0.0.0/0"
  else
    pass "маршрут по умолчанию не через $IFACE (сплит-туннель)"
  fi

  case "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" in
    1) info "ip_forward=1 — для этой схемы не нужен (туннель «до сервера», не «весь трафик»); проверь, кто включил" ;;
    0) pass "ip_forward=0 — маршрутизации через wg0 нет, как и задумано" ;;
    *) skip "не удалось прочитать ip_forward" ;;
  esac
}

# --- S. стек: bind и доступность ---------------------------------------------
sec_stack() {
  section "S. Стек: bind и доступность"
  local lan; lan=$(cfg_get LAN_IP)
  if [ -z "$lan" ]; then
    skip "LAN_IP не задан ни в окружении, ни в $ENV_FILE — не с чем сверять bind"
    return
  fi
  local tunnel_ip=${TUNNEL%/*}
  if [ "$lan" = "$tunnel_ip" ]; then
    pass "LAN_IP=$lan — стек переведён на туннель"
  else
    info "LAN_IP=$lan, туннельный адрес $tunnel_ip — кат-овер ещё не сделан (шаг 5 рунбука)"
  fi

  if ! command -v ss >/dev/null 2>&1; then
    skip "нет ss — bind не проверить"
    return
  fi
  # разбор слушателей — тем же способом, что в check.sh (§B)
  local addrs on8731="" bad="" a host ok
  addrs=$(ss -ltnH 2>/dev/null | awk '{print $4}')
  for a in $addrs; do
    case "$a" in
      *:8731)
        host=${a%:8731}
        on8731="$on8731 $host"
        case "$host" in 0.0.0.0|"[::]"|"*") bad="$bad $a" ;; esac ;;
    esac
  done
  if [ -z "$on8731" ]; then
    fail "на 8731 никто не слушает — контейнер не поднялся или bind не удался (wg0 должен быть раньше podman)"
  else
    case "$bad" in
      "") : ;;
      *) fail "8731 слушает на всех адресах:$bad — так публиковать LLM-порт нельзя" ;;
    esac
    local ok=1 l
    for l in $on8731; do [ "$l" = "$lan" ] || ok=0; done
    if [ "$ok" = "1" ]; then
      pass "8731 слушает только$on8731"
    else
      fail "8731 слушает не только на LAN_IP:$on8731 (ожидался $lan)"
    fi
    if [ "$lan" = "$tunnel_ip" ]; then
      info "проверка «в LAN слушателя нет» отсюда не видна — её делают с устройства, не являющегося пиром WG: nc -vz <адрес-хоста> 8731"
    fi
  fi

  # 443 — фаза 2; PUBLIC_BIND_IP пуст = 0.0.0.0 (осознанно до VLAN)
  local pub_bind; pub_bind=$(cfg_get PUBLIC_BIND_IP)
  local on443=""
  for a in $addrs; do
    case "$a" in *:443) on443="$on443 ${a%:443}" ;; esac
  done
  if [ -z "$on443" ]; then
    info "443 не слушается — waf-firewall не поднят (фаза 2 выключена)"
  elif [ -n "$pub_bind" ]; then
    case "$on443" in
      *" $pub_bind"*) pass "443 на $pub_bind (PUBLIC_BIND_IP)" ;;
      *) fail "443 слушает не на PUBLIC_BIND_IP:$on443 (ожидался $pub_bind)" ;;
    esac
  else
    info "443 на$on443, PUBLIC_BIND_IP пуст — после VLAN сюда ставят адрес WAN/VLAN-интерфейса"
  fi

  if ! command -v curl >/dev/null 2>&1; then
    skip "нет curl — HTTP-проверки пропущены"
    return
  fi
  local code
  code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$lan:8731/healthz" 2>/dev/null)
  if [ "$code" = "200" ]; then pass "GET http://$lan:8731/healthz → 200"; else fail "GET http://$lan:8731/healthz → ${code:-000} (ждали 200)"; fi
  code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$lan:8731/v1/models" 2>/dev/null)
  if [ "$code" = "401" ]; then pass "GET /v1/models без ключа → 401 (forward-auth работает)"; else fail "GET /v1/models без ключа → ${code:-000} (ждали 401)"; fi
}

# --- самопроверка парсеров ---------------------------------------------------
selftest() {
  local tdir rc=0 v
  tdir=$(mktemp -d) || { echo "  BAD mktemp не сработал"; return 1; }
  printf 'LAN_IP=10.80.0.1\nPUBLIC_BIND_IP=\n# LAN_IP=1.2.3.4\nexport WEBUI_SECRET_KEY = "k" \n' > "$tdir/.env"
  cat > "$tdir/wg.txt" <<'FIXTURE'
interface: wg0
  public key: q9p6EXAMPLEkey=
  private key: (hidden)
  listening port: 51820

peer: 6k8AAAAPubOne=
  endpoint: 10.20.0.5:51900
  allowed ips: 10.80.0.2/32
  latest handshake: 1 minute, 22 seconds ago
  transfer: 1.02 KiB received, 12.34 KiB sent

peer: 7m3BBBBBPubTwo=
  allowed ips: 10.80.0.3/32
  latest handshake: never
FIXTURE

  local save_env=$ENV_FILE
  ENV_FILE="$tdir/.env"

  v=$(dotenv_get LAN_IP);        [ "$v" = "10.80.0.1" ] && echo "  ok  dotenv: LAN_IP" || { echo "  BAD dotenv LAN_IP: '$v'"; rc=1; }
  v=$(cfg_get PUBLIC_BIND_IP);   [ -z "$v" ] && echo "  ok  dotenv: пустое значение" || { echo "  BAD пустое PUBLIC_BIND_IP: '$v'"; rc=1; }
  v=$(dotenv_get NOPE);          [ -z "$v" ] && echo "  ok  dotenv: нет ключа → пусто" || { echo "  BAD dotenv: отсутствующий ключ"; rc=1; }

  # разбор вывода wg show
  local rows; rows=$(cat "$tdir/wg.txt" | wg_parse)
  local n; n=$(printf '%s' "$rows" | grep -c .)
  [ "$n" = "2" ] && echo "  ok  wg_parse: два пира" || { echo "  BAD wg_parse: стр $n"; rc=1; }
  local first_sec second_sec first_ips
  first_sec=$(printf '%s\n' "$rows" | sed -n '1p' | cut -f4)
  second_sec=$(printf '%s\n' "$rows" | sed -n '2p' | cut -f4)
  first_ips=$(printf '%s\n' "$rows" | sed -n '1p' | cut -f2)
  [ "$first_sec" = "82" ] && echo "  ok  handshake «1 minute, 22 seconds ago» → 82" || { echo "  BAD handshake: '$first_sec'"; rc=1; }
  [ "$second_sec" = "-1" ] && echo "  ok  handshake never → -1" || { echo "  BAD never: '$second_sec'"; rc=1; }
  [ "$first_ips" = "10.80.0.2/32" ] && echo "  ok  allowed-ips" || { echo "  BAD allowed-ips: '$first_ips'"; rc=1; }
  [ "$(printf '%s\n' "$rows" | sed -n '2p' | cut -f3)" = "off" ] && echo "  ok  endpoint у молчаливого пира = off" || { echo "  BAD endpoint"; rc=1; }

  # форма «N … ago» разных размеров — прогоняем через тот же парсер
  local shapes got
  shapes=$(printf 'interface: wg0\n\npeer: A=\n  latest handshake: 12 seconds ago\n\npeer: B=\n  latest handshake: 2 hours, 5 minutes ago\n\npeer: C=\n  latest handshake: 1 day, 4 hours ago\n' | wg_parse | cut -f4 | tr '\n' ' ')
  [ "$shapes" = "12 7500 100800 " ] && echo "  ok  handshake: секунды/часы/сутки" || { echo "  BAD handshake-формы: '$shapes'"; rc=1; }

  # ip_in_cidr
  ip_in_cidr 10.80.0.2 10.80.0.1/24 && echo "  ok  cidr: /24 попадает" || { echo "  BAD cidr /24"; rc=1; }
  ip_in_cidr 10.80.1.2 10.80.0.1/24 && { echo "  BAD cidr: /24 не должен пускать 10.80.1.2"; rc=1; } || echo "  ok  cidr: /24 не пропускает чужую /24"
  ip_in_cidr 10.80.0.2 10.80.0.1/32 && { echo "  BAD cidr: /32 не должен пускать чужой адрес"; rc=1; } || echo "  ok  cidr: /32 строго"
  ip_in_cidr 10.20.0.10 10.20.0.0/24 && echo "  ok  cidr: сеть как префикс" || { echo "  BAD cidr: сетевой адрес"; rc=1; }
  ip_in_cidr 192.168.1.20 10.80.0.1/24 && { echo "  BAD cidr: LAN попала в туннельную"; rc=1; } || echo "  ok  cidr: LAN вне туннельной"
  ip_in_cidr 10.80.0.2 10.80.0.1/0 && echo "  ok  cidr: /0 ловит всё" || { echo "  BAD cidr /0"; rc=1; }
  ip_in_cidr nope 10.80.0.1/24 && { echo "  BAD cidr: мусор не отклонён"; rc=1; } || echo "  ok  cidr: мусор → не входит"

  ENV_FILE=$save_env
  rm -rf "$tdir"
  return $rc
}

# --- main --------------------------------------------------------------------
if [ "$SELFTEST" = 1 ]; then
  printf '%sСамопроверка check-wg.sh%s\n' "$C_B" "$C_0"
  selftest
  rc=$?
  if [ $rc = 0 ]; then echo "  всё сошлось"; else echo "  ЕСТЬ РАСХОЖДЕНИЯ"; fi
  exit $rc
fi

printf '%shalogen-stack: состояние WireGuard-пути%s\n' "$C_B" "$C_0"
printf 'каталог: %s · интерфейс: %s · туннель: %s\n' "$ROOT" "$IFACE" "$TUNNEL"
[ -n "$PEERS" ] && printf 'ожидаемые пиры: %s\n' "$PEERS"

sec_iface
sec_peers
sec_routes
if [ "$NO_STACK" = 1 ]; then
  section "S. Стек"
  skip "--no-stack: bind и HTTP не проверялись"
else
  sec_stack
fi

printf '\n%sИтог:%s PASS %d · FAIL %d · SKIP %d\n' "$C_B" "$C_0" "$N_PASS" "$N_FAIL" "$N_SKIP"
if [ "$N_FAIL" != 0 ]; then
  printf '%sЕсть проваленные проверки — см. строки FAIL выше%s\n' "$C_R" "$C_0"
  exit 1
fi
exit 0
