#!/usr/bin/env bash
#
# check-ocp-build-data.sh — Pipeline step 4: compare openshift-eng/ocp-build-data
# (branch = art_branch from the state file) with release-state.yaml.
# Read-only. Never edits files and never opens a PR.
#
# Usage:
#   ./check-ocp-build-data.sh --state releases/cm-1.19.3/release-state.yaml \
#     [--obd-dir ~/src/ocp-build-data]   # local clone already on art_branch
#
# Without --obd-dir, a shallow clone of OBD_REPO (default
# https://github.com/openshift-eng/ocp-build-data.git) at art_branch is made
# in a temp dir and removed on exit.
#
# Compared:
#   group.yml  name                      == art_group
#   group.yml  OCP_TARGET_VERSIONS       == ocp_versions (order-insensitive)
#   group.yml  vars.GO_LATEST            == go_version
#   streams.yml rhel-9-golang image      contains v<go_version>
#   images/*.yml content.source.git.branch.target
#              cert-manager-operator     == operator_branch
#              every other image         == branch
#              (base_only images skipped)
#   group.yml  mr_approvers              printed only — confirm by hand
#
# Exit 0 = MATCH, no ocp-build-data edit needed. Exit 1 = mismatch or error.
#
# Requires: yq (mikefarah v4), git
#
# CM-1543 Task 3

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

STATE=""
OBD_DIR=""
OBD_REPO="${OBD_REPO:-https://github.com/openshift-eng/ocp-build-data.git}"

usage() {
  sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --state) STATE="$2"; shift 2 ;;
    --obd-dir) OBD_DIR="$2"; shift 2 ;;
    -h|--help) usage 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

[[ -n "$STATE" ]] || usage 1
require_live_state "$STATE"
require_cmd git

RELEASE="$(state_get "$STATE" '.release')"
ART_GROUP="$(state_get "$STATE" '.art_group')"
ART_BRANCH="$(state_get "$STATE" '.art_branch')"
OPERATOR_BRANCH="$(state_get "$STATE" '.operator_branch')"
OPERAND_BRANCH="$(state_get "$STATE" '.branch')"
GO_VERSION="$(state_get "$STATE" '.go_version')"
[[ -n "$ART_BRANCH" && -n "$OPERATOR_BRANCH" && -n "$OPERAND_BRANCH" && -n "$GO_VERSION" ]] \
  || die "state needs art_branch, operator_branch, branch, go_version"

if [[ -z "$OBD_DIR" ]]; then
  OBD_DIR="$(mktemp -d)"
  trap 'rm -rf "$OBD_DIR"' EXIT
  info "cloning ${OBD_REPO} branch ${ART_BRANCH}"
  git clone -q --depth 1 -b "$ART_BRANCH" "$OBD_REPO" "$OBD_DIR" 2>/dev/null \
    || die "could not clone ${OBD_REPO} branch ${ART_BRANCH}"
else
  [[ -d "$OBD_DIR" ]] || die "--obd-dir not found: $OBD_DIR"
  cur="$(git -C "$OBD_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
  [[ "$cur" == "$ART_BRANCH" ]] || warn "${OBD_DIR} is on '${cur}', expected '${ART_BRANCH}'"
fi

GROUP="${OBD_DIR}/group.yml"
STREAMS="${OBD_DIR}/streams.yml"
[[ -f "$GROUP" ]] || die "group.yml not found in $OBD_DIR"

MISMATCH=0
row() { # status field have want
  printf '  %-8s %-40s %-24s %s\n' "$1" "$2" "$3" "${4:+(state: $4)}"
  [[ "$1" == "MATCH" ]] || MISMATCH=$((MISMATCH + 1))
}
cmp_row() { # field have want
  if [[ "$2" == "$3" ]]; then row MATCH "$1" "$2" ""; else row MISMATCH "$1" "${2:-<missing>}" "$3"; fi
}

echo "${RELEASE} — ocp-build-data ${ART_BRANCH}"

cmp_row "group.yml name" "$(yq -r '.name // ""' "$GROUP")" "$ART_GROUP"

have_ocp="$(yq -r '(.OCP_TARGET_VERSIONS // [])[]' "$GROUP" | sort -V | paste -sd, -)"
want_ocp="$(state_list "$STATE" '.ocp_versions' | sort -V | paste -sd, -)"
cmp_row "group.yml OCP_TARGET_VERSIONS" "$have_ocp" "$want_ocp"

cmp_row "group.yml vars.GO_LATEST" "$(yq -r '.vars.GO_LATEST // ""' "$GROUP")" "$GO_VERSION"

if [[ -f "$STREAMS" ]]; then
  img="$(yq -r '.["rhel-9-golang"].image // ""' "$STREAMS")"
  if [[ "$img" == *"v${GO_VERSION}"* ]]; then
    row MATCH "streams.yml rhel-9-golang" "golang ${GO_VERSION}" ""
  else
    row MISMATCH "streams.yml rhel-9-golang" "${img:-<missing>}" "$GO_VERSION"
  fi
else
  row MISMATCH "streams.yml" "<missing>" "$GO_VERSION"
fi

shopt -s nullglob
images=("${OBD_DIR}"/images/*.yml)
[[ ${#images[@]} -gt 0 ]] || die "no images/*.yml in $OBD_DIR"
for f in "${images[@]}"; do
  name="$(basename "$f" .yml)"
  [[ "$(yq -r '.base_only // false' "$f")" == "true" ]] && continue
  want="$OPERAND_BRANCH"
  [[ "$name" == "cert-manager-operator" ]] && want="$OPERATOR_BRANCH"
  cmp_row "images/${name}.yml branch.target" "$(yq -r '.content.source.git.branch.target // ""' "$f")" "$want"
done

qe="$(yq -r '(.mr_approvers.QE // [])[]' "$GROUP" | paste -sd, -)"
docs="$(yq -r '(.mr_approvers.DOCS // [])[]' "$GROUP" | paste -sd, -)"
echo "  INFO     mr_approvers QE=${qe:-<none>} DOCS=${docs:-<none>}  — confirm these are still the real QE/DOC owners"

if [[ "$MISMATCH" -gt 0 ]]; then
  echo "FAIL: ${MISMATCH} mismatch(es) — an ocp-build-data PR against ${ART_BRANCH} is needed (not opened by this script)" >&2
  exit 1
fi
echo "PASS: ocp-build-data MATCH, no edit"
