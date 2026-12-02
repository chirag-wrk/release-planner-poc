#!/usr/bin/env bash
#
# bump-operator-version.sh — Pipeline step 2 (runbook Step 2): set the operator
# version on a NEW branch of a local cert-manager-operator checkout, run the
# tag collision check, commit, push the new branch and open a PR. It never
# pushes to the release branch; a human merges the PR.
#
# Usage:
#   ./bump-operator-version.sh --state releases/cm-1.19.3/release-state.yaml \
#     --repo-dir ~/src/cert-manager-operator \
#     [--base-remote origin]      # remote holding operator_branch (default origin)
#     [--push-remote origin]      # remote to push the bump branch to (your fork)
#     [--base-repo openshift/cert-manager-operator]
#     [--dry-run]                 # edit, show diff, then restore; no commit
#     [--no-push]                 # commit locally; no push / PR
#     [--no-fetch] [--skip-tag-check]
#
# Versions come from versions.cert-manager-operator.{current,new} (v prefix ok).
# Files edited (old -> new):
#   Makefile                                                 DEFAULT_VERSION
#   config/manager/manager.yaml                              OPERATOR_IMAGE_VERSION
#   config/manifests/bases/cert-manager-operator.clusterserviceversion.yaml
#   bundle/manifests/cert-manager-operator.clusterserviceversion.yaml
#        metadata.name, spec.version, olm.skipRange upper bound,
#        spec.replaces -> cert-manager-operator.v<old>
#   bundle/cert-manager-operator.package.yaml                currentCSV
#
# If operator_branch already has DEFAULT_VERSION == new, prints
# "already <new>" and exits 0.
#
# Exit 0 = PR opened / already bumped / dry-run ok. Exit 1 = error.
#
# Requires: yq (mikefarah v4), git; skopeo+jq for the tag check; gh optional
# (without gh the compare URL is printed so the PR can be opened in a browser)
#
# CM-1543 Task 3

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

STATE=""
REPO_DIR=""
BASE_REMOTE="origin"
PUSH_REMOTE="origin"
BASE_REPO="openshift/cert-manager-operator"
DRY_RUN=0
NO_PUSH=0
NO_FETCH=0
SKIP_TAG_CHECK=0

FILES=(
  "Makefile"
  "config/manager/manager.yaml"
  "config/manifests/bases/cert-manager-operator.clusterserviceversion.yaml"
  "bundle/manifests/cert-manager-operator.clusterserviceversion.yaml"
  "bundle/cert-manager-operator.package.yaml"
)
CSV_FILES=(
  "config/manifests/bases/cert-manager-operator.clusterserviceversion.yaml"
  "bundle/manifests/cert-manager-operator.clusterserviceversion.yaml"
)

usage() {
  sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --state) STATE="$2"; shift 2 ;;
    --repo-dir) REPO_DIR="$2"; shift 2 ;;
    --base-remote) BASE_REMOTE="$2"; shift 2 ;;
    --push-remote) PUSH_REMOTE="$2"; shift 2 ;;
    --base-repo) BASE_REPO="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --no-push) NO_PUSH=1; shift ;;
    --no-fetch) NO_FETCH=1; shift ;;
    --skip-tag-check) SKIP_TAG_CHECK=1; shift ;;
    -h|--help) usage 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

[[ -n "$STATE" && -n "$REPO_DIR" ]] || usage 1
require_live_state "$STATE"
require_cmd git
[[ -d "$REPO_DIR" ]] || die "--repo-dir not found: $REPO_DIR"
REPO_DIR="$(cd "$REPO_DIR" && pwd)"
git -C "$REPO_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not a git checkout: $REPO_DIR"

RELEASE="$(state_get "$STATE" '.release')"
OPERATOR_BRANCH="$(state_get "$STATE" '.operator_branch')"
OLD="$(state_get "$STATE" '.versions["cert-manager-operator"].current')"
NEW="$(state_get "$STATE" '.versions["cert-manager-operator"].new')"
OLD="${OLD#v}"
NEW="${NEW#v}"
[[ "$OLD" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "versions.cert-manager-operator.current is not X.Y.Z: $OLD"
[[ "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "versions.cert-manager-operator.new is not X.Y.Z: $NEW"
[[ "$OLD" != "$NEW" ]] || die "current and new operator versions are both $NEW"

BUMP_BRANCH="zstream/${RELEASE}-operator-version"
[[ "$BUMP_BRANCH" != "$OPERATOR_BRANCH" ]] || die "refusing: bump branch equals release branch"

git_r() { git -C "$REPO_DIR" "$@"; }

# --- base ref -------------------------------------------------------------
if [[ "$NO_FETCH" -eq 0 ]]; then
  info "fetching ${BASE_REMOTE}/${OPERATOR_BRANCH}"
  git_r fetch -q "$BASE_REMOTE" "$OPERATOR_BRANCH" || die "fetch ${BASE_REMOTE} ${OPERATOR_BRANCH} failed"
fi
BASE_REF="${BASE_REMOTE}/${OPERATOR_BRANCH}"
git_r rev-parse --verify -q "${BASE_REF}^{commit}" >/dev/null || die "base ref ${BASE_REF} not found in $REPO_DIR"

base_version="$(git_r show "${BASE_REF}:Makefile" | awk -F':=' '/^DEFAULT_VERSION[[:space:]]*:=/{gsub(/[[:space:]]/,"",$2); print $2; exit}')"
[[ -n "$base_version" ]] || die "DEFAULT_VERSION not found in ${BASE_REF}:Makefile"
if [[ "$base_version" == "$NEW" ]]; then
  echo "version PR            already ${NEW} on ${OPERATOR_BRANCH} — nothing to do"
  exit 0
fi
[[ "$base_version" == "$OLD" ]] || die "${BASE_REF} DEFAULT_VERSION is ${base_version}; state says current ${OLD}. Fix the state file."

# --- tag collision check (only components whose tag changes) --------------
if [[ "$SKIP_TAG_CHECK" -eq 1 ]]; then
  warn "tag collision check SKIPPED (--skip-tag-check)"
  TAG_RESULT="skipped"
else
  declare -A IMAGE_OF=(
    [cert-manager-operator]=cert-manager-operator-rhel9
    [cert-manager-operator-bundle]=cert-manager-operator-bundle
    [jetstack-cert-manager]=jetstack-cert-manager-rhel9
    [jetstack-cert-manager-acmesolver]=jetstack-cert-manager-acmesolver-rhel9
    [cert-manager-istio-csr]=cert-manager-istio-csr-rhel9
    [cert-manager-trust-manager]=cert-manager-trust-manager-rhel9
  )
  MAP=()
  for comp in "${!IMAGE_OF[@]}"; do
    cur="$(state_get "$STATE" ".versions[\"${comp}\"].current")"
    new="$(state_get "$STATE" ".versions[\"${comp}\"].new")"
    [[ -n "$new" && "$new" != "$cur" ]] || continue
    [[ "$new" == v* ]] || new="v${new}"
    MAP+=("${IMAGE_OF[$comp]}=${new}")
  done
  if [[ ${#MAP[@]} -eq 0 ]]; then
    warn "no component tag changes — tag check not needed"
    TAG_RESULT="pass"
  else
    map_csv="$(IFS=,; echo "${MAP[*]}")"
    info "tag-collision-check --map ${map_csv}"
    "${SCRIPT_DIR}/../tag-collision-check.sh" --map "$map_csv" \
      || die "tag collision — pick new tags in the state file before bumping"
    TAG_RESULT="pass"
  fi
fi

# --- edit on a new branch -------------------------------------------------
[[ -z "$(git_r status --porcelain --untracked-files=no)" ]] || die "$REPO_DIR has uncommitted changes; commit or stash first"
ORIG_REF="$(git_r symbolic-ref -q --short HEAD || git_r rev-parse HEAD)"
if git_r rev-parse --verify -q "refs/heads/${BUMP_BRANCH}" >/dev/null; then
  die "local branch ${BUMP_BRANCH} already exists; delete it or finish that PR"
fi
git_r checkout -q -b "$BUMP_BRANCH" "$BASE_REF"

restore() {
  git_r checkout -q -- . 2>/dev/null || true
  git_r checkout -q "$ORIG_REF" 2>/dev/null || true
  git_r branch -q -D "$BUMP_BRANCH" 2>/dev/null || true
}
on_exit() {
  local rc=$?
  if [[ $rc -ne 0 ]]; then
    warn "failed — restoring ${ORIG_REF}"
    restore
  fi
}
trap on_exit EXIT

for f in "${FILES[@]}"; do
  [[ -f "${REPO_DIR}/${f}" ]] || die "expected file missing on ${OPERATOR_BRANCH}: ${f}"
done

# 1) every literal old version -> new (name, version, skipRange, env, Makefile, currentCSV)
for f in "${FILES[@]}"; do
  replace_in_file "${REPO_DIR}/${f}" "$OLD" "$NEW"
done

# 2) upgrade edge: the new CSV replaces the old one
for f in "${CSV_FILES[@]}"; do
  p="${REPO_DIR}/${f}"
  tmp="$(mktemp)"
  awk -v old="$OLD" '
    /^[[:space:]]*replaces:[[:space:]]*cert-manager-operator\.v/ {
      sub(/cert-manager-operator\.v.*/, "cert-manager-operator.v" old); n++
    }
    { print }
    END { if (n != 1) exit 3 }
  ' "$p" >"$tmp" || { rm -f "$tmp"; die "expected exactly one spec.replaces in $f"; }
  mv "$tmp" "$p"
  info "updated $f (replaces: cert-manager-operator.v${OLD})"
done

# 3) verify
for f in "${CSV_FILES[@]}"; do
  p="${REPO_DIR}/${f}"
  [[ "$(yq -r '.metadata.name' "$p")" == "cert-manager-operator.v${NEW}" ]] || die "$f metadata.name is not v${NEW}"
  [[ "$(yq -r '.spec.version' "$p")" == "$NEW" ]] || die "$f spec.version is not ${NEW}"
  [[ "$(yq -r '.spec.replaces' "$p")" == "cert-manager-operator.v${OLD}" ]] || die "$f spec.replaces is not v${OLD}"
done
grep -Eq "^DEFAULT_VERSION[[:space:]]*:=[[:space:]]*${NEW//./\\.}\$" "${REPO_DIR}/Makefile" || die "Makefile DEFAULT_VERSION is not ${NEW}"

echo "${RELEASE} — operator ${OLD} -> ${NEW} on ${BUMP_BRANCH} (base ${BASE_REF})"
git_r --no-pager diff --stat

if [[ "$DRY_RUN" -eq 1 ]]; then
  git_r --no-pager diff
  trap - EXIT
  restore
  echo "DRY RUN: changes discarded; back on ${ORIG_REF}. tag check: ${TAG_RESULT}"
  exit 0
fi

git_r add -- "${FILES[@]}"
git_r commit -q -s -m "${RELEASE}: bump operator version ${OLD} -> ${NEW}" \
  -m "Updates CSV (name, version, skipRange, replaces), package currentCSV, Makefile DEFAULT_VERSION and manager OPERATOR_IMAGE_VERSION. Tag collision check: ${TAG_RESULT}."
trap - EXIT
info "committed on ${BUMP_BRANCH}"

if [[ "$NO_PUSH" -eq 1 ]]; then
  echo "version PR            committed locally on ${BUMP_BRANCH} (--no-push); push it and open a PR against ${OPERATOR_BRANCH}"
  exit 0
fi

# Push ONLY the bump branch. Never the release branch.
git_r push -q "$PUSH_REMOTE" "HEAD:refs/heads/${BUMP_BRANCH}" \
  || die "push to ${PUSH_REMOTE} failed; the commit is kept on local branch ${BUMP_BRANCH} — push it by hand and open the PR"

TITLE="[${OPERATOR_BRANCH}] ${RELEASE}: bump operator version to ${NEW}"
push_url="$(git_r remote get-url "$PUSH_REMOTE")"
owner="$(sed -E 's#(\.git)?$##; s#.*[:/]([^/]+)/[^/]+$#\1#' <<<"$push_url")"
if command -v gh >/dev/null 2>&1; then
  pr_url="$(cd "$REPO_DIR" && gh pr create --repo "$BASE_REPO" --base "$OPERATOR_BRANCH" \
    --head "${owner}:${BUMP_BRANCH}" --title "$TITLE" \
    --body "Automated operator version bump ${OLD} -> ${NEW} for ${RELEASE}. Tag collision check: ${TAG_RESULT}.")" \
    || die "gh pr create failed; branch ${BUMP_BRANCH} is pushed — open the PR by hand"
  echo "version PR            opened, waiting for merge: ${pr_url}"
else
  echo "version PR            branch pushed; gh not installed — open the PR here:"
  echo "  https://github.com/${BASE_REPO}/compare/${OPERATOR_BRANCH}...${owner}:${BUMP_BRANCH}?expand=1"
fi
if [[ "$TAG_RESULT" == "pass" ]]; then
  echo "Record in ${STATE}: phases.version_bump.pr_url and tag_collision_check: pass"
else
  echo "Record in ${STATE}: phases.version_bump.pr_url (leave tag_collision_check: null until the tag check is run)"
fi
echo "STOP: wait for the PR to merge before continuing."
