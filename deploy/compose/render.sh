#!/usr/bin/env bash
# Build-time translator: renders a bridge-network Docker Compose stack from the
# Helm chart values (single source of truth in deploy/helm/music-browser).
#
# Usage:
#   deploy/compose/render.sh --out <output-dir> [--values <override.yaml> ...]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"

exec python3 "$HERE/render.py" --chart "$REPO/deploy/helm/music-browser" "$@"
