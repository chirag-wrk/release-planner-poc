# Complete ART release automation

One command runs a cert-manager z-stream on the ART path, from "are the bump PRs merged?" through a saved QE report. It does not start the ART build, approve the shipment merge request, or trigger production.

Release runbook and ART best-practices docs: kept outside this repo (team shared drive).

Konflux bump helpers were removed from this repo. This flow uses `scripts/art/` for QE and will use `scripts/tag-collision-check.sh` for prep checks.

## What the user runs

```text
/release cm-1.19.3
```

The only input is the release id. Everything else is read from `releases/cm-1.19.3/release-state.yaml`: ART group, branches, old and new versions, CVE list, channel, and OCP versions.

Example state after the operand and operator bump PRs are already merged:

```yaml
release: cm-1.19.3
art_group: cert-manager-1.19
art_branch: cert-manager-1.19
channels: [stable-v1.19]
ocp_versions: ["4.18", "4.19", "4.20", "4.21", "4.22"]
versions:
  cert-manager-operator: { current: v1.19.2, new: v1.19.3 }
  jetstack-cert-manager: { current: v1.19.6-1, new: v1.19.6-2 }
  cert-manager-istio-csr: { current: v0.16.0-1-1, new: v0.16.0-1-1 }
phases:
  cve_prs: { status: done }
  version_bump: { status: done }
```

## Pipeline

```text
/release cm-1.19.3
  1. Confirm operand and operator PRs are merged
  2. check-art-files.sh
  3. check-ocp-build-data.sh
  4. bump-operator-version.sh + tag-collision-check.sh
     open a version PR if the branch is not already 1.19.3
     wait until that PR is merged
  5. STOP — tell the user to hand the release to ART
  6. After the user says the build has started, poll the ART dashboard
     any failed row stops the run and prints the reason
  7. If every image, the bundle, and the FBC succeeded:
       Slack MCP asks the cluster bot for a cluster
       verify-staged-release.sh
       test-upgrade-paths.sh
       make test-e2e
  8. Write releases/cm-1.19.3/qe-report.md and stop
```

The version bump does not push to the release branch. It opens a pull request and waits for merge. If the version is already 1.19.3, that step prints `already 1.19.3` and continues.

## What the user sees

Checks:

```text
cm-1.19.3
operand PR            merged
operator PR           merged
Containerfile.art     PASS on all branches
ocp-build-data        MATCH, no edit
tag v1.19.3           free
version PR            opened, waiting for merge
```

Handoff, on purpose:

```text
Ready for ART.
Ask ART to build group cert-manager-1.19.
Reply "build started" to continue.
```

Dashboard failure stops the run. No cluster is created.

```text
operator     Success
jetstack     Success
istio-csr    Failed   reason: Containerfile.art build error
bundle       not started
```

QE success:

```text
9a verify    PASS
9b upgrade   PASS
9c e2e       PASS
report       releases/cm-1.19.3/qe-report.md
Next         paste this on the shipment MR and approve it yourself
```

## Still manual

| Step | Why |
|------|-----|
| ART starts the Jenkins / layered-products build | ART credentials and pipeline |
| Start stage (`release-from-fbc`) | ART console. The plugin may print the CVE and Jira list to paste. It does not click Start. |
| QE and DOC approve the shipment MR | Production gate |
| ART runs production | Same handoff as the build. Tell ART only after the MR is merged. |

## Tasks

### Task 1 — ART phases in the state schema

Replace the Konflux phase list in `schema/release-state.schema.yaml` and `schema/release-state.template.yaml` with:

`art_contract`, `cve_prs`, `version_bump`, `art_files`, `ocp_build_data`, `art_build`, `dashboard`, `stage_release`, `stage_green`, `qe`, `shipment_mr`, `prod`, `jira`

Add `art_group`, `art_branch`, `channels`, `ocp_versions`, `shipment_mr_url`, and `qe_report`. Update the demo YAMLs so `/zstream-status` matches this order.

Done when a filled state file validates and a template full of `<PLACEHOLDER>` is still refused as a live release.

### Task 2 — Point zstream-status at ART

Update `skills/zstream-status/SKILL.md` to print the ART steps, the next action, and the "do not treat the template as live" rule. Copy it to `~/.cursor/skills/zstream-status`. The skill stays read-only.

### Task 3 — Prep checks

Add under `scripts/art/`:

| Script | Step | Behavior |
|--------|------|----------|
| `check-art-files.sh` | 3 | Fail if `Containerfile.art` is missing on any branch in the state file. On the operator branch, also require `bundle/art.yaml` and `bundle/image-references`. |
| `check-ocp-build-data.sh` | 4 | Read `openshift-eng/ocp-build-data` branch `cert-manager-1.19`. Print whether `branch.target`, the Go stream, and `OCP_TARGET_VERSIONS` match the state file. Exit 0 when no edit is needed. Do not open a PR. |
| `bump-operator-version.sh` | 2 | Replace the old operator version in a local checkout (CSV, package, Makefile, manager config, bundle manifests). Run `tag-collision-check.sh` for the new tags. Open a PR and stop for merge. Do not push to the release branch. |

### Task 4 — QE report

Add `scripts/art/run-qe.sh`. It reads the state file and runs, in order, stopping on the first failure:

1. `scripts/art/verify-staged-release.sh` once, with the staged bundle digest and target CVEs
2. `scripts/art/compare-release-cves.sh` — prod vs staged image per component; fixed CVE IDs under `releases/<release>/cve-compare/`
3. `scripts/art/test-upgrade-paths.sh` on every `qe.clusters` entry at the same time (per-cluster staged index and channel)
4. `make test-e2e` on every cluster that passed upgrade, at the same time

For 1.19 the two clusters are 4.18 AWS and 4.22 GCP. Each row has its own `staged_index_image` and `kubeconfig`. The script does not launch a cluster. A cluster's e2e starts only after that cluster's upgrade succeeds. The other cluster is left running. The report keeps both results.

It writes `releases/<release>/qe-report.md`. It does not approve or merge.

### Task 5 — Shipment digest check

Add `scripts/art/check-shipment-mr.sh`. It compares digests in a local copy of the shipment MR with the digests saved after stage. It prints match or mismatch and whether `stage-release-success` is present. It does not call GitLab approve or merge.

### Task 6 — `/release` runner

Add a Cursor skill `skills/zstream-release/SKILL.md` that runs Tasks 3–5 in the pipeline order above.

- It checks GitHub that the operand and operator PRs recorded in the state file are merged. If not, it prints the links and stops.
- It pauses at "Ready for ART" until the user says the build has started.
- It polls the ART build dashboard (same data as the build history page) and stops with the failed row and reason.
- On full Success it calls the Slack cluster bot, then `run-qe.sh`.
- It records the report path and tells the user to paste it on the shipment MR.

### Task 7 — Docs

This file is the plan. `README.md` documents `scripts/art/` plus `/release` as the supported path.

## Build order

1. Task 1 and Task 2 (the board shows the right steps)
2. Task 3 (the checks the user can run before ART exists)
3. Task 4 and Task 5 (QE and shipment compare, still started by hand)
4. Task 6 (one command wires them, including the Slack cluster bot and the dashboard poll)
5. Task 7

No Jira edits. No pull request to `cert-manager-operator-release` or `ocp-build-data` as part of building this. The version-bump PR in Task 3 is a release PR, created only when someone actually runs a release.
