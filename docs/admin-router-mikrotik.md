# Роутер MikroTik: VLAN для сервера и проброс публичного входа

Часть схемы «агенты — через WireGuard, сервер — в отдельном VLAN». Канон
архитектуры: `docs/architecture.md` §3. Смежные документы:
`docs/admin-server-ubuntu.md` (настройка сервера), `docs/admin-client-macos.md`
(клиенты-агенты).

Имена интерфейсов (`bridge1`, `ether1-WAN`, `ether5`) подставьте свои — ниже они
условные. Проверено на агенте не было: это план для ручного ввода в RouterOS 7.x.

## 1. Что должно получиться

| Поток | Разрешение |
|---|---|
| интернет → `10.20.0.10:443` | да (WebUI) |
| интернет → `10.20.0.10:80` | да, только для ACME (см. §4) |
| интернет → `10.20.0.10:51820/udp` | только если агенты ходят извне (§4) |
| VLAN агентов → `10.20.0.10:51820/udp` | да (это и есть путь агентов) |
| VLAN агентов → `10.20.0.10:22` | только адрес администратора |
| сервер → остальная LAN | **нет** |
| сервер → интернет | да (образы контейнеров, egress squid) |

Порт `8731` (LLM API) наружу не пробрасывается вообще: он слушает только
WireGuard-адрес сервера.

Адреса: LAN — `192.168.1.0/24`, VLAN сервера — `10.20.0.0/24` (сервер
`10.20.0.10`, роутер `10.20.0.1`), WireGuard — `10.80.0.0/24` (сервер
`10.80.0.1`, ноутбуки `10.80.0.2…4`).

## 2. VLAN 20

**Самое опасное место.** `vlan-filtering=yes` на живом бридже без записей VLAN
для существующих портов отрезает от сети всё, включая вас. Порядок: сначала
записи VLAN для **всех** портов, только потом включение фильтрации. Работайте
через консоль/Serial или порт, который точно останется в своём VLAN.

```routeros
# 2.1. Существующая LAN — VLAN 10 (пример: ether2..ether4)
/interface bridge vlan add bridge=bridge1 vlan-id=10 untagged=bridge1,ether2,ether3,ether4

# 2.2. VLAN 20 — порт сервера
/interface bridge vlan add bridge=bridge1 vlan-id=20 untagged=bridge1,ether5
/interface bridge port add bridge=bridge1 interface=ether5 pvid=20 \
    frame-types=admit-only-untagged-and-priority-tagged ingress-filtering=yes

# 2.3. Включить фильтрацию (только после 2.1 и 2.2)
/interface bridge set bridge1 vlan-filtering=yes
```

Порт сервера — access (untagged): на Ubuntu не нужно никакой конфигурации VLAN,
там обычная сеть `10.20.0.0/24`. Если решите гнать серверу trunk — тогда на
стороне Ubuntu нужен VLAN-субинтерфейс, и вся конфигурация в
`docs/admin-server-ubuntu.md` §2 меняется.

## 2b. Сервер за управляемым коммутатором (как реализовано 2026-12-10)

Если сервер висит не в порту роутера, а за управляемым коммутатором, «перевести
его порт в отдельный мост» нельзя: аплинк коммутатора несёт и остальные устройства.
Тогда VLAN 20 делается тэгом. Имена ниже — этого роутера (`bridge-LAN`, аплинк
коммутатора на `ether2`), подставляйте свои.

- **Коммутатор.** Аплинк: `VLAN 1 untagged + VLAN 20 tagged` (trunk). Порт сервера:
  **access — PVID 20, членство VLAN 20 untagged, из VLAN 1 выведен**. Запись вида
  `Trunk / PVID 1 / VLAN 20` — это тэгированное членство при PVID 1: сервер метки
  не ставит, его кадрам присваивается PVID 1, и они уходят в VLAN 1 (сервер при
  этом продолжает сидеть в прежней подсети — признак именно этого).
- **Роутер** (записи VLAN добавляются к уже существующим; `vlan-filtering` здесь
  был включён и до нас):

```routeros
/interface bridge vlan add bridge=bridge-LAN vlan-id=20 tagged=ether2,bridge-LAN
/interface bridge port set bridge=bridge-LAN interface=ether2 frame-types=admit-all
/interface bridge set bridge-LAN frame-types=admit-all
```

**`frame-types=admit-all` обязателен и порту аплинка, и самому бриджу.** У порта по
умолчанию `admit-only-untagged-and-priority-tagged`, у бриджевого устройства `auto`,
и в обоих случаях тэгированные кадры отбрасываются **независимо от записей VLAN**.
Сбой на бридже виден только по L3 роутера: ARP-запись сервера на `vlan20-srv`
висит в `failed` при безупречной VLAN-таблице.

Дальше — §3 без изменений (`vlan20-srv`, адрес, split DNS).

## 3. Адресация и DNS

```routeros
/interface vlan add name=vlan20-srv interface=bridge1 vlan-id=20
/ip address add address=10.20.0.1/24 interface=vlan20-srv

# статика для сервера (или DHCP-пул с lease по MAC)
/ip dhcp-server network add address=10.20.0.0/24 gateway=10.20.0.1 dns-server=10.20.0.1

# split DNS: из LAN публичное имя ведёт на внутренний адрес (иначе нужен hairpin-NAT)
/ip dns static add name=ai.dda2543.ru address=10.20.0.10
```

Про `ai.dda2543.ru` в бою (проверено с WG-пира 2026-12-11). Статика ведёт не на
`10.20.0.10`, как в листинге выше, а на **`10.80.0.1`** — туннельный адрес сервера,
на который waf поднят на время предполёта (`PUBLIC_BIND_IP`,
`docs/admin-waf-preflight.md` п. 1). Из LAN и из WG запрос поэтому наружу не
выходит вовсе, и hairpin-NAT для публичного имени не нужен.

Следствие для этапа WAN — **статика и `PUBLIC_BIND_IP` переезжают одним шагом**.
Если сменить `PUBLIC_BIND_IP` на адрес VLAN 20 и оставить статику на `10.80.0.1`,
контейнер перестанет слушать туннельный адрес, и все, кто резолвится через роутер
(то есть почти все в LAN и в WG), потеряют WebUI — при полностью исправном входе
снаружи. Проверка после переезда: `dscacheutil -q host -a name ai.dda2543.ru` и
`curl -k -I https://ai.dda2543.ru/` с пира (не забыть `ip dns cache flush` на
роутере — кэш имён уже давал ложный «сервер недоступен», `docs/admin-waf-preflight.md` п. 7.1).

Про `halogen-server.local` (уточнение 2026-12-10). Прежняя формулировка «имя больше
не используется, mDNS не ходит между VLAN» для этой конфигурации неверна: агенты
работают именно с ним, а имя живёт **DNS-статиком роутера** (`/ip dns static`,
`→ 10.80.0.1`, то есть на туннельный адрес). Оговорка, из-за которой имя не стоит
считать каноном: зона `.local` зарезервирована под mDNS (RFC 6762), и клиент,
который отдаёт `.local` только mDNS, это имя не разрешит — работает оно ровно
потому, что резолвится юникейт-DNS роутера. На `halogen.dda2543.ru` агентов сейчас
не переводим (решение человека 2026-12-10: смена URL агентов затруднительна).

## 4. Проброс из интернета

```routeros
/ip firewall address-list add list=srv-halogen address=10.20.0.10
/ip firewall address-list add list=agents address=192.168.1.20 address=192.168.1.21

# WebUI
/ip firewall nat add chain=dstnat action=dst-nat to-addresses=10.20.0.10 to-ports=443 \
    protocol=tcp in-interface=ether1-WAN dst-port=443 comment="halogen: WebUI"
# ACME: certbot --standalone на сервере занимает :80 на время выпуска/продления.
# Правило по умолчанию ВЫКЛЮЧЕНО, окно ему открывает планировщик (§4b).
# comment здесь — ключ, по которому скрипт находит правило: латиницей, без
# пробелов и без кавычек (в §5 тот же совет про комментарии был «для чтения»,
# здесь он функциональный).
/ip firewall nat add chain=dstnat action=dst-nat to-addresses=10.20.0.10 to-ports=80 \
    protocol=tcp in-interface=ether1-WAN dst-port=80 disabled=yes comment=certbot-80
# Опционально: агенты извне. Без этого WireGuard работает только внутри сети.
/ip firewall nat add chain=dstnat action=dst-nat to-addresses=10.20.0.10 to-ports=51820 \
    protocol=udp in-interface=ether1-WAN dst-port=51820 comment="halogen: WireGuard (агенты извне)"
```

Если вместо 80 выберете DNS-01 (выпуск сертификата через API DNS-провайдера),
правило для :80 не нужен — см. `docs/admin-public.md` §6.

**Имя WAN-интерфейса в бою — `ether1-WAN1`.** До 2026-12-20 оно называлось
`ether1 WAN1`, где между словами стоял U+2009 THIN SPACE (в `print` —
`ether1\E2\80\91WAN1`), и набранное с клавиатуры имя с обычным пробелом в
`in-interface=` не совпадало. Переименовано через UI; ссылки в правилах
(dst-nat 40101, дропы input) поехали за переименованием сами — проверено
`print where in-interface~"ether1"` сразу после, ни одного `INVALID`.

**Лист `WAN` на этом роутере — не про ether1, и это шире нашего 443.** В
`/interface list member` в нём только `Internet-MTS` (PPPoE, выключен). Значит
правило `chain=input action=drop in-interface-list=WAN` на ether1 не действует,
а правило с обоими условиями (`in-interface=ether1-WAN1` **и**
`in-interface-list=WAN`) не срабатывает никогда: условия одного правила
складываются через И. Финального «drop всё с WAN» на input нет, а несопоставленный
пакет RouterOS пропускает, — то есть наружу торчит всё, что слушает сам роутер:
WinBox 8291, API 8728, его собственный www на :80 (пока наше правило :80
выключено). Сверка: `/ip service print`; наружные `nc -vz <PUBLIC_IP> 8291` и
`curl -m5 http://<PUBLIC_IP>/` — только с точкой вне оператора (§4a).

Финальный `drop in-interface=ether1-WAN1` закрывает и это, и **открытый резолвер**
(`/ip dns print` → `allow-remote-requests=yes`, замер 2026-12-20, то есть `:53` с
WAN отвечает). Ранбук дропа — §4a.

WireGuard-прокси дропу не помеха: у `HWG` пир с
`endpoint-address=192.168.100.208` (замер 2026-12-20;
`allowed-address=0.0.0.0/0`, `persistent-keepalive=30s`), то есть он **клиент** к
внутреннему серверу. Входящий handshake с WAN ему не нужен, ответы проходят правилом
`established,related`. Прежняя оговорка «drop убьёт прокси» была неверна.

Уже сделано 2026-12-20: `winbox` привязан к `192.168.100.0/24` и
`192.168.101.0/24` (`/ip service set winbox address=…`), сервис
`reverse-proxy` выключен. После привязки проверять не только снаружи
(`nc -vz <PUBLIC_IP> 8291` → таймаут), но и из LAN: подсеть `192.168.1.0/24` в
привязку не попала.

## 4a. Финальный drop input с WAN

Дыра того же происхождения, что и незакрытый `winbox` в §4: несопоставленный пакет
RouterOS пропускает, а правила 20/21 (лист `WAN`) на `ether1-WAN1` не действуют
(§4). Наружу торчит всё, что слушает сам роутер, — в том числе резолвер
(`allow-remote-requests=yes`). Глобально резолвер выключать нельзя: через роутер
резолвит весь LAN, включая наши статики (`halogen-server.local`,
`ai.dda2543.ru`, `monitoring.dda.srv`), поэтому лечится именно дропом с WAN, а не
`/ip dns set`.

**Решение человека 2026-12-20: роутер из интернета не администрируется** — дроп
без белого списка. Ошибка в порядке правил лечится из LAN (WinBox/ssh) или serial,
не паникой.

**Единственное жёсткое условие — порядок.** Дроп ставится **ниже**
`accept connection-state=established,related` и **выше** правила с комментарием
`drop invalid`. Выше первого — режутся ответы на исходящие самого роутера (NTP,
`/tool fetch` у `awg-proxy-ru-update`). Ниже второго — правило попадает в хвост,
где его закрывают прочие.

Сначала читаем цепочку и выписываем номера (`#` из `print`; после каждой вставки
номера съезжают — перепечатывать):

```routeros
/ip firewall filter print where chain=input
/ip firewall filter print where chain=input and comment~"invalid"
```

Рядом две сверки. Легитимные accept'ы с WAN выше точки вставки (свой L2TP/IPsec,
WireGuard-слушатель роутера) — если есть, они обязаны остаться **над** дропом.
И что второй WAN нет:

```routeros
/ip route print where dst-address="0.0.0.0/0"
/interface print where name~"WAN"
```

Вставка (`<ID>` — номер правила `drop invalid`; на этом роутере так и встало —
№23, замер 2026-12-20):

```routeros
/ip firewall filter add chain=input action=drop in-interface=ether1-WAN1 comment="halogen: drop input from WAN" place-before=<ID>
```

Комментарий латиницей (§5). Если `accept established,related` выше точки вставки
**нет**, дроп обязан получить `connection-state=new`, иначе срежет ответы роутера на
его же исходящие:

```routeros
/ip firewall filter add chain=input action=drop in-interface=ether1-WAN1 connection-state=new comment="halogen: drop new from WAN" place-before=<ID>
```

**Что остаётся живым и почему.** dst-nat 443 и окно ACME на :80 (§4b) уходят в
`forward`, цепочка `input` их не видит, — дроп их не касается. `HWG` — WG-клиент
(замер 2026-12-20, §4): handshake исходящий, ответы проходят `established,related`.
Доступ к роутеру по VPN тоже выживает: пакет приходит с `in-interface=HWG`, а дроп
привязан к `ether1-WAN1`. То же про PPPoE `Internet-MTS`: он **не** накрывается этим
дропом, и если его когда-нибудь включат — нужен второй дроп или честный лист `WAN`.

Если интернет-администрирование понадобится — дроп не отключать, а поставить над
ним `action=accept` по постоянному адресу администратора (`src-address-list`).

**Проверка. Точка обязана быть вне оператора.** С мобильного интернета промерить
нельзя: DPI режет произвольные порты на входе (замер 2026-12-20 — `nc -vz
<PUBLIC_IP> 443` проходит, `8291` и `:53` нет), и таймаут тогда означает и «дроп
сработал», и «порезал DPI». Та же ловушка, что с «молчание `certbot renew`
неотлично от закрытого порта» (`docs/admin-public.md` §3.3). Подходящая точка —
свой хост вне сети оператора, вход по ssh (прогон 2026-12-20):

```
dig +time=3 +tries=1 @<PUBLIC_IP> ai.dda2543.ru   # → таймаут, резолвер с WAN молчит
nc -vz <PUBLIC_IP> 8291                           # → висит до Ctrl-C
curl -m5 -sv http://<PUBLIC_IP>/                  # → таймаут
nc -vz <PUBLIC_IP> 443                            # → refused, НЕ таймаут
```

Четвёртая строка — регрессия: `refused` значит «dst-nat и `forward` живы, слушателя
просто ещё нет» (состояние до переезда `PUBLIC_BIND_IP`, журнал s48); `timeout`
вместо `refused` = дроп залез в forward-путь, правило убирать и разбираться.

**Сами по себе четыре строки дроп не доказывают.** `8291` молчит и без него — порт
закрывает привязка `winbox` к LAN-подсетям (§4), а `:53` мог молчать по причине
выше. Доказательство — связка пробы со счётчиком: `print stats` до пробы и сразу
после неё, у правила `halogen: drop input from WAN` обязан прибыть ровно тот
трафик, который послали:

```routeros
/ip firewall filter print stats where chain=input
```

Заодно видно, что правила 21/22 (лист `WAN`) мёртвы: у них нули. Второй усилитель —
побудительный контроль, что резолвер жив и от WAN его прикрывает ровно этот дроп: с
halogen-хоста (`10.20.0.10`, VLAN 20) `dig +time=3 +tries=1 @10.20.0.1
ai.dda2543.ru` (или `nslookup ai.dda2543.ru 10.20.0.1`) → **отвечает**, потому что
input с VLAN 20 до дропа не доходит (§ ниже).

Если нужен состав (кто стучался и куда), **над** дропом ставится отдельное
log-правило с ограничением:

```routeros
/ip firewall filter add chain=input action=log in-interface=ether1-WAN1 log-prefix="WAN-DROP " comment="halogen: log wan input" limit=6/1m place-before=[find where comment="halogen: drop input from WAN"]
/log print where message~"WAN-DROP"
/ip firewall filter remove [find where comment="halogen: log wan input"]
```

`limit` вешаем именно на log-правило, а не на дроп: по описанию свойства он
ограничивает число пакетов, которые правило **обрабатывает**, а излишек уходит
дальше по цепочке — на дропе это было бы «пропустить лишнее» (вывод из описания
свойства, живьём не проверяли и проверять на дропе нечем).

Регрессия по месту: `/ping 1.1.1.1` с роутера отвечает, `nslookup ai.dda2543.ru` из
LAN отвечает, WinBox открывается из `192.168.100.0/24` и `192.168.101.0/24` (из
`192.168.1.0/24` не обязан — подсеть в привязку `winbox` не попала, §4).

### Что показал реальный `chain=input` (замер 2026-12-20)

Дроп встал правилом №23 — условие порядка выполнено. Рядом в цепочке оказалось
немного неожиданного:

- **#0 `chain=input action=accept dst-address-list=40101`** — стоит выше **всего**,
  включая `established,related`. Что в листе `40101`, не смотрели: если там адрес
  роутера на WAN, правило принимает input с WAN в обход нашего дропа. Сверять
  первым: `/ip firewall address-list print where list=40101`.
- **#9–#11 `accept src-address=192.168.100.0/24` / `192.168.1.0/24` /
  `192.168.101.0/24`** — матчинг по **источнику**, без `in-interface`, и стоят выше
  дропа. Пакет с подделанным LAN-источником, пришедший с `ether1-WAN1`, уйдёт на
  accept, не дойдя до #23. Риск ровно тот, что пропускает провайдер: RFC 1918 с WAN
  обычно не идёт.
- **#19 `Allow DNS from LAN`** привязан к листу `LOCAL`, а не к LAN-интерфейсам:
  состав листа сверять вместе с привязкой `winbox`
  (`/interface list member print where list=LOCAL`) — попади WAN-интерфейс в
  `LOCAL`, `:53` открылся бы выше дропа.
- **#21, #22, #25, #26 — мёртвый код.** #21/#22 не срабатывали и раньше (лист `WAN`),
  #25/#26 теперь ниже #23 и для `ether1-WAN1` недостижимы, #2 — подмножество #23.
  Не удалены: править чужие правила без нужды дороже пользы.
- **Финального дропа в `input` нет** — несопоставленный пакет принимается политикой
  по умолчанию. #23 закрывает только WAN: `input` с VLAN 20 (`10.20.0.10`) и из
  туннеля `HWG` по-прежнему падает на default accept и попадает на сервисы роутера.
  Отдельный разговор, не этот шаг.

Отдельно, если роутеру выдан публичный IPv6: `/ip firewall filter` — только IPv4.
Смотреть `/ipv6 address print` и `/ipv6 firewall filter print`; при живом префиксе
и пустом фильтре v6-адреса сервисов остаются доступны, v4-дроп их не касается.

## 4b. Планировщик: окно на :80 под продление сертификата

Схема и разбор — `docs/admin-public.md` §3 (решение человека 2026-12-20). Смысл
в двух строках: сертификат Let's Encrypt живёт 90 дней, `certbot renew` берётся
его продлевать, когда осталось ≤30 дней, значит **окна должны повторяться чаще,
чем раз в 30 дней** — иначе полоса продления промахивается при некоторой дате
выпуска. Отсюда окна 1-го и 15-го каждого месяца (промежуток ≤17 дней), а не
«раз в 60 дней»: последний вариант даёт промежуток 59–62 дня и на нашей фазе
промахивается сразу (разбор с датами — §3.1 того же дока).

Сервер в 05:12 тех же дней запускает `make cert-renew`; сам `certbot renew` в
лишние окна завершается молча, ничего не продлевая.

Окно задают **две задачи планировщика**. Первая каждый день проверяет число и в
нужный день открывает :80, сама ждёт 15 минут и закрывает (`:delay` в одном
скрипте, чтобы окно не могло остаться шире задуманного); вторая страхует раз в
сутки. Условие дня обязано совпадать с серверным cron `12 5 1,15 * *` из
`docs/admin-public.md` §3 — иначе продление придёт в закрытый порт.

```routeros
/system scheduler add name=acme-window interval=1d start-time=05:10:00 policy=read,test,write,policy comment="halogen: ACME window" on-event=":local d [/system clock get date]; :local dy [:pick $d 8 10]; :if ($dy=\"01\" || $dy=\"15\") do={ /ip firewall nat enable [find comment=certbot-80]; :delay 900s; /ip firewall nat disable [find comment=certbot-80] }"

# страховка: каждый день, без условий. Если роутер перезагрузился внутри окна
# (между enable и :delay), правило закроется следующим заходом
/system scheduler add name=acme-window-off interval=1d start-time=05:25:00 policy=read,test,write,policy comment="halogen: ACME safety close" on-event="/ip firewall nat disable [find comment=certbot-80]"
```

**Как режется дата — и почему это сверяют до ввода, а не после.** Свойства
`date-format` в `/system clock` на этом роутере **нет**: замер 2026-12-20 —
`/system clock set` предлагает только `date`, `time`, `time-zone-autodetect` и
`time-zone-name`. Но из отсутствия `date-format` **не** следует `mmm/dd/yyyy`:
здесь дата в ISO, `/system clock get date` → `2026-12-20`; тот же замер —
`/system scheduler print detail` печатает `start-date=2026-06-07` и
`next-run=2026-12-21 04:00:00`. Значит **день лежит в `[:pick $d 8 10]`**,
месяц — в `[:pick $d 5 7]`. Прежняя версия этого раздела утверждала обратное
(`mmm/dd/yyyy`, день в `4 6`) — при таком индексе условие дня не истина
никогда: правило не открывается, ошибок нет, в логе пусто.

Формат сверяют перед вводом, одной командой (день берут такой, в котором оба
варианта читаются однозначно и не совпадают):

```routeros
:put [:pick [/system clock get date] 4 6]
```

`-1` → ISO, день в `8 10` — наш случай, замер 2026-12-20 (там же `8 10` → `20`
и `5 7` → `12`). Двузначное число → `mmm/dd/yyyy`, день в `4 6`, и листинг
выше правят под него.

**Листинг выше — по одной команде на строку, и это не косметика.**
Интерактивный терминал RouterOS не продолжает команду через `\`, а `\$d`
вместо `$d` ломает подстановку переменной: обе мины были в первой версии
листинга, и с любой из них команда не копируется в терминал.

Что ещё проверить на живом роутере (всё три — про то, что планировщик не
отвечает в терминал):

1. **Имена свойств.** На этом роутере v7 — `start-time` и `start-date` (замер
   2026-12-20); в v6 время старта называется `time-to-start`. Смотреть
   `/system scheduler print detail`.
2. **`policy`.** `enable`/`disable` правила firewall требует `write` в `policy`
   задачи; без него скрипт пишет «package requires write access» в `/log`, а не
   в терминал.
3. **Прогон вручную.** `/system scheduler run acme-window` срабатывает только в
   день 01 или 15, поэтому для проверки условие временно убирают: правило должно
   стать `disabled=no`, через 15 минут — снова `disabled=yes`. Смотреть
   `/ip firewall nat print where comment=certbot-80` и `/log print`.
   Отдельно сверить, что `run acme-window-off` выключает правило сразу.

Окно 15 минут (05:10 → 05:25) при продлении в 05:12 — запас на расхождение
часов роутера и сервера: оба должны быть на NTP, проверка —
`/system clock print` и `date` на хосте. Дешевле, чем проваленная валидация:
у Let's Encrypt лимит 5 неуспешных валидаций в час на домен.

## 5. Фильтрация forward

Новые правила должны стоять **выше** финального `accept` в цепочке `forward`
(в дефолтом конфиге RouterOS он последний) — используйте `place-before`.

На этом роутере финальный `accept` в `forward` — правило `;;; halogen-anchor`,
оно **безусловное**, и после него в цепочке ничего нет. Порядок наших правил
здесь функционально не виден: всё, что не отдропали правила выше (главное —
дроп сервера в `192.168.0.0/16`), якорь примет сам. Сверять порядок придётся
глазами, `print detail` — наружный ответ его не подтверждает.

```routeros
/ip firewall filter add chain=forward action=accept protocol=tcp in-interface=ether1-WAN \
    dst-address-list=srv-halogen dst-port=443,80 comment="публичный вход + ACME"
/ip firewall filter add chain=forward action=accept protocol=tcp in-interface=ether1-WAN \
    protocol=udp dst-address-list=srv-halogen dst-port=51820 comment="WireGuard снаружи" disabled=yes
/ip firewall filter add chain=forward action=accept protocol=tcp src-address-list=agents \
    dst-address-list=srv-halogen dst-port=51820 comment="агенты → WireGuard"
/ip firewall filter add chain=forward action=accept protocol=tcp src-address=192.168.1.10 \
    dst-address-list=srv-halogen dst-port=22 comment="admin ssh"
# единственное исключение из следующего дропа: push метрик на monitoring.dda.srv
/ip firewall filter add chain=forward action=accept protocol=tcp \
    src-address-list=srv-halogen dst-address=<MON_IP> dst-port=8428 \
    comment="halogen: metrics -> VM 8428"
/ip firewall filter add chain=forward action=drop src-address-list=srv-halogen \
    dst-address=192.168.1.0/24 comment="сервер не ходит в LAN"
```

Обратный трафик (ответы сервера агентам) проходит правилом
`established,related`, который в дефолтном конфиге стоит раньше.

**Дроп в бою шире листинга — и это уже ловило нас.** На роутере стоит
`dst-address=192.168.0.0/16`, а не `192.168.1.0/24`: под него попадают все сегменты
LAN, в том числе тот, где живёт `monitoring.dda.srv`. Из-за этого
`curl -m 5 http://<MON_IP>:8428/-/healthy` с halogen-хоста давал таймаут при
полностью исправном приёмнике (замер 2026-12-13): `/tool fetch` того же URL **с
самого роутера** отвечал `200`, потому что трафик роутера идёт через цепочку
`output`, а не `forward`. Маршрутизация между `vlan20-srv` и сетью Pi есть по
построению — обе сети на роутере прямые.

Отсюда два правила на такие исключения. **Точечность:** один адрес и один порт;
«разрешить VLAN 20 → LAN» отменило бы containment «сервер не ходит в LAN», а он в
числе доказанных ограничений (`CLAUDE.md` §1.2). **Проверка узости после вставки:**
`curl -m 5 http://<MON_IP>:8428/-/healthy` → `VictoriaMetrics is Healthy.`, а
`nc -vz -w3 <MON_IP> 3000` с хоста — по-прежнему таймаут (Grafana осталась закрытой,
значит дроп продолжает работать по остальным портам). Прогнано 2026-12-13:
`8428` → `VictoriaMetrics is Healthy.`, `3000` → таймаут.

Комментарии правил, которые потом читают через консоль роутера, лучше писать
латиницей: в выводе `print` кириллица теряется на кодировке терминала — наши
`;;; halogen: … LAN` в логах и скриншотах читаются как пробелы.

## 6. Проверка

```bash
# с ноутбука-агента (VLAN 10), до поднятого WG:
nc -vz 10.20.0.10 8731      # → refused/timeout: LLM API в LAN не светится
nc -vzu 10.20.0.10 51820    # → UDP «открыт» проверяется иначе: wg show должен показать handshake
# с любого устройства LAN:
nc -vz 10.20.0.10 22        # → refused/timeout (кроме машины администратора)
# снаружи (с мобильного интернета):
curl -sv --resolve ai.dda2543.ru:443:<публичный-IP> https://ai.dda2543.ru/ -o /dev/null
# сервер не видит LAN (на самом сервере):
ip route get 192.168.1.1    # через 10.20.0.1 — и должно быть закрыто файрволом роутера
```

Сам роутер, по VLAN 20:

```routeros
/interface bridge vlan print where vlan-ids~"20"
/ip arp print where address=10.20.0.10
```

Фильтр — `vlan-ids~"20"`, а **не** `vlan-id=20`: свойство списочное и называется
`vlan-ids`, поэтому `where vlan-id=20` даёт пустой вывод при живой записи (пусто —
не признак пропажи). ARP обязан быть `reachable`; `failed` — см. §7.

Итоговая проверка «зелёного» состояния — в `docs/server-test-checklist.md` §B/§E.

## 7. Типичные отказы

- **Пропала LAN после включения `vlan-filtering`** — не добавлены записи VLAN для
  существующих портов. Подключение по Serial/Winbox с порта вне бриджа,
  `vlan-filtering=no`, затем заново по §2.
- **ARP сервера в `failed`, хотя VLAN-таблица верная** (`current-tagged`
  показывает `bridge-LAN,ether2`) — `frame-types` не `admit-all` на порту аплинка
  или на самом бридже (§2b). Смотреть надо `frame-types`, а не записи VLAN: они при
  этой поломке выглядят безупречно.
- **Сервер после «перевода порта в VLAN 20» остался в прежней подсети** — на
  коммутаторе порт записан как `Trunk / PVID 1 / VLAN 20`, то есть тэгированное
  членство при PVID 1. Нужен access с PVID 20 (§2b).
- **`make cert` падает** — не проброшен :80 или на :80 что-то уже слушает
  (проверить `ss -ltnp | grep :80` на сервере).
- **`wg show` не показывает handshake** — правило `dst-port=51820` не попало в
  нужную цепочку/порядок, либо `Endpoint` в конфиге клиента указывает не туда.
- **Веб-интерфейс роутера стал недоступен с сервера** — так и задумано (drop
  сервер→LAN). Администрирование роутера — с машины из LAN.
