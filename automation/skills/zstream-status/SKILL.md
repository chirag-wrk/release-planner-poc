---
name: zstream-status
description: >-
  Show cert-manager ART z-stream release progress from release-state.yaml (schema v2).
  Use when the user runs /zstream-status, asks for release status, phase board,
  or where a CM z-stream release stands (CM-1508, CM-1543).
---

# zstream-status

Read-only skill. Display progress for a **specific** cert-manager z-stream release
on the **ART path** from its filled `release-state.yaml` (schema_version `"2"`).
Never modify state. Never treat the generic template as a live release.

## Generic vs specific

| Path | Use |
|------|-----|
| `schema/release-state.template.yaml` | **Generic** — placeholders only. Not a release. Do not status this. |
| `releases/<release>/release-state.yaml` | **Specific** — live state |
| `examples/release-state.demo-*.yaml` | Demo fixtures only |

## Paths (live status)

1. `automation/releases/<release>/release-state.yaml` (in release-planner-poc)
2. `~/CERT-MANAGER-WORK/releases/<release>/release-state.yaml`
3. Explicit path if the user provides one

Schema: `automation/schema/release-state.schema.yaml` (v2)

## Input

| Input | Behavior |
|-------|----------|
| (none) | List dirs under `releases/` with filled state (schema v2, no placeholders) |
| `cm-1.19.3` / `1.19.3` | Load that release |
| path to YAML | Load if no `<PLACEHOLDER>` |
| `demo` / `--demo` | `examples/release-state.demo-in-progress.yaml` |

Reject if `<PLACEHOLDER>` or `<RELEASE>` present, or `schema_version` ≠ `"2"` (warn on legacy v1 Konflux files).

## Steps

1. Discover live releases under `releases/*/release-state.yaml`.
2. Load file; require `release`, `art_group`, `versions`, `phases`, `channels`, `ocp_versions`.
3. Render status board:

```text
CM <version> Z-Stream Release Status (ART)
══════════════════════════════════════════
Release:     <release>
ART group:   <art_group>  branch <art_branch>
Operator:    <operator_branch>  (operands <branch>)
Channels:    <channels>
OCP:         <ocp_versions>
Jira:        <jira_ticket>
Go:          <go_version>

Versions (current → new):
  operator:  ...
  jetstack:  ...
  istio-csr: ...

ART phases:
  ✅ / 🔄 / ⏳ / ❌  per phase

Next action: <guidance>
```

4. Phase order (walk for next action):

```
art_contract → cve_prs → version_bump → art_files → ocp_build_data →
art_build → dashboard → stage_release → stage_green → qe → shipment_mr →
prod → jira
```

| status | emoji |
|--------|-------|
| done | ✅ |
| in_progress | 🔄 |
| pending | ⏳ |
| failed | ❌ |

5. **Next action** — first `failed`, else first `in_progress`, else first `pending`
   whose dependencies are all `done` (use `phase_dependencies` if present,
   otherwise the order above). Print the matching line from this table. If every
   phase is `done`, print `Release complete`.

| Phase | Next action (print this) | Who |
|-------|--------------------------|-----|
| `art_contract` | Confirm ART group, channel(s), OCP versions and image list with ART; record them in the state file | You + ART |
| `cve_prs` | Merge operand CVE PRs (jetstack, istio-csr) then the operator PR on `operator_branch`; record each PR in `phases.cve_prs.prs` | You |
| `version_bump` | `scripts/art/bump-operator-version.sh --state <file> --repo-dir <operator checkout>`, then wait for the PR to merge | Script → human merge |
| `art_files` | `scripts/art/check-art-files.sh --state <file>` | Script |
| `ocp_build_data` | `scripts/art/check-ocp-build-data.sh --state <file>`; open an ocp-build-data PR by hand only on mismatch | Script → you |
| `art_build` | **Ready for ART.** Ask ART to build group `<art_group>`; reply "build started" | ART (manual) |
| `dashboard` | Watch the ART build dashboard until every image, bundle and FBC are Success; any Failed row stops the release | You |
| `stage_release` | Start `release-from-fbc` stage in the ART console (paste the CVE/Jira list) | You (manual) |
| `stage_green` | Wait for `stage-release-success`; record staged digests, bundle digest and index pullspec | You |
| `qe` | `scripts/art/run-qe.sh --state <file>` (verify → CVE compare → upgrade paths → e2e; writes `releases/<release>/qe-report.md`). Needs cluster kubeconfig(s) in `qe:` | Script |
| `shipment_mr` | Paste the QE report on the shipment MR; QE and DOC approve it | QE + DOC (manual) |
| `prod` | After the shipment MR merges, tell ART to run production | ART (manual) |
| `jira` | Comment on and close the release Jira tickets | You |

   For a `failed` phase prefix the line with `Fix:` and show the phase `notes`.

6. Print `shipment_mr_url`, `qe_report`, `staged_index_pullspec`, staged digests when non-null.

## Guardrails

- Read-only: never edit the state file and never run phase scripts — only print the command for the user to run
- **Do not treat the template as live:** refuse `schema/release-state.template.yaml` and any file with `<PLACEHOLDER>` values, even if the user asks for it
- Demo files are labelled `DEMO` on the board
- No secrets

Optional validation (if the user asks whether a state file is valid):
`scripts/validate-release-state.sh releases/<release>/release-state.yaml`

## Install

```bash
mkdir -p ~/.cursor/skills
cp -a automation/skills/zstream-status ~/.cursor/skills/   # from the release-planner-poc root
```

## Examples

**User:** `/zstream-status demo`  
**Agent:** Load demo-in-progress; board shows dashboard `in_progress`.
Next action: Watch the ART build dashboard until every image, bundle and FBC are Success.

**User:** `/zstream-status schema/release-state.template.yaml`  
**Agent:** Refuse — that is the generic template, not a live release. Copy it to
`releases/cm-X.Y.Z/release-state.yaml` and fill every placeholder.

**User:** `/zstream-status cm-1.19.3`  
**Agent:** Load live state or say missing; point to copy template + fill ART fields.