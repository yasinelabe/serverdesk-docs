# ServerDesk — hardened production deployment

**Audience:** platform operators, security engineers, and anyone deploying API + gateway + clients for company mode.

This guide describes a **defense-in-depth** layout for ServerDesk. It complements (not replaces) the [platform handbook](serverdesk-platform.md), [security baseline](../serverdesk-api/docs/security-baseline.md), and [host firewall lockdown](../serverdesk-gateway/docs/firewall-lockdown.md).

---

## 1. Security goals

| Goal | How the platform supports it |
|------|------------------------------|
| Operators never hold company host keys | Credentials stay on API/gateway; clients use asset id + short-lived connect tokens |
| No bypass of access policy | LDAP/OIDC login, RBAC, grants, JIT, break-glass auditing on the API |
| No direct laptop → production SSH/RDP | Host firewalls allow only gateway source IPs |
| Stolen laptop ≠ long-lived access | Session JWT TTL; connect tokens are short-lived and **one-time** (`jti`) |
| Compromised gateway ≠ arbitrary dial | Dial info only via authenticated internal API + bound session row |
| Evidence for compliance | Audit log, optional SIEM webhook, session recordings |

**Out of scope today:** full PAM, endpoint DLP, mutual TLS baked into the app binaries, or multi-writer API HA. TLS and network zoning are **deployment** responsibilities.

---

## 2. Reference architecture (recommended)

Split the estate into zones. Example:

```
                    Internet / corp WAN
                            │
                    ┌───────▼────────┐
                    │ TLS reverse     │
                    │ proxy (nginx,   │
                    │ Caddy, IIS)     │
                    └───────┬────────┘
                            │ HTTPS / WSS only
         ┌──────────────────┼──────────────────┐
         │   DMZ / app tier │                  │
         │  ┌─────────────▼─────────────┐    │
         │  │ serverdesk-api             │    │
         │  │  LISTEN=127.0.0.1:8080     │    │
         │  │  Admin + /api              │    │
         │  └─────────────┬───────────────┘    │
         │                │ HTTP(S) internal   │
         │  ┌─────────────▼───────────────┐   │
         │  │ serverdesk-gateway (1..N)  │   │
         │  │  WS :9090  (not public)    │   │
         │  │  HTTP :9091 (mgmt only)    │   │
         │  └─────────────┬───────────────┘   │
         └────────────────┼───────────────────┘
                          │ SSH 22 / RDP 3389 only
                    ┌─────▼──────────────────────┐
                    │ Production / server VLAN    │
                    │ (hosts firewall → gateway)  │
                    └────────────────────────────┘
```

### Routing choices

| Pattern | When to use | Notes |
|---------|-------------|--------|
| **API WebSocket proxy** (default) | Most enterprises | Clients use `wss://<api>/api/gateway/{id}/session`; gateway WS **not** exposed on the internet. `gateway_client_direct=false`. |
| **Direct gateway WSS** | Dedicated gateway VIP, strict firewall | Clients dial gateway URL from connect response; operators must reach gateway network. |
| **Split admin** | High security | `/admin/` only on management VPN or split DNS; same API process, different vhost + IP allowlist. |

---

## 3. TLS and reverse proxy

**Requirement:** All operator traffic to the API uses **HTTPS**. WebSockets use **WSS** (`Upgrade` through the same proxy).

| Surface | Bind in app | Expose via proxy |
|---------|-------------|------------------|
| API HTTP | `LISTEN=127.0.0.1:8080` (or private IP) | `https://serverdesk.company.tld` |
| Gateway session/SFTP WS | `LISTEN_WS=0.0.0.0:9090` on **private** NIC | Optional `wss://gw…` **or** only loopback + API proxy |
| Gateway admin HTTP | `LISTEN_HTTP=127.0.0.1:9091` | **Do not** publish to the internet |

**Proxy headers:** Terminate TLS at the proxy and forward `X-Forwarded-Proto: https` so connect responses use `wss://` for client URLs.

**Hardening:**

- Modern TLS (1.2+), strong ciphers, HSTS on the public API hostname.
- Separate certificates for API and gateway if both are public.
- Rate limiting at the proxy on `/api/auth/login` (in addition to API `LOGIN_RATE_LIMIT_PER_MIN`).

---

## 4. Secrets and key material

### 4.1 Mandatory secrets

| Secret | Where | Purpose | Production rule |
|--------|-------|---------|-----------------|
| `JWT_SECRET` | API **and every gateway** | Session JWT, connect JWT, watch JWT (HS256) | ≥32 random bytes; **identical** on all gateways; rotate in a maintenance window |
| `GATEWAY_SHARED_SECRET` | API + gateway (fleet default) | `X-Gateway-Auth` on gateway→API and API→gateway kill | ≥32 random; replace dev defaults |
| Per-gateway auth secret | API DB (`gateways.auth_secret_enc`) + matching env on **that** gateway | Finer isolation than one fleet secret | Set in Admin → Gateways when running multiple gateways |
| `ASSET_KEY_ENCRYPTION_KEY` | API only | Encrypt asset PEMs/passwords at rest | **Independent** of `JWT_SECRET` in production (do not rely on fallback) |

Generate examples:

```bash
openssl rand -base64 48   # JWT_SECRET, GATEWAY_SHARED_SECRET
openssl rand -base64 48   # ASSET_KEY_ENCRYPTION_KEY
```

Store in a vault (HashiCorp Vault, cloud SM) or sealed files with `0600` and systemd `EnvironmentFile` — never in git.

### 4.2 Rotation

1. **JWT_SECRET:** Stop gateways → update API + all gateways → restart. Invalidates all logged-in sessions and in-flight connect tokens (acceptable in a announced window).
2. **GATEWAY_SHARED_SECRET / per-gateway secret:** Update API settings/DB row → update gateway env → restart gateway → verify `/health` and a test connect.
3. **ASSET_KEY_ENCRYPTION_KEY:** Changing this requires re-encrypting or re-uploading asset keys (plan before rotating).

### 4.3 What never leaves the server

- Asset private keys and managed passwords (decrypted only on internal **`GET /api/internal/assets/{id}/dial`** after `GatewayAuth` + session binding).
- Internal CA private key (SSH user cert minting).

Clients receive **connect tokens** and display metadata only.

---

## 5. API ↔ gateway trust

Two mechanisms work together:

### 5.1 Gateway → API (control)

Every internal call includes:

- `X-Gateway-Id` — must match the gateway row and the session’s `gateway_id` for dial/start.
- `X-Gateway-Auth` — compared in **constant time** to the per-gateway or fleet secret.

**Critical endpoints:**

| Endpoint | Why it matters |
|----------|----------------|
| `POST /api/internal/sessions/{id}/start` | Consumes one-time `jti`; marks session `active`; rejects wrong `gateway_id` |
| `GET /api/internal/assets/{id}/dial?sessionId=` | Returns credentials; requires pending/active session for that asset + gateway |
| `POST /api/sessions/{id}/end` | Closes session lifecycle from gateway |
| `POST /api/internal/gateway-events` | Audit feed from gateway |

**Deploy rule:** `API_BASE_URL` on the gateway must be **HTTPS** if the path crosses an untrusted network (use private VLAN or TLS).

### 5.2 Client → gateway (data plane)

1. User authenticates to API (session JWT).
2. `POST /api/connect` (RBAC, JIT, tickets, recording policy) creates `sessions_meta` + `connect_tokens(jti)`.
3. Client sends connect JWT on WebSocket `hello`.
4. Gateway verifies JWT locally (`JWT_SECRET`), checks `gateway_id`, calls **start** to burn `jti`, then **dial**.

Replay of the same connect token fails at start. Forged tokens without a matching pending session cannot obtain dial info.

### 5.3 API → gateway (admin)

Kill and metrics use gateway HTTP with `X-Gateway-Auth`. Bind `:9091` to **localhost or management network** only. Watch uses a short-lived **watch** JWT issued by the API, not the shared secret alone.

---

## 6. Network and firewall

### 6.1 Host lockdown (required)

Production SSH/RDP must accept connections **only from gateway IPs**. See [firewall-lockdown.md](../serverdesk-gateway/docs/firewall-lockdown.md).

**Validation:**

- `ssh user@prod` from an operator PC → **fails** (timeout/refused).
- ServerDesk connect to the same asset → **succeeds**.

### 6.2 Gateway egress

- Gateway nodes need outbound TCP to **API** (dial, start, end) and to **asset** hostnames/ports.
- No requirement for gateways to accept inbound from the internet if you use the **API WebSocket proxy** exclusively.

### 6.3 Database

- Prefer **MySQL** on a private subnet for production (not SQLite on a shared NFS share).
- API is single-writer; one active API instance behind the proxy (or sticky sessions not required for API if stateless except DB).

---

## 7. Authentication and authorization

### 7.1 Prefer enterprise IdP

| Mode | Recommendation |
|------|------------------|
| **OIDC** (Entra, Okta, …) | Preferred for SSO + IdP MFA; set `OIDC_*`, map groups → roles |
| **LDAP** | Air-gapped or legacy AD; lock `LDAP_*`, schedule sync, least-privilege bind DN |
| **Local users** | **Disable or rotate** default `admin`/`operator` seeds before go-live |

Enable **step-up** patterns already in the client (domain password confirm before connect) where policy requires.

### 7.2 RBAC minimum

| Role | Typical permissions |
|------|---------------------|
| Operator | `asset.view`, `asset.connect` + grants on assets |
| Approver | `access.approve` for JIT |
| Auditor | `session.replay`, read-only audit |
| Admin | `org.admin` — few humans; MFA at IdP |

Use **JIT** for sensitive assets; **break-glass** only with `break_glass` permission + reason (audited). Tag prod assets with `REQUIRE_TICKET_TAGS` and enforce ticket ids on connect.

### 7.3 Session lifetime

- Keep `CONNECT_TOKEN_TTL_SECS` low (e.g. **60–120**).
- Tune `SESSION_TOKEN_TTL_SECS` to match corporate session policy (default 8h).
- Idle lock in the desktop client for shared workstations.

---

## 8. Gateway hardening

| Control | Setting / action |
|---------|------------------|
| Unique `GATEWAY_ID` per instance | Must match connect token and DB row |
| `SSH_COMMAND_AUDIT=true` | Passive input auditing |
| SFTP path limits | Per-asset `sftp_allow_prefixes` + optional `SFTP_ALLOW_PREFIXES` |
| SSH host keys | First-seen pin via API; investigate mismatches |
| `managed_cert` | Short `SSH_CERT_TTL_SECS`; install **CA pubkey only** on hosts |
| Recordings | Shared `RECORDINGS_DIR`; queue cap prevents live-session stall |
| OS | Dedicated VM/container; patch monthly; no unrelated services |

---

## 9. Desktop client distribution

| Control | Action |
|---------|--------|
| **Stamped builds only** | Operators download from Admin → Desktop Clients; API rejects unstamped clients when enforcement is on |
| **API URL in stamp** | Prevents casual phishing to a rogue API |
| **Code signing** | Authenticode (EV recommended) to satisfy SmartScreen — signing must be **last** step after stamp trailer |
| **Version hygiene** | Remove old installs; avoid pinned shortcuts to stale `serverdesk.exe` |

Company mode must not store company PEMs in the local SQLite inventory.

---

## 10. Data protection and compliance

| Data | Location | Hardening |
|------|----------|-----------|
| Audit events | API DB | `AUDIT_RETENTION_DAYS`; export to SIEM via `SIEM_WEBHOOK_URL` |
| Recordings | `RECORDINGS_DIR` | Encrypt volume at rest; `RECORDING_RETENTION_DAYS`; restrict filesystem ACLs |
| Backups | Off-site | Encrypt backups; include DB + recordings; test restore |
| Admin UI | `/admin/` | CSP in app; strong admin auth; consider IP allowlist on proxy |

---

## 11. Monitoring and incident response

| Signal | Source |
|--------|--------|
| Failed logins | API audit + rate limit |
| `host_key_mismatch` / `session_failed` | Gateway events → audit |
| Connect denied (RBAC/JIT) | API audit |
| Gateway health | `GET /health` (API), gateway metrics HTTP (internal) |
| Active sessions | Admin Sessions tab; kill path for compromise |

**Incident playbooks (short):**

1. **Stolen operator laptop** — revoke IdP session, shorten JWT TTL policy, review audit for that user id, kill open sessions.
2. **Suspected gateway compromise** — drain gateway (disable in Admin), rotate gateway secret + JWT if needed, review dial audit.
3. **Leaked `GATEWAY_SHARED_SECRET`** — rotate secret on API and all gateways; review internal API access logs if available.

---

## 12. Pre-production checklist

### Infrastructure

- [ ] TLS on public API hostname; WSS for sessions (proxy or direct)
- [ ] API and gateway bound to private/loopback where appropriate
- [ ] Gateway `:9091` not reachable from untrusted networks
- [ ] MySQL (or hardened SQLite on local disk) with backups
- [ ] Recordings volume shared or replicated API ↔ gateway

### Secrets

- [ ] Dev `JWT_SECRET` / `GATEWAY_SHARED_SECRET` removed
- [ ] `ASSET_KEY_ENCRYPTION_KEY` set independently
- [ ] Per-gateway secrets configured if multi-gateway
- [ ] Secrets not in git; file permissions restricted

### Access control

- [ ] Default seeded passwords changed or local logins disabled
- [ ] OIDC/LDAP with MFA at IdP
- [ ] Roles and asset grants least-privilege
- [ ] JIT / tickets configured for production tags
- [ ] Break-glass limited and audited

### Network

- [ ] All managed hosts: SSH/RDP only from gateway IPs ([checklist](../serverdesk-gateway/docs/firewall-lockdown.md))
- [ ] Spot-test direct SSH/RDP from laptops fails

### Client

- [ ] Stamped client builds published from Admin
- [ ] Code signing on Windows downloads (recommended)
- [ ] Operators trained: no legacy shortcuts / old binaries

### Functional smoke test

- [ ] Login → asset list → SSH terminal via gateway
- [ ] SFTP via gateway (separate WS; same policy)
- [ ] Session appears in Admin; replay works
- [ ] Kill session from Admin works
- [ ] Connect token reuse fails on second WebSocket hello

---

## 13. Related documents

| Document | Path |
|----------|------|
| Platform handbook | [serverdesk-platform.md](serverdesk-platform.md) |
| Security baseline (code defaults) | [serverdesk-api/docs/security-baseline.md](../serverdesk-api/docs/security-baseline.md) |
| Host firewall | [serverdesk-gateway/docs/firewall-lockdown.md](../serverdesk-gateway/docs/firewall-lockdown.md) |
| Gateway protocol & env | [serverdesk-gateway/README.md](../serverdesk-gateway/README.md) |
| API contract | [serverdesk-api/docs/api-contract.md](../serverdesk-api/docs/api-contract.md) |
| Release packaging | [serverdesk-platform-release.md](serverdesk-platform-release.md) |

---

## 14. Environment-specific notes (Telesom lab)

For the internal lab (`https://pam.telesom.com` → lab API IP, split-DNS / hosts file):

- Treat lab secrets as **non-production** but still avoid shipping dev defaults to operator PCs.
- Use API WebSocket proxy (`gateway_client_direct=false`) so clients only need **one HTTPS port** through the firewall.
- TLS lab bootstrap: [deploy/nginx-serverdesk.conf.example](deploy/nginx-serverdesk.conf.example) and [deploy/setup-tls-lab.sh](deploy/setup-tls-lab.sh) (self-signed cert, nginx → `127.0.0.1:8080`, `X-Forwarded-Proto: https` for `wss://` connect URLs).
- When promoting to production, re-run this checklist on a **new** hostname, new secrets, and host firewall rules aimed at production gateway VIPs — do not copy lab `JWT_SECRET` into prod.