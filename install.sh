#!/usr/bin/env bash
set -Eeuo pipefail
BASE=/opt/remnanode
SSL=$BASE/configs/xray/ssl
WEB=$BASE/website
STATE=/var/lib/badcorp-node-installer
HOOK=/etc/letsencrypt/renewal-hooks/deploy/remnanode-copy-certs.sh
info(){ echo "[ИНФО] $*"; }
ok(){ echo "[ГОТОВО] $*"; }
die(){ echo "[ОШИБКА] $*" >&2; exit 1; }
ask(){ local v default="${!2-}"; if [[ -n "$default" ]]; then read -r -p "$1 [$default]: " v </dev/tty; else read -r -p "$1 " v </dev/tty; fi; [[ -n "$v" ]] || v="$default"; printf -v "$2" '%s' "$v"; }
SETTINGS="$STATE/settings"
load_settings(){
 [[ -f "$SETTINGS" ]] || return 0
 chmod 600 "$SETTINGS" 2>/dev/null || true
 while IFS='=' read -r key value; do
  case "$key" in
   NODE_DOMAIN|CERT_EMAIL|PANEL|XRAY_VERSION|EXTRA) printf -v "$key" '%s' "$value" ;;
  esac
 done < "$SETTINGS"
 info "Найдены сохранённые настройки. Нажмите Enter, чтобы использовать прежнее значение."
}
save_settings(){
 (
  umask 077
  {
   printf 'NODE_DOMAIN=%s\n' "${NODE_DOMAIN:-}"
   printf 'CERT_EMAIL=%s\n' "${CERT_EMAIL:-}"
   printf 'PANEL=%s\n' "${PANEL:-}"
   printf 'XRAY_VERSION=%s\n' "${XRAY_VERSION:-}"
   printf 'EXTRA=%s\n' "${EXTRA:-}"
  } > "$SETTINGS"
  chmod 600 "$SETTINGS"
 )
}
yesno(){ local v; read -r -p "$1 [y/N]: " v </dev/tty; [[ "$v" =~ ^([yY]|[дД]) ]]; }

[[ "$EUID" -eq 0 ]] || die "Запустите: sudo bash install.sh"
. /etc/os-release
[[ "$ID" == ubuntu && ( "$VERSION_ID" == 22.04 || "$VERSION_ID" == 24.04 ) ]] || die "Поддерживаются только Ubuntu 22.04/24.04."
[[ "$(dpkg --print-architecture)" == amd64 ]] || die "Поддерживается только архитектура amd64."
[[ -d "$BASE" ]] || die "Не найден существующий проект в /opt/remnanode."
COMPOSE="$BASE/docker-compose.yml"
[[ -f "$COMPOSE" ]] || COMPOSE="$BASE/compose.yaml"
[[ -f "$COMPOSE" ]] || COMPOSE="$BASE/compose.yml"
[[ -f "$COMPOSE" ]] || die "Не найден файл Docker Compose."

mkdir -p "$STATE"
load_settings
SSH_PORT="$(sshd -T 2>/dev/null | awk '$1=="port" && !found {port=$2; found=1} END {if (found) print port}')"
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] || SSH_PORT=22
info "Обнаружен SSH-порт: $SSH_PORT"
ask "Домен ноды (A-запись должна указывать на этот сервер):" NODE_DOMAIN
[[ "$NODE_DOMAIN" =~ ^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}$ ]] || die "Некорректный домен ноды."
XRAY_SNI="sn.${NODE_DOMAIN}"
ask "Электронная почта для сертификата Let’s Encrypt:" CERT_EMAIL
[[ "$CERT_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "Некорректный адрес электронной почты."
ask "IPv4-адрес или домен панели Remnawave:" PANEL
if [[ "$PANEL" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
 python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$PANEL" || die "Некорректный IPv4-адрес."
 PANEL_IPS="$PANEL"
else
 PANEL_IPS="$(getent ahostsv4 "$PANEL" | awk '{print $1}' | sort -u)"
 [[ -n "$PANEL_IPS" ]] || die "Для домена панели не найдены IPv4-адреса."
 if [[ "$(printf '%s\n' "$PANEL_IPS" | wc -l)" -gt 1 ]]; then
  echo "Найдены A-записи панели:"; printf '%s\n' "$PANEL_IPS" | nl -w2 -s') '
  ask "Выберите номер адреса или 0 для всех:" PICK
  if [[ "$PICK" != 0 ]]; then PANEL_IPS="$(printf '%s\n' "$PANEL_IPS" | sed -n "${PICK}p")"; [[ -n "$PANEL_IPS" ]] || die "Неверный выбор."; fi
 fi
fi
ask "Версия Xray Core (например, 26.7.28):" XRAY_VERSION
[[ "$XRAY_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Некорректный номер версии Xray."
save_settings
ok "Настройки сохранены в $SETTINGS."

# TCP/443 должен быть свободен для Nginx. UDP/443 остаётся за Xray.
TCP443_LISTENERS="$(ss -lntpH 'sport = :443' 2>/dev/null || true)"
if [[ -n "$TCP443_LISTENERS" && "$TCP443_LISTENERS" != *nginx* ]]; then
 echo "Порт TCP/443 сейчас занят:"
 echo "$TCP443_LISTENERS"
 echo "Сначала измени в панели Remnawave TCP-порт входящего Xray на 8443."
 echo "UDP-порт 443 не меняй."
 die "Освободи TCP/443 для сайта и запусти установщик повторно."
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y curl unzip nginx libnginx-mod-stream certbot ufw dnsutils openssl python3-yaml
docker compose version >/dev/null 2>&1 || die "Требуется Docker Compose версии 2."
# Определяем публичный IPv4 сервера и ждём, пока DNS домена укажет именно на него.
SERVER_IPV4="$(curl -4fsS --max-time 15 https://api.ipify.org 2>/dev/null || curl -4fsS --max-time 15 https://checkip.amazonaws.com 2>/dev/null || true)"
SERVER_IPV4="$(echo "$SERVER_IPV4" | tr -d '[:space:]')"
python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$SERVER_IPV4" 2>/dev/null || die "Не удалось определить публичный IPv4 этого сервера."
info "Публичный IPv4 сервера: $SERVER_IPV4"
info "Проверяю A-записи $NODE_DOMAIN и $XRAY_SNI. Обе должны указывать на $SERVER_IPV4."
while true; do
 DNS_OK=1
 for domain in "$NODE_DOMAIN" "$XRAY_SNI"; do
  DNS_A="$(dig +time=5 +tries=1 +short A "$domain" 2>/dev/null | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}; trap 'rm -rf "$TMP"' EXIT
curl -fL --retry 3 "https://github.com/XTLS/Xray-core/releases/download/v$XRAY_VERSION/Xray-linux-64.zip" -o "$TMP/xray.zip"
unzip -oq "$TMP/xray.zip" xray -d "$TMP"
install -m 0755 "$TMP/xray" "$BASE/xray-core"
XRAY_INFO="$("$BASE/xray-core" version)"
echo "$XRAY_INFO" | sed -n '1p'

mkdir -p "$WEB" "$SSL"
[[ -f "$WEB/index.html" ]] || echo '<h1>Сайт работает</h1><p>Поместите файлы сайта в каталог /opt/remnanode/website.</p>' >"$WEB/index.html"
# Nginx (www-data) must be able to traverse directories and read static files.
# Do not change ownership; ensure all website directories/files are readable.
find "$WEB" -type d -exec chmod 0755 {} +
find "$WEB" -type f -exec chmod 0644 {} +
cat >/etc/nginx/sites-available/remnanode-site <<NGINX
server {
 listen 80;
 server_name $NODE_DOMAIN $XRAY_SNI;
 location /.well-known/acme-challenge/ { root /var/www/html; }
 location / { return 301 https:\$host\$request_uri; }
}
NGINX
ln -sfn /etc/nginx/sites-available/remnanode-site /etc/nginx/sites-enabled/remnanode-site
rm -f /etc/nginx/sites-enabled/default
nginx -t && systemctl enable --now nginx
install -m 0644 "/etc/letsencrypt/live/$NODE_DOMAIN/fullchain.pem" "$SSL/fullchain.pem"
install -m 0640 "/etc/letsencrypt/live/$NODE_DOMAIN/privkey.pem" "$SSL/privkey.pem"
chown root:root "$SSL/fullchain.pem" "$SSL/privkey.pem"

cp -a "$COMPOSE" "$COMPOSE.bak.$(date +%Y%m%d-%H%M%S)"
python3 - "$COMPOSE" "$BASE/xray-core" "$SSL" "$STATE/compose-service" <<'PY'
import sys,yaml
p,x,s,state=sys.argv[1:]
with open(p,encoding="utf-8") as f: d=yaml.safe_load(f) or {}
sv=d.get("services",{})
m=[k for k,v in sv.items() if k=="remnanode" or (isinstance(v,dict) and v.get("container_name")=="remnanode")]
if len(m)==1: n=m[0]
elif len(sv)==1: n=next(iter(sv))
else: raise SystemExit("Не удалось определить сервис Node. Назовите его remnanode или задайте container_name.")
v=sv[n].setdefault("volumes",[])
if not isinstance(v,list): raise SystemExit("Параметр volumes сервиса Node должен быть YAML-списком.")
for item in [s+":/var/lib/remnawave/configs/xray/ssl:ro",x+":/usr/local/bin/xray:ro"]:
 t=item.split(":")[1]
 v[:]=[z for z in v if not (isinstance(z,str) and len(z.split(":"))>1 and z.split(":")[1]==t)]
 v.append(item)
with open(p,"w",encoding="utf-8") as f: yaml.safe_dump(d,f,sort_keys=False,allow_unicode=True)
with open(state,"w",encoding="utf-8") as f: f.write(n+"\n")
print("Сервис Compose:",n)
PY

echo "Текущие правила UFW будут сброшены. Будут разрешены SSH $SSH_PORT, TCP 80/443, UDP 443 и TCP 2222 только с IP-адресов панели. TCP/8443 останется закрытым извне."
yesno "Продолжить настройку межсетевого экрана?" || die "Настройка межсетевого экрана отменена пользователем."
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow "$SSH_PORT/tcp" comment 'BADCORP SSH'
ufw allow 80/tcp comment 'BADCORP HTTP'
ufw allow 443/tcp comment 'BADCORP HTTPS site'
ufw allow 443/udp comment 'BADCORP Xray UDP'
while IFS= read -r ip; do [[ -n "$ip" ]] && ufw allow from "$ip" to any port 2222 proto tcp comment 'BADCORP panel'; done <<<"$PANEL_IPS"
ufw --force enable

ask "Дополнительные порты/диапазоны через запятую (например, 8080,9000-9010); Enter — пропустить:" EXTRA
save_settings
if [[ -n "$EXTRA" ]]; then
 IFS=',' read -ra PORTS <<<"$EXTRA"
 for port in "${PORTS[@]}"; do
  port="$(echo "$port" | tr -d ' ')"
  [[ "$port" =~ ^[0-9]+(-[0-9]+)?$ ]] || die "Некорректный порт: $port"
  start="${port%-*}"; end="${port#*-}"; [[ "$port" == *-* ]] || end="$start"
  (( start>=1 && end<=65535 && start<=end && end-start<=1000 )) || die "Некорректный диапазон портов: $port"
  ask "Протокол для $port (tcp/udp/both):" proto; proto="${proto,,}"
  [[ "$proto" == tcp || "$proto" == udp || "$proto" == both ]] || die "Укажите tcp, udp или both."
  yesno "Открыть $port/$proto для всех IP-адресов?" || continue
  [[ "$proto" == tcp || "$proto" == both ]] && ufw allow "$port/tcp" comment 'BADCORP extra'
  [[ "$proto" == udp || "$proto" == both ]] && ufw allow "$port/udp" comment 'BADCORP extra'
 done
fi

if ! [[ "$PANEL" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
 echo "$PANEL" >/etc/badcorp-panel-domain
 cat >/usr/local/sbin/badcorp-panel-firewall-refresh <<'REFRESH'
#!/usr/bin/env bash
set -euo pipefail
domain="$(cat /etc/badcorp-panel-domain)"
state=/var/lib/badcorp-node-installer/panel-ips
new="$(getent ahostsv4 "$domain" | awk '{print $1}' | sort -u)"
[[ -n "$new" ]] || exit 0
old="$(cat "$state" 2>/dev/null || true)"
while IFS= read -r ip; do
 [[ -n "$ip" ]] || continue
 grep -Fxq "$ip" <<<"$new" || ufw --force delete allow from "$ip" to any port 2222 proto tcp >/dev/null 2>&1 || true
done <<<"$old"
while IFS= read -r ip; do [[ -n "$ip" ]] && ufw allow from "$ip" to any port 2222 proto tcp comment 'BADCORP panel' >/dev/null; done <<<"$new"
printf '%s\n' "$new" >"$state"
REFRESH
 chmod 0755 /usr/local/sbin/badcorp-panel-firewall-refresh
 cat >/etc/systemd/system/badcorp-panel-firewall-refresh.service <<'UNIT'
[Unit]
Description=Refresh BADCORP panel firewall addresses
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/badcorp-panel-firewall-refresh
UNIT
 cat >/etc/systemd/system/badcorp-panel-firewall-refresh.timer <<'UNIT'
[Unit]
Description=Refresh BADCORP panel DNS every five minutes
[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
Persistent=true
[Install]
WantedBy=timers.target
UNIT
 printf '%s\n' "$PANEL_IPS" >"$STATE/panel-ips"
 systemctl daemon-reload && systemctl enable --now badcorp-panel-firewall-refresh.timer
fi

mkdir -p "$(dirname "$HOOK")"
cat >"$HOOK" <<'HOOK'
#!/usr/bin/env bash
set -Eeuo pipefail
src="${RENEWED_LINEAGE:?}"
dst="/opt/remnanode/configs/xray/ssl"
install -d -m 0755 "$dst"
tmp="$(mktemp -d "$dst/.certs.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
install -m 0644 "$src/fullchain.pem" "$tmp/fullchain.pem"
install -m 0640 "$src/privkey.pem" "$tmp/privkey.pem"
chown root:root "$tmp/fullchain.pem" "$tmp/privkey.pem"
mv -f "$tmp/fullchain.pem" "$dst/fullchain.pem"
mv -f "$tmp/privkey.pem" "$dst/privkey.pem"
cd /opt/remnanode
service="$(cat /var/lib/badcorp-node-installer/compose-service)"
docker compose restart "$service"
systemctl reload nginx
HOOK
chmod 0755 "$HOOK"
cd "$BASE"
docker compose config >/dev/null
docker compose up -d
docker compose ps
echo
echo "============================================================"
echo "  УСТАНОВКА BADCORP NODE УСПЕШНО ЗАВЕРШЕНА!"
echo "============================================================"
echo "Сайт:       https://$NODE_DOMAIN"
echo "HTTP:       порт 80 (перенаправление на HTTPS:443)"
echo "Xray TCP:   внутренний порт 8443 (внешний TCP/8443 закрыт; вход через SNI на TCP/443)"
echo "Xray UDP:   порт 443"
echo "Сайт:       $WEB"
echo "Сертификат: $SSL/fullchain.pem"
echo "Ключ:       $SSL/privkey.pem"
echo "============================================================"
ok "Все этапы установщика выполнены успешно."
 | sort -u || true)"
  if [[ "$DNS_A" != "$SERVER_IPV4" || "$(printf '%s\n' "$DNS_A" | grep -c .)" -ne 1 ]]; then
   DNS_OK=0
   echo "$domain — обнаружено: ${DNS_A:-A-запись не найдена}; ожидается $SERVER_IPV4"
  else
   ok "$domain → $SERVER_IPV4"
  fi
 done
 [[ "$DNS_OK" -eq 1 ]] && break
 echo "Ожидаем правильные DNS A-записи. Повторная проверка через 30 секунд. Для отмены нажмите Ctrl+C."
 sleep 30
done
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
curl -fL --retry 3 "https://github.com/XTLS/Xray-core/releases/download/v$XRAY_VERSION/Xray-linux-64.zip" -o "$TMP/xray.zip"
unzip -oq "$TMP/xray.zip" xray -d "$TMP"
install -m 0755 "$TMP/xray" "$BASE/xray-core"
XRAY_INFO="$("$BASE/xray-core" version)"
echo "$XRAY_INFO" | sed -n '1p'

mkdir -p "$WEB" "$SSL"
[[ -f "$WEB/index.html" ]] || echo '<h1>Сайт работает</h1><p>Поместите файлы сайта в каталог /opt/remnanode/website.</p>' >"$WEB/index.html"
# Nginx (www-data) must be able to traverse directories and read static files.
# Do not change ownership; ensure all website directories/files are readable.
find "$WEB" -type d -exec chmod 0755 {} +
find "$WEB" -type f -exec chmod 0644 {} +
cat >/etc/nginx/sites-available/remnanode-site <<NGINX
server {
 listen 80;
 server_name $NODE_DOMAIN;
 location /.well-known/acme-challenge/ { root /var/www/html; }
 location / { return 301 https://\$host\$request_uri; }
}
NGINX
ln -sfn /etc/nginx/sites-available/remnanode-site /etc/nginx/sites-enabled/remnanode-site
rm -f /etc/nginx/sites-enabled/default
nginx -t && systemctl enable --now nginx
# Ensure the HTTP-01 ACME challenge is reachable on inbound TCP/80.
ensure_acme_http_port() {
 info "Проверяю доступность TCP/80 для получения сертификата Let's Encrypt..."

 # Nginx must have an active listener on TCP/80.
 if ! ss -lntH 'sport = :80' 2>/dev/null | grep -q LISTEN; then
  info "Nginx не слушает TCP/80. Проверяю конфигурацию и запускаю Nginx..."
  nginx -t || die "Конфигурация Nginx некорректна; невозможно открыть TCP/80."
  systemctl enable --now nginx || die "Не удалось запустить Nginx."
  systemctl reload nginx || die "Не удалось применить конфигурацию Nginx."
 fi
 ss -lntH 'sport = :80' 2>/dev/null | grep -q LISTEN || die "TCP/80 не прослушивается Nginx. Сертификат получить невозможно."

 # Add an allow rule. This is safe both when UFW is active and inactive.
 ufw allow 80/tcp comment 'BADCORP ACME HTTP-01' >/dev/null || die "Не удалось добавить разрешающее правило UFW для TCP/80."

 local ufw_state
 ufw_state="$(ufw status 2>/dev/null || true)"
 if grep -q "Status: active" <<<"$ufw_state"; then
  if ! grep -Eq '^80/tcp[[:space:]]+ALLOW IN([[:space:]]|$)' <<<"$ufw_state"; then
   ufw status numbered || true
   die "UFW активен, но разрешение входящего TCP/80 не подтверждено."
  fi
  ok "UFW разрешает входящий TCP/80."
 else
  info "UFW неактивен: правило TCP/80 добавлено и будет применено при включении UFW."
 fi

 ok "Nginx слушает TCP/80; локальная проверка порта для ACME пройдена."
 info "Для HTTP-01 также требуется разрешить входящий TCP/80 во внешнем firewall/панели провайдера, если он используется."
}
ensure_acme_http_port
CERT_DIR="/etc/letsencrypt/live/$NODE_DOMAIN"
certificate_is_valid() {
 [[ -s "$CERT_DIR/fullchain.pem" && -s "$CERT_DIR/privkey.pem" ]] || return 1
 openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -checkend 0 >/dev/null 2>&1 || return 1
 openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -checkhost "$NODE_DOMAIN" >/dev/null 2>&1 || return 1
 openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -checkhost "$XRAY_SNI" >/dev/null 2>&1 || return 1
 openssl verify -CAfile /etc/ssl/certs/ca-certificates.crt -untrusted "$CERT_DIR/chain.pem" "$CERT_DIR/cert.pem" >/dev/null 2>&1 || return 1
 local cert_pub key_pub
 cert_pub="$(openssl x509 -in "$CERT_DIR/fullchain.pem" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
 key_pub="$(openssl pkey -in "$CERT_DIR/privkey.pem" -pubout -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
 [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]]
}
if certificate_is_valid; then
 ok "Найден действующий сертификат для $NODE_DOMAIN. Повторный выпуск не требуется."
else
 info "Действующий сертификат для $NODE_DOMAIN не найден или он недействителен."
 while true; do
  info "Запрашиваю сертификат Let’s Encrypt для $NODE_DOMAIN..."
  if certbot certonly --webroot -w /var/www/html -d "$NODE_DOMAIN" -d "$XRAY_SNI" --cert-name "$NODE_DOMAIN" --expand --non-interactive --agree-tos -m "$CERT_EMAIL" --keep-until-expiring; then
   if certificate_is_valid; then
    ok "Сертификат выпущен и проверен: домен, срок действия и соответствие ключа подтверждены."
    break
   fi
   echo "[ОШИБКА] Certbot завершился, но сертификат не прошёл проверку."
  else
   echo "[ОШИБКА] Не удалось получить сертификат. Проверьте доступность TCP/80 и DNS."
  fi
  echo "Установщик не продолжит работу без действующего сертификата. Повторная попытка через 5 минут. Для отмены нажмите Ctrl+C."
  sleep 300
 done
fi
cat >/etc/nginx/sites-available/remnanode-site <<NGINX
server {
 listen 80;
 server_name $NODE_DOMAIN $XRAY_SNI;
 location /.well-known/acme-challenge/ { root /var/www/html; }
 location / { return 301 https:\$host\$request_uri; }
}
server {
 listen 127.0.0.1:4443 ssl;
 server_name $NODE_DOMAIN $XRAY_SNI;
 root $WEB;
 index index.html;
 ssl_certificate /etc/letsencrypt/live/$NODE_DOMAIN/fullchain.pem;
 ssl_certificate_key /etc/letsencrypt/live/$NODE_DOMAIN/privkey.pem;
 location / { try_files \$uri \$uri/ =404; }
}
NGINX

mkdir -p /etc/nginx/stream-conf.d
cat >/etc/nginx/stream-conf.d/sni-routing.conf <<NGINX
stream {
    map \$ssl_preread_server_name \$backend {
        $NODE_DOMAIN 127.0.0.1:4443;
        $XRAY_SNI 127.0.0.1:8443;
        default 127.0.0.1:4443;
    }
    server {
        listen 443;
        listen [::]:443;
        ssl_preread on;
        proxy_connect_timeout 5s;
        proxy_timeout 1h;
        proxy_pass \$backend;
    }
}
NGINX

python3 - <<'PY'
p="/etc/nginx/nginx.conf"
s=open(p,encoding="utf-8").read()
inc="include /etc/nginx/stream-conf.d/*.conf;"
if inc not in s:
    pos=s.find("http {")
    if pos < 0: raise SystemExit("Не найден блок http {} в /etc/nginx/nginx.conf")
    s=s[:pos]+inc+"\n\n"+s[pos:]
    open(p,"w",encoding="utf-8").write(s)
PY
install -m 0644 "/etc/letsencrypt/live/$NODE_DOMAIN/fullchain.pem" "$SSL/fullchain.pem"
install -m 0640 "/etc/letsencrypt/live/$NODE_DOMAIN/privkey.pem" "$SSL/privkey.pem"
chown root:root "$SSL/fullchain.pem" "$SSL/privkey.pem"

cp -a "$COMPOSE" "$COMPOSE.bak.$(date +%Y%m%d-%H%M%S)"
python3 - "$COMPOSE" "$BASE/xray-core" "$SSL" "$STATE/compose-service" <<'PY'
import sys,yaml
p,x,s,state=sys.argv[1:]
with open(p,encoding="utf-8") as f: d=yaml.safe_load(f) or {}
sv=d.get("services",{})
m=[k for k,v in sv.items() if k=="remnanode" or (isinstance(v,dict) and v.get("container_name")=="remnanode")]
if len(m)==1: n=m[0]
elif len(sv)==1: n=next(iter(sv))
else: raise SystemExit("Не удалось определить сервис Node. Назовите его remnanode или задайте container_name.")
v=sv[n].setdefault("volumes",[])
if not isinstance(v,list): raise SystemExit("Параметр volumes сервиса Node должен быть YAML-списком.")
for item in [s+":/var/lib/remnawave/configs/xray/ssl:ro",x+":/usr/local/bin/xray:ro"]:
 t=item.split(":")[1]
 v[:]=[z for z in v if not (isinstance(z,str) and len(z.split(":"))>1 and z.split(":")[1]==t)]
 v.append(item)
with open(p,"w",encoding="utf-8") as f: yaml.safe_dump(d,f,sort_keys=False,allow_unicode=True)
with open(state,"w",encoding="utf-8") as f: f.write(n+"\n")
print("Сервис Compose:",n)
PY

echo "Текущие правила UFW будут сброшены. Будут разрешены SSH $SSH_PORT, TCP 80/443, UDP 443 и TCP 2222 только с IP-адресов панели. TCP/8443 останется закрытым извне."
yesno "Продолжить настройку межсетевого экрана?" || die "Настройка межсетевого экрана отменена пользователем."
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow "$SSH_PORT/tcp" comment 'BADCORP SSH'
ufw allow 80/tcp comment 'BADCORP HTTP'
ufw allow 443/tcp comment 'BADCORP HTTPS site'
ufw allow 443/udp comment 'BADCORP Xray UDP'
while IFS= read -r ip; do [[ -n "$ip" ]] && ufw allow from "$ip" to any port 2222 proto tcp comment 'BADCORP panel'; done <<<"$PANEL_IPS"
ufw --force enable

ask "Дополнительные порты/диапазоны через запятую (например, 8080,9000-9010); Enter — пропустить:" EXTRA
save_settings
if [[ -n "$EXTRA" ]]; then
 IFS=',' read -ra PORTS <<<"$EXTRA"
 for port in "${PORTS[@]}"; do
  port="$(echo "$port" | tr -d ' ')"
  [[ "$port" =~ ^[0-9]+(-[0-9]+)?$ ]] || die "Некорректный порт: $port"
  start="${port%-*}"; end="${port#*-}"; [[ "$port" == *-* ]] || end="$start"
  (( start>=1 && end<=65535 && start<=end && end-start<=1000 )) || die "Некорректный диапазон портов: $port"
  ask "Протокол для $port (tcp/udp/both):" proto; proto="${proto,,}"
  [[ "$proto" == tcp || "$proto" == udp || "$proto" == both ]] || die "Укажите tcp, udp или both."
  yesno "Открыть $port/$proto для всех IP-адресов?" || continue
  [[ "$proto" == tcp || "$proto" == both ]] && ufw allow "$port/tcp" comment 'BADCORP extra'
  [[ "$proto" == udp || "$proto" == both ]] && ufw allow "$port/udp" comment 'BADCORP extra'
 done
fi

if ! [[ "$PANEL" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
 echo "$PANEL" >/etc/badcorp-panel-domain
 cat >/usr/local/sbin/badcorp-panel-firewall-refresh <<'REFRESH'
#!/usr/bin/env bash
set -euo pipefail
domain="$(cat /etc/badcorp-panel-domain)"
state=/var/lib/badcorp-node-installer/panel-ips
new="$(getent ahostsv4 "$domain" | awk '{print $1}' | sort -u)"
[[ -n "$new" ]] || exit 0
old="$(cat "$state" 2>/dev/null || true)"
while IFS= read -r ip; do
 [[ -n "$ip" ]] || continue
 grep -Fxq "$ip" <<<"$new" || ufw --force delete allow from "$ip" to any port 2222 proto tcp >/dev/null 2>&1 || true
done <<<"$old"
while IFS= read -r ip; do [[ -n "$ip" ]] && ufw allow from "$ip" to any port 2222 proto tcp comment 'BADCORP panel' >/dev/null; done <<<"$new"
printf '%s\n' "$new" >"$state"
REFRESH
 chmod 0755 /usr/local/sbin/badcorp-panel-firewall-refresh
 cat >/etc/systemd/system/badcorp-panel-firewall-refresh.service <<'UNIT'
[Unit]
Description=Refresh BADCORP panel firewall addresses
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/badcorp-panel-firewall-refresh
UNIT
 cat >/etc/systemd/system/badcorp-panel-firewall-refresh.timer <<'UNIT'
[Unit]
Description=Refresh BADCORP panel DNS every five minutes
[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
Persistent=true
[Install]
WantedBy=timers.target
UNIT
 printf '%s\n' "$PANEL_IPS" >"$STATE/panel-ips"
 systemctl daemon-reload && systemctl enable --now badcorp-panel-firewall-refresh.timer
fi

mkdir -p "$(dirname "$HOOK")"
cat >"$HOOK" <<'HOOK'
#!/usr/bin/env bash
set -Eeuo pipefail
src="${RENEWED_LINEAGE:?}"
dst="/opt/remnanode/configs/xray/ssl"
install -d -m 0755 "$dst"
tmp="$(mktemp -d "$dst/.certs.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
install -m 0644 "$src/fullchain.pem" "$tmp/fullchain.pem"
install -m 0640 "$src/privkey.pem" "$tmp/privkey.pem"
chown root:root "$tmp/fullchain.pem" "$tmp/privkey.pem"
mv -f "$tmp/fullchain.pem" "$dst/fullchain.pem"
mv -f "$tmp/privkey.pem" "$dst/privkey.pem"
cd /opt/remnanode
service="$(cat /var/lib/badcorp-node-installer/compose-service)"
docker compose restart "$service"
HOOK
chmod 0755 "$HOOK"
cd "$BASE"
docker compose config >/dev/null
docker compose up -d
docker compose ps
echo
echo "============================================================"
echo "  УСТАНОВКА BADCORP NODE УСПЕШНО ЗАВЕРШЕНА!"
echo "============================================================"
echo "Сайт:       https://$NODE_DOMAIN"
echo "HTTP:       порт 80 (перенаправление на HTTPS:443)"
echo "Xray TCP:   внутренний порт 8443 (внешний TCP/8443 закрыт; вход через SNI на TCP/443)"
echo "Xray UDP:   порт 443"
echo "Сайт:       $WEB"
echo "Сертификат: $SSL/fullchain.pem"
echo "Ключ:       $SSL/privkey.pem"
echo "============================================================"
ok "Все этапы установщика выполнены успешно."
