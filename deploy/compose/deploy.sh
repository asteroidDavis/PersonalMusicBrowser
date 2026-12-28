#!/usr/bin/env bash
# Single-script SSH deployer for the Music Browser Docker Compose control plane.
#
# Runs from either:
#   - PersonalMusicBrowser (renders the Compose bundle from the Helm chart first), or
#   - PersonalMusicBrowser-DockerCompose (uses the pre-rendered docker-compose.yml).
#
# Usage:
#   HOST=user@192.168.1.50 LAN_IP=192.168.1.50 ./deploy/compose/deploy.sh
#   ./deploy.sh user@192.168.1.50 [--dry-run]
#
# Optional environment variables:
#   HOST            SSH target (user@host); can also be passed as $1.
#   LAN_IP          LAN IPv4 address for TLS SAN + CoreDNS (defaults to host part of HOST).
#   LAN_SUBNET      CIDR for LAN CA NameConstraints (default: derived /24 of LAN_IP).
#   HOSTNAME_FQDN   Control-plane FQDN (default: music.home.arpa).
#   REMOTE_DIR      Remote install path (default: /opt/music-browser).
#   IMAGE_PREFIX    Container registry prefix (default: ghcr.io/asteroiddavis/).
#   IMAGE_TAG       Image tag (default: latest).
#   LAN_CA_DIR      Local directory for LAN CA root + issued leaves (default: ~/.config/music-browser-ca).
#   HTTP_PORT       Published HTTP port (default: 80).
#   HTTPS_PORT      Published HTTPS port (default: 443).
#   DNS_PORT        Published CoreDNS UDP/TCP port (default: 53).
#   SSH_OPTS        Extra flags passed to ssh (space-separated).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help)
            sed -n '2,23p' "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            if [ -z "${HOST:-}" ]; then
                HOST="$1"
                shift
            else
                printf 'deploy: unexpected argument: %s\n' "$1" >&2
                exit 2
            fi
            ;;
    esac
done

die() { printf 'deploy: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

[ -n "${HOST:-}" ] || die "HOST is required (e.g. HOST=user@192.168.1.50 $0)"

HOST_ONLY="${HOST#*@}"
LAN_IP="${LAN_IP:-$HOST_ONLY}"
HOSTNAME_FQDN="${HOSTNAME_FQDN:-music.home.arpa}"
REMOTE_DIR="${REMOTE_DIR:-/opt/music-browser}"
IMAGE_PREFIX="${IMAGE_PREFIX:-ghcr.io/asteroiddavis/}"
IMAGE_TAG="${IMAGE_TAG:-latest}"
LAN_CA_DIR="${LAN_CA_DIR:-$HOME/.config/music-browser-ca}"
HTTP_PORT="${HTTP_PORT:-80}"
HTTPS_PORT="${HTTPS_PORT:-443}"
DNS_PORT="${DNS_PORT:-53}"

if [ -z "${LAN_SUBNET:-}" ]; then
    # Derive /24 from IPv4 LAN_IP when possible; fall back to RFC1918 /16.
    if [[ "$LAN_IP" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
        LAN_SUBNET="${BASH_REMATCH[1]}.0/24"
    else
        LAN_SUBNET="192.168.0.0/16"
    fi
fi

# Locate lan-ca.sh (either beside this script in the Compose repo, or in deploy/tls/).
if [ -f "$HERE/lan-ca.sh" ]; then
    LAN_CA_SH="$HERE/lan-ca.sh"
elif [ -f "$HERE/../tls/lan-ca.sh" ]; then
    LAN_CA_SH="$HERE/../tls/lan-ca.sh"
else
    die "could not find lan-ca.sh next to $0 or in ../tls/"
fi

STAGING="$(mktemp -d)"
cleanup() { rm -rf "$STAGING"; }
trap cleanup EXIT

BUNDLE_DIR="$STAGING/bundle"
mkdir -p "$BUNDLE_DIR/tls" "$BUNDLE_DIR/trust"

# 1. Prepare Compose bundle (use pre-rendered bundle if present, else render from Helm).
if [ -f "$HERE/docker-compose.yml" ]; then
    log "Using pre-rendered Compose bundle in $HERE"
    cp "$HERE/docker-compose.yml" "$BUNDLE_DIR/docker-compose.yml"
    cp -R "$HERE/traefik" "$BUNDLE_DIR/traefik"
    cp -R "$HERE/coredns" "$BUNDLE_DIR/coredns"
elif [ -f "$HERE/render.sh" ]; then
    log "Rendering Compose bundle from Helm chart"
    LAN_IP="$LAN_IP" HOSTNAME_FQDN="$HOSTNAME_FQDN" \
        bash "$HERE/render.sh" --out "$BUNDLE_DIR"
else
    die "neither docker-compose.yml nor render.sh found in $HERE"
fi

# 2. Ensure LAN CA exists locally (root key stays on this machine, never copied to host).
if [ ! -f "$LAN_CA_DIR/ca.crt" ]; then
    log "Initializing LAN CA in $LAN_CA_DIR (subnet $LAN_SUBNET)"
    LAN_CA_DIR="$LAN_CA_DIR" bash "$LAN_CA_SH" init "$LAN_SUBNET"
fi
if [ ! -f "$LAN_CA_DIR/$HOSTNAME_FQDN/tls.crt" ]; then
    log "Issuing leaf certificate for $HOSTNAME_FQDN ($LAN_IP)"
    LAN_CA_DIR="$LAN_CA_DIR" bash "$LAN_CA_SH" issue "$HOSTNAME_FQDN" "$LAN_IP"
fi
if [ ! -f "$LAN_CA_DIR/music-browser-ca.mobileconfig" ]; then
    LAN_CA_DIR="$LAN_CA_DIR" bash "$LAN_CA_SH" mobileconfig
fi

LEAF_DIR="$LAN_CA_DIR/$HOSTNAME_FQDN"
if [ -f "$LEAF_DIR/fullchain.crt" ]; then
    cp "$LEAF_DIR/fullchain.crt" "$BUNDLE_DIR/tls/tls.crt"
else
    cp "$LEAF_DIR/tls.crt" "$BUNDLE_DIR/tls/tls.crt"
fi
cp "$LEAF_DIR/tls.key" "$BUNDLE_DIR/tls/tls.key"
chmod 0644 "$BUNDLE_DIR/tls/tls.key"

cp "$LAN_CA_DIR/ca.crt" "$BUNDLE_DIR/trust/ca.crt"
[ -f "$LAN_CA_DIR/ca.cer" ] && cp "$LAN_CA_DIR/ca.cer" "$BUNDLE_DIR/trust/ca.cer"
[ -f "$LAN_CA_DIR/music-browser-ca.mobileconfig" ] && \
    cp "$LAN_CA_DIR/music-browser-ca.mobileconfig" "$BUNDLE_DIR/trust/music-browser-ca.mobileconfig"
FINGERPRINT="$(LAN_CA_DIR="$LAN_CA_DIR" bash "$LAN_CA_SH" fingerprint)"
printf '%s\n' "$FINGERPRINT" >"$BUNDLE_DIR/trust/fingerprint"

cat >"$BUNDLE_DIR/.env" <<EOF
COMPOSE_PROJECT_NAME=music-browser
BIND_IP=0.0.0.0
LAN_IP=$LAN_IP
HOSTNAME_FQDN=$HOSTNAME_FQDN
HTTP_PORT=$HTTP_PORT
HTTPS_PORT=$HTTPS_PORT
DNS_PORT=$DNS_PORT
IMAGE_PREFIX=$IMAGE_PREFIX
IMAGE_TAG=$IMAGE_TAG
TLS_CERT_DIR=$REMOTE_DIR/tls
TRUST_DIR=$REMOTE_DIR/trust
DATA_DIR=$REMOTE_DIR/data
EOF

if [ "$DRY_RUN" -eq 1 ]; then
    log "[dry-run] Would sync $BUNDLE_DIR -> $HOST:$REMOTE_DIR"
    ls -la "$BUNDLE_DIR" "$BUNDLE_DIR/tls" "$BUNDLE_DIR/trust"
    log "[dry-run] .env contents:"
    cat "$BUNDLE_DIR/.env"
    log "[dry-run] Would run on $HOST: cd $REMOTE_DIR && docker compose pull && docker compose up -d --wait"
    log "[dry-run] CA fingerprint: $FINGERPRINT"
    exit 0
fi

SSH_ARGS=()
if [ -n "${SSH_OPTS:-}" ]; then
    # shellcheck disable=SC2206
    SSH_ARGS=($SSH_OPTS)
fi

log "Preparing $REMOTE_DIR on $HOST"
# shellcheck disable=SC2029
ssh "${SSH_ARGS[@]}" "$HOST" \
    "mkdir -p '$REMOTE_DIR/tls' '$REMOTE_DIR/trust' '$REMOTE_DIR/data/app' '$REMOTE_DIR/data/pb' && chmod 0777 '$REMOTE_DIR/data/app' '$REMOTE_DIR/data/pb'"

log "Syncing Compose bundle, leaf TLS cert, and public /trust files to $HOST:$REMOTE_DIR"
# shellcheck disable=SC2029
tar -C "$BUNDLE_DIR" -cf - . | ssh "${SSH_ARGS[@]}" "$HOST" "tar -C '$REMOTE_DIR' -xf -"

log "Pulling images and starting control plane on $HOST"
# shellcheck disable=SC2029
ssh "${SSH_ARGS[@]}" "$HOST" \
    "cd '$REMOTE_DIR' && docker compose pull && docker compose up -d --wait --wait-timeout 120"

log "Verifying HTTPS /healthz on $HOSTNAME_FQDN ($LAN_IP:$HTTPS_PORT)"
curl --fail --silent --show-error \
    --cacert "$LAN_CA_DIR/ca.crt" \
    --resolve "$HOSTNAME_FQDN:$HTTPS_PORT:$LAN_IP" \
    "https://$HOSTNAME_FQDN:$HTTPS_PORT/healthz" >/dev/null

log "Control plane is healthy!"
printf '  HTTPS URL:      https://%s\n' "$HOSTNAME_FQDN"
printf '  Device trust:   http://%s/trust\n' "$HOSTNAME_FQDN"
printf '  CA fingerprint: %s\n' "$FINGERPRINT"
