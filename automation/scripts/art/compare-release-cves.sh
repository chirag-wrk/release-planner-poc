#!/usr/bin/env bash
#
# compare-release-cves.sh — compare prod vs staged images per component using compare-cves.sh.
#
# Writes under releases/<release>/cve-compare/:
#   <component>/fixed-cves.txt, old.json, compare.log
#   fixed-cves-merged.txt — union of RH-accessible fixed CVE IDs
#   fixed-cves-by-component.yaml — component -> list of CVE IDs
#
# Image pairs come from versions.current/new, or cve_compare.components in the state file.
#
# Usage:
#   ./scripts/art/compare-release-cves.sh --state releases/cm-1.18.2/release-state.yaml

set -uo pipefail

ART_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUTO_ROOT="$(cd "${ART_DIR}/../.." && pwd)"

STATE=""
OUTPUT_DIR=""
COMPARE_CVES_SH="${ART_DIR}/compare-cves.sh"
DRY_RUN="false"

usage() {
    cat <<EOF
Usage: $0 --state <release-state.yaml> [--output-dir DIR] [--dry-run]

Compares production (registry.redhat.io) images to staged (registry.stage.redhat.io)
for each component that changed in the state file. Stores fixed CVE IDs only.
EOF
    exit 2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --state) STATE="$2"; shift 2 ;;
        --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
        --compare-cves) COMPARE_CVES_SH="$2"; shift 2 ;;
        --dry-run) DRY_RUN="true"; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

[[ -n "$STATE" && -f "$STATE" ]] || { echo "Error: --state must point to a file" >&2; usage; }
[[ -x "$COMPARE_CVES_SH" ]] || { echo "Error: compare-cves.sh not executable: $COMPARE_CVES_SH" >&2; exit 2; }

pairs_env="$(python3 "${ART_DIR}/resolve-cve-image-pairs.py" "$STATE")" || exit $?
eval "$pairs_env"

PAIR_COUNT="${PAIR_COUNT:-0}"
if [[ "$PAIR_COUNT" -lt 1 ]]; then
    echo "Nothing to compare." >&2
    exit 2
fi

if [[ -z "$OUTPUT_DIR" ]]; then
    OUTPUT_DIR="${AUTO_ROOT}/releases/${STATE_RELEASE}/cve-compare"
fi
mkdir -p "$OUTPUT_DIR"

safe_name() {
    echo "$1" | tr '/:' '__'
}

echo "CVE compare for ${STATE_RELEASE}"
echo "  output: ${OUTPUT_DIR}"
echo "  pairs:  ${PAIR_COUNT}"

if [[ "$DRY_RUN" == "true" ]]; then
    for ((i = 0; i < PAIR_COUNT; i++)); do
        n_var="PAIR_${i}_NAME"
        f_var="PAIR_${i}_FROM"
        t_var="PAIR_${i}_TO"
        echo "  ${!n_var}"
        echo "    from: ${!f_var}"
        echo "    to:   ${!t_var}"
    done
    exit 0
fi

MERGED="${OUTPUT_DIR}/fixed-cves-merged.txt"
BY_COMPONENT="${OUTPUT_DIR}/fixed-cves-by-component.yaml"
: > "$MERGED"
echo "components:" > "$BY_COMPONENT"

any_fail=0
for ((i = 0; i < PAIR_COUNT; i++)); do
    n_var="PAIR_${i}_NAME"
    f_var="PAIR_${i}_FROM"
    t_var="PAIR_${i}_TO"
    name="${!n_var}"
    from_img="${!f_var}"
    to_img="${!t_var}"
    dest="${OUTPUT_DIR}/$(safe_name "$name")"
    mkdir -p "$dest"

    echo
    echo "=== ${name} ==="
  if COMPARE_CVES_RESULT_DIR="$dest" "$COMPARE_CVES_SH" "$from_img" "$to_img" \
        >"${dest}/compare.log" 2>&1
    then
        rc=0
    else
        rc=$?
    fi

    if [[ $rc -ne 0 ]]; then
        echo "FAIL compare-cves (exit ${rc}) — see ${dest}/compare.log"
        any_fail=1
        echo "  - name: ${name}" >> "$BY_COMPONENT"
        echo "    status: fail" >> "$BY_COMPONENT"
        echo "    exit_code: ${rc}" >> "$BY_COMPONENT"
        continue
    fi

    if [[ -s "${dest}/fixed-cves.txt" ]]; then
        cat "${dest}/fixed-cves.txt" >> "$MERGED"
        echo "  - name: ${name}" >> "$BY_COMPONENT"
        echo "    from: ${from_img}" >> "$BY_COMPONENT"
        echo "    to: ${to_img}" >> "$BY_COMPONENT"
        echo "    fixed_cves:" >> "$BY_COMPONENT"
        while read -r cve; do
            [[ -n "$cve" ]] || continue
            echo "      - ${cve}" >> "$BY_COMPONENT"
        done < "${dest}/fixed-cves.txt"
        echo "PASS ${name}: $(wc -l < "${dest}/fixed-cves.txt") fixed CVE(s)"
    else
        echo "PASS ${name}: no Red Hat-tracked fixed CVEs"
        echo "  - name: ${name}" >> "$BY_COMPONENT"
        echo "    from: ${from_img}" >> "$BY_COMPONENT"
        echo "    to: ${to_img}" >> "$BY_COMPONENT"
        echo "    fixed_cves: []" >> "$BY_COMPONENT"
    fi
done

if [[ -s "$MERGED" ]]; then
    LC_ALL=C sort -u -o "$MERGED" "$MERGED"
    echo
    echo "Merged fixed CVEs (${OUTPUT_DIR}/fixed-cves-merged.txt):"
    cat "$MERGED"
else
    : > "$MERGED"
    echo
    echo "No fixed CVEs across components."
fi

echo
echo "Wrote: ${BY_COMPONENT}"

if [[ $any_fail -ne 0 ]]; then
    exit 1
fi
exit 0