#!/usr/bin/env bash
#
# validate-release-state.sh — Validate release-state.yaml files against
# schema/release-state.schema.yaml (ART schema v2).
#
# Usage:
#   ./validate-release-state.sh <state.yaml> [<state.yaml> ...]
#   ./validate-release-state.sh --expect-invalid schema/release-state.template.yaml
#
# Checks, per file:
#   1) no <PLACEHOLDER> values (template is never a live release)
#   2) JSON Schema (Draft 2020-12) validation
#
# --expect-invalid inverts the result: exit 0 only if every file is REFUSED.
# Used to prove the generic template cannot pass as a live release.
#
# Exit 0 = all files valid (or all refused with --expect-invalid). Exit 1 otherwise.
#
# Requires: yq (mikefarah v4), python3 with the jsonschema module
#
# CM-1543 Task 1

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

SCHEMA="${SCHEMA:-${SCRIPT_DIR}/../schema/release-state.schema.yaml}"
EXPECT_INVALID=0
FILES=()

usage() {
  sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --expect-invalid) EXPECT_INVALID=1; shift ;;
    --schema) SCHEMA="$2"; shift 2 ;;
    -h|--help) usage 0 ;;
    -*) die "unknown arg: $1" ;;
    *) FILES+=("$1"); shift ;;
  esac
done

[[ ${#FILES[@]} -gt 0 ]] || usage 1
[[ -f "$SCHEMA" ]] || die "schema not found: $SCHEMA"
require_cmd yq python3
python3 -c 'import jsonschema' 2>/dev/null || die "python3 module 'jsonschema' not installed (pip install jsonschema)"

SCHEMA_JSON="$(mktemp)"
trap 'rm -f "$SCHEMA_JSON"' EXIT
yq -o=json '.' "$SCHEMA" >"$SCHEMA_JSON" || die "could not convert schema to JSON"

# Prints errors to stderr; returns 0 if valid.
validate_one() {
  local file="$1" rc=0
  [[ -f "$file" ]] || { echo "  file not found" >&2; return 1; }

  local ph
  ph="$(state_placeholders "$file" | sort -u | head -8 | tr '\n' ' ')"
  if [[ -n "$ph" ]]; then
    echo "  contains <PLACEHOLDER> values: ${ph}" >&2
    rc=1
  fi

  yq -o=json '.' "$file" | python3 -c '
import json, sys
from jsonschema import Draft202012Validator
schema = json.load(open(sys.argv[1]))
doc = json.load(sys.stdin)
errs = sorted(Draft202012Validator(schema).iter_errors(doc), key=lambda e: list(e.path))
for e in errs[:15]:
    path = "/".join(str(p) for p in e.path) or "(root)"
    print(f"  schema: {path}: {e.message}", file=sys.stderr)
if len(errs) > 15:
    print(f"  ... {len(errs) - 15} more", file=sys.stderr)
sys.exit(1 if errs else 0)
' "$SCHEMA_JSON" || rc=1

  return "$rc"
}

FAILED=0
for f in "${FILES[@]}"; do
  if validate_one "$f"; then
    if [[ "$EXPECT_INVALID" -eq 1 ]]; then
      echo "FAIL  $f  (validated, but was expected to be refused)"
      FAILED=$((FAILED + 1))
    else
      echo "VALID $f"
    fi
  else
    if [[ "$EXPECT_INVALID" -eq 1 ]]; then
      echo "REFUSED $f  (as expected)"
    else
      echo "INVALID $f"
      FAILED=$((FAILED + 1))
    fi
  fi
done

[[ "$FAILED" -eq 0 ]] || { echo "FAIL: ${FAILED} file(s) did not meet expectation" >&2; exit 1; }
echo "PASS"
