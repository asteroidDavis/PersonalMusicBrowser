#!/usr/bin/env bash
# Smoke tests for the deploy/images builds — one scenario per image, plus a
# `manifest` scenario that builds the dual-platform OCI archives and asserts
# both arches are present (CI-only; needs docker buildx + QEMU).
#
# Usage:
#   test-images.sh                    # all loaded-image tests (default)
#   test-images.sh music-browser      # only the music-browser image tests
#   test-images.sh pocketbase         # only the pocketbase image tests
#   test-images.sh manifest           # dual-platform buildx -> OCI tarballs;
#                                     # assert amd64 + arm64 in each index
#
# Env overrides:
#   IMAGE_TAG             (default: dev) tag of the locally built images
#   IMAGE_PREFIX          (default: "") e.g. a registry/owner prefix
#   MUSIC_OPERATIONS_REF  (default: main) only used by the manifest scenario
#   POCKETBASE_VERSION    (default: 0.38.0) only used by the manifest scenario

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

IMAGE_TAG="${IMAGE_TAG:-dev}"
IMAGE_PREFIX="${IMAGE_PREFIX:-}"
MUSIC_OPERATIONS_REF="${MUSIC_OPERATIONS_REF:-main}"
POCKETBASE_VERSION="${POCKETBASE_VERSION:-0.38.0}"

MB_IMAGE="${IMAGE_PREFIX}music-browser:${IMAGE_TAG}"
PB_IMAGE="${IMAGE_PREFIX}music-browser-pocketbase:${IMAGE_TAG}"

CID=""
TMP_DIR=""

cleanup() {
    if [ -n "$CID" ]; then
        docker rm -f "$CID" >/dev/null 2>&1 || true
    fi
    if [ -n "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# Poll url until curl gets any HTTP response, the container dies, or ~60s
# elapse. Prints the http_code on success. Adapted from the /api/health wait
# loop in music_browser/scripts/run-pocketbase-integration-tests.sh.
wait_for_http() { # url container_id
    local url="$1" cid="$2" code=""
    for _ in $(seq 1 60); do
        code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$url" 2>/dev/null)" || code=""
        if [ -n "$code" ] && [ "$code" != "000" ]; then
            printf '%s' "$code"
            return 0
        fi
        docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null | grep -q true || return 1
        sleep 1
    done
    return 1
}

# Start the image (its CMD must serve on container_port), wait for the server,
# and assert path answers HTTP 200 on the published port.
serve_test() { # image container_port path
    local img="$1" port="$2" path="$3" host_port code
    CID="$(docker run -d -p "127.0.0.1::${port}" "$img")" || fail "docker run failed for $img"
    host_port="$(docker port "$CID" "${port}/tcp" | sed 's/.*://')"
    code="$(wait_for_http "http://127.0.0.1:${host_port}${path}" "$CID")" || true
    if [ "$code" != "200" ]; then
        docker logs "$CID" >&2 || true
        fail "$img did not serve HTTP 200 on $path (got '${code:-no response}')"
    fi
    docker rm -f "$CID" >/dev/null
    CID=""
}

run_music_browser() {
    echo "==> Scenario: music-browser image ($MB_IMAGE)"
    docker image inspect "$MB_IMAGE" >/dev/null 2>&1 \
        || fail "image $MB_IMAGE not found (run 'make images' first)"

    echo "    case: bundled programs run (bulk-import, repomix, music-operations, node)"
    docker run --rm --entrypoint sh "$MB_IMAGE" -c \
        'bulk-import --help >/dev/null && repomix --version >/dev/null && music-operations --help >/dev/null && node --version >/dev/null' \
        || fail "a bundled program failed to run in $MB_IMAGE"
    echo "    ok"

    echo "    case: music-browser serves GET /"
    serve_test "$MB_IMAGE" 3000 "/"
    echo "    ok"
}

run_pocketbase() {
    echo "==> Scenario: pocketbase image ($PB_IMAGE)"
    docker image inspect "$PB_IMAGE" >/dev/null 2>&1 \
        || fail "image $PB_IMAGE not found (run 'make images' first)"

    echo "    case: pocketbase --version"
    docker run --rm --entrypoint pocketbase "$PB_IMAGE" --version >/dev/null \
        || fail "pocketbase --version failed in $PB_IMAGE"
    echo "    ok"

    echo "    case: pocketbase serves /api/health"
    serve_test "$PB_IMAGE" 8090 "/api/health"
    echo "    ok"
}

# Assert an OCI-image tarball's manifest list contains both amd64 and arm64.
# buildx nests the real platform index one level below index.json, so every
# referenced manifest blob is concatenated and searched too.
assert_dual_arch() { # oci_tar label
    local tar_file="$1" label="$2" member index digest blob
    member="$(tar -tf "$tar_file" | grep -E '(^|/)index\.json$' | head -1)"
    [ -n "$member" ] || fail "$label: no index.json in $tar_file"
    index="$(tar -xOf "$tar_file" "$member")" || fail "$label: cannot read index.json"
    for digest in $(printf '%s' "$index" | grep -oE 'sha256:[0-9a-f]{64}' | cut -d: -f2); do
        if blob="$(tar -xOf "$tar_file" "blobs/sha256/$digest" 2>/dev/null)"; then
            index="$index$blob"
        fi
    done
    for want in amd64 arm64; do
        printf '%s' "$index" | grep -qE "\"architecture\": *\"$want\"" \
            || fail "$label: missing linux/$want in image manifest"
    done
}

build_oci() { # dockerfile dest
    docker buildx build --platform linux/amd64,linux/arm64 \
        -f "$1" --build-arg "POCKETBASE_VERSION=$POCKETBASE_VERSION" \
        --output "type=oci,dest=$2" "$REPO_ROOT" >/dev/null
}

run_manifest() {
    echo "==> Scenario: dual-platform manifests (linux/amd64 + linux/arm64)"
    TMP_DIR="$(mktemp -d)"

    echo "    case: music-browser manifest lists amd64 + arm64"
    docker buildx build --platform linux/amd64,linux/arm64 \
        -f "$SCRIPT_DIR/music-browser.Dockerfile" \
        --build-arg "MUSIC_OPERATIONS_REF=$MUSIC_OPERATIONS_REF" \
        --output "type=oci,dest=$TMP_DIR/music-browser.oci" "$REPO_ROOT" >/dev/null
    assert_dual_arch "$TMP_DIR/music-browser.oci" music-browser
    echo "    ok"

    echo "    case: pocketbase manifest lists amd64 + arm64"
    build_oci "$SCRIPT_DIR/pocketbase.Dockerfile" "$TMP_DIR/pocketbase.oci"
    assert_dual_arch "$TMP_DIR/pocketbase.oci" pocketbase
    echo "    ok"

    rm -rf "$TMP_DIR"
    TMP_DIR=""
}

case "${1:-all}" in
    music-browser) run_music_browser ;;
    pocketbase) run_pocketbase ;;
    manifest) run_manifest ;;
    all)
        run_music_browser
        run_pocketbase
        ;;
    *)
        echo "usage: $0 [music-browser|pocketbase|manifest|all]" >&2
        exit 2
        ;;
esac
