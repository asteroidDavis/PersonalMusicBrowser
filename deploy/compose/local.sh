#!/usr/bin/env bash
# Start or stop the bridge-network Docker Compose control plane locally
# against an already-running Docker or Colima daemon.
#
# Usage:
#   deploy/compose/local.sh start
#   deploy/compose/local.sh stop
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/../.." && pwd)"

PROJECT_NAME="${COMPOSE_PROJECT_NAME:-music-browser-local}"
STATE_DIR="${STATE_DIR:-${REPO_ROOT}/.local-control-plane}"
HOSTNAME_FQDN="${HOSTNAME_FQDN:-music-browser.nateadavis.com}"
LAN_IP="${LAN_IP:-127.0.0.1}"
BIND_IP="${BIND_IP:-127.0.0.1}"
HTTP_PORT="${HTTP_PORT:-8080}"
HTTPS_PORT="${HTTPS_PORT:-8443}"
DNS_PORT="${DNS_PORT:-1053}"
POCKETBASE_PORT="${POCKETBASE_PORT:-8090}"
IMAGE_PREFIX="${IMAGE_PREFIX-}"
IMAGE_TAG="${IMAGE_TAG:-dev}"
TLS_EMAIL="${TLS_EMAIL:-}"
ACME_SERVER="${ACME_SERVER:-}"
CSRF_SECRET="${CSRF_SECRET:-}"
PURGE="${PURGE:-0}"

PEBBLE_IMAGE="ghcr.io/letsencrypt/pebble:latest"
CERTBOT_IMAGE="certbot/certbot:latest"

main() {
    local subcommand="${1:-}"
    case "$subcommand" in
        start) cmd_start ;;
        stop) cmd_stop ;;
        *) die "usage: $0 {start|stop}" ;;
    esac
}

die() {
    echo "error: $*" >&2
    exit 1
}

cmd_start() {
    require_tools
    prepare_state_dirs
    render_stack
    configure_local_traefik
    configure_local_pocketbase
    ensure_csrf_secret
    write_env_file
    ensure_tls_cert
    start_compose_stack
    verify_local_health
}

cmd_stop() {
    stop_pebble
    if [[ -f "${STATE_DIR}/.env" && -f "${STATE_DIR}/stack/docker-compose.yml" ]]; then
        docker compose \
            --env-file "${STATE_DIR}/.env" \
            -f "${STATE_DIR}/stack/docker-compose.yml" \
            down --remove-orphans
    fi
    if [[ "$PURGE" == "1" ]]; then
        rm -rf "$STATE_DIR"
        echo "Removed local control-plane state at ${STATE_DIR}"
    fi
}

require_tools() {
    command -v docker >/dev/null 2>&1 || die "docker is required (start Colima or Docker first)"
    docker info >/dev/null 2>&1 || die "docker daemon is not reachable (is Colima/Docker running?)"
    command -v curl >/dev/null 2>&1 || die "curl is required"
}

prepare_state_dirs() {
    mkdir -p \
        "${STATE_DIR}/stack" \
        "${STATE_DIR}/letsencrypt" \
        "${STATE_DIR}/data/app" \
        "${STATE_DIR}/data/pb/pb_data"
    chmod 0777 "${STATE_DIR}/letsencrypt" "${STATE_DIR}/data/app" "${STATE_DIR}/data/pb" "${STATE_DIR}/data/pb/pb_data"
}

render_stack() {
    LAN_IP="$LAN_IP" HOSTNAME_FQDN="$HOSTNAME_FQDN" \
        bash "${SCRIPT_DIR}/render.sh" --out "${STATE_DIR}/stack"
}

configure_local_traefik() {
    local dynamic_yml="${STATE_DIR}/stack/traefik/dynamic.yml"
    local local_rule="Host(\`${HOSTNAME_FQDN}\`) || Host(\`localhost\`) || Host(\`127.0.0.1\`)"

    LOCAL_RULE="$local_rule" yq -i '
        .http.routers.music-browser-http.rule = strenv(LOCAL_RULE) |
        .http.routers.music-browser-https.rule = strenv(LOCAL_RULE)
    ' "$dynamic_yml"

    if [[ "$HTTPS_PORT" != "443" ]]; then
        LOCAL_HTTPS_PORT="$HTTPS_PORT" yq -i '
            .http.middlewares.https-redirect.redirectScheme.port = strenv(LOCAL_HTTPS_PORT)
        ' "$dynamic_yml"
    fi
}

configure_local_pocketbase() {
    local compose_yml="${STATE_DIR}/stack/docker-compose.yml"
    local pb_mapping="${BIND_IP}:${POCKETBASE_PORT}:8090"

    PB_PORT_MAPPING="$pb_mapping" yq -i '
        .services.pocketbase.ports = [strenv(PB_PORT_MAPPING)]
    ' "$compose_yml"
}

ensure_csrf_secret() {
    if [[ -n "$CSRF_SECRET" ]]; then
        return 0
    fi
    if [[ -f "${STATE_DIR}/.env" ]]; then
        local existing
        existing="$(grep -E '^CSRF_SECRET=' "${STATE_DIR}/.env" | head -n 1 | cut -d= -f2- || true)"
        if [[ -n "$existing" ]]; then
            CSRF_SECRET="$existing"
            return 0
        fi
    fi
    CSRF_SECRET="$(openssl rand -hex 24)"
}

write_env_file() {
    cat >"${STATE_DIR}/.env" <<EOF
COMPOSE_PROJECT_NAME=${PROJECT_NAME}
BIND_IP=${BIND_IP}
LAN_IP=${LAN_IP}
HOSTNAME_FQDN=${HOSTNAME_FQDN}
HTTP_PORT=${HTTP_PORT}
HTTPS_PORT=${HTTPS_PORT}
DNS_PORT=${DNS_PORT}
IMAGE_PREFIX=${IMAGE_PREFIX}
IMAGE_TAG=${IMAGE_TAG}
DATA_DIR=${STATE_DIR}/data
LETSENCRYPT_DIR=${STATE_DIR}/letsencrypt
ACME_SERVER=${ACME_SERVER:-https://acme-v02.api.letsencrypt.org/directory}
TLS_EMAIL=${TLS_EMAIL}
CSRF_SECRET=${CSRF_SECRET}
EOF
    chmod 600 "${STATE_DIR}/.env"
}

ensure_tls_cert() {
    if [[ -f "${STATE_DIR}/letsencrypt/live/${HOSTNAME_FQDN}/fullchain.pem" ]]; then
        return 0
    fi
    if [[ -n "$ACME_SERVER" ]]; then
        [[ -n "$TLS_EMAIL" ]] || die "TLS_EMAIL is required when ACME_SERVER is set"
        docker compose \
            --env-file "${STATE_DIR}/.env" \
            -f "${STATE_DIR}/stack/docker-compose.yml" \
            --profile certbot run --rm certbot
        return 0
    fi
    issue_local_pebble_cert
}

issue_local_pebble_cert() {
    local pebble_net="${PROJECT_NAME}-acme"
    local pebble_name="${PROJECT_NAME}-pebble"
    local mgmt_addr

    trap 'stop_pebble' EXIT
    stop_pebble
    docker network create "$pebble_net" >/dev/null
    docker run -d --rm \
        --name "$pebble_name" \
        --network "$pebble_net" \
        -p 127.0.0.1:0:15000 \
        -e PEBBLE_VA_NOSLEEP=1 \
        -e PEBBLE_VA_ALWAYS_VALID=1 \
        "$PEBBLE_IMAGE" >/dev/null

    mgmt_addr="$(docker port "$pebble_name" 15000/tcp | head -n 1)"
    wait_for_pebble "$mgmt_addr"
    curl -sk "https://${mgmt_addr}/roots/0" >"${STATE_DIR}/acme-root.crt"

    docker run --rm \
        --network "$pebble_net" \
        -v "${STATE_DIR}/letsencrypt:/etc/letsencrypt" \
        --entrypoint sh \
        "$CERTBOT_IMAGE" \
        -c "certbot certonly --non-interactive --agree-tos --register-unsafely-without-email --standalone --http-01-port 5002 --server https://${pebble_name}:14000/dir --no-verify-ssl -d ${HOSTNAME_FQDN} && chmod -R a+rwX /etc/letsencrypt" \
        >/dev/null

    stop_pebble
    trap - EXIT
}

wait_for_pebble() {
    local mgmt_addr="$1"
    for _ in $(seq 1 20); do
        if curl -sk "https://${mgmt_addr}/roots/0" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done
    die "local Pebble ACME server did not become ready on ${mgmt_addr}"
}

stop_pebble() {
    docker rm -f "${PROJECT_NAME}-pebble" >/dev/null 2>&1 || true
    docker network rm "${PROJECT_NAME}-acme" >/dev/null 2>&1 || true
}

start_compose_stack() {
    docker compose \
        --env-file "${STATE_DIR}/.env" \
        -f "${STATE_DIR}/stack/docker-compose.yml" \
        up -d --wait --wait-timeout 90
}

verify_local_health() {
    local cacert_args=()
    if [[ -f "${STATE_DIR}/acme-root.crt" ]]; then
        cacert_args=(--cacert "${STATE_DIR}/acme-root.crt")
    fi
    curl -fsSk --max-time 15 \
        "https://localhost:${HTTPS_PORT}/healthz" >/dev/null
    curl -fsS --max-time 15 \
        "${cacert_args[@]}" \
        --resolve "${HOSTNAME_FQDN}:${HTTPS_PORT}:127.0.0.1" \
        "https://${HOSTNAME_FQDN}:${HTTPS_PORT}/healthz" >/dev/null
    curl -fsS --max-time 15 \
        "http://127.0.0.1:${POCKETBASE_PORT}/api/health" >/dev/null

    echo "Control plane running:"
    echo "  Browser:    https://localhost:${HTTPS_PORT}/ (accept local dev cert warning)"
    echo "  HTTP:       http://localhost:${HTTP_PORT}/ (redirects to HTTPS)"
    echo "  PocketBase: http://localhost:${POCKETBASE_PORT}/_/ (API: http://localhost:${POCKETBASE_PORT}/)"
    echo "  Domain:     https://${HOSTNAME_FQDN}:${HTTPS_PORT}/ (CoreDNS at ${BIND_IP}:${DNS_PORT} -> ${LAN_IP})"
    if [[ -f "${STATE_DIR}/acme-root.crt" ]]; then
        echo "  Local CA:   ${STATE_DIR}/acme-root.crt"
    fi
}

main "$@"
