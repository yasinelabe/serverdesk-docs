# ServerDesk lab — HTTPS / WSS behind nginx

Operators use **`https://pam.telesom.com`** (set `PUBLIC_HOST` to override). SSH/deploy to the lab API host by IP (**`10.9.0.197`**). WebSockets use **`wss://`** via the API gateway proxy (no public `:9090`).

Until corp DNS points `pam.telesom.com` at the lab, add on **operator PCs and the API host**:

```text
10.9.0.197  pam.telesom.com
```

(`complete-tls-remote.sh` can append this on the server when `PUBLIC_HOST` does not resolve.)

## 1. Copy deploy files to the server

From your workstation (VPN on):

```bash
scp f:/telesom/docs/deploy/nginx-serverdesk.conf.example \
    f:/telesom/docs/deploy/setup-tls-lab.sh \
    f:/telesom/docs/deploy/complete-tls-remote.sh \
    tlsadmin@10.9.0.197:~/serverdesk/
```

## 2. Install nginx + self-signed cert (air-gapped lab)

If the server has **no outbound DNS** (common on the lab host), copy offline RPMs from a workstation with internet into `~/serverdesk/nginx-rpms/` before running the script:

- `nginx`, `nginx-core`, `nginx-filesystem` (Rocky 10 AppStream)
- `openssl` (Rocky 10 BaseOS)

Then on the server:

```bash
export SSH_P='your-sudo-password'
export PUBLIC_HOST=pam.telesom.com
bash ~/serverdesk/complete-tls-remote.sh
```

`complete-tls-remote.sh` uses **`SSH_P`** for `sudo -S` (same pattern as your interactive session). It also fixes empty `/etc/resolv.conf`, SELinux `httpd_can_network_connect`, API/gateway restarts, runtime `client_api_url`, and re-stamps the client.

Or run the manual steps:

On the server:

```bash
sudo dnf install -y nginx   # or: sudo yum install nginx
cd ~/serverdesk
chmod +x setup-tls-lab.sh
sudo PUBLIC_HOST=pam.telesom.com ./setup-tls-lab.sh
```

This writes `/etc/nginx/conf.d/serverdesk.conf`, creates `/etc/nginx/ssl/serverdesk.{crt,key}`, and sets `LISTEN=127.0.0.1:8080` in `~/serverdesk/api/.env`.

## 3. Restart API and gateway

```bash
# If only gateway is under systemd:
systemctl --user restart serverdesk-gateway.service

# Restart API whichever way you run it today, e.g.:
systemctl --user restart serverdesk-api.service   # if you added the unit
# or kill + nohup ./serverdesk-api from ~/serverdesk/api
```

Check:

```bash
curl -sk https://pam.telesom.com/health
curl -sS http://127.0.0.1:8080/health
```

## 4. Admin settings

Open **https://pam.telesom.com/admin/** → **System → Settings**:

| Field | Value |
|-------|--------|
| **Desktop client API URL** | `https://pam.telesom.com` (no path, no `:8080`) |
| **Gateway client direct** | off (API WebSocket proxy) |

Save and restart API if prompted for listen address.

## 5. Firewall

- Allow **443/tcp** to the lab host.
- **Do not** expose **8080** or **9090** on the WAN; gateway stays on loopback/private.

## 6. Stamped client

Deploy updated `serverdesk.exe`, then on the server:

```bash
cd ~/serverdesk/api
export SERVERDESK_API_URL=https://pam.telesom.com
python3 scripts/stamp_windows_client.py
# Script prints clients/windows/serverdesk-<id8>.exe — promote it:
cp -f clients/windows/serverdesk-<id8>.exe clients/windows/serverdesk.exe
```

**TLS cert:** `issue-serverdesk-cert.sh` issues a cert with **SAN** `DNS:pam.telesom.com` (+ lab IP). Copy from the server: `~/serverdesk/serverdesk-lab-ca.crt`.

On each operator PC:

1. `scp tlsadmin@10.9.0.197:~/serverdesk/serverdesk-lab-ca.crt docs/deploy/certs/`
2. `powershell -File docs/deploy/trust-serverdesk-lab-cert.ps1`
3. If `pam.telesom.com` is not `10.9.0.197`, run **Admin** PowerShell: `docs/deploy/add-lab-hosts.ps1`

## 7. Smoke test

1. New stamped client → login at `https://pam.telesom.com`
2. SSH session — connect URL should begin with `wss://pam.telesom.com/api/gateway/...`
3. Idle lock shows a **single** account label (not `DOMAIN\DOMAIN\user`)