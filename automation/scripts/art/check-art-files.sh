#!/usr/bin/env bash
#
# check-art-files.sh — Pipeline step 3: confirm ART build files exist on every
# in-scope release branch recorded in release-state.yaml. Read-only.
#
# Usage:
#   ./check-art-files.sh --state releases/cm-1.19.3/release-state.yaml \
#     [--repo-dir cert-manager-operator=~/src/cert-manager-operator ...] \
#     [--org openshift]
#
# Required files (release-plan Step 3; dockerfile names from ocp-build-data):
#   cert-manager-operator       @ operator_branch : Containerfile.art,
#                                                   bundle/art.yaml,
#                                                   bundle/image-references
#   jetstack-cert-manager       @ branch          : Containerfile.art,
#                                                   Containerfile.acmesolver.art
#   cert-manager-istio-csr      @ branch          : Containerfile.art
#   cert-manager-trust-manager  @ branch          : Containerfile.art
#                                 (only if versions.cert-manager-trust-manager
#                                  is present and new != current)
#
# Lookup per repo:
#   --repo-dir NAME=PATH  local clone; checks origin/<branch> then <branch>
#                         (git cat-file — the working tree is not used)
#   otherwise             GitHub contents API (uses GITHUB_TOKEN if set)
#
# Exit 0 = every required file present. Exit 1 = something missing / error.
#
# Requires: yq (mikefarah v4), git, curl
#
# CM-1543 Task 3

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

STATE=""
ORG="openshift"
declare -A REPO_DIRS=()

usage() {
  sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --state) STATE="$2"; shift 2 ;;
    --org) ORG="$2"; shift 2 ;;
    --repo-dir)
      [[ "$2" == *=* ]] || die "bad --repo-dir: $2 (want NAME=PATH)"
      REPO_DIRS["${2%%=*}"]="${2#*=}"; shift 2 ;;
    -h|--help) usage 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

[[ -n "$STATE" ]] || usage 1
require_live_state "$STATE"
require_cmd git curl

OPERATOR_BRANCH="$(state_get "$STATE" '.operator_branch')"
OPERAND_BRANCH="$(state_get "$STATE" '.branch')"
RELEASE="$(state_get "$STATE" '.release')"
[[ -n "$OPERATOR_BRANCH" ]] || die "operator_branch missing in $STATE"
[[ -n "$OPERAND_BRANCH" ]] || die "branch (operand release branch) missing in $STATE"

# repo|branch|space-separated files
CHECKS=(
  "cert-manager-operator|${OPERATOR_BRANCH}|Containerfile.art bundle/art.yaml bundle/image-references"
  "jetstack-cert-manager|${OPERAND_BRANCH}|Containerfile.art Containerfile.acmesolver.art"
  "cert-manager-istio-csr|${OPERAND_BRANCH}|Containerfile.art"
)
TM_CUR="$(state_get "$STATE" '.versions["cert-manager-trust-manager"].current')"
TM_NEW="$(state_get "$STATE" '.versions["cert-manager-trust-manager"].new')"
if [[ -n "$TM_NEW" && "$TM_NEW" != "$TM_CUR" ]]; then
  CHECKS+=("cert-manager-trust-manager|${OPERAND_BRANCH}|Containerfile.art")
else
  info "trust-manager not rebuilt in this z-stream — skipped"
fi

# Returns 0 present, 1 missing, 2 lookup error.
file_exists_local() {
  local dir="$1" branch="$2" path="$3" ref
  [[ -d "$dir/.git" || -f "$dir/.git" ]] || { warn "not a git checkout: $dir"; return 2; }
  for ref in "origin/${branch}" "${branch}"; do
    if git -C "$dir" rev-parse --verify -q "${ref}^{commit}" >/dev/null; then
      git -C "$dir" cat-file -e "${ref}:${path}" 2>/dev/null && return 0
      return 1
    fi
  done
  warn "branch ${branch} not found in $dir (fetch it first)"
  return 2
}

file_exists_remote() {
  local repo="$1" branch="$2" path="$3" code
  local url="https://api.github.com/repos/${ORG}/${repo}/contents/${path}?ref=${branch}"
  local -a hdr=(-H "Accept: application/vnd.github+json")
  [[ -n "${GITHUB_TOKEN:-}" ]] && hdr+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  code="$(curl -sS -o /dev/null -w '%{http_code}' "${hdr[@]}" "$url" 2>/dev/null)" || code="000"
  case "$code" in
    200) return 0 ;;
    404) return 1 ;;
    *) warn "GitHub API HTTP ${code} for ${ORG}/${repo}:${path}@${branch} (rate limit? set GITHUB_TOKEN)"; return 2 ;;
  esac
}

MISSING=0
ERRORS=0
echo "${RELEASE} — ART build files"
for entry in "${CHECKS[@]}"; do
  IFS='|' read -r repo branch files <<<"$entry"
  src="github ${ORG}/${repo}"
  [[ -n "${REPO_DIRS[$repo]:-}" ]] && src="local ${REPO_DIRS[$repo]}"
  for f in $files; do
    rc=0
    if [[ -n "${REPO_DIRS[$repo]:-}" ]]; then
      file_exists_local "${REPO_DIRS[$repo]}" "$branch" "$f" || rc=$?
    else
      file_exists_remote "$repo" "$branch" "$f" || rc=$?
    fi
    case "$rc" in
      0) printf '  PASS     %-28s %-20s %s\n' "$repo" "$branch" "$f" ;;
      1) printf '  MISSING  %-28s %-20s %s\n' "$repo" "$branch" "$f"; MISSING=$((MISSING + 1)) ;;
      *) printf '  ERROR    %-28s %-20s %s  (%s)\n' "$repo" "$branch" "$f" "$src"; ERRORS=$((ERRORS + 1)) ;;
    esac
  done
done

if [[ "$MISSING" -gt 0 || "$ERRORS" -gt 0 ]]; then
  echo "FAIL: ${MISSING} missing, ${ERRORS} lookup error(s). Add the files and merge before asking ART to build." >&2
  exit 1
fi
echo "PASS: Containerfile.art present on all branches"
