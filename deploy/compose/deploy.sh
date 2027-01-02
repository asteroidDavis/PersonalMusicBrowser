#!/usr/bin/env bash
# Deploy the bridge-network Docker Compose control plane to a target host over SSH.
# Usage:
#   HOST=user@192.168.1.50 LAN_IP=192.168.1.50 TLS_EMAIL=you@example.com ./deploy.sh
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

HOST="${HOST:?set HOST=user@host (SSH target)}"
REMOTE_DIR="${REMOTE_DIR:-/opt/music-browser}"
HOSTNAME_FQDN="${HOSTNAME_FQDN:-music-browser.nateadavis.com}"
LAN_IP="${LAN_IP:-${HOST#*@}}"
BIND_IP="${BIND_IP:-0.0.0.0}"
HTTP_PORT="${HTTP_PORT:-80}"
HTTPS_PORT="${HTTPS_PORT:-443}"
DNS_PORT="${DNS_PORT:-53}"
TLS_EMAIL="${TLS_EMAIL:?set TLS_EMAIL for Certbot ACME registration (never commit in plaintext)}"
ACME_SERVER="${ACME_SERVER:-https://acme-v02.api.letsencrypt.org/directory}"
CSRF_SECRET="${CSRF_SECRET:-}"
BUNDLE_DIR="${BUNDLE_DIR:-}"
SSH_OPTS="${SSH_OPTS:-}"
WORK_DIR=""

main() {
    require_tools
    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf "${WORK_DIR:-}"' EXIT

    local bundle
    bundle="$(resolve_bundle_dir)"
    ensure_csrf_secret
    write_remote_env "${bundle}/.env"
    prepare_remote_dirs
    sync_bundle "$bundle"
    obtain_or_renew_cert
    start_remote_stack
    verify_remote_health
}

die() {
    echo "error: $*" >&2
    exit 1
}

require_tools() {
    command -v ssh >/dev/null 2>&1 || die "ssh is required"
    command -v tar >/dev/null 2>&1 || die "tar is required"
    command -v curl >/dev/null 2>&1 || die "curl is required"
}

run_ssh() {
    # shellcheck disable=SC2086,SC2029
    ssh $SSH_OPTS "$HOST" "$@"
}

resolve_bundle_dir() {
    if [[ -n "$BUNDLE_DIR" ]]; then
        [[ -f "${BUNDLE_DIR}/docker-compose.yml" ]] || die "missing docker-compose.yml in BUNDLE_DIR=${BUNDLE_DIR}"
        printf '%s' "$BUNDLE_DIR"
        return 0
    fi

    if [[ -f "${SCRIPT_DIR}/docker-compose.yml" ]]; then
        local staged="${WORK_DIR}/bundle"
        mkdir -p "$staged"
        cp -R "${SCRIPT_DIR}/." "$staged/"
        printf '%s' "$staged"
        return 0
    fi

    local rendered="${WORK_DIR}/bundle"
    LAN_IP="$LAN_IP" HOSTNAME_FQDN="$HOSTNAME_FQDN" \
        bash "${SCRIPT_DIR}/render.sh" --out "$rendered"
    printf '%s' "$rendered"
}

ensure_csrf_secret() {
    if [[ -n "$CSRF_SECRET" ]]; then
        return 0
    fi
    CSRF_SECRET="$(openssl rand -hex 24)"
}

write_remote_env() {
    local env_file="$1"
    cat >"$env_file" <<EOF
BIND_IP=${BIND_IP}
HTTP_PORT=${HTTP_PORT}
HTTPS_PORT=${HTTPS_PORT}
DNS_PORT=${DNS_PORT}
DATA_DIR=${REMOTE_DIR}/data
LETSENCRYPT_DIR=${REMOTE_DIR}/letsencrypt
ACME_SERVER=${ACME_SERVER}
TLS_EMAIL=${TLS_EMAIL}
CSRF_SECRET=${CSRF_SECRET}
EOF
    chmod 600 "$env_file"
}

prepare_remote_dirs() {
    # shellcheck disable=SC2029
    run_ssh "mkdir -p '${REMOTE_DIR}/data/app' '${REMOTE_DIR}/data/pb/pb_data' '${REMOTE_DIR}/letsencrypt' && \
        chown -R 10001:10001 '${REMOTE_DIR}/data/app' && \
        chown -R 10002:10002 '${REMOTE_DIR}/data/pb'"
}

sync_bundle() {
    local bundle="$1"
    # shellcheck disable=SC2029
    tar -C "$bundle" -cf - . | run_ssh "tar -C '${REMOTE_DIR}' -xf -"
}

obtain_or_renew_cert() {
    # shellcheck disable=SC2029
    run_ssh "cd '${REMOTE_DIR}' && \
        if [ ! -f '${REMOTE_DIR}/letsencrypt/live/${HOSTNAME_FQDN}/fullchain.pem' ]; then
            docker compose --profile certbot run --rm certbot
        else
            docker compose --profile certbot run --rm --entrypoint certbot certbot renew --non-interactive
        fi"
}

start_remote_stack() {
    # shellcheck disable=SC2029
    run_ssh "cd '${REMOTE_DIR}' && docker compose pull && docker compose up -d --wait"
}

verify_remote_health() {
    curl -fsS --max-time 15 \
        --resolve "${HOSTNAME_FQDN}:${HTTPS_PORT}:${LAN_IP}" \
        "https://${HOSTNAME_FQDN}:${HTTPS_PORT}/healthz" >/dev/null
    echo "Control plane healthy at https://${HOSTNAME_FQDN}:${HTTPS_PORT}/healthz"
}

main "$@"
