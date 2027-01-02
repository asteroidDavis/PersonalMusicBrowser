#!/usr/bin/env bash
# Composable fixture for control-plane E2E tests.
# Renders the Compose stack, issues an ACME certificate via Certbot against an
# ephemeral Pebble server, starts Docker Compose, inspects hardening/memory via
# jq, and tears everything down cleanly.
#
# Usage:
#   deploy/tests/control-plane-fixture.sh up <workdir> <http_port> <https_port> <dns_port>
#   deploy/tests/control-plane-fixture.sh inspect <workdir>
#   deploy/tests/control-plane-fixture.sh down <workdir>
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
HOSTNAME_FQDN="${HOSTNAME_FQDN:-music-browser.nateadavis.com}"
LAN_IP="${LAN_IP:-127.0.0.1}"
PEBBLE_IMAGE="${PEBBLE_IMAGE:-ghcr.io/letsencrypt/pebble:latest}"
CERTBOT_IMAGE="${CERTBOT_IMAGE:-certbot/certbot:latest}"

main() {
    local subcommand="${1:-}"
    shift || true

    case "$subcommand" in
        up) cmd_up "$@" ;;
        inspect) cmd_inspect "$@" ;;
        down) cmd_down "$@" ;;
        *) die "usage: $0 {up|inspect|down} <workdir> [args...]" ;;
    esac
}

die() {
    printf 'fixture: %s\n' "$*" >&2
    exit 1
}

project_name_for() {
    local workdir="$1"
    local slug
    slug="$(basename "$workdir" | tr -cd 'a-z0-9' | head -c 16)"
    printf 'mb-e2e-%s' "$slug"
}

cmd_up() {
    local workdir="${1:?workdir}"
    local http_port="${2:?http_port}"
    local https_port="${3:?https_port}"
    local dns_port="${4:?dns_port}"
    local project
    project="$(project_name_for "$workdir")"

    prepare_workdir "$workdir"
    render_stack "$workdir"
    issue_acme_test_cert "$workdir" "$project"
    write_fixture_env "$workdir" "$project" "$http_port" "$https_port" "$dns_port"
    start_compose_stack "$workdir"
}

cmd_inspect() {
    local workdir="${1:?workdir}"
    local ids=()
    mapfile -t ids < <(collect_container_ids "$workdir")
    [ "${#ids[@]}" -gt 0 ] || die "no running containers in fixture"

    local containers_json total_memory_mib
    containers_json="$(inspect_containers_json "${ids[@]}")"
    total_memory_mib="$(measure_memory_mib "${ids[@]}")"

    jq -n \
        --argjson containers "$containers_json" \
        --argjson total_memory_mib "$total_memory_mib" \
        '{containers: $containers, total_memory_mib: $total_memory_mib}'
}

cmd_down() {
    local workdir="${1:?workdir}"
    local project
    project="$(project_name_for "$workdir")"

    stop_pebble "$project"
    if [ -f "$workdir/fixture.env" ] && [ -f "$workdir/stack/docker-compose.yml" ]; then
        docker compose \
            --env-file "$workdir/fixture.env" \
            -f "$workdir/stack/docker-compose.yml" \
            down -v --remove-orphans >/dev/null 2>&1 || true
    fi
}

prepare_workdir() {
    local workdir="$1"
    mkdir -p \
        "$workdir/stack" \
        "$workdir/certs" \
        "$workdir/data/app" \
        "$workdir/data/pb/pb_data"
    chmod 0777 "$workdir/certs" "$workdir/data/app" "$workdir/data/pb" "$workdir/data/pb/pb_data"
}

render_stack() {
    local workdir="$1"
    local render="$REPO/deploy/compose/render.sh"
    [ -f "$render" ] || die "missing build-time translator script: $render"

    LAN_IP="$LAN_IP" HOSTNAME_FQDN="$HOSTNAME_FQDN" \
        bash "$render" --out "$workdir/stack"
}

issue_acme_test_cert() {
    local workdir="$1"
    local project="$2"
    local pebble_net="${project}-acme"
    local pebble_name="${project}-pebble"
    local mgmt_addr

    start_pebble "$pebble_net" "$pebble_name"
    mgmt_addr="$(docker port "$pebble_name" 15000/tcp | head -n 1)"
    wait_for_pebble "$mgmt_addr"
    fetch_pebble_root_ca "$mgmt_addr" "$workdir/acme-root.crt"
    run_certbot_against_pebble "$pebble_net" "$pebble_name" "$workdir/certs"
    stop_pebble "$project"
}

start_pebble() {
    local pebble_net="$1"
    local pebble_name="$2"

    docker network create "$pebble_net" >/dev/null
    docker run -d --rm \
        --name "$pebble_name" \
        --network "$pebble_net" \
        -p 127.0.0.1:0:15000 \
        -e PEBBLE_VA_NOSLEEP=1 \
        -e PEBBLE_VA_ALWAYS_VALID=1 \
        "$PEBBLE_IMAGE" >/dev/null
}

wait_for_pebble() {
    local mgmt_addr="$1"
    for _ in $(seq 1 20); do
        if curl -sk "https://${mgmt_addr}/roots/0" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done
    die "pebble ACME test server did not become ready on ${mgmt_addr}"
}

fetch_pebble_root_ca() {
    local mgmt_addr="$1"
    local out_path="$2"
    curl -sk "https://${mgmt_addr}/roots/0" >"$out_path"
    [ -s "$out_path" ] || die "failed to fetch pebble ACME root certificate"
}

run_certbot_against_pebble() {
    local pebble_net="$1"
    local pebble_name="$2"
    local certs_dir="$3"

    docker run --rm \
        --network "$pebble_net" \
        -v "$certs_dir:/etc/letsencrypt" \
        --entrypoint sh \
        "$CERTBOT_IMAGE" \
        -c "certbot certonly --non-interactive --agree-tos --register-unsafely-without-email --standalone --http-01-port 5002 --server https://${pebble_name}:14000/dir --no-verify-ssl -d ${HOSTNAME_FQDN} && chmod -R a+rwX /etc/letsencrypt" \
        >/dev/null
}

stop_pebble() {
    local project="$1"
    docker rm -f "${project}-pebble" >/dev/null 2>&1 || true
    docker network rm "${project}-acme" >/dev/null 2>&1 || true
}

write_fixture_env() {
    local workdir="$1"
    local project="$2"
    local http_port="$3"
    local https_port="$4"
    local dns_port="$5"

    cat >"$workdir/fixture.env" <<EOF
COMPOSE_PROJECT_NAME=$project
BIND_IP=127.0.0.1
LAN_IP=$LAN_IP
HOSTNAME_FQDN=$HOSTNAME_FQDN
HTTP_PORT=$http_port
HTTPS_PORT=$https_port
DNS_PORT=$dns_port
IMAGE_PREFIX=${CONTROL_PLANE_IMAGE_PREFIX:-}
IMAGE_TAG=${CONTROL_PLANE_IMAGE_TAG:-ci-e2e}
LETSENCRYPT_DIR=$workdir/certs
DATA_DIR=$workdir/data
TLS_EMAIL=${TLS_EMAIL:-ci-e2e@example.invalid}
EOF
}

start_compose_stack() {
    local workdir="$1"
    docker compose \
        --env-file "$workdir/fixture.env" \
        -f "$workdir/stack/docker-compose.yml" \
        up -d --wait --wait-timeout 90
}

collect_container_ids() {
    local workdir="$1"
    docker compose \
        --env-file "$workdir/fixture.env" \
        -f "$workdir/stack/docker-compose.yml" \
        ps -q
}

inspect_containers_json() {
    docker inspect "$@" | jq '[
        .[] | {
            name: (.Name | ltrimstr("/")),
            privileged: (.HostConfig.Privileged // false),
            user: (.Config.User // ""),
            uid: (((.Config.User // "") | split(":")[0]) | try tonumber catch 0)
        }
    ]'
}

measure_memory_mib() {
    docker stats --no-stream --format '{{.MemUsage}}' "$@" | jq -Rn '
        def to_mib:
            split("/")[0] | gsub("^\\s+|\\s+$"; "") |
            if endswith("GiB") then (rtrimstr("GiB") | tonumber) * 1024
            elif endswith("MiB") then (rtrimstr("MiB") | tonumber)
            elif endswith("KiB") then (rtrimstr("KiB") | tonumber) / 1024
            elif endswith("GB") then (rtrimstr("GB") | tonumber) * 1000
            elif endswith("MB") then (rtrimstr("MB") | tonumber)
            else 0 end;
        ([inputs | select(length > 0) | to_mib] | add // 0) * 10 | round / 10
    '
}

main "$@"
