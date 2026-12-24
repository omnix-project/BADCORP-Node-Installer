#!/usr/bin/env bash
set -Eeuo pipefail
BASE=/opt/remnanode
SSL=$BASE/configs/xray/ssl
WEB=$BASE/website
STATE=/var/lib/badcorp-node-installer
HOOK=/etc/letsencrypt/renewal-hooks/deploy/remnanode-copy-certs.sh
info(){ echo "[INFO] $*"; }
ok(){ echo "[OK] $*"; }
die(){ echo "[ERROR] $*" >&2; exit 1; }
ask(){ local v; read -r -p "$1 " v </dev/tty; printf -v "$2" '%s' "$v"; }
yesno(){ local v; read -r -p "$1 [y/N]: " v </dev/tty; [[ "$v" =~ ^([yY]|[дД]) ]]; }

[[ "$EUID" -eq 0 ]] || die "Run: sudo bash install.sh"
. /etc/os-release
[[ "$ID" == ubuntu && ( "$VERSION_ID" == 22.04 || "$VERSION_ID" == 24.04 ) ]] || die "Ubuntu 22.04/24.04 only."
[[ "$(dpkg --print-architecture)" == amd64 ]] || die "amd64 only."
[[ -d "$BASE" && -f "$BASE/.env" ]] || die "Existing /opt/remnanode project and .env required."
grep -Eq '^SECRET_KEY=.+$' "$BASE/.env" || die "SECRET_KEY missing in .env."
COMPOSE="$BASE/docker-compose.yml"
[[ -f "$COMPOSE" ]] || COMPOSE="$BASE/compose.yaml"
[[ -f "$COMPOSE" ]] || COMPOSE="$BASE/compose.yml"
[[ -f "$COMPOSE" ]] || die "Compose file not found."

# TCP/443 must be free for Nginx HTTPS. Move Xray TCP to 8443 in Remnawave first.
# UDP/443 remains available for Xray.
TCP443_LISTENERS="$(ss -H -ltnp 'sport = :443' 2>/dev/null || true)"
if grep -q 'rw-core' <<<"$TCP443_LISTENERS"; then
 die "rw-core still occupies TCP/443. Change the Xray TCP inbound port to 8443 in Remnawave, then rerun. UDP/443 remains open."
fi
NON_NGINX_443="$(grep -v 'nginx' <<<"$TCP443_LISTENERS" || true)"
[[ -z "$NON_NGINX_443" ]] || die "TCP/443 is occupied by another process. Free it for Nginx before continuing."

mkdir -p "$STATE"
SSH_PORT="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}')"
[[ "$SSH_PORT" =~ ^[0-9]+$ ]] || SSH_PORT=22
info "Detected SSH port: $SSH_PORT"
ask "Node domain (A record must point to this server):" NODE_DOMAIN
[[ "$NODE_DOMAIN" =~ ^([a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}$ ]] || die "Invalid node domain."
ask "Let's Encrypt email:" CERT_EMAIL
[[ "$CERT_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "Invalid email."
ask "Remnawave panel IPv4 or domain:" PANEL
if [[ "$PANEL" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
 python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$PANEL" || die "Invalid IPv4 address."
 PANEL_IPS="$PANEL"
else
 PANEL_IPS="$(getent ahostsv4 "$PANEL" | awk '{print $1}' | sort -u)"
 [[ -n "$PANEL_IPS" ]] || die "No IPv4 records for panel."
 if [[ "$(printf '%s\n' "$PANEL_IPS" | wc -l)" -gt 1 ]]; then
  echo "Panel A records:"; printf '%s\n' "$PANEL_IPS" | nl -w2 -s') '
  ask "Select number, or 0 for all:" PICK
  if [[ "$PICK" != 0 ]]; then PANEL_IPS="$(printf '%s\n' "$PANEL_IPS" | sed -n "${PICK}p")"; [[ -n "$PANEL_IPS" ]] || die "Invalid choice."; fi
 fi
fi
ask "Xray Core version (example 26.7.28):" XRAY_VERSION
[[ "$XRAY_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid Xray version."

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y curl unzip nginx certbot ufw dnsutils python3-yaml
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 required."
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
curl -fL --retry 3 "https://github.com/XTLS/Xray-core/releases/download/v$XRAY_VERSION/Xray-linux-64.zip" -o "$TMP/xray.zip"
unzip -oq "$TMP/xray.zip" xray -d "$TMP"
install -m 0755 "$TMP/xray" "$BASE/xray-core"
"$BASE/xray-core" version | head -n 1

mkdir -p "$WEB" "$SSL"
[[ -f "$WEB/index.html" ]] || echo '<h1>It works</h1><p>Put your site files in /opt/remnanode/website.</p>' >"$WEB/index.html"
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
# Permit the ACME HTTP challenge even if UFW was already active.
ufw allow 80/tcp comment 'BADCORP temporary ACME' >/dev/null 2>&1 || true
certbot certonly --webroot -w /var/www/html -d "$NODE_DOMAIN" --non-interactive --agree-tos -m "$CERT_EMAIL" --keep-until-expiring
cat >/etc/nginx/sites-available/remnanode-site <<NGINX
server {
 listen 80;
 server_name $NODE_DOMAIN;
 location /.well-known/acme-challenge/ { root /var/www/html; }
 location / { return 301 https://\$host\$request_uri; }
}
server {
 listen 443 ssl http2;
 server_name $NODE_DOMAIN;
 root $WEB;
 index index.html;
 ssl_certificate /etc/letsencrypt/live/$NODE_DOMAIN/fullchain.pem;
 ssl_certificate_key /etc/letsencrypt/live/$NODE_DOMAIN/privkey.pem;
 location / { try_files \$uri \$uri/ =404; }
}
NGINX
nginx -t && systemctl reload nginx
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
else: raise SystemExit("Cannot identify Node service; name it remnanode or set container_name.")
v=sv[n].setdefault("volumes",[])
if not isinstance(v,list): raise SystemExit("Node volumes must be a YAML list.")
for item in [s+":/var/lib/remnawave/configs/xray/ssl:ro",x+":/usr/local/bin/xray:ro"]:
 t=item.split(":")[1]
 v[:]=[z for z in v if not (isinstance(z,str) and len(z.split(":"))>1 and z.split(":")[1]==t)]
 v.append(item)
with open(p,"w",encoding="utf-8") as f: yaml.safe_dump(d,f,sort_keys=False,allow_unicode=True)
with open(state,"w",encoding="utf-8") as f: f.write(n+"\n")
print("Compose service:",n)
PY

echo "UFW rules will be reset. SSH $SSH_PORT, TCP 80/443/8443, UDP 443, TCP 2222 from panel IPs will be allowed."
yesno "Continue?" || die "Firewall setup cancelled."
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow "$SSH_PORT/tcp" comment 'BADCORP SSH'
ufw allow 80/tcp comment 'BADCORP HTTP'
ufw allow 443/tcp comment 'BADCORP HTTPS'
ufw allow 443/udp comment 'BADCORP Xray UDP'
ufw allow 8443/tcp comment 'BADCORP Xray TCP'
while IFS= read -r ip; do [[ -n "$ip" ]] && ufw allow from "$ip" to any port 2222 proto tcp comment 'BADCORP panel'; done <<<"$PANEL_IPS"
ufw --force enable

ask "Extra ports/ranges, comma-separated (e.g. 8080,9000-9010), blank to skip:" EXTRA
if [[ -n "$EXTRA" ]]; then
 IFS=',' read -ra PORTS <<<"$EXTRA"
 for port in "${PORTS[@]}"; do
  port="$(echo "$port" | tr -d ' ')"
  [[ "$port" =~ ^[0-9]+(-[0-9]+)?$ ]] || die "Invalid port: $port"
  start="${port%-*}"; end="${port#*-}"; [[ "$port" == *-* ]] || end="$start"
  (( start>=1 && end<=65535 && start<=end && end-start<=1000 )) || die "Invalid range: $port"
  ask "Protocol for $port (tcp/udp/both):" proto; proto="${proto,,}"
  [[ "$proto" == tcp || "$proto" == udp || "$proto" == both ]] || die "Protocol must be tcp, udp or both."
  yesno "Open $port/$proto for all source IPs?" || continue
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
ok "Done. Website: $WEB"
ok "TLS: $SSL/fullchain.pem and $SSL/privkey.pem"
ok "Node Compose project started."
