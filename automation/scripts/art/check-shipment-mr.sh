#!/usr/bin/env bash
#
# check-shipment-mr.sh — compare shipment MR digests against the digests saved after stage.
#
# After ART stages the release it opens a merge request in ocp-shipment-data. This
# script reads a LOCAL copy of that MR (a checkout of the MR branch, or the shipment
# files downloaded from it) and checks two things before a human approves it:
#
#   1. Every per-component digest saved after stage (phases.stage_green.staged_digests
#      and staged_bundle_digest in the release-state.yaml) appears in the MR content.
#   2. Whether the `stage-release-success` marker is present in the local MR copy.
#
# It prints a match / mismatch line per component and the marker result. It is a
# read-only gate: it does NOT call GitLab, approve, or merge.
#
# Exit code:
#   0  every saved digest matched AND stage-release-success present  (ready to approve)
#   1  a digest mismatch, a missing component digest, or marker absent
#   2  usage / setup error (bad args, missing state, no saved digests)
#
# Usage:
#   ./scripts/art/check-shipment-mr.sh \
#       --state releases/cm-1.19.3/release-state.yaml \
#       --mr-dir ../ocp-shipment-data
#
# Optional:
#   --mr-json <path>   local `glab mr view --output json` dump; its labels are also
#                      searched for the stage-release-success marker
#   --allow-missing-marker  do not fail when stage-release-success is absent (still reported)
#   --dry-run          print what would be compared and exit 0

set -uo pipefail

ART_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUTO_ROOT="$(cd "${ART_DIR}/../.." && pwd)"

STATE=""
MR_DIR=""
MR_JSON=""
ALLOW_MISSING_MARKER="false"
DRY_RUN="false"

MARKER="stage-release-success"

# Component -> staged digest, in the order shown in the state schema digestMap.
COMPONENTS=(operator jetstack acmesolver istio-csr bundle trust-manager)

usage() {
    cat <<EOF
Usage: $0 --state <release-state.yaml> --mr-dir <local shipment MR copy> [options]

Compares the digests saved after stage (phases.stage_green.staged_digests and
staged_bundle_digest) against a local copy of the ocp-shipment-data MR, and reports
whether the ${MARKER} marker is present. Read-only: never approves or merges.

Options:
  --mr-json <path>         local glab MR JSON dump to also search for the marker
  --allow-missing-marker   report a missing ${MARKER} marker without failing
  --dry-run                show the plan and exit 0
EOF
    exit 2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --state) STATE="$2"; shift 2 ;;
        --mr-dir) MR_DIR="$2"; shift 2 ;;
        --mr-json) MR_JSON="$2"; shift 2 ;;
        --allow-missing-marker) ALLOW_MISSING_MARKER="true"; shift ;;
        --dry-run) DRY_RUN="true"; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

[[ -n "$STATE" && -f "$STATE" ]] || { echo "Error: --state must point to a file" >&2; usage; }
[[ -n "$MR_DIR" && -d "$MR_DIR" ]] || { echo "Error: --mr-dir must point to a local copy of the shipment MR" >&2; usage; }
if [[ -n "$MR_JSON" && ! -f "$MR_JSON" ]]; then
    echo "Error: --mr-json not found: ${MR_JSON}" >&2
    exit 2
fi

# Read release id and staged digests from the state file.
state_env="$(python3 - "$STATE" <<'PY'
import shlex
import sys

import yaml


def dig(data, *path):
    cur = data
    for part in path:
        if not isinstance(cur, dict) or part not in cur:
            return None
        cur = cur[part]
    return cur


def norm(value):
    if value is None:
        return ""
    text = str(value).strip()
    if text in ("null", "None"):
        return ""
    return text


with open(sys.argv[1], encoding="utf-8") as handle:
    data = yaml.safe_load(handle) or {}

release = norm(data.get("release"))
if not release or "<" in release:
    print("state file is still a template (release is empty or a placeholder)", file=sys.stderr)
    sys.exit(2)

digests = dig(data, "phases", "stage_green", "staged_digests")
if not isinstance(digests, dict):
    digests = {}

bundle_digest = norm(dig(data, "phases", "stage_green", "staged_bundle_digest"))
# staged_bundle_digest is the authoritative bundle value when the map omits it.
if bundle_digest and not norm(digests.get("bundle")):
    digests["bundle"] = bundle_digest

print(f"STATE_RELEASE={shlex.quote(release)}")
for component in ("operator", "jetstack", "acmesolver", "istio-csr", "bundle", "trust-manager"):
    var = "STATE_DIGEST_" + component.upper().replace("-", "_")
    print(f"{var}={shlex.quote(norm(digests.get(component)))}")
PY
)"
read_rc=$?
if [[ $read_rc -ne 0 ]]; then
    exit "$read_rc"
fi
eval "$state_env"

digest_var_for() {
    local component="$1"
    local upper
    upper="$(echo "$component" | tr '[:lower:]-' '[:upper:]_')"
    echo "STATE_DIGEST_${upper}"
}

# How many components actually have a saved digest.
saved_count=0
for component in "${COMPONENTS[@]}"; do
    var="$(digest_var_for "$component")"
    [[ -n "${!var}" ]] && saved_count=$((saved_count + 1))
done

if [[ "$saved_count" -lt 1 ]]; then
    echo "Error: no staged digests saved in ${STATE} (phases.stage_green.staged_digests)." >&2
    echo "Run stage and record the staged digests before checking the shipment MR." >&2
    exit 2
fi

echo "Shipment MR digest check for ${STATE_RELEASE}"
echo "  state:   ${STATE}"
echo "  mr-dir:  ${MR_DIR}"
[[ -n "$MR_JSON" ]] && echo "  mr-json: ${MR_JSON}"
echo "  marker:  ${MARKER}"
echo "  saved digests: ${saved_count}"

if [[ "$DRY_RUN" == "true" ]]; then
    echo
    echo "Would compare these saved digests against the MR copy:"
    for component in "${COMPONENTS[@]}"; do
        var="$(digest_var_for "$component")"
        [[ -n "${!var}" ]] && echo "  ${component}: ${!var}"
    done
    exit 0
fi

# Collect every sha256 digest that appears anywhere in the local MR copy.
# A digest is globally unique, so its presence proves the MR ships that exact image.
mr_digests="$(grep -rhoE 'sha256:[0-9a-f]{64}' "$MR_DIR" 2>/dev/null | sort -u)"

digest_in_mr() {
    local digest="$1"
    grep -qF -- "$digest" <<<"$mr_digests"
}

echo
printf '%-14s %-10s %s\n' "COMPONENT" "RESULT" "DIGEST"
printf '%-14s %-10s %s\n' "---------" "------" "------"

mismatch=0
for component in "${COMPONENTS[@]}"; do
    var="$(digest_var_for "$component")"
    digest="${!var}"
    [[ -n "$digest" ]] || continue
    if digest_in_mr "$digest"; then
        printf '%-14s %-10s %s\n' "$component" "MATCH" "$digest"
    else
        printf '%-14s %-10s %s\n' "$component" "MISMATCH" "$digest"
        mismatch=1
    fi
done

# Report MR digests that are not among the saved staged digests (informational).
unaccounted=()
while IFS= read -r digest; do
    [[ -n "$digest" ]] || continue
    found=0
    for component in "${COMPONENTS[@]}"; do
        var="$(digest_var_for "$component")"
        if [[ "${!var}" == "$digest" ]]; then
            found=1
            break
        fi
    done
    [[ $found -eq 0 ]] && unaccounted+=("$digest")
done <<<"$mr_digests"

if [[ ${#unaccounted[@]} -gt 0 ]]; then
    echo
    echo "MR digests not in the saved stage set (${#unaccounted[@]}):"
    printf '  %s\n' "${unaccounted[@]}"
fi

# stage-release-success marker: search the local MR copy (and optional JSON dump).
marker_present=0
if grep -rqF -- "$MARKER" "$MR_DIR" 2>/dev/null; then
    marker_present=1
elif [[ -n "$MR_JSON" ]] && grep -qF -- "$MARKER" "$MR_JSON" 2>/dev/null; then
    marker_present=1
fi

echo
if [[ $marker_present -eq 1 ]]; then
    echo "${MARKER}: present"
else
    echo "${MARKER}: ABSENT"
fi

echo
if [[ $mismatch -eq 0 ]]; then
    echo "Digests: all ${saved_count} saved digest(s) found in the MR."
else
    echo "Digests: one or more saved digests were NOT found in the MR."
fi

exit_code=0
[[ $mismatch -ne 0 ]] && exit_code=1
if [[ $marker_present -ne 1 && "$ALLOW_MISSING_MARKER" != "true" ]]; then
    exit_code=1
fi

echo
if [[ $exit_code -eq 0 ]]; then
    if [[ $marker_present -eq 1 ]]; then
        echo "OK — digests match and ${MARKER} present. Human still approves and merges the MR."
    else
        echo "OK (marker override) — digests match; ${MARKER} ABSENT but allowed. Human still approves and merges the MR."
    fi
else
    echo "NOT READY — resolve the above before approving. This script never approves or merges."
fi

exit "$exit_code"
