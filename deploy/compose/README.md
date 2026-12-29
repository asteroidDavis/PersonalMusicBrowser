# Docker Compose Control Plane (MVP)

The control plane runs on a single Docker bridge network with four core services plus an on-demand Certbot service:

- **Traefik OSS** — TLS 1.3 ingress, HTTP→HTTPS redirect, HSTS/security headers, JSON access logs
- **Certbot** (`--profile certbot`) — obtains and renews standard PEM certificates (`fullchain.pem` / `privkey.pem`) for `music-browser.nateadavis.com`
- **CoreDNS** — local-mode DNS mapping `music-browser.nateadavis.com` to `LAN_IP` and forwarding other queries upstream
- **PocketBase** — user authentication and ACL storage
- **music-browser** — core web application and bundled `music-operations` / `repomix` CLIs

`deploy/helm/music-browser/values*.yaml` is the single source of truth. `deploy/compose/render.sh` merges the Helm values with `yq` and substitutes them into `deploy/compose/templates/*` using `envsubst`.

## Prerequisites

- Docker Engine or [Colima](https://github.com/abiosoft/colima) already running with Docker Compose v2 (`docker compose`)
- `yq` (v4), `envsubst` (`gettext-base`), `curl`, and `openssl`
- For local DNS checks: `dig` (`dnsutils` / `bind`)

## Local Quickstart (`make start` / `make stop`)

1. Build local images once (or set `IMAGE_PREFIX=ghcr.io/asteroiddavis/ IMAGE_TAG=latest` to pull published images):

   ```bash
   make images
   ```

2. Start the local control plane:

   ```bash
   make start
   ```

   By default, `make start` binds to `127.0.0.1` on unprivileged ports (`8080`, `8443`, `1053`, and `8090` for PocketBase), issues a local ACME certificate via an ephemeral Pebble test server + Certbot, enables local browser access at `https://localhost:8443/` (with `http://localhost:8080/` redirecting to HTTPS) and PocketBase Admin UI at `http://localhost:8090/_/`, and stores state in `.local-control-plane/` (git-ignored).

3. Open **`https://localhost:8443/`** in your browser (accept the local dev certificate warning) or **`http://localhost:8090/_/`** for PocketBase Admin UI, or verify via CLI:

   ```bash
   curl -k https://localhost:8443/healthz

   curl --cacert .local-control-plane/acme-root.crt \
     --resolve music-browser.nateadavis.com:8443:127.0.0.1 \
     https://music-browser.nateadavis.com:8443/healthz

   dig +short @127.0.0.1 -p 1053 music-browser.nateadavis.com A
   ```

4. Stop the stack (keeps local data and certs):

   ```bash
   make stop
   # To also remove .local-control-plane/ data and certs:
   make stop PURGE=1
   ```

### Options (`make start` / `deploy/compose/local.sh` / `deploy/compose/deploy.sh`)

All options can be passed as Make arguments (`make start HTTP_PORT=80 HTTPS_PORT=443`) or environment variables:

| Variable | Local default (`make start`) | SSH default (`deploy.sh`) | Purpose |
|---|---|---|---|
| `HOSTNAME_FQDN` | `music-browser.nateadavis.com` | `music-browser.nateadavis.com` | Certificate and Traefik routing hostname |
| `LAN_IP` | `127.0.0.1` | Host IP from `HOST` | CoreDNS A-record target for `HOSTNAME_FQDN` |
| `BIND_IP` | `127.0.0.1` | `0.0.0.0` | Host interface to bind published ports |
| `HTTP_PORT` | `8080` | `80` | Host HTTP port (redirects to HTTPS; ACME HTTP-01) |
| `HTTPS_PORT` | `8443` | `443` | Host HTTPS port |
| `DNS_PORT` | `1053` | `53` | Host CoreDNS UDP/TCP port |
| `POCKETBASE_PORT` | `8090` | *(internal only)* | Local host port for PocketBase Admin UI (`/_/`) and API |
| `IMAGE_PREFIX` | `""` (local images) | `ghcr.io/asteroiddavis/` | Image registry prefix |
| `IMAGE_TAG` | `dev` | Chart `appVersion` | Image tag |
| `TLS_EMAIL` | `""` (Pebble local mode) | *required* | Certbot ACME registration email (never commit in plaintext) |
| `ACME_SERVER` | `""` (uses local Pebble) | Let's Encrypt production | ACME directory URL |
| `CSRF_SECRET` | Auto-generated | Auto-generated | 48-char hex secret persisted in `.env` |
| `STATE_DIR` | `.local-control-plane` | `REMOTE_DIR` (`/opt/music-browser`) | Data, certs, and rendered bundle directory |

## Remote SSH Deployment (1 Script)

From this repo or from the generated `PersonalMusicBrowser-DockerCompose` repository:

```bash
HOST=user@192.168.1.50 \
LAN_IP=192.168.1.50 \
TLS_EMAIL=you@example.com \
  deploy/compose/deploy.sh
```

`deploy.sh` renders (or uses the pre-rendered) Compose bundle, writes `.env` with mode `600`, syncs the bundle over SSH, runs `docker compose --profile certbot run --rm certbot` to issue or renew the TLS certificate, starts the stack with `docker compose pull && docker compose up -d --wait`, and verifies `https://music-browser.nateadavis.com/healthz`.

## Rendering Manually

```bash
deploy/compose/render.sh --out dist/compose
```

Pass `--values <file>` (repeatable), `--hostname <fqdn>`, `--lan-ip <ip>`, or `--image-tag <tag>` to override Helm values.

## Verification

Run the end-to-end control-plane suite locally (requires `jq`, `yq`, `dig`, `envsubst`, and `make images IMAGE_TAG=ci-e2e`):

```bash
CONTROL_PLANE_IMAGE_TAG=ci-e2e cargo test \
  --manifest-path music_browser/Cargo.toml \
  --test control_plane_e2e_tests \
  -- --ignored --test-threads=1 --nocapture
```
