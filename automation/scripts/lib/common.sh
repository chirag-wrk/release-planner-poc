#!/usr/bin/env bash
# Shared helpers for z-stream shell scripts (CM-1510).
# shellcheck shell=bash

die() {
  echo "ERROR: $*" >&2
  exit 1
}

info() {
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] INFO  $*" >&2
}

warn() {
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] WARN  $*" >&2
}

require_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "required command not found: $c"
  done
}

# Replace all occurrences of literal OLD with NEW in FILE (awk — no sed metachar issues).
# Idempotent if NEW already present and OLD absent.
replace_in_file() {
  local file="$1"
  local old="$2"
  local new="$3"
  local before after tmp

  [[ -f "$file" ]] || die "file not found: $file"
  [[ -n "$old" && -n "$new" ]] || die "old and new must be non-empty"

  if ! grep -Fq -- "$old" "$file"; then
    if grep -Fq -- "$new" "$file"; then
      info "already up to date: $file (contains $new)"
      return 0
    fi
    die "old string not found in $file: $old"
  fi

  before="$(grep -Fc -- "$old" "$file" || true)"
  tmp="$(mktemp)"
  awk -v old="$old" -v new="$new" '
    BEGIN { ol = length(old) }
    {
      s = $0
      out = ""
      while ((i = index(s, old)) > 0) {
        out = out substr(s, 1, i - 1) new
        s = substr(s, i + ol)
      }
      print out s
    }
  ' "$file" >"$tmp" || {
    rm -f "$tmp"
    die "awk replace failed on $file"
  }
  mv "$tmp" "$file"

  if grep -Fq -- "$old" "$file"; then
    die "replacement incomplete in $file: still contains $old"
  fi
  grep -Fq -- "$new" "$file" || die "replacement failed in $file: missing $new"
  after="$(grep -Fc -- "$new" "$file" || true)"
  info "updated $file ($before occurrence(s) of old → now $after of new)"
}

# ---------------------------------------------------------------------------
# release-state.yaml helpers (ART schema v2, CM-1543)
# Requires mikefarah yq v4.
# ---------------------------------------------------------------------------

# Print every YAML string value that still looks like <PLACEHOLDER>.
# Comments are ignored (only parsed values are inspected).
# Usage: state_placeholders <path>
state_placeholders() {
  yq -r '.. | select(tag == "!!str")' "$1" 2>/dev/null | grep -Eo '<[A-Z][A-Z0-9_]*>' || true
}

# Refuse anything that is not a filled, schema v2, live state file.
# Usage: require_live_state <path>
require_live_state() {
  local file="$1"
  [[ -n "$file" ]] || die "state file path is empty"
  [[ -f "$file" ]] || die "state file not found: $file"
  require_cmd yq
  yq --version 2>/dev/null | grep -q 'mikefarah' || die "yq must be mikefarah yq v4 (https://github.com/mikefarah/yq)"

  if state_placeholders "$file" | grep -q .; then
    die "$file still contains <PLACEHOLDER> values — the template is not a live release"
  fi
  local sv
  sv="$(yq -r '.schema_version // ""' "$file")"
  [[ "$sv" == "2" ]] || die "$file has schema_version '${sv}', expected \"2\" (ART path)"
}

# Read a scalar from the state file; empty string if null/missing.
# Usage: state_get <file> <yq-expression>
state_get() {
  local v
  v="$(yq -r "$2 // \"\"" "$1")" || die "yq failed reading $2 from $1"
  [[ "$v" == "null" ]] && v=""
  printf '%s' "$v"
}

# Read an array from the state file, one item per line.
# Usage: state_list <file> <yq-expression>
state_list() {
  yq -r "($2 // [])[]" "$1" || die "yq failed reading $2 from $1"
}
