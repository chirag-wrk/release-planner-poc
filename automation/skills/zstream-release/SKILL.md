---
name: zstream-release
description: >-
  Run one cert-manager z-stream release on the ART path end to end with
  /release <release-id> (e.g. /release cm-1.19.3). Confirms the bump PRs are
  merged, runs the prep checks, opens the version PR, hands off to ART, polls
  the build dashboard, then asks the Slack cluster bot for clusters and runs QE.
  Use for /release, "run the z-stream release", "drive the ART release pipeline"
  (CM-1508, CM-1543). Never starts the ART build, approves, or merges.
---

# zstream-release (`/release`)

Executor skill for one **specific** cert-manager z-stream on the **ART path**.
It drives the pipeline in [`ART-COMPLETE-AUTOMATION.md`](../../ART-COMPLETE-AUTOMATION.md)
from "are the bump PRs merged?" through a saved QE report, updating
`releases/<release>/release-state.yaml` (schema_version `"2"`) as it goes.

The **only** input is the release id. Everything else — ART group, branches,
old/new versions, CVE list, channel, OCP versions — is read from the state file.

## What this skill never does

Hard stops, by design (matches **Still manual** in the plan):

- Does **not** start the ART Jenkins / layered-products build. It hands off and waits.
- Does **not** click Start on stage (`release-from-fbc`).
- Does **not** approve or merge the shipment MR, and does **not** trigger production.
- Does **not** launch clusters itself (the Slack cluster bot does), and `run-qe.sh`
  does not launch clusters either.
- Does **not** edit Jira or open PRs against `ocp-build-data` as part of running.

## Input

| Input | Behavior |
|-------|----------|
| `cm-1.19.3` / `1.19.3` | Load `releases/cm-1.19.3/release-state.yaml` |
| path to YAML | Load that file |
| (none) | List live releases under `releases/*/release-state.yaml` and ask which |

Reject a file that still has `<PLACEHOLDER>` / `<RELEASE>`, or whose
`schema_version` ≠ `"2"`. Never treat `schema/release-state.template.yaml` or the
`examples/` fixtures as a live release. For a read-only board use `/zstream-status`.

## Prerequisite scripts

The pipeline calls these. If any is missing, stop and say so rather than
skipping the check. `tag-collision-check.sh` is invoked **by**
`bump-operator-version.sh`; it is not called directly here.

| Step | Script | Location |
|------|--------|----------|
| 2 | `check-art-files.sh` | `scripts/art/` |
| 3 | `check-ocp-build-data.sh` | `scripts/art/` |
| 4 | `bump-operator-version.sh` (runs `tag-collision-check.sh`) | `scripts/art/` (+ `scripts/`) |
| 7 | `run-qe.sh` → `verify-staged-release.sh`, `compare-release-cves.sh`, `test-upgrade-paths.sh`, `make test-e2e` | `scripts/art/` |
| 9 | `check-shipment-mr.sh` | `scripts/art/` |

Requires `gh` (PR checks), `yq` v4 and `git` (prep checks), plus the tools
`run-qe.sh` needs (`skopeo`/`jq`/`opm`/`trivy`/`podman`/`go`).

## Pipeline

Run these in order. Stop on the first failure; print why and leave the state at
the phase that failed (`status: failed`, with `notes`).

### 1. Confirm operand and operator PRs are merged

Read the recorded PRs from the state file:
`phases.cve_prs.prs[]` (operand PRs — jetstack, istio-csr — and the operator PR)
and `phases.version_bump.pr_url` if already set. Check each on GitHub:

```bash
gh pr view <url> --json state,mergedAt,url -q '{state: .state, merged: .mergedAt}'
```

If any PR is not `MERGED`, print the link(s) and **stop**:

```text
cm-1.19.3
operand PR  https://github.com/openshift/jetstack-cert-manager/pull/99   OPEN — not merged
operator PR https://github.com/openshift/cert-manager-operator/pull/500  MERGED
Stop: merge the operand/operator PRs, then re-run /release cm-1.19.3.
```

When all are merged, mark `phases.cve_prs.status: done`.

### 2. `check-art-files.sh`

```bash
./scripts/art/check-art-files.sh --state releases/<release>/release-state.yaml \
  [--repo-dir cert-manager-operator=<path> ...] [--org openshift]
```

Fails if a required ART build file is missing on any in-scope branch: on the
operator branch `Containerfile.art`, `bundle/art.yaml`, `bundle/image-references`;
on the operand branches `Containerfile.art` (and `Containerfile.acmesolver.art`
for jetstack, plus trust-manager when that version changed). Without `--repo-dir`
it reads via the GitHub contents API (`GITHUB_TOKEN` if set). Requires `yq` v4.
On pass set `phases.art_files.status: done`; on fail stop and print the branch.

### 3. `check-ocp-build-data.sh`

```bash
./scripts/art/check-ocp-build-data.sh --state releases/<release>/release-state.yaml \
  [--obd-dir <ocp-build-data checkout on art_branch>]
```

Reports whether `group.yml` name / `OCP_TARGET_VERSIONS` / `GO_LATEST`, the
`rhel-9-golang` stream, and each image's `branch.target` in
`openshift-eng/ocp-build-data` branch `<art_branch>` match the state file.
Without `--obd-dir` it shallow-clones the repo at `<art_branch>` into a temp dir.
It exits 0 when no edit is needed and does **not** open a PR. On a mismatch, show
the diff and stop so a human edits ocp-build-data. On pass set
`phases.ocp_build_data.status: done`.

### 4. Version bump + tag collision, open PR, wait for merge

```bash
./scripts/art/bump-operator-version.sh --state releases/<release>/release-state.yaml \
  --repo-dir <cert-manager-operator checkout> [--push-remote <your-fork>]
```

`--repo-dir` is **required** (a local cert-manager-operator clone).

- If the operator branch is already at the new version, it prints `already <new>`
  and the step continues. (Compare `versions.cert-manager-operator.new`.)
- Otherwise it edits the operator version on a **new** branch of that checkout
  (Makefile `DEFAULT_VERSION`, manager config, CSV base + bundle manifests incl.
  `olm.skipRange` / `spec.replaces`, package `currentCSV`), runs the tag
  collision check for the new tags (`--skip-tag-check` to skip), commits, pushes
  the bump branch, and opens a PR, then **stops for merge**. It does **not** push
  to the release branch. Use `--dry-run` (edit+diff+restore) or `--no-push` to
  rehearse without a PR.

Record `phases.version_bump.pr_url` and `phases.version_bump.tag_collision_check`.
Wait until the PR is merged (poll with `gh pr view`), then set
`phases.version_bump.status: done`. Print the checks block:

```text
cm-1.19.3
operand PR            merged
operator PR           merged
Containerfile.art     PASS on all branches
ocp-build-data        MATCH, no edit
tag v1.19.3           free
version PR            opened, waiting for merge
```

### 5. STOP — hand the release to ART

Set `phases.art_build.status: in_progress`. Print exactly this handoff and wait
for the user to say the build has started (e.g. "build started"):

```text
Ready for ART.
Ask ART to build group <art_group>.
Reply "build started" to continue.
```

Do nothing else until the user confirms. This skill never starts the build.

### 6. Poll the ART build dashboard

After the user confirms, poll the ART build dashboard (same data as the build
history page) for group `<art_group>`. Track every image, the bundle, and the
FBC. Any failed row **stops the run**; print the failed row and reason, set
`phases.dashboard.status: failed`, and **do not** create a cluster:

```text
operator     Success
jetstack     Success
istio-csr    Failed   reason: Containerfile.art build error
bundle       not started
```

When every image, the bundle, and the FBC are `Success`, record the staged
digests under `phases.stage_green.staged_digests`, `staged_bundle_digest`, and
`staged_index_pullspec`, set `phases.dashboard.status: done` and
`phases.stage_green.status: done`.

### 7. Clusters (Slack bot) → QE

Only when step 6 is fully Success:

1. Use the **Slack MCP** to ask the cluster bot for the QE clusters this stream
   needs (for 1.19: 4.18 AWS and 4.22 GCP). Retrieve each kubeconfig path and
   write one entry per cluster under `qe.clusters` in the state file, each with
   its own `ocp_version`, `platform`, `staged_index_image`, and `kubeconfig`.
   If the Slack MCP is not authorized, stop and tell the user to authorize it
   (it cannot be authorized from a non-interactive session).
2. Run QE:

   ```bash
   ./scripts/art/run-qe.sh --state releases/<release>/release-state.yaml
   ```

   `run-qe.sh` runs **verify → CVE compare → upgrade paths (all clusters in
   parallel) → e2e (only clusters that passed upgrade, in parallel)**. A
   cluster's e2e starts only after that cluster's upgrade passes; the other
   cluster keeps running. It does not launch clusters and does not approve or merge.

### 8. Report

`run-qe.sh` writes `releases/<release>/qe-report.md`. Record the path in
`phases.qe.report` and top-level `qe_report`, set `phases.qe.status` to `done`
(or `failed` if QE failed), and show:

```text
9a verify    PASS
9b upgrade   PASS
9c e2e       PASS
report       releases/<release>/qe-report.md
Next         paste this on the shipment MR and approve it yourself
```

Then **stop**. The next gates (shipment MR approve + merge, prod) are human.

### 9. Shipment digest check (Task 5, when the MR exists)

ART opens the shipment MR in `ocp-shipment-data` after stage. When a local copy
is available (checkout of the MR branch or the downloaded shipment files), run:

```bash
./scripts/art/check-shipment-mr.sh \
  --state releases/<release>/release-state.yaml \
  --mr-dir <local ocp-shipment-data copy> \
  [--mr-json <glab mr view --output json dump>]
```

It compares the digests saved after stage against the MR and reports whether
`stage-release-success` is present. Record `shipment_mr_url` and
`phases.shipment_mr.mr_url`. It never approves or merges — a human does that.
If no local MR copy exists yet, tell the user to run this check once ART opens
the MR.

## State updates

This skill writes `releases/<release>/release-state.yaml` as it advances:
set each phase's `status` (`in_progress` → `done`, or `failed` with `notes`) and
`completed_at`, and fill `version_bump.pr_url`, `stage_green.staged_digests` /
`staged_bundle_digest` / `staged_index_pullspec`, `qe.report`, `qe_report`,
`shipment_mr_url`, and `shipment_mr.mr_url` as each becomes known. Keep the ART
phase order and never write secrets (no kubeconfig contents — paths only).

Phase order:

```
art_contract → cve_prs → version_bump → art_files → ocp_build_data →
art_build → dashboard → stage_release → stage_green → qe → shipment_mr →
prod → jira
```

## Guardrails

- One release at a time; the release id is the only input.
- Never start the ART build, click stage Start, approve/merge the shipment MR,
  or trigger prod.
- Stop on the first failure and leave the failed phase marked, with a reason.
- Template and `examples/` fixtures are never live releases.
- No secrets in state; kubeconfig **paths** only.

## Examples

**User:** `/release cm-1.19.3`
**Agent:** Load state; confirm operand+operator PRs merged; run `check-art-files.sh`,
`check-ocp-build-data.sh`, `bump-operator-version.sh` (+ `tag-collision-check.sh`),
open and wait on the version PR; print "Ready for ART" and wait.

**User:** `build started`
**Agent:** Poll the dashboard; on a failed row, stop with the reason; on full
Success, ask the Slack cluster bot for clusters, run `run-qe.sh`, record
`qe-report.md`, and tell the user to paste it on the shipment MR.
