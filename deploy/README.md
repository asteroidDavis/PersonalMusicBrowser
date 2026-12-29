# Deployment

`deploy/helm/music-browser/` is the single source of truth for the control plane. For the MVP, build-time translation renders a pure bridge-network Docker Compose stack from those Helm values (no Kubernetes or k3s required).

## Directory Structure

| Path | Purpose | Docs |
|---|---|---|
| `deploy/compose/` | Build-time Helm → Compose translator (`render.sh` + `templates/`), local `make start`/`make stop` runner (`local.sh`), and 1-script SSH deployer (`deploy.sh`) | [`deploy/compose/README.md`](compose/README.md) |
| `deploy/helm/music-browser/` | Helm chart (source of truth for services, Traefik OSS ingress, cert-manager TLS Secret hook, CoreDNS, and `values-mini*.yaml` resource profiles) | [`values.yaml`](helm/music-browser/values.yaml) |
| `deploy/images/` | Multi-arch (`amd64` + `arm64`) Dockerfiles and smoke tests for `music-browser` and `music-browser-pocketbase` | [`deploy/images/README.md`](images/README.md) |
| `deploy/mini/` | Read-only POSIX `sh` host preflight probe (`make mini-preflight`) for sizing small hosts (2–4 GB RAM) | [`deploy/mini/README.md`](mini/README.md) |
| `deploy/tests/` | Composable E2E control-plane fixture (`control-plane-fixture.sh`) driven by `music_browser/tests/control_plane_e2e_tests.rs` | — |

## Deployment Modes

### 1. Local development (Docker or Colima)

```bash
make images
make start
# Open https://localhost:8443/ in your browser
make stop
```

`make start` boots Traefik OSS, CoreDNS, PocketBase, and `music-browser` on a local bridge network using unprivileged ports (`8080`/`8443`/`1053`) and an ephemeral local ACME server (Pebble + Certbot). See [`deploy/compose/README.md`](compose/README.md) for all options.

### 2. Single-host MVP over SSH (Docker Compose)

```bash
HOST=user@192.168.1.50 \
LAN_IP=192.168.1.50 \
TLS_EMAIL=you@example.com \
  deploy/compose/deploy.sh
```

CI also publishes the rendered Compose bundle to `asteroidDavis/PersonalMusicBrowser-DockerCompose` via `.github/workflows/publish-compose.yml`.

### 3. Native Kubernetes / K3s (Helm)

Install the chart directly on an existing Kubernetes/K3s cluster with Traefik OSS and `cert-manager`:

```bash
helm upgrade --install music-browser deploy/helm/music-browser \
  -f deploy/helm/music-browser/values-mini.yaml \
  --set tls.certManagerClusterIssuer=letsencrypt-prod \
  --set 'lanDns.records.music-browser\.nateadavis\.com=<LAN_IP>'
```
