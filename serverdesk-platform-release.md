# ServerDesk Platform — release & install

For architecture, configuration, day-to-day ops, and security, open **[serverdesk-platform.html](serverdesk-platform.html)** in a browser (or see [serverdesk-platform.md](serverdesk-platform.md)).

This note covers **packaging and what to put on which machine**.

## What operators install on PCs

**ServerDesk Client** — Windows installer (NSIS `.exe` and/or MSI).

Built artifacts (after release):

```
dist/serverdesk-platform-<version>/
  ServerDesk Client_<version>_x64-setup.exe   # recommended
  ServerDesk Client_<version>_x64_en-US.msi   # optional MSI
  serverdesk-api-<version>-windows-x64.zip
  serverdesk-gateway-<version>-windows-x64.zip
  CHECKSUMS.txt
  RELEASE_NOTES.txt
```

API and gateway zips are for **ops servers**, not every laptop.

### Windows installers vs official stamped clients

| Distribution | Who gets it | How |
|--------------|-------------|-----|
| **NSIS/MSI installers** (`ServerDesk Client_*_x64-setup.exe`) | General operator rollout | Built by `release-platform.sh` / `.ps1`. No API URL baked in; users type the API address (or use other org packaging). |
| **Stamped desktop clients** | Company official builds tied to this API | Base binaries live on the API host under `CLIENTS_DIR` (default `./clients`, often `~/serverdesk/api/clients`). Admins download from **Admin → System → Desktop Clients**; each file is stamped with this server’s API URL and an HMAC’d build id. Only stamped downloads (or the admin UI in the browser) can sign in. |

Windows stamp base: copy `serverdesk.exe` from `serverdesk-client/src-tauri/target/release/serverdesk.exe` after a release build into `clients/windows/serverdesk.exe` (the platform release script produces installers only, not this folder).

## Official Mac and Linux clients (stamped)

Linux and macOS base builds are **not** in the platform release bundle today. Build them in CI or on a builder machine, stage them on the API host, then issue per-user downloads from the admin page.

### Build artifacts (GitHub Actions)

Workflow: `serverdesk-client/.github/workflows/desktop-clients.yml`

- Triggers: **workflow_dispatch** or push of tag `v*`
- **linux** job (Ubuntu): artifact `serverdesk-linux` containing `serverdesk` (primary stamp base), optional `ServerDesk.AppImage`, and `README.txt`
- **macos** job: artifact `serverdesk-macos` containing `ServerDesk.app.tar`, the `ServerDesk.app` folder, and `README.txt`

### Place bases on the API host

Set `CLIENTS_DIR` in the API `.env` if not using the default `./clients`. Expected layout:

| Platform | Path under `CLIENTS_DIR` | Notes |
|----------|--------------------------|--------|
| Windows | `windows/serverdesk.exe` | From local release build (see above). |
| Linux | `linux/serverdesk` | **Use the bare binary**, not AppImage. Stamps are a trailer on the executable; AppImage runs from a mount so `current_exe()` does not see the trailer. |
| macOS | `macos/ServerDesk.app.tar` or `macos/ServerDesk.app/` | Tar is preferred for upload. Admin downloads add `Contents/Resources/serverdesk-stamp.json` inside the bundle. |

Helper script (on the API server or from an artifact checkout):

```bash
# from serverdesk-api/
chmod +x scripts/stage-clients.sh
CLIENTS_DIR=~/serverdesk/api/clients ./scripts/stage-clients.sh /path/to/unzipped-artifacts
```

`artifacts-root` can be a folder containing `serverdesk-linux/` and `serverdesk-macos/` (GitHub download layout), or `serverdesk-client/dist` after `scripts/build-linux-docker.sh` / `scripts/build-macos.sh`.

### Operators (Linux / macOS)

1. Org admin opens **Admin → System → Desktop Clients**, confirms each platform shows **Ready**, and downloads the stamped build.
2. **Linux:** save the downloaded file, `chmod +x`, run `./serverdesk-<buildid>` (name varies).
3. **macOS:** extract the stamped `.app.tar`, open `ServerDesk.app` (first launch may require **Right-click → Open** for Gatekeeper).
4. Sign in with company credentials; no API URL field—the stamp supplies it.

Revoked builds cannot sign in; users must download again.

## One-command release (each new version)

From Git Bash / WSL on a machine with Rust, Node 20+, pnpm, and WebView2:

```bash
# from f:/telesom
./scripts/release-platform.sh 0.2.0
```

PowerShell:

```powershell
cd F:\telesom
.\scripts\release-platform.ps1 -Version 0.2.0
```

What the script does:

1. Bumps version in `serverdesk-api`, `serverdesk-gateway`, `serverdesk-client`
2. `cargo build --release` for API + gateway
3. `pnpm build:installer` (Tauri NSIS + MSI) for the client
4. Stages installers + zips under `dist/serverdesk-platform-<version>/`

### Client-only installer

```bash
cd serverdesk-client
pnpm install
bash scripts/bump-version.sh 0.2.0   # optional
pnpm build:installer
```

Output under `serverdesk-client/src-tauri/target/release/bundle/nsis/` and `.../msi/`.

## Install on another PC (operators)

1. Copy `ServerDesk Client_*_x64-setup.exe` to the PC
2. Run the installer (WebView2 bootstrapper downloads if needed)
3. Launch **ServerDesk Client**
4. Sign in with company LDAP (or seeded users) against your API URL, e.g. `https://serverdesk.company.local`

No company SSH keys are installed on the PC.

## Deploy API / gateway (ops)

Unzip each package on the server, copy `.env.example` → `.env`, set the same `JWT_SECRET`, then:

```powershell
# After unzip
.\install.ps1
.\run.ps1
```

Or use your own process manager / Windows Service wrapper.

See also:

- `serverdesk-gateway/docs/firewall-lockdown.md`
- `serverdesk-api/docs/security-baseline.md`
