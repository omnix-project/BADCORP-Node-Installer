# BADCORP Node Installer

Интерактивный установщик/настройщик существующего Remnawave Node Docker Compose проекта для Ubuntu Server 22.04/24.04 LTS (amd64).

## Запуск с GitHub

Актуальная версия установщика находится в ветке main.

```bash
curl -fsSL https://raw.githubusercontent.com/omnix-project/BADCORP-Node-Installer/main/install.sh | sudo bash
```

Скрипт скачивается во временный файл намеренно: установщик интерактивный и читает ответы с терминала.

## Предварительные требования

- Ubuntu Server 22.04 или 24.04, amd64.
- Docker Engine и Docker Compose v2.
- Уже созданный Remnawave Node проект в /opt/remnanode.
- Файл /opt/remnanode/.env с непустым SECRET_KEY.
- Compose service называется remnanode, имеет container_name: remnanode, либо в Compose только один сервис.
- A-запись домена ноды указывает на этот сервер; входящий TCP/80 доступен для проверки Let's Encrypt.
- Порты Xray остаются TCP/443 и UDP/443; сайт Nginx будет доступен по HTTPS на TCP/8443.

## Что делает установщик

- Определяет текущий SSH-порт и добавляет разрешающее правило.
- Запрашивает домен ноды, email и IPv4/домен панели.
- Разрешает DNS панели в IPv4 и предлагает выбрать адрес или все найденные адреса.
- Устанавливает Nginx и получает Let's Encrypt сертификат.
- Размещает сайт из /opt/remnanode/website; TCP/80 перенаправляет HTTP-запросы на HTTPS-порт 8443 (https://домен:8443).
- Скачивает выбранную версию Xray Core с официального репозитория XTLS/Xray-core.
- Создаёт резервную копию Compose и добавляет bind mounts для Xray и TLS.
- Использует fullchain.pem и privkey.pem на хосте и в контейнере.
- Настраивает UFW: SSH, TCP/80, TCP/443 и UDP/443 для Xray, TCP/8443 для HTTPS-сайта, TCP/2222 только с IP панели.
- Предлагает дополнительные порты/диапазоны и протокол TCP, UDP или оба.
- При указании домена панели обновляет IPv4 правила TCP/2222 каждые пять минут.
- После продления сертификата копирует PEM-файлы и перезапускает Compose service remnanode.
- После настройки запускает Compose проект.

## Важно

Установщик сбрасывает существующие правила UFW после отдельного подтверждения. Он повторно открывает обнаруженный SSH-порт, TCP/80, TCP/443 и UDP/443 для Xray, TCP/8443 для HTTPS-сайта и TCP/2222 с адресов панели. Xray остаётся на TCP/443 и UDP/443; Nginx обслуживает сайт на TCP/8443, а запросы к HTTP-порту 80 перенаправляются на HTTPS-порт 8443. Убедись, что SSH-порт определён правильно и есть доступ к консоли сервера.

Дополнительные порты открываются для всех источников. Для домена панели обновление DNS правил может занимать до пяти минут. Если DNS временно не разрешается, последние сохранённые правила остаются.

Установщик не создаёт Node через API панели и не устанавливает исходный Compose-проект с нуля. Команды repair/update/uninstall пока не входят в MVP.

## Пути сертификатов

Хост:
- /opt/remnanode/configs/xray/ssl/fullchain.pem
- /opt/remnanode/configs/xray/ssl/privkey.pem

Контейнер:
- /var/lib/remnawave/configs/xray/ssl/fullchain.pem
- /var/lib/remnawave/configs/xray/ssl/privkey.pem

Пути в конфигурации Xray панели должны совпадать с контейнерными путями выше.
