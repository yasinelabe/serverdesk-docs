#!/usr/bin/env bash
# Issue (or re-issue) nginx TLS cert with SAN for the public hostname + lab IP.
# Run as root: PUBLIC_HOST=pam.telesom.com LAB_API_IP=10.9.0.197 ./issue-serverdesk-cert.sh
set -euo pipefail

PUBLIC_HOST="${PUBLIC_HOST:-pam.telesom.com}"
LAB_API_IP="${LAB_API_IP:-10.9.0.197}"
SSL_DIR="${SSL_DIR:-/etc/nginx/ssl}"
DAYS="${TLS_CERT_DAYS:-825}"
KEY="$SSL_DIR/serverdesk.key"
CRT="$SSL_DIR/serverdesk.crt"
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

mkdir -p "$SSL_DIR"

cat >"$TMP" <<EOF
[req]
distinguished_name = req_distinguished_name
req_extensions = v3_req
prompt = no

[req_distinguished_name]
CN = ${PUBLIC_HOST}
O = ServerDesk Lab

[v3_req]
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = @alt_names

[alt_names]
DNS.1 = ${PUBLIC_HOST}
DNS.2 = localhost
IP.1 = ${LAB_API_IP}
IP.2 = 127.0.0.1
EOF

if [[ ! -f "$KEY" ]]; then
  openssl req -x509 -nodes -days "$DAYS" -newkey rsa:2048 \
    -keyout "$KEY" -out "$CRT" -config "$TMP" -extensions v3_req
else
  openssl req -x509 -nodes -days "$DAYS" \
    -key "$KEY" -out "$CRT" -config "$TMP" -extensions v3_req
fi

chmod 600 "$KEY"
chmod 644 "$CRT"

echo "Wrote $CRT"
openssl x509 -in "$CRT" -noout -subject -ext subjectAltName

# Operator copy (tlsadmin home, no sudo to read)
PUB="${OPERATOR_CERT_COPY:-/home/tlsadmin/serverdesk/serverdesk-lab-ca.crt}"
cp -f "$CRT" "$PUB"
chown tlsadmin:tlsadmin "$PUB" 2>/dev/null || true
chmod 644 "$PUB"
echo "Operator trust file: $PUB"