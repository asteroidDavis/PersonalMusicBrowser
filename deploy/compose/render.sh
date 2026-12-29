#!/usr/bin/env bash
# Render a bridge-network Docker Compose stack from the Helm chart values.
# All defaults live in deploy/helm/music-browser/values*.yaml; this script only
# merges values with yq and substitutes them into deploy/compose/templates/*.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/../.." && pwd)"
TEMPLATES_DIR="${SCRIPT_DIR}/templates"

CHART_DIR="${REPO_ROOT}/deploy/helm/music-browser"
OUTPUT_DIR=""
IMAGE_TAG_OVERRIDE=""
HOSTNAME_OVERRIDE="${HOSTNAME_FQDN:-}"
LAN_IP_OVERRIDE="${LAN_IP:-}"
VALUES_FILES=()
MERGED_VALUES=""

# shellcheck disable=SC2016
TEMPLATE_VARS='${RENDER_HOSTNAME} ${RENDER_TRAEFIK_IMAGE} ${RENDER_COREDNS_IMAGE} ${RENDER_CERTBOT_IMAGE} ${RENDER_IMAGE_PREFIX} ${RENDER_IMAGE_TAG} ${RENDER_ACME_SERVER} ${RENDER_HTTP_PORT} ${RENDER_HTTPS_PORT} ${RENDER_PB_PORT} ${RENDER_MB_PORT} ${RENDER_PB_UID} ${RENDER_MB_UID} ${RENDER_TRAEFIK_MEM_LIMIT} ${RENDER_COREDNS_MEM_LIMIT} ${RENDER_PB_MEM_LIMIT} ${RENDER_MB_MEM_LIMIT} ${RENDER_MIN_TLS} ${RENDER_ACCESS_LOG_FORMAT} ${RENDER_HSTS_SECONDS} ${RENDER_HSTS_SUBDOMAINS} ${RENDER_RUST_LOG} ${RENDER_AUTH_REQUIRE_LOGIN} ${RENDER_LAN_IP} ${RENDER_UPSTREAMS}'

main() {
    parse_args "$@"
    require_tools
    resolve_values_files

    MERGED_VALUES="$(mktemp)"
    trap 'rm -f "${MERGED_VALUES:-}"' EXIT

    merge_helm_values "$MERGED_VALUES"
    export_template_vars "$MERGED_VALUES"
    write_bundle
}

die() {
    echo "error: $*" >&2
    exit 1
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --chart) CHART_DIR="${2:?--chart requires a path}"; shift 2 ;;
            --values) VALUES_FILES+=("${2:?--values requires a path}"); shift 2 ;;
            --out|--output) OUTPUT_DIR="${2:?--out requires a path}"; shift 2 ;;
            --tag|--image-tag) IMAGE_TAG_OVERRIDE="${2:?--image-tag requires a value}"; shift 2 ;;
            --hostname) HOSTNAME_OVERRIDE="${2:?--hostname requires a value}"; shift 2 ;;
            --lan-ip) LAN_IP_OVERRIDE="${2:?--lan-ip requires a value}"; shift 2 ;;
            *) die "unknown argument: $1" ;;
        esac
    done
    [[ -n "$OUTPUT_DIR" ]] || die "--output is required"
}

require_tools() {
    command -v yq >/dev/null 2>&1 || die "yq is required"
    command -v envsubst >/dev/null 2>&1 || die "envsubst (gettext-base) is required"
}

resolve_values_files() {
    if [[ ${#VALUES_FILES[@]} -eq 0 ]]; then
        VALUES_FILES=(
            "${CHART_DIR}/values.yaml"
            "${CHART_DIR}/values-mini.yaml"
        )
    fi
    local file
    for file in "${VALUES_FILES[@]}"; do
        [[ -f "$file" ]] || die "values file not found: ${file}"
    done
}

merge_helm_values() {
    local merged="$1"
    # shellcheck disable=SC2016
    yq eval-all '. as $item ireduce ({}; . * $item)' "${VALUES_FILES[@]}" >"$merged"
}

yq_req() {
    local file="$1"
    local expr="$2"
    local value
    value="$(yq eval "$expr" "$file")"
    [[ -n "$value" && "$value" != "null" ]] || die "missing required Helm value: ${expr}"
    printf '%s' "$value"
}

k8s_mem_to_compose() {
    local raw="$1"
    case "$raw" in
        *Gi) printf '%sg' "${raw%Gi}" ;;
        *Mi) printf '%sm' "${raw%Mi}" ;;
        *Ki) printf '%sk' "${raw%Ki}" ;;
        *) printf '%s' "$raw" ;;
    esac
}

resolve_image_tag() {
    local merged="$1"
    if [[ -n "$IMAGE_TAG_OVERRIDE" ]]; then
        printf '%s' "$IMAGE_TAG_OVERRIDE"
        return 0
    fi
    local tag
    tag="$(yq eval '.image.tag // ""' "$merged")"
    if [[ -n "$tag" ]]; then
        printf '%s' "$tag"
        return 0
    fi
    yq_req "${CHART_DIR}/Chart.yaml" '.appVersion'
}

resolve_lan_ip() {
    local merged="$1"
    local hostname="$2"
    if [[ -n "$LAN_IP_OVERRIDE" ]]; then
        printf '%s' "$LAN_IP_OVERRIDE"
        return 0
    fi
    local record_ip
    record_ip="$(yq eval ".lanDns.records[\"${hostname}\"] // \"\"" "$merged")"
    printf '%s' "${record_ip:-127.0.0.1}"
}

export_template_vars() {
    local merged="$1"
    local registry tag
    registry="$(yq_req "$merged" '.image.registry')"
    tag="$(resolve_image_tag "$merged")"

    RENDER_HOSTNAME="${HOSTNAME_OVERRIDE:-$(yq_req "$merged" '.hostname')}"
    RENDER_TRAEFIK_IMAGE="$(yq_req "$merged" '.ingress.image')"
    RENDER_COREDNS_IMAGE="$(yq_req "$merged" '.lanDns.image')"
    RENDER_CERTBOT_IMAGE="$(yq_req "$merged" '.tls.certbotImage')"
    RENDER_IMAGE_PREFIX="${registry}/"
    RENDER_IMAGE_TAG="${tag}"
    RENDER_ACME_SERVER="$(yq_req "$merged" '.tls.acmeServer')"

    RENDER_HTTP_PORT="$(yq_req "$merged" '.ingress.httpPort')"
    RENDER_HTTPS_PORT="$(yq_req "$merged" '.ingress.httpsPort')"
    RENDER_PB_PORT="$(yq_req "$merged" '.pocketbase.port')"
    RENDER_MB_PORT="$(yq_req "$merged" '.musicBrowser.port')"
    RENDER_PB_UID="$(yq_req "$merged" '.pocketbase.fsGroup')"
    RENDER_MB_UID="$(yq_req "$merged" '.musicBrowser.fsGroup')"

    RENDER_TRAEFIK_MEM_LIMIT="$(k8s_mem_to_compose "$(yq_req "$merged" '.ingress.resources.limits.memory')")"
    RENDER_COREDNS_MEM_LIMIT="$(k8s_mem_to_compose "$(yq_req "$merged" '.lanDns.resources.limits.memory')")"
    RENDER_PB_MEM_LIMIT="$(k8s_mem_to_compose "$(yq_req "$merged" '.pocketbase.resources.limits.memory')")"
    RENDER_MB_MEM_LIMIT="$(k8s_mem_to_compose "$(yq_req "$merged" '.musicBrowser.resources.limits.memory')")"

    RENDER_MIN_TLS="$(yq_req "$merged" '.ingress.minTlsVersion')"
    RENDER_ACCESS_LOG_FORMAT="$(yq_req "$merged" '.ingress.accessLog.format')"
    RENDER_HSTS_SECONDS="$(yq_req "$merged" '.ingress.securityHeaders.hstsSeconds')"
    RENDER_HSTS_SUBDOMAINS="$(yq_req "$merged" '.ingress.securityHeaders.includeSubdomains')"
    RENDER_RUST_LOG="$(yq_req "$merged" '.musicBrowser.env.RUST_LOG')"
    RENDER_AUTH_REQUIRE_LOGIN="$(yq_req "$merged" '.musicBrowser.env.AUTH_REQUIRE_LOGIN')"

    RENDER_LAN_IP="$(resolve_lan_ip "$merged" "$RENDER_HOSTNAME")"
    RENDER_UPSTREAMS="$(yq_req "$merged" '.lanDns.upstreams | join(" ")')"

    export RENDER_HOSTNAME RENDER_TRAEFIK_IMAGE RENDER_COREDNS_IMAGE RENDER_CERTBOT_IMAGE
    export RENDER_IMAGE_PREFIX RENDER_IMAGE_TAG RENDER_ACME_SERVER
    export RENDER_HTTP_PORT RENDER_HTTPS_PORT RENDER_PB_PORT RENDER_MB_PORT
    export RENDER_PB_UID RENDER_MB_UID
    export RENDER_TRAEFIK_MEM_LIMIT RENDER_COREDNS_MEM_LIMIT RENDER_PB_MEM_LIMIT RENDER_MB_MEM_LIMIT
    export RENDER_MIN_TLS RENDER_ACCESS_LOG_FORMAT RENDER_HSTS_SECONDS RENDER_HSTS_SUBDOMAINS
    export RENDER_RUST_LOG RENDER_AUTH_REQUIRE_LOGIN RENDER_LAN_IP RENDER_UPSTREAMS
}

render_template() {
    local template_file="$1"
    local dest_file="$2"
    envsubst "$TEMPLATE_VARS" <"$template_file" >"$dest_file"
}

write_bundle() {
    mkdir -p "${OUTPUT_DIR}/traefik" "${OUTPUT_DIR}/coredns"
    render_template "${TEMPLATES_DIR}/docker-compose.yml.tmpl" "${OUTPUT_DIR}/docker-compose.yml"
    render_template "${TEMPLATES_DIR}/traefik.yml.tmpl" "${OUTPUT_DIR}/traefik/traefik.yml"
    render_template "${TEMPLATES_DIR}/dynamic.yml.tmpl" "${OUTPUT_DIR}/traefik/dynamic.yml"
    render_template "${TEMPLATES_DIR}/Corefile.tmpl" "${OUTPUT_DIR}/coredns/Corefile"
    render_template "${TEMPLATES_DIR}/.env.example.tmpl" "${OUTPUT_DIR}/.env.example"
}

main "$@"
