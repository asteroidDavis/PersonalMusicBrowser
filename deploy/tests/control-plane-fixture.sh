#!/usr/bin/env bash
# Composable fixture for control-plane E2E tests.
# Handles rendering the Compose stack, issuing an ephemeral LAN CA, starting
# containers, collecting inspect/memory stats, and tearing everything down.
#
# Usage:
#   deploy/tests/control-plane-fixture.sh up <workdir> <http_port> <https_port> <dns_port>
#   deploy/tests/control-plane-fixture.sh inspect <workdir>
#   deploy/tests/control-plane-fixture.sh down <workdir>
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
HOSTNAME_FQDN="${HOSTNAME_FQDN:-music.home.arpa}"
LAN_IP="${LAN_IP:-127.0.0.1}"

die() { printf 'fixture: %s\n' "$*" >&2; exit 1; }

cmd_up() {
    local workdir="${1:?workdir}" http_port="${2:?http_port}" https_port="${3:?https_port}" dns_port="${4:?dns_port}"
    local render="$REPO/deploy/compose/render.sh"
    local lan_ca="$REPO/deploy/tls/lan-ca.sh"
    [ -f "$render" ] || die "missing build-time translator script: $render"
    [ -f "$lan_ca" ] || die "missing LAN CA tooling script: $lan_ca"

    mkdir -p "$workdir/stack" "$workdir/ca" "$workdir/tls" "$workdir/trust" \
        "$workdir/data/app" "$workdir/data/pb"
    chmod 0777 "$workdir/data/app" "$workdir/data/pb"

    # 1. Render Compose stack from Helm chart values.
    LAN_IP="$LAN_IP" HOSTNAME_FQDN="$HOSTNAME_FQDN" \
        bash "$render" --out "$workdir/stack"

    # 2. Issue ephemeral LAN CA + leaf cert for the test stack.
    LAN_CA_DIR="$workdir/ca" bash "$lan_ca" init 127.0.0.0/8 >/dev/null
    LAN_CA_DIR="$workdir/ca" bash "$lan_ca" issue "$HOSTNAME_FQDN" "$LAN_IP" >/dev/null
    LAN_CA_DIR="$workdir/ca" bash "$lan_ca" mobileconfig >/dev/null

    local leaf_dir="$workdir/ca/$HOSTNAME_FQDN"
    if [ -f "$leaf_dir/fullchain.crt" ]; then
        cp "$leaf_dir/fullchain.crt" "$workdir/tls/tls.crt"
    else
        cp "$leaf_dir/tls.crt" "$workdir/tls/tls.crt"
    fi
    cp "$leaf_dir/tls.key" "$workdir/tls/tls.key"
    chmod 0644 "$workdir/tls/tls.key"

    cp "$workdir/ca/ca.crt" "$workdir/trust/ca.crt"
    [ -f "$workdir/ca/ca.cer" ] && cp "$workdir/ca/ca.cer" "$workdir/trust/ca.cer"
    [ -f "$workdir/ca/music-browser-ca.mobileconfig" ] && \
        cp "$workdir/ca/music-browser-ca.mobileconfig" "$workdir/trust/music-browser-ca.mobileconfig"
    LAN_CA_DIR="$workdir/ca" bash "$lan_ca" fingerprint >"$workdir/trust/fingerprint"

    local project
    project="mb-e2e-$(basename "$workdir" | tr -cd 'a-z0-9' | head -c 16)"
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
TLS_CERT_DIR=$workdir/tls
TRUST_DIR=$workdir/trust
DATA_DIR=$workdir/data
EOF

    docker compose --env-file "$workdir/fixture.env" \
        -f "$workdir/stack/docker-compose.yml" \
        up -d --wait --wait-timeout 90
}

cmd_inspect() {
    local workdir="${1:?workdir}"
    local ids
    mapfile -t ids < <(docker compose --env-file "$workdir/fixture.env" \
        -f "$workdir/stack/docker-compose.yml" ps -q)
    [ "${#ids[@]}" -gt 0 ] || die "no running containers in fixture"

    local inspect_json stats_out
    inspect_json="$(docker inspect "${ids[@]}")"
    stats_out="$(docker stats --no-stream --format '{{.Name}}	{{.MemUsage}}' "${ids[@]}")"

    INSPECT_JSON="$inspect_json" STATS_OUT="$stats_out" python3 - <<'PY'
import json, os

def parse_mib(usage: str) -> float:
    used = usage.split("/")[0].strip()
    for suffix, mult in [("GiB", 1024.0), ("MiB", 1.0), ("KiB", 1.0 / 1024.0), ("GB", 1000.0), ("MB", 1.0)]:
        if used.endswith(suffix):
            return float(used[:-len(suffix)].strip()) * mult
    return 0.0

containers = []
for c in json.loads(os.environ["INSPECT_JSON"]):
    user = c["Config"].get("User", "")
    uid = int(user.split(":")[0]) if user.split(":")[0].isdigit() else 0
    containers.append({
        "name": c.get("Name", "").lstrip("/"),
        "privileged": bool(c["HostConfig"].get("Privileged", False)),
        "uid": uid,
        "user": user,
    })

mem = {}
total_mib = 0.0
for line in os.environ["STATS_OUT"].splitlines():
    if "\t" in line:
        name, usage = line.split("\t", 1)
        mib = round(parse_mib(usage), 1)
        mem[name] = mib
        total_mib += mib

print(json.dumps({
    "containers": containers,
    "memory_mib_by_container": mem,
    "total_memory_mib": round(total_mib, 1),
}))
PY
}

cmd_down() {
    local workdir="${1:?workdir}"
    [ -f "$workdir/fixture.env" ] && [ -f "$workdir/stack/docker-compose.yml" ] || return 0
    docker compose --env-file "$workdir/fixture.env" \
        -f "$workdir/stack/docker-compose.yml" \
        down -v --remove-orphans >/dev/null 2>&1 || true
}

case "${1:-}" in
up | inspect | down)
    c="$1"
    shift
    "cmd_$c" "$@"
    ;;
*) die "usage: $0 {up|inspect|down} <workdir> [args...]" ;;
esac
