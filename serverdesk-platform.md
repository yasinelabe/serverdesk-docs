# ServerDesk Platform

**Audience:** platform operators, security/ops engineers, and developers who run or extend ServerDesk.

This document is the primary handbook for the company access platform: what it is, how the pieces fit together, how to install and configure it, and what is (and is not) in scope today.

Component-level notes live next to each repo. Use this file when you need the whole picture.

| Document | Location |
|----------|----------|
| This handbook | `docs/serverdesk-platform.md` |
| **Hardened production deployment** | `docs/serverdesk-secure-deployment.md` |
| Release packaging | `docs/serverdesk-platform-release.md` |
| HTTP API reference | `serverdesk-api/docs/api-contract.md` |
| Security baseline | `serverdesk-api/docs/security-baseline.md` |
| Host firewall lock | `serverdesk-gateway/docs/firewall-lockdown.md` |
| Gateway protocol | `serverdesk-gateway/README.md` |

---

## 1. What ServerDesk is

ServerDesk is a **company SSH/RDP access platform** with a desktop operator client.

It is not a general bastion product and not a full PAM suite. The design goal is narrower and deliberate:

- Operators reach production hosts **only through a company gateway**.
- Private keys and managed passwords stay on the **server**, never on laptops, in company mode.
- Access is decided by **login identity + roles + per-asset grants** (and optional JIT approval).
- Sessions are **recorded**, and admins can **replay**, **kill**, or **watch** live SSH sessions.

There is also a **local mode** in the desktop client: personal inventory and direct SSH, same as a normal workstation tool. Company mode and local mode share one UI; they use different connection paths.

### Repositories

| Repo | Role |
|------|------|
| `serverdesk-api` | Control plane: auth, org/RBAC, assets, connect tokens, admin UI, audit |
| `serverdesk-gateway` | Data plane: SSH/SFTP/RDP WebSockets, dial hosts, recordings, kill/watch |
| `serverdesk-client` | Windows desktop (Tauri) for operators |
| `serverdesk` | Standalone local client (left alone; enterprise client was forked from it) |

Do not put LDAP or RBAC logic in the gateway. Do not put SSH byte proxying in the API.

---

## 2. Architecture

```
  Operator PC                         Company network
  ┌─────────────────────┐             ┌──────────────────────────────┐
  │ ServerDesk Client   │── HTTPS ──►│ serverdesk-api                │
  │  (company mode)     │            │  login, assets, grants, JWT   │
  │                     │── WSS ────►│                               │
  │                     │            └──────────────┬───────────────┘
  │                     │                           │ X-Gateway-Auth
  │                     │            ┌──────────────▼───────────────┐
  │                     │── WSS ────►│ serverdesk-gateway             │
  └─────────────────────┘            │  /session  /sftp               │
                                     │  dial host by asset id only    │
                                     └──────────────┬───────────────┘
                                                    │ SSH 22 / RDP 3389
                                     ┌──────────────▼───────────────┐
                                     │ Linux / Windows hosts          │
                                     │ (firewall: gateway IPs only)   │
                                     └────────────────────────────────┘
```

**Connect flow (company mode):**

1. Client logs in → session JWT from API.
2. Client calls `POST /api/connect` with **asset id only** (no host:port from the laptop).
3. API checks grants (or JIT / break-glass), creates a pending session, returns a short-lived **connect token** (`jti` is one-time).
4. Client opens a WebSocket to the gateway with that token.
5. Gateway verifies the JWT locally, **consumes** `jti` via the API, fetches dial info (hostname, credentials/cert), opens SSH/RDP/SFTP to the host.
6. Recording is written asynchronously; live traffic is not blocked by disk.

If someone reuses a connect token, start fails. If someone tries to dial a host from a laptop, host firewalls should drop it.

---

## 3. Features (current)

### Authentication

| Method | Notes |
|--------|--------|
| Local users | Seeded in empty DB (`admin` / `admin`, `operator` / `operator`). Argon2 password hashes. |
| LDAP / AD | Bind, then group → role (`LDAP_GROUP_ROLE_MAP`) and group → org / department / team (`LDAP_GROUP_ORG_MAP`). Import is manual or on `LDAP_SYNC_INTERVAL_MINS`. Login accepts `DOMAIN\user` and `user@dns`. |
| OIDC | Entra/Okta-style authorization code flow with **JWKS signature verification** (`aud` / `iss` / `exp` / `nonce`). **MFA is enforced by the IdP** when OIDC is enabled (optional `OIDC_ACR_VALUES`). |

### Authorization

- Roles carry permission strings (`asset.view`, `asset.connect`, `org.admin`, `session.replay`, `session.watch`, `break_glass`, `access.approve`, …).
- `role_asset_grants` control view / connect / edit per asset.
- Admins manage roles, users, org tree (org → department → team), and grants from `/admin/`.

### Asset access

- Inventory of SSH and RDP assets (hostname stays server-side for dial).
- Auth modes: `managed_key`, `managed_password`, `managed_cert`, `ldap_user` (label; injected credentials remain the usual path today).
- Keys uploaded once; PEM is write-only in the API and **encrypted at rest** (AES-256-GCM, `ASSET_KEY_ENCRYPTION_KEY`).
- `managed_cert`: API mints a short-lived user certificate from an internal CA; gateway presents it to `sshd`. Hosts must trust the CA pubkey (`GET /api/admin/ssh-ca`).

### Sessions & files

- SSH interactive PTY through gateway WebSocket.
- Company-mode **SFTP** through gateway (`/sftp`); no laptop private key for company hosts.
- **SFTP path allowlists** per asset (`sftp_allow_prefixes`) and optional global `SFTP_ALLOW_PREFIXES`; denials are audited in gateway logs.
- Company-mode **RDP** via localhost TCP↔gateway WS bridge + IronRDP (same gateway `rdp_proxy` splice as before).
- Asciicast-style SSH recordings; admin replay in the admin UI.
- Live **kill** and read-only **watch** for active sessions, routed to the session’s gateway.
- Passive **SSH command audit** (line-buffered client input → structured logs; `SSH_COMMAND_AUDIT`).

### Gateways & forwards

- **Multi-gateway sticky routing**: `gateways` table or `GATEWAYS` JSON; connect stamps `gateway_id` and returns that gateway’s WS URL; mismatches are rejected.
- Company mode hides unrestricted `-L`/`-R`/`-D` tunnels; **allowlisted local forwards** (`forward_allowlist`) open audited gateway TCP splices to admin-defined targets only.

### Privileged access (PAM-lite)

- **JIT requests**: request → approve/deny → time-boxed window → connect allowed without a standing grant.
- **Break-glass**: requires `break_glass` permission + mandatory reason; always audited.
- Assets tagged `prod` (or tags in `REQUIRE_TICKET_TAGS`) require a ticket id on connect.

### Compliance

- Append-only audit events; JSON export for SIEM; optional webhook (`SIEM_WEBHOOK_URL`).
- Retention sweeps for audit rows and recording files (`AUDIT_RETENTION_DAYS`, `RECORDING_RETENTION_DAYS`).

### Desktop client

- Company mode after platform login.
- Local-only mode without login (personal hosts, direct SSH)—useful for lab work; not a substitute for company controls.

---

## 4. Prerequisites

### Development machine

- Rust stable (rustup), Cargo on `PATH`
- Node.js 20+ and [pnpm](https://pnpm.io/) (client)
- Windows with WebView2 for the desktop app (primary target)
- Git Bash or PowerShell

### Production (minimum)

- One host for **API**, with either a SQLite file on local disk or a MySQL 8 database
- One host (or same machine for small installs) for **gateway** (scale-out via gateway registry)
- Shared or mirrored **recordings** directory between API and gateway
- TLS reverse proxy in front of API (and WSS for gateway) — apps speak HTTP/WS on the loopback/bind address by default
- Firewall rules so only gateway IPs reach host SSH/RDP (see firewall doc)
- **Backup** the database and `RECORDINGS_DIR` on a regular schedule

SQLite (WAL) is the default control-plane store. MySQL 8 and MariaDB 10.6+ are supported by setting `DATABASE_URL` to a `mysql://` URL. Create the database before starting the API. Keep the SQLite file on local disk, not a network share. Run one API process: the login limiter and the directory-import lock live in that process. Postgres and multi-writer API failover are out of scope.

---

## 5. Installation

### 5.1 Development (all three services)

Terminals from `f:\telesom` (or your clone root):

**API**

```bash
cd serverdesk-api
cp .env.example .env
# Edit secrets if you want; defaults work for local dogfood
cargo run
```

- API: `http://127.0.0.1:8080`
- Admin UI: `http://127.0.0.1:8080/admin/`
- Health: `GET /health`

**Gateway** (second terminal)

```bash
cd serverdesk-gateway
cp .env.example .env
# JWT_SECRET and GATEWAY_SHARED_SECRET must match the API .env
cargo run
```

- Session WS: `ws://127.0.0.1:9090/session`
- SFTP WS: `ws://127.0.0.1:9090/sftp`
- Metrics / kill / watch HTTP: `http://127.0.0.1:9091`

**Client** (third terminal)

```bash
cd serverdesk-client
pnpm install
pnpm dev:app
```

Sign in with `admin` / `admin` against `http://127.0.0.1:8080` when LDAP/OIDC are unset.

First empty database is seeded with org “Telesom”, roles (`admin`, `operator`, `auditor`, `approver`), demo assets (`demo-linux`, `demo-linux-cert`, `demo-windows`), and grants. Demo SSH password asset uses password `demo` against `127.0.0.1`—replace before any real use.

### 5.2 Production binaries

Prefer the platform release script (builds API, gateway, and Windows client installers):

```powershell
cd F:\telesom
.\scripts\release-platform.ps1 -Version 0.2.0
```

Or Bash:

```bash
./scripts/release-platform.sh 0.2.0
```

Artifacts land under `dist/serverdesk-platform-<version>/`. Details: `docs/serverdesk-platform-release.md`.

**On the server:** unpack the API and gateway zips, create `.env` from each `.env.example`, set matching secrets, point `RECORDINGS_DIR` at the same volume, then run the binaries under your process manager (NSSM, Windows Service, systemd under WSL/Linux, etc.). Bind `LISTEN` / `LISTEN_WS` to the addresses your reverse proxy expects.

**On operator PCs (Windows installer path):** install `ServerDesk Client_*_x64-setup.exe` only. No company PEM files are installed.

**Official stamped clients (Windows / Linux / macOS):** ops copies base builds into the API’s `CLIENTS_DIR` tree (see `docs/serverdesk-platform-release.md` — Linux/macOS via GitHub Actions `desktop-clients` workflow or local build scripts). Org admins issue stamped downloads from **Admin → System → Desktop Clients**; operators must use those builds (or sign in through the admin page in a browser) so the API URL and build stamp match the server.

### 5.3 Reverse proxy (sketch)

Terminate TLS at nginx/Caddy/IIS:

- `https://serverdesk.example.local` → API `:8080` (include `/admin/` and `/api/`)
- `wss://gw.example.local` → gateway `:9090` (WebSocket upgrade)
- Keep gateway admin HTTP (`:9091`) on a management network or localhost only—do not expose kill/watch to the internet.

Set client and API `GATEWAY_URL` to the public `wss://` URL operators will use.

---

## 6. Configuration

### Shared secrets (must match)

| Variable | API | Gateway | Purpose |
|----------|-----|---------|---------|
| `JWT_SECRET` | yes | yes | Session + connect (+ watch) JWT HS256 |
| `GATEWAY_SHARED_SECRET` | yes | yes | `X-Gateway-Auth` on internal API calls and gateway kill |

Generate long random values in production. Rotating either requires coordinating both processes.

### API (`serverdesk-api/.env`)

`DATABASE_URL` and `ASSET_KEY_ENCRYPTION_KEY` are read from the environment on every start. The other variables seed the database the first time the API starts. After that, Admin → System → Settings is the source of truth; changing the environment does not override a stored value. The listen address is stored in settings and applied the next time the process starts. The gateway is a separate process and still reads `JWT_SECRET`, `GATEWAY_SHARED_SECRET`, and `RECORDINGS_DIR` from its own environment. Those three must match the settings page.

| Variable | Purpose |
|----------|---------|
| `DATABASE_URL` | `sqlite:serverdesk-api.db?mode=rwc` (default) or `mysql://user:pass@host:3306/serverdesk` |
| `LISTEN` | Bind address (default `127.0.0.1:8080`) |
| `GATEWAY_URL` | Default / single-gateway WebSocket base (also seeded into `gateways`) |
| `GATEWAY_HTTP_URL` | Fallback gateway metrics/admin base for kill/watch |
| `GATEWAYS` | Optional JSON array `[{"id":"gw-1","wsUrl":"…","httpUrl":"…"}]` for multi-gateway sticky routing |
| `RECORDINGS_DIR` | Where API reads recordings for replay |
| `ASSET_KEY_ENCRYPTION_KEY` | At-rest encryption; falls back to `JWT_SECRET` if empty |
| `CONNECT_TOKEN_TTL_SECS` | Default 120 |
| `SESSION_TOKEN_TTL_SECS` | Default 28800 (8h) |
| `SSH_CERT_TTL_SECS` | User cert lifetime for `managed_cert` |
| `LDAP_*` / `LDAP_DOMAINS` | Directory login and group import; leave `LDAP_URL` empty for local-only |
| `OIDC_*` | Issuer, client id/secret, redirect URI, optional ACR / group map (JWKS verified) |
| `AUDIT_RETENTION_DAYS` / `RECORDING_RETENTION_DAYS` | Cleanup job |
| `SIEM_WEBHOOK_URL` | Optional POST of audit payloads |
| `REQUIRE_TICKET_TAGS` | Comma-separated asset tags needing ticket on connect |

### Gateway (`serverdesk-gateway/.env`)

| Variable | Purpose |
|----------|---------|
| `LISTEN_WS` / `LISTEN_HTTP` | Data plane vs metrics/admin |
| `API_BASE_URL` | Control plane base for dial/start/end |
| `GATEWAY_ID` | This instance id; must match connect JWT `gateway_id` (reject mismatch) |
| `RECORDINGS_DIR` | Write path for `.cast` / `.rdpframe` |
| `RECORD_QUEUE_CAP` | Max buffered record chunks before drop |
| `SFTP_ALLOW_PREFIXES` | Global SFTP path prefixes (merged with per-asset dial prefixes) |
| `SSH_COMMAND_AUDIT` | `true`/`1` (default) to log passive SSH input lines |

---

## 7. First-time operational setup

Work through this once per environment.

1. **Deploy API + gateway** with production secrets and TLS.
2. **Log into admin** (`/admin/`) as a local admin or via OIDC/LDAP.
3. **Create or import assets** (hostname, port, protocol, username, auth mode).
4. **Attach credentials**
   - `managed_key`: upload OpenSSH PEM (never shown again).
   - `managed_password`: set password on the asset.
   - `managed_cert`: set auth mode; install CA pubkey on hosts (`TrustedUserCAKeys`); confirm pubkey under Admin → SSH CA.
5. **Roles and grants** — give operators `asset.view` + `asset.connect` and grant specific assets; give approvers `access.approve`; auditors `session.replay`.
6. **Host firewall** — SSH/RDP only from gateway IPs. Spot-check: raw `ssh` from a laptop fails; client via gateway works.
7. **Point the client** at the API base URL and sign in.
8. **Dogfood** a non-prod host end-to-end (connect, SFTP, replay, kill).

OIDC: register redirect `https://<api>/api/auth/oidc/callback`, set issuer and client credentials, map IdP groups with `OIDC_GROUP_ROLE_MAP` (or fall back to `LDAP_GROUP_ROLE_MAP` shape).

---

## 8. Day-to-day use

### Operators (desktop)

1. Launch ServerDesk Client, enter API URL, sign in.
2. Company inventory appears (role-filtered).
3. Open terminal / SFTP — traffic goes through the gateway.
4. If access is missing, submit a JIT request (admin Access tab, or API) and wait for approval—or use break-glass only if you have that permission and a real emergency.

### Admins (browser `/admin/`)

| Tab | Use |
|-----|-----|
| Stats | Counts, pending JIT |
| Assets | CRUD, keys, auth mode |
| Grants | Role ↔ asset ACL |
| Users / Roles / Org | Identity and structure |
| Access | JIT queue |
| Sessions | Replay, kill, watch |
| Audit | Recent events + JSON export |
| SSH CA | Public key for hosts |

Default seeded admin has full permissions including break-glass and approve. Change the password before any shared environment.

---

## 9. Security model (short)

Controls that matter in practice:

1. **Network** — hosts accept SSH/RDP only from gateway addresses.
2. **Secrets** — company PEMs encrypted at rest; never returned to clients after upload.
3. **Tokens** — connect JWT is short-lived and **single use** (`jti` consume).
4. **Dial trust** — gateway authenticates to API with `GATEWAY_SHARED_SECRET`; dial never trusts client host:port.
5. **Host keys** — first-seen pin per asset; mismatch rejects.
6. **Audit** — login, connect, break-glass, JIT decisions, kills, and SFTP path denials are recorded.
7. **OIDC** — ID tokens verified via discovery JWKS (`aud` / `iss` / `exp` / `nonce`); MFA when required by the IdP.
8. **Gateway identity** — connect tokens are bound to a `gateway_id`; wrong gateway rejects the session.

What this does **not** claim: endpoint DLP, a complete SSH command firewall (passive audit only), SCIM provisioning, or multi-writer API HA.

---

## 10. Operations

### Recordings

- Path: `{RECORDINGS_DIR}/{session_id}.cast` (SSH) or `.rdpframe` (RDP samples).
- API and gateway must see the same files for replay (shared volume or sync).
- Retention job clears old files and clears paths in `sessions_meta`.

### Kill / watch

- API resolves the session’s `gateway_id` to that gateway’s HTTP URL (registry / `GATEWAYS`), then proxies kill.
- Watch tokens include the sticky gateway WS/HTTP URLs for the live session.
- Keep gateway admin HTTP (`:9091`) off the public internet.

### Backup

- SQLite file (`DATABASE_URL` path, WAL) or a MySQL dump — back up with `RECORDINGS_DIR`
- `.env` secrets (store in a vault, not git)
- CA private material lives encrypted in `ssh_ca_keys`—backing up the DB backs up the CA

### Health checks

- API: `GET /health`
- Gateway: `GET http://<gw>:9091/health`, `GET /metrics`, `GET /active`

---

## 11. Troubleshooting

| Symptom | Check |
|---------|--------|
| Login fails for everyone | LDAP URL/bind; rate limit; clock skew if OIDC; JWKS unreachable |
| Connect forbidden | Role grants or JIT window; break-glass reason length |
| Gateway “session start failed” | Token reuse; `GATEWAY_SHARED_SECRET` mismatch; API down |
| `gateway_id mismatch` | `GATEWAY_ID` must match the gateway stamped on connect |
| SSH auth failed on host | Wrong auth mode; missing key; CA not trusted for `managed_cert`; password |
| Host key mismatch | Host was rebuilt—clear pin in `asset_host_keys` only after verification |
| SFTP path denied | Asset `sftp_allow_prefixes` / `SFTP_ALLOW_PREFIXES` |
| Replay 404 | `RECORDINGS_DIR` mismatch between API and gateway; session never ended cleanly |
| Kill does nothing | Session gateway HTTP URL; gateway HTTP bind; session already gone |
| Client can’t reach API | CORS/TLS; wrong base URL; CSP only affects admin UI in-browser |

Logs: set `RUST_LOG=serverdesk_api=debug,serverdesk_gateway=debug` when hunting issues (avoid leaving debug on in production). SSH command audit lines use target `serverdesk_gateway::ssh_audit`.

---

## 12. Developer notes

- Migrations: `serverdesk-api/migrations/` applied on startup (`db::migrate`).
- Admin static files: `serverdesk-api/admin/` served at `/admin/`.
- API contract for integrators: `serverdesk-api/docs/api-contract.md`.
- Gateway client protocol (hello → ready → binary): `serverdesk-gateway/README.md`.
- Do not commit `.env` or production databases.

When changing connect or dial behavior, update the API contract and this handbook in the same change.

---

## 13. Quick reference — default ports

| Service | Port | Protocol |
|---------|------|----------|
| API + admin | 8080 | HTTP |
| Gateway sessions | 9090 | WebSocket |
| Gateway metrics/admin | 9091 | HTTP |

Dev credentials (empty DB, no LDAP): `admin` / `admin`, `operator` / `operator`.
