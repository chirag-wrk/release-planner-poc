#!/usr/bin/env bash
#
# tag-collision-check.sh — Verify proposed version tags are not already present
# on registry.redhat.io (and optionally stage) before Phase 3A.
#
# Usage:
#   ./tag-collision-check.sh \
#     --tags v1.18.7-1,v0.14.3-1,v1.18.3 \
#     --images jetstack-cert-manager-rhel9,cert-manager-istio-csr-rhel9,cert-manager-operator-rhel9 \
#     [--also-stage] \
#     [--map jetstack-cert-manager-rhel9=v1.18.7-1,cert-manager-operator-rhel9=v1.18.3]
#
# Modes:
#   1) --tags + --images : cartesian check (every tag against every image) — useful
#      for a quick scan but may false-positive across components.
#   2) --map image=tag[,image=tag...] : precise per-component checks (preferred).
#
# Exit 0 = no collisions. Exit 1 = collision(s) found.
#
# Requires: skopeo, jq
#
# CM-1510

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

TAGS_CSV=""
IMAGES_CSV=""
MAP_CSV=""
ALSO_STAGE=0

usage() {
  sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tags) TAGS_CSV="$2"; shift 2 ;;
    --images) IMAGES_CSV="$2"; shift 2 ;;
    --map) MAP_CSV="$2"; shift 2 ;;
    --also-stage) ALSO_STAGE=1; shift ;;
    -h|--help) usage 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

require_cmd skopeo jq

REGISTRIES=("registry.redhat.io")
if [[ "$ALSO_STAGE" -eq 1 ]]; then
  REGISTRIES+=("registry.stage.redhat.io")
fi

# Build pairs: image|tag
PAIRS=()
if [[ -n "$MAP_CSV" ]]; then
  IFS=',' read -ra MAP_ITEMS <<<"$MAP_CSV"
  for item in "${MAP_ITEMS[@]}"; do
    [[ -n "$item" ]] || continue
    img="${item%%=*}"
    tag="${item#*=}"
    [[ -n "$img" && -n "$tag" && "$img" != "$tag" ]] || die "bad --map entry: $item (want image=tag)"
    PAIRS+=("${img}|${tag}")
  done
elif [[ -n "$TAGS_CSV" && -n "$IMAGES_CSV" ]]; then
  warn "cartesian --tags×--images mode; prefer --map for precise checks"
  IFS=',' read -ra TAGS <<<"$TAGS_CSV"
  IFS=',' read -ra IMAGES <<<"$IMAGES_CSV"
  for img in "${IMAGES[@]}"; do
    [[ -n "$img" ]] || continue
    for tag in "${TAGS[@]}"; do
      [[ -n "$tag" ]] || continue
      PAIRS+=("${img}|${tag}")
    done
  done
else
  die "provide --map image=tag,... OR both --tags and --images"
fi

[[ ${#PAIRS[@]} -gt 0 ]] || die "no image/tag pairs to check"

COLLISIONS=0

list_has_tag() {
  local registry="$1"
  local image="$2"
  local tag="$3"
  local ref="docker://${registry}/cert-manager/${image}"
  local tags_json
  if ! tags_json="$(skopeo list-tags "$ref" 2>/dev/null)"; then
    warn "could not list-tags ${ref} (auth or missing repo?) — treating as no collision for this registry"
    return 1
  fi
  if echo "$tags_json" | jq -e --arg t "$tag" '.Tags[]? | select(. == $t)' >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

for pair in "${PAIRS[@]}"; do
  IFS='|' read -r img tag <<<"$pair"
  for reg in "${REGISTRIES[@]}"; do
    info "checking ${reg}/cert-manager/${img}:${tag}"
    if list_has_tag "$reg" "$img" "$tag"; then
      echo "COLLISION: ${reg}/cert-manager/${img}:${tag} already exists" >&2
      COLLISIONS=$((COLLISIONS + 1))
    else
      info "OK: ${img}:${tag} not found on ${reg}"
    fi
  done
done

if [[ "$COLLISIONS" -gt 0 ]]; then
  echo "FAIL: ${COLLISIONS} collision(s) detected — choose a different tag suffix" >&2
  exit 1
fi

echo "PASS: no collisions detected"
exit 0
