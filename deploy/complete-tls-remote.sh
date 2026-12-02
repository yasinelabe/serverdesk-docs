#!/usr/bin/env bash
# Run on the API host (SSH by lab IP), e.g. tlsadmin@10.9.0.197:
#   export SSH_P='...' PUBLIC_HOST=pam.telesom.com && bash complete-tls-remote.sh
set -euo pipefail

PUBLIC_HOST="${PUBLIC_HOST:-pam.telesom.com}"
LAB_API_IP="${LAB_API_IP:-10.9.0.197}"
API_DIR="${API_DIR:-$HOME/serverdesk/api}"
DEPLOY_DIR="${DEPLOY_DIR:-$HOME/serverdesk}"

if [[ -z "${SSH_P:-}" ]]; then
  echo "Export SSH_P (sudo password) first." >&2
  exit 1
fi

sudo_cmd() {
  # Use a separate fd so sudo -S does not consume heredocs / file bodies on stdin.
  { printf '%s\n' "$SSH_P"; } | sudo -S -p '' "$@"
}

# Rocky sometimes ships without resolv.conf (dnf then cannot resolve mirrors).
if [[ ! -s /etc/resolv.conf ]]; then
  echo "Creating /etc/resolv.conf"
  sudo_cmd bash -c 'printf "%s\n" "nameserver 10.9.0.1" "nameserver 8.8.8.8" > /etc/resolv.conf'
fi

# Strip CRLF from deploy scripts (Windows copy).
for f in "$DEPLOY_DIR/setup-tls-lab.sh" "$DEPLOY_DIR/issue-serverdesk-cert.sh" "$DEPLOY_DIR/nginx-serverdesk.conf.example"; do
  [[ -f "$f" ]] && sed -i 's/\r$//' "$f" || true
done
chmod +x "$DEPLOY_DIR/setup-tls-lab.sh"

# Internal lab: public DNS may still point elsewhere — prefer LAB_API_IP on this host.
ensure_lab_hosts() {
  if grep -qE "[[:space:]]${PUBLIC_HOST}[[:space:]]*\$" /etc/hosts 2>/dev/null; then
    if grep -qE "^${LAB_API_IP}[[:space:]]+${PUBLIC_HOST}" /etc/hosts 2>/dev/null; then
      return 0
    fi
    echo "NOTE: /etc/hosts already maps ${PUBLIC_HOST}; ensure it uses ${LAB_API_IP} for this lab." >&2
    return 0
  fi
  echo "Adding ${PUBLIC_HOST} -> ${LAB_API_IP} in /etc/hosts (lab split-DNS)"
  sudo_cmd bash -c "echo '${LAB_API_IP} ${PUBLIC_HOST}' >> /etc/hosts"
}
resolved=$(getent ahosts "$PUBLIC_HOST" 2>/dev/null | awk '/STREAM|RAW/ {print $1; exit}')
if [[ -z "$resolved" ]]; then
  ensure_lab_hosts
elif [[ "$resolved" != "$LAB_API_IP" ]]; then
  echo "WARNING: ${PUBLIC_HOST} resolves to ${resolved}, not lab ${LAB_API_IP}." >&2
  ensure_lab_hosts
fi

RPMS_DIR="$DEPLOY_DIR/nginx-rpms"
if compgen -G "$RPMS_DIR"/*.rpm >/dev/null 2>&1; then
  if ! command -v openssl >/dev/null 2>&1; then
    echo "Installing openssl from offline RPMs..."
    sudo_cmd rpm -Uvh --replacepkgs --nodeps "$RPMS_DIR"/openssl-*.rpm 2>/dev/null || true
  fi
  if ! command -v nginx >/dev/null 2>&1; then
    echo "Installing nginx from offline RPMs in $RPMS_DIR..."
    # Lab offline: skip weak branding deps (e.g. system-logos-httpd) when mirrors are unreachable.
    sudo_cmd rpm -Uvh --replacepkgs --nodeps "$RPMS_DIR"/nginx*.rpm
  fi
elif ! command -v nginx >/dev/null 2>&1; then
  echo "Installing nginx via dnf..."
  sudo_cmd dnf install -y nginx
fi

echo "Configuring TLS proxy..."
sudo_cmd env PUBLIC_HOST="$PUBLIC_HOST" LAB_API_IP="$LAB_API_IP" FORCE_TLS_RENEW=1 API_DIR="$API_DIR" \
  bash "$DEPLOY_DIR/setup-tls-lab.sh"

# Runtime settings listen address (API reads from DB at start).
python3 <<'PY'
import json, os, subprocess
cnf = os.path.expanduser("~/serverdesk/api/mysql-client.cnf")
raw = subprocess.check_output(
    ["mysql", f"--defaults-extra-file={cnf}", "-N", "-e", 'SELECT body FROM app_settings WHERE id="runtime"'],
    text=True,
)
doc = json.loads(raw)
doc["listen"] = "127.0.0.1:8080"
host = os.environ.get("PUBLIC_HOST", "pam.telesom.com")
doc["client_api_url"] = f"https://{host}"
body = json.dumps(doc, separators=(",", ":"))
q = body.replace("\\", "\\\\").replace('"', '\\"')
subprocess.check_call(
    ["mysql", f"--defaults-extra-file={cnf}", "-e", f'UPDATE app_settings SET body="{q}", updated_at=NOW() WHERE id="runtime"'],
)
print("runtime settings: listen + client_api_url updated")
PY

mysql --defaults-extra-file="$API_DIR/mysql-client.cnf" -e \
  "UPDATE app_settings SET body = JSON_SET(body, '\$.gatewayUrl', 'ws://127.0.0.1:9090', '\$.gatewayHttpUrl', 'http://127.0.0.1:9091'), updated_at=NOW() WHERE id='runtime';" \
  2>/dev/null || true
mysql --defaults-extra-file="$API_DIR/mysql-client.cnf" -e \
  "UPDATE gateways SET ws_url='ws://127.0.0.1:9090', http_url='http://127.0.0.1:9091' WHERE id='gw-default';" \
  2>/dev/null || true

export PUBLIC_HOST
if systemctl --user cat serverdesk-api.service >/dev/null 2>&1; then
  pkill -x serverdesk-api 2>/dev/null || true
  sleep 1
  systemctl --user restart serverdesk-api.service
  GW_ENV="$HOME/serverdesk/gateway/.env"
  if [[ -f "$GW_ENV" ]]; then
    if grep -q '^LISTEN_WS=' "$GW_ENV"; then
      sed -i 's/^LISTEN_WS=.*/LISTEN_WS=127.0.0.1:9090/' "$GW_ENV"
    else
      echo 'LISTEN_WS=127.0.0.1:9090' >>"$GW_ENV"
    fi
  fi
  systemctl --user restart serverdesk-gateway.service || true
else
  pkill -x serverdesk-api 2>/dev/null || true
  sleep 1
  (cd "$API_DIR" && nohup ./serverdesk-api >>api.log 2>&1 &)
fi

sleep 2
echo "--- health ---"
curl -sk "https://${PUBLIC_HOST}/health" || true
echo ""
curl -sS "http://127.0.0.1:8080/health" || true
echo ""

if [[ -x "$API_DIR/scripts/stamp_windows_client.py" ]] || [[ -f "$API_DIR/scripts/stamp_windows_client.py" ]]; then
  export SERVERDESK_API_URL="https://${PUBLIC_HOST}"
  (cd "$API_DIR" && python3 scripts/stamp_windows_client.py)
  short=$(ls -t "$API_DIR/clients/windows"/serverdesk-*.exe 2>/dev/null | head -1)
  if [[ -n "$short" ]]; then
    cp -f "$short" "$API_DIR/clients/windows/serverdesk.exe"
    echo "Promoted $(basename "$short") -> serverdesk.exe"
  fi
fi

echo "Done. Open https://${PUBLIC_HOST}/admin/"