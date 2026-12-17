# obla-node-starter

Три bash-утилиты для развёртывания ноды Remnawave на чистом Linux VPS.

## Что это

| Утилита | Версия | Команда после установки | Назначение |
|---|---|---|---|
| `remnanode.sh` | 5.0.0 | `remnanode` | RemnaNode (контейнер `remnawave/node`) и Xray-core, геоданные roscomvpn |
| `selfsteal.sh` | 3.1.1 | `selfsteal` | Сайт-маскировка для Xray Reality на Caddy или Nginx, сертификаты, шаблоны сайтов |
| `warp.sh` | 1.0.0 | `warp-manager` | Cloudflare WARP (через wgcf и WireGuard), готовые outbound для Xray, watchdog |

Репозиторий: https://github.com/celestialhq/obla-node-starter, ветка `main`.

## Требования

Скрипты рассчитаны на **чистый сервер**. Перенос установок, сделанных оригинальным
[remnawave-scripts](https://github.com/DigneZzZ/remnawave-scripts) или форком pius-pp, **не
поддерживается**: ставьте на чистую машину.

Общее для всех трёх:

- root (все команды, меняющие систему, проверяют `id -u` и отказываются работать без root);
- доступ к GitHub и к ресурсам, с которых скрипты скачивают зависимости (см. ниже);
- не менее 1 ГБ свободного места на `/` (проверяют `remnanode.sh` и `selfsteal.sh`).

Что нужно каждой утилите:

- **remnanode.sh**
  - Определение ОС и пакетного менеджера поддерживает: Ubuntu, Debian (`apt-get`), CentOS, AlmaLinux,
    Amazon Linux (`yum`), Fedora (`dnf`), Arch (`pacman`), openSUSE (`zypper`); на другой ОС установка
    прервётся с `Unsupported operating system`.
  - Если нет `curl` или Docker, скрипт ставит их сам (Docker через `get.docker.com`; на Amazon Linux
    через `yum`). Нужен плагин `docker compose` (или `docker-compose`).
  - Порт ноды по умолчанию 3000 (`--port`), он должен быть свободен.
- **selfsteal.sh**
  - Нужны `docker`, `docker compose` v2 и `curl`. Docker, если его нет, ставится через `get.docker.com`;
    `curl` скрипт сам не ставит.
  - Домен (например `reality.example.com`) должен иметь A-запись на IP сервера. Без `--force` скрипт
    проверяет DNS; с `--force` проверка пропускается.
  - Выпуск и продление сертификата идут по HTTP-01: **порт 80 должен быть свободен и доступен из
    интернета** (проверьте и файрвол хостера). Порт 443 принадлежит Xray, скрипт его не трогает.
  - Для сертификатов через acme.sh (Nginx без своего сертификата, или `--external-cert`) нужен cron:
    если `crontab` не найден, скрипт попробует поставить `cron`/`cronie` через `apt-get`, `dnf`, `yum`,
    `pacman` или `apk`. Обычному Caddy и установкам с `--ssl-cert` cron не нужен.
- **warp.sh**
  - Поддерживаемые ОС: Ubuntu, Debian, CentOS, RHEL, Rocky, AlmaLinux, Fedora; архитектуры amd64, arm64,
    armv7. На других ОС установка завершится ошибкой `Unsupported OS`.
  - Нужны `systemd`, `curl`, `wget`; `wireguard-tools` ставится автоматически (на EL8 дополнительно
    модуль ядра из ELRepo). Для работы watchdog нужен запущенный cron.
  - Скрипт скачивает `wgcf` через GitHub API и регистрируется в Cloudflare, поэтому нужен доступ к
    `api.github.com`, `github.com` и API Cloudflare. На время установки DNS временно подменяется и
    затем восстанавливается.

## Быстрый старт

Ниже `URL` это `https://raw.githubusercontent.com/celestialhq/obla-node-starter/main/<файл>`.
Первый аргумент `@` скрипты принимают и отбрасывают (формат совместим с оригинальными скриптами).

От root:

```bash
# RemnaNode
bash <(curl -Ls https://raw.githubusercontent.com/celestialhq/obla-node-starter/main/remnanode.sh) @ install

# Selfsteal (спросит, Nginx или Caddy; по умолчанию Nginx)
bash <(curl -Ls https://raw.githubusercontent.com/celestialhq/obla-node-starter/main/selfsteal.sh) @ install

# WARP
bash <(curl -Ls https://raw.githubusercontent.com/celestialhq/obla-node-starter/main/warp.sh) @ install-warp
```

Не от root:

- `sudo bash <(curl ...)` **не работает**: `sudo` закрывает дескриптор `/dev/fd/63`, будет ошибка
  `/dev/fd/63: No such file or directory` (проверено).
- `sudo bash -c "$(curl ...)" @ install` для `remnanode.sh` и `selfsteal.sh` тоже **не работает**: скрипт
  больше 128 КиБ, и Linux отвечает `Argument list too long` (проверено на Debian).

Поэтому либо станьте root (`sudo -i`) и запустите команду выше, либо скачайте файл и запустите его:

```bash
curl -fsSL https://raw.githubusercontent.com/celestialhq/obla-node-starter/main/remnanode.sh -o remnanode.sh
sudo bash remnanode.sh @ install
```

После установки в `/usr/local/bin` лежат команды `remnanode`, `selfsteal` и `warp-manager`
(`warp-manager` ставится при первой установке WARP или командой `install-script`).
Запуск без аргументов открывает интерактивное меню; `--help` показывает полную справку.

Типичный порядок для ноды с маскировкой: `remnanode install`, затем `selfsteal install`, затем при
необходимости `warp-manager install-warp`.

## RemnaNode

Каталоги: `/opt/remnanode` (compose и `.env`), `/var/lib/remnanode` (Xray и данные).
Образ: `ghcr.io/remnawave/node`, контейнер работает в `network_mode: host`.

### Установка

Интерактивно (спросит `SECRET_KEY` из панели, порт и нужны ли геоданные roscomvpn):

```bash
sudo remnanode install
```

Без вопросов (`--force`; `SECRET_KEY` без ключа `--secret-key` всё равно будет запрошен):

```bash
sudo remnanode install --force --secret-key="YOUR_SECRET_KEY"
sudo remnanode install -f --secret-key="YOUR_SECRET_KEY" --port=3001 --xray --roscomvpn
```

Флаги `install` (допустимы только с командой `install`, значения можно писать и через `=`):

| Флаг | Действие |
|---|---|
| `--force`, `-f` | не задавать вопросов; без `--port` порт 3000, Xray и roscomvpn не ставятся |
| `--secret-key KEY` | `SECRET_KEY` из панели (псевдонимы `--secret`, `--key`) |
| `--port PORT` | `NODE_PORT`, по умолчанию 3000 |
| `--xtls-port PORT` | устаревший `XTLS_API_PORT` (по умолчанию 61000; нода 2.8.0+ его игнорирует) |
| `--xray` / `--no-xray` | скачать Xray-core сейчас / пропустить (по умолчанию пропускается, позже: `core-update`) |
| `--roscomvpn` / `--no-roscomvpn` | установить геоданные roscomvpn с ежедневным обновлением / пропустить |
| `--name NAME` | своё имя установки (по умолчанию `remnanode`; также принимает `install-script`) |
| `--dev` | образ `remnawave/node:dev` |
| `--tag TAG` | зафиксировать точную версию образа ноды, например `--tag 3.4.1` (принимают `install` и `update`) |

С нодой 3.3.0 до 3.3.2 нужна панель 3.3.0+ (такие версии проверяют SNI); начиная с ноды 3.4.0
проверка отключена по умолчанию. При установке такой версии скрипт один раз попросит подтверждение.

### Основные команды

```text
install | uninstall | update | core-update | migrate
up | down | restart | status | logs
xray-log-out | xray-log-err | setup-logs
edit | edit-env | ports
enable-socket | enable-cert-volume | roscomvpn
auto-restart [enable|disable|status|test] [--hour H] [--minute M] [--schedule "CRON"]
install-script | uninstall-script | version | help | menu
```

`up`, `restart` и `logs` принимают `-n` (`--no-logs` / `--no-follow`): не показывать логи после запуска.

- `update` сначала обновляет сам скрипт (и перезапускает себя с теми же аргументами), затем образ ноды.
  `update --tag X` переключает ноду на указанную версию; закреплённая версия сама не обновляется.
- `core-update` показывает выбор версии Xray-core, скачивает бинарник в `/var/lib/remnanode/xray`,
  монтирует его в контейнер как `/usr/local/bin/xray` и перезапускает ноду.
- `enable-socket` добавляет в compose `/dev/shm`, чтобы Xray видел сокет `/dev/shm/nginx.sock` Nginx из
  selfsteal (при установке ноды это делается автоматически, если сокет уже есть).

### Геоданные roscomvpn

Файлы скачиваются из [hydraponique/roscomvpn-geoip](https://github.com/hydraponique/roscomvpn-geoip) и
[hydraponique/roscomvpn-geosite](https://github.com/hydraponique/roscomvpn-geosite) (последние релизы).

```bash
sudo remnanode install --roscomvpn   # при установке
sudo remnanode roscomvpn             # на уже установленной ноде (повторный запуск обновляет файлы)
```

| Что | Путь |
|---|---|
| Файлы на хосте | `/opt/remnawave/xray/share/geoip-roscomvpn.dat`, `/opt/remnawave/xray/share/geosite-roscomvpn.dat` |
| В контейнере (только чтение) | `/usr/local/bin/geoip-roscomvpn.dat`, `/usr/local/bin/geosite-roscomvpn.dat` |
| Скрипт обновления | `/opt/remnanode/update-roscomvpn-geodata.sh` |
| Cron | `/etc/cron.d/remnanode-roscomvpn-geodata`, каждый день в 04:17 от root |
| Лог | `/var/log/remnanode-roscomvpn-geodata.log` |

Скрипт обновления скачивает файл во временный, заменяет рабочий только при успешной загрузке и
оставляет прежнюю копию при ошибке. **Нода подхватывает новые файлы только после следующего перезапуска
Xray** (`sudo remnanode restart`), cron сам Xray не перезапускает.

В маршрутизации Xray на файлы ссылаются по имени через стандартный синтаксис `ext:` (этот синтаксис
принадлежит Xray, скрипт его не создаёт; доступные теги смотрите в репозиториях выше):

```json
"domain": ["ext:geosite-roscomvpn.dat:TAG"],
"ip":     ["ext:geoip-roscomvpn.dat:TAG"]
```

### Общий сертификат для trojan: enable-cert-volume

Монтирует каталог с `fullchain.crt` и `private.key` в контейнер ноды (только чтение) и пересоздаёт
контейнер:

```bash
sudo remnanode enable-cert-volume                                   # найдёт единственный сертификат в /opt/remnawave/shared-ssl/*/
sudo remnanode enable-cert-volume --cert-dir /opt/nginx-selfsteal/ssl
```

Внутри контейнера файлы доступны как `/etc/ssl/selfsteal/fullchain.crt` и
`/etc/ssl/selfsteal/private.key`. Если подходящих каталогов несколько, нужен явный `--cert-dir`.
Флаг `--cert-dir` допустим только с этой командой. Selfsteal с `--external-cert` вызывает её сам.

## Selfsteal

Ставит локальный HTTPS-сайт, на который Xray Reality отправляет «чужой» трафик. Файлы:
`/opt/caddy` (контейнер `caddy-selfsteal`) или `/opt/nginx-selfsteal` (контейнер `nginx-selfsteal`),
HTML в `html/` внутри каталога. Одновременно ставится только один сервер.

### Caddy или Nginx

- На чистом сервере без `--caddy`/`--nginx` установка в терминале спрашивает, какой сервер ставить
  (Enter = Nginx); с `--force` или без терминала берётся Nginx. Если сервер уже установлен, вопроса нет
  и он сохраняется; перейти с Caddy на Nginx: `sudo selfsteal --nginx install`.
- Почему Nginx по умолчанию: Reality отдаёт сканеру чужой трафик «как есть» на `target`, и сканер видит
  служебные кадры HTTP/2 этого сервера. У Caddy (Go) это `net/http2`, как у xray, а у Nginx настоящий
  почерк nginx. Настройки в Caddy для этого нет. При установке Caddy скрипт выводит предупреждение.
- `--nginx`: по умолчанию слушает Unix-сокет `/dev/shm/nginx.sock` (`--socket`); `--tcp` переключает
  на TCP-порт.
- `--caddy`: всегда TCP-порт, `--socket`/`--tcp` для Caddy игнорируются (с предупреждением).
  HTTP/3 выключен, включается `--h3` (`--quic`; с Nginx флаг игнорируется с предупреждением).
- HTTPS-порт по умолчанию 9443 (`--port`), слушает на `127.0.0.1`.

Что прописать в Xray Reality (`serverNames` = ваш домен):

| Режим | `target` | `xver` |
|---|---|---|
| Nginx, сокет (по умолчанию) | `/dev/shm/nginx.sock` | `1` |
| Nginx, `--tcp` | `127.0.0.1:9443` (ваш порт) | `1` |
| Caddy | `127.0.0.1:9443` (ваш порт) | `0` |

При установке Nginx в режиме сокета selfsteal добавляет `/dev/shm` в compose ноды (если нашёл
remnanode); вручную: `sudo remnanode enable-socket`.

### Установка

```bash
sudo selfsteal install                                                     # интерактивно
sudo selfsteal --nginx --force --domain reality.example.com install        # без вопросов
sudo selfsteal --nginx --force --domain reality.example.com --port 8443 --template 5 install
```

`--force` (`-f`) требует `--domain` и пропускает проверку DNS и все вопросы. **Если сайт уже
установлен, с `--force` он будет удалён вместе с каталогом (включая `html/`) и поставлен заново.**

| Флаг | Действие |
|---|---|
| `--domain D`, `--port N`, `--template N` | домен, порт, номер шаблона 1-11 |
| `--api-stub` | вместо сайта отдавать JSON с кодом 401 (`{"error":"unauthorized",...}`) по HTTPS; порт 80 редиректит на HTTPS (301) |
| `--no-randomize` | не менять шаблон при установке (по умолчанию он слегка уникализируется) |
| `--external-cert` / `--no-external-cert` | общий сертификат acme.sh для веб-сервера и ноды / отключить |
| `--remnanode-container NAME` | контейнер ноды, который перезапускается при продлении (по умолчанию `remnanode`) |
| `--staging` (`--test-cert`), `--acme-server CA` | тестовый CA Let's Encrypt / другой CA acme.sh |
| `--trojan-fallback`, `--trojan-fallback-port N`, `--no-trojan-fallback` | сайт для fallback trojan (порт по умолчанию 7077) |
| `--ssl-cert FILE --ssl-key FILE` | свой сертификат (нужны оба) |
| `--acme-port` | устарел, игнорируется |

Опции вида `--debug` и `--source URL` (URL на `selfsteal.sh`) нужно ставить первыми в строке, до
остальных флагов.

Порт 80 всегда отвечает редиректом `301` на `https://` (и в режиме сайта, и с `--api-stub`), кроме пути
`/.well-known/acme-challenge/` для выпуска сертификата. Ответ 204/401/404 на голом HTTP выдаёт сайт,
поднятый «для вида».

### Hysteria2 рядом с VLESS Reality на порту 443

Нужны и TCP, и UDP 443. Инбаунд Hysteria2 создаётся в панели, selfsteal его не ставит. Без маскировки
Hysteria2 на UDP 443 отвечает на HTTP/3-запрос сканера кодом 404 вместо сайта. Есть два варианта, вместе
их не включают. Начните с `masquerade`; `salamander` берите, если он проходит у вашего провайдера.

| | `masquerade` | `salamander` |
|---|---|---|
| Что видит сканер | тот же сайт по HTTP/3, но с параметрами QUIC, как у прокси (DATAGRAM, большие окна) | ничего, сервер не отвечает |
| Как выглядит трафик | обычный QUIC | неопознанный UDP, провайдер может его резать |

**Вариант 1: masquerade.** Нужны сайт из `--trojan-fallback` (порт по умолчанию 7077) и тот же
сертификат, что у TCP-сайта (например из `--external-cert`). Полный инбаунд (формат проверен на Xray
26.11.9):

```json
{
  "port": 443,
  "protocol": "hysteria",
  "settings": { "version": 2, "users": [] },
  "streamSettings": {
    "network": "hysteria",
    "security": "tls",
    "tlsSettings": {
      "alpn": ["h3"],
      "certificates": [
        { "certificateFile": "/etc/ssl/selfsteal/fullchain.crt", "keyFile": "/etc/ssl/selfsteal/private.key" }
      ]
    },
    "hysteriaSettings": {
      "version": 2,
      "masquerade": { "type": "proxy", "url": "http://127.0.0.1:7077" }
    }
  }
}
```

**Вариант 2: salamander.** В том же инбаунде уберите `masquerade` и добавьте в `streamSettings`:

```json
"finalmask": { "udp": [ { "type": "salamander", "settings": { "password": "<случайный>" } } ] }
```

Пароль: `openssl rand -hex 16`. Поле Final Mask у хоста в Remnawave оставьте пустым: маска возьмётся из
инбаунда. Если заполняете его, вставляйте только внутренний объект `{ "udp": [ ... ] }`, без
`"finalmask"`. После изменения клиентам нужно обновить подписку.

Проверяйте `salamander` обычным трафиком, а не только пингом в клиенте: бывает, что пинг проходит, а сайты
не открываются. Тогда вернитесь к `masquerade`.

Если Hysteria2 не используется, на UDP 443 не должно ничего слушать.

### Шаблоны

Одиннадцать готовых сайтов из каталога `sni-templates/` этого репозитория (скачиваются при установке):
10gag, Convertit, Converter, Downloader, FileCloud, Games-site, ModManager, SpeedTest, YouTube и две
страницы ошибки 503. Без `--template` выбирается случайный. Сменить позже: `sudo selfsteal template`
(выбор номера, `r` случайный, `v` показать текущий). В режиме `--api-stub` шаблоны не используются.

### Общий сертификат acme.sh для trojan (`--external-cert`)

Один сертификат используется и веб-сервером, и нодой (trojan/TLS-инбаунды читают его как файл).

```bash
# сначала проверить на тестовом CA, потом без --staging
sudo selfsteal --external-cert --staging --force --domain reality.example.com install
sudo selfsteal --external-cert --force --domain reality.example.com install
```

| Что | Путь |
|---|---|
| Caddy: на хосте | `/opt/remnawave/shared-ssl/reality.example.com/fullchain.crt` и `private.key` |
| Nginx: на хосте | `/opt/nginx-selfsteal/ssl/fullchain.crt` и `private.key` |
| В контейнере ноды | `/etc/ssl/selfsteal/fullchain.crt` и `/etc/ssl/selfsteal/private.key` |

После установки selfsteal сам вызывает `remnanode enable-cert-volume --cert-dir ...` (если `remnanode`
установлен, иначе выведет команду для ручного запуска). В trojan-инбаунде панели укажите внутренние пути
из таблицы (`certificateFile` / `keyFile`).

Для Nginx при `--external-cert` сертификат и так выпускает acme.sh, режим добавляет только общий доступ
для ноды и перезапуск ноды после продления. `--external-cert` нельзя сочетать с `--ssl-cert`.

### Fallback для trojan

`--trojan-fallback` (или `--trojan-fallback-port N`) добавляет сайт на **обычном HTTP** на
`127.0.0.1:7077` (HTTP/1.1 и h2c): trojan сам терминирует TLS, поэтому его `fallbacks` должен вести на
HTTP, а не на HTTPS-сайт selfsteal. После установки скрипт покажет, что добавить в `settings`
trojan-инбаунда в панели:

```json
"fallbacks": [ { "dest": "127.0.0.1:7077" } ]
```

Порт не должен совпадать с 80, 443 и HTTPS-портом selfsteal.

### Свой сертификат

`--ssl-cert /path/fullchain.crt --ssl-key /path/private.key` копирует файлы в `ssl/` каталога
установки (`/opt/caddy/ssl` или `/opt/nginx-selfsteal/ssl`). Продлением такого сертификата скрипт не
занимается: замените файлы и выполните `sudo selfsteal restart`.

### Команды

```text
install | up | down | restart | status | logs | logs-size | clean-logs
edit | template | uninstall | menu | guide
renew-ssl | reissue-cert | update
```

## Сертификаты и продление

Скрипт не использует перенаправление портов и не трогает порт 443.

- **Nginx** (без `--ssl-cert`) и любой сервер с **`--external-cert`**: сертификат выпускает acme.sh
  (Let's Encrypt, `--staging` для теста) методом HTTP-01 через webroot `html/.well-known/acme-challenge`
  в каталоге установки. Этот каталог отдаёт сам Caddy/Nginx на порту 80. Установка идёт так: веб-сервер
  стартует с временным самоподписанным сертификатом, затем скрипт проверяет, что порт 80 действительно
  отдаёт webroot, и запрашивает настоящий сертификат. Если выпустить его не удалось, установка с
  `--external-cert` откатывается, а обычная установка Nginx остаётся на временном сертификате только при
  `--force` или явном согласии.
- **Caddy без `--external-cert`**: сертификат получает и продлевает сам Caddy (встроенный ACME), порт 80
  и DNS нужны так же; acme.sh и cron не используются.
- **Продление** acme.sh делает собственным cron-заданием `acme.sh --cron --home "/root/.acme.sh"` в
  crontab root; скрипт устанавливает его при установке (проверка: `sudo crontab -l | grep acme.sh`).
  После продления выполняется перезагрузка: для Nginx `nginx -s reload` (при ошибке перезапуск
  контейнера), для Caddy перезапуск контейнера; в режиме `--external-cert` дополнительно перезапускается
  контейнер ноды (`--remnanode-container`).
- **Принудительно сейчас**: `sudo selfsteal renew-ssl` или `sudo selfsteal reissue-cert` (`-f` без
  подтверждения). Лимит Let's Encrypt на дубликаты около 5 в неделю, поэтому команда спрашивает
  подтверждение. Для Caddy без `--external-cert` это принудительный перевыпуск сертификата Caddy.
- Ошибки выпуска чаще всего: домен не указывает на сервер, порт 80 закрыт файрволом или занят другим
  сервисом, превышен лимит Let's Encrypt.

## WARP

Устанавливает Cloudflare WARP как WireGuard-интерфейс `warp` (сервис `wg-quick@warp`, конфиг
`/etc/wireguard/warp.conf`; `Table = off`, поэтому маршрут по умолчанию и SSH не затрагиваются) и
готовит outbound для Xray. Tor не поддерживается.

```bash
sudo warp-manager install-warp
sudo warp-manager install-warp --license 1a2b3c4d-5e6f7g8h-9i0j1k2l    # сразу WARP+
```

| Команда | Действие |
|---|---|
| `install-warp`, `install-warp-force` (`install-warp --force`) | установка / переустановка |
| `start-warp`, `stop-warp`, `restart-warp` | управление сервисом |
| `status`, `test`, `logs [warp]`, `warp-memory`, `system-info` | состояние и диагностика |
| `warp-plus KEY` | включить лицензионный ключ WARP+ на установленном WARP (ключ также можно передать как `--license KEY`) |
| `watchdog-on`, `watchdog-off` | включить / выключить watchdog |
| `regen-warp-xray` | пересоздать outbound для Xray и пересчитать `reserved` |
| `xray-examples` | показать примеры конфигурации Xray |
| `remove-warp` (`--yes`) | удалить WARP (спросит подтверждение; без терминала нужен `--yes`) |
| `install-script`, `uninstall-script`, `self-update`, `check-updates`, `version` | управление самим скриптом |

**Watchdog** ставится вместе с WARP: cron-задание `/etc/cron.d/warp-manager-watchdog` каждые 5 минут
запускает `/opt/warp-manager/warp-watchdog.sh`, который перезапускает `wg-quick@warp`, если сервис
остановлен, handshake устарел или нет трафика (лог `/var/log/warp-manager-watchdog.log`).

**Лицензионный ключ WARP+** имеет вид `XXXXXXXX-XXXXXXXX-XXXXXXXX`; при установке его можно передать
флагом `--license` или переменной окружения `WARP_LICENSE_KEY`. Если Cloudflare ключ не принял, скрипт
продолжит с бесплатным аккаунтом.

**Outbound для Xray.** При установке создаются два готовых фрагмента с тегом `warp` (вставляйте только
один):

- `/etc/wireguard/warp-xray-outbound.json`: встроенный `wireguard`-outbound с вашими ключами. Работает
  везде, в том числе в Docker; в Xray должен лежать как обычный outbound.
- `/etc/wireguard/warp-sockopt-outbound.json`: `freedom` с привязкой к интерфейсу `warp`. Быстрее, но
  Xray должен видеть интерфейс хоста. Нода, установленная `remnanode.sh`, работает в
  `network_mode: host`, поэтому подходит.

Дальше в маршрутизации Xray направьте нужный трафик в `outboundTag: "warp"`. Примеры правил:
`sudo warp-manager xray-examples`. Файл с ключом создаётся с правами 600.

## Обновление скриптов

| Утилита | Команда |
|---|---|
| remnanode | `sudo remnanode update` (обновляет скрипт автоматически и затем ноду); только скрипт: `sudo remnanode install-script` |
| selfsteal | `sudo selfsteal update` (сравнивает версии, спрашивает подтверждение, показывает версию Nginx). Заменяется только скрипт; конфиг веб-сервера (порт 80, сервер по умолчанию) пересоздаётся переустановкой |
| warp-manager | `sudo warp-manager self-update`; проверить: `sudo warp-manager check-updates` |

`remnanode` скачивает скрипт с `raw.githubusercontent.com`, при недоступности пробует зеркала jsDelivr,
`install-script --source URL` позволяет указать свой URL (на `remnanode.sh`).

## Тесты

Наборы тестов лежат в `tests/` и не запускают реальные контейнеры. На Windows и macOS запускайте их в
контейнере:

```bash
bash tests/run-in-docker.sh      # все наборы в контейнере Debian (нужен Docker)
bash tests/run-tests.sh          # все наборы на Linux-хосте
```

Подробности: [tests/README.md](tests/README.md).

## Лицензия и благодарности

Лицензия MIT, см. [LICENSE](LICENSE).

- Основа: [remnawave-scripts](https://github.com/DigneZzZ/remnawave-scripts) автора DigneZzZ.
- Поддержка внешнего сертификата (`--external-cert`), заглушка API (`--api-stub`) и геоданные roscomvpn
  первоначально появились в форке pius-pp/remnawave-scripts.
- Геоданные roscomvpn: [hydraponique/roscomvpn-geoip](https://github.com/hydraponique/roscomvpn-geoip) и
  [hydraponique/roscomvpn-geosite](https://github.com/hydraponique/roscomvpn-geosite).
- Шаблоны сайтов в `sni-templates/`: [SmallPoppa/sni-templates](https://github.com/SmallPoppa/sni-templates)
  (автор [@SmallPoppa](https://github.com/SmallPoppa); по описанию автора, шаблоны созданы с помощью
  ИИ-инструментов и распространяются свободно, см. `sni-templates/README-templates.md`).
- Xray-core: [XTLS/Xray-core](https://github.com/XTLS/Xray-core); WARP-профиль создаётся через
  [ViRb3/wgcf](https://github.com/ViRb3/wgcf).
