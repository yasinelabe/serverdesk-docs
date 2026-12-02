#!/usr/bin/env bash
# Lab TLS for ServerDesk — self-signed nginx in front of API :8080.
# SSH to the API host by IP; operators use https://PUBLIC_HOST (default pam.telesom.com).
set -euo pipefail

PUBLIC_HOST="${PUBLIC_HOST:-pam.telesom.com}"
API_DIR="${API_DIR:-/home/tlsadmin/serverdesk/api}"
SSL_DIR="${SSL_DIR:-/etc/nginx/ssl}"
NGINX_CONF="${NGINX_CONF:-/etc/nginx/conf.d/serverdesk.conf}"
HTTPS_BASE="https://${PUBLIC_HOST}"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run with sudo: sudo PUBLIC_HOST=${PUBLIC_HOST} $0" >&2
  exit 1
fi

command -v nginx >/dev/null || { echo "Install nginx first (dnf install nginx / apt install nginx)" >&2; exit 1; }

mkdir -p "$SSL_DIR"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_API_IP="${LAB_API_IP:-10.9.0.197}"
if [[ ! -f "$SSL_DIR/serverdesk.crt" || "${FORCE_TLS_RENEW:-}" == 1 ]]; then
  if [[ -f "$SCRIPT_DIR/issue-serverdesk-cert.sh" ]]; then
    env PUBLIC_HOST="$PUBLIC_HOST" LAB_API_IP="$LAB_API_IP" SSL_DIR="$SSL_DIR" \
      bash "$SCRIPT_DIR/issue-serverdesk-cert.sh"
  else
    openssl req -x509 -nodes -days 825 -newkey rsa:2048 \
      -keyout "$SSL_DIR/serverdesk.key" \
      -out "$SSL_DIR/serverdesk.crt" \
      -subj "/CN=${PUBLIC_HOST}/O=ServerDesk Lab"
    chmod 600 "$SSL_DIR/serverdesk.key"
  fi
fi
if [[ -f "$SCRIPT_DIR/nginx-serverdesk.conf.example" ]]; then
  sed "s/server_name pam.telesom.com;/server_name ${PUBLIC_HOST};/g" \
    "$SCRIPT_DIR/nginx-serverdesk.conf.example" >"$NGINX_CONF"
else
  echo "Missing nginx-serverdesk.conf.example next to this script" >&2
  exit 1
fi

# Bind API to loopback only (env + suggest restart).
if [[ -f "$API_DIR/.env" ]]; then
  if grep -q '^LISTEN=' "$API_DIR/.env"; then
    sed -i 's/^LISTEN=.*/LISTEN=127.0.0.1:8080/' "$API_DIR/.env"
  else
    echo 'LISTEN=127.0.0.1:8080' >>"$API_DIR/.env"
  fi
fi

nginx -t
systemctl enable --now nginx
systemctl reload nginx

# Rocky/RHEL: nginx workers must be allowed to reach the API upstream.
if command -v setsebool >/dev/null 2>&1 && getenforce 2>/dev/null | grep -qi enforcing; then
  setsebool -P httpd_can_network_connect 1 || true
fi

echo ""
echo "Next (as tlsadmin):"
echo "  1. Restart API so LISTEN=127.0.0.1:8080 applies."
echo "  2. Admin → Settings → Client API URL = ${HTTPS_BASE}"
echo "  3. Re-stamp Windows client: API_URL=${HTTPS_BASE} in stamp_windows_client.py"
echo "  4. Open firewall for 443/tcp only (not 8080)."
echo "  5. Operators trust ${SSL_DIR}/serverdesk.crt or accept browser warning once."