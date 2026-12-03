import { useEffect, useState } from "react";
import { api } from "../services/api";
import type { RebaseArtifacts, SyncDepsArtifacts, ZStreamRun, ZStreamStage } from "../types";
import {
  btnGhost,
  btnGreen,
  btnPrimary,
  btnWarn,
  fmtTime,
  inputCls,
  labelCls,
  statusBadge,
} from "./zstreamUi";

const SEMVER = /^\d+\.\d+\.\d+$/;

/** Colour a log line by its [LEVEL] tag, matching the script's own scheme. */
function logLineClass(line: string): string {
  if (line.startsWith("[ERROR]")) return "text-terminal-red";
  if (line.startsWith("[SUCCESS]")) return "text-terminal-green";
  if (line.startsWith("[WARNING]")) return "text-terminal-yellow";
  if (line.startsWith("[INFO]")) return "text-terminal-accent";
  if (line.startsWith("$ ")) return "text-terminal-muted font-bold";
  return "text-terminal-muted";
}

function LogView({ text }: { text: string }) {
  if (!text) {
    return (
      <pre className="mt-2 bg-terminal-bg border border-terminal-border rounded p-3 text-[11px] text-terminal-muted font-mono">
        No output yet.
      </pre>
    );
  }
  return (
    <pre className="mt-2 bg-terminal-bg border border-terminal-border rounded p-3 text-[11px] font-mono leading-relaxed max-h-80 overflow-auto whitespace-pre-wrap">
      {text.split("\n").map((line, i) => (
        <div key={i} className={logLineClass(line)}>
          {line || "\u00A0"}
        </div>
      ))}
    </pre>
  );
}

const STEP_STATUS_CLS: Record<string, string> = {
  completed: "text-terminal-green",
  planned: "text-terminal-accent",
  skipped: "text-terminal-muted",
  running: "text-terminal-yellow",
};

/** Structured result parsed out of the script log. */
function RebaseResult({ artifacts }: { artifacts: RebaseArtifacts }) {
  const {
    dry_run,
    detected_versions = {},
    version_changes = [],
    steps = [],
    planned_changes = [],
    modified_files = [],
    errors = [],
  } = artifacts;

  const hasAnything =
    version_changes.length ||
    steps.length ||
    planned_changes.length ||
    modified_files.length ||
    errors.length ||
    Object.keys(detected_versions).length;
  if (!hasAnything) return null;

  return (
    <div className="space-y-3 border border-terminal-border rounded-lg p-3 bg-terminal-bg/40">
      <div className="flex items-center gap-2">
        <h4 className="text-xs font-bold text-terminal-muted uppercase tracking-wider">
          Result
        </h4>
        {dry_run && (
          <span className="px-1.5 py-0.5 rounded text-[9px] font-bold uppercase bg-terminal-yellow/20 text-terminal-yellow">
            dry run — nothing written
          </span>
        )}
      </div>

      {errors.length > 0 && (
        <div className="space-y-1">
          {errors.map((e, i) => (
            <div key={i} className="text-xs text-terminal-red">
              {e}
            </div>
          ))}
        </div>
      )}

      {version_changes.length > 0 && (
        <div>
          <div className="text-[10px] text-terminal-muted uppercase mb-1">
            Versions
          </div>
          <div className="space-y-1">
            {version_changes.map((v) => {
              const same = v.from === v.to;
              return (
                <div key={v.component} className="flex items-center gap-2 text-xs">
                  <span className="text-terminal-text w-28 shrink-0">
                    {v.component}
                  </span>
                  <span className="font-mono text-terminal-muted">{v.from}</span>
                  {!same && (
                    <>
                      <span className="text-terminal-muted">→</span>
                      <span className="font-mono text-terminal-green">{v.to}</span>
                    </>
                  )}
                  {same && (
                    <span className="text-[10px] text-terminal-muted">(no change)</span>
                  )}
                </div>
              );
            })}
          </div>
        </div>
      )}

      {steps.length > 0 && (
        <div>
          <div className="text-[10px] text-terminal-muted uppercase mb-1">Steps</div>
          <div className="space-y-1">
            {steps.map((s) => (
              <div key={s.step} className="flex items-start gap-2 text-xs">
                <span className="text-terminal-muted w-4 shrink-0">{s.step}</span>
                <span className="text-terminal-text flex-1">{s.title}</span>
                <span
                  className={`shrink-0 ${STEP_STATUS_CLS[s.status] || "text-terminal-muted"}`}
                >
                  {s.status}
                  {s.status === "skipped" && s.detail ? ` — ${s.detail}` : ""}
                </span>
              </div>
            ))}
          </div>
        </div>
      )}

      {planned_changes.length > 0 && (
        <div>
          <div className="text-[10px] text-terminal-muted uppercase mb-1">
            Planned changes
          </div>
          <div className="space-y-0.5">
            {planned_changes.map((c, i) => (
              <div key={i} className="text-xs font-mono text-terminal-yellow">
                {c}
              </div>
            ))}
          </div>
        </div>
      )}

      {modified_files.length > 0 && (
        <div>
          <div className="text-[10px] text-terminal-muted uppercase mb-1">
            Modified files ({modified_files.length})
          </div>
          <div className="space-y-0.5 max-h-32 overflow-auto">
            {modified_files.map((f) => (
              <div key={f} className="text-xs font-mono text-terminal-text">
                {f}
              </div>
            ))}
          </div>
        </div>
      )}
    </div>
  );
}

/** Result of one sync-operand-deps.sh run (go.mod/go.sum/vendor refresh). */
function SyncDepsResult({ artifacts }: { artifacts: SyncDepsArtifacts }) {
  if (!artifacts.status) return null;
  return (
    <div className="space-y-1 border border-terminal-border rounded-lg p-3 bg-terminal-bg/40 text-xs">
      <div className="flex items-center gap-2">
        <span className="text-terminal-muted">status:</span>
        <span className="font-mono text-terminal-text">{artifacts.status}</span>
      </div>
      {artifacts.module && artifacts.to && (
        <div>
          <span className="text-terminal-muted">target: </span>
          <span className="font-mono text-terminal-text">
            {artifacts.module}@{artifacts.to}
          </span>
        </div>
      )}
      {artifacts.branch && (
        <div>
          <span className="text-terminal-muted">branch: </span>
          <span className="font-mono text-terminal-text">{artifacts.branch}</span>
        </div>
      )}
      {artifacts.pr_url && (
        <div>
          <a
            href={artifacts.pr_url}
            target="_blank"
            rel="noopener noreferrer"
            className="text-terminal-accent underline hover:no-underline"
          >
            {artifacts.pr_url}
          </a>
        </div>
      )}
    </div>
  );
}

/**
 * Sync deps · <component> — driven by `sync-operand-deps.sh`. Refreshes
 * go.mod/go.sum/vendor on the operator repo for one operand, opening its own
 * PR against the release branch. Only relevant when Step 0 rebased that
 * operand's fork for this z-stream.
 */
function SyncDepsRow({
  stage,
  component,
  target,
  safeMode,
  liveLogs,
  version,
  onChanged,
}: {
  stage: ZStreamStage;
  component: string;
  /** z-stream-safe target version from the tracker, if any. */
  target: string;
  safeMode: boolean;
  liveLogs: Record<string, string[]>;
  version: string;
  onChanged: () => void;
}) {
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const [log, setLog] = useState("");
  const [open, setOpen] = useState(false);

  useEffect(() => {
    api
      .getZStreamStageLog(version, stage.stage_key, stage.sub_key)
      .then((r) => setLog(r.log || ""))
      .catch(() => {});
  }, [version, stage.status]);

  const live = liveLogs[`version_bump:${stage.sub_key}`] || [];
  const logText = live.length > 0 ? live.join("\n") : log;
  const artifacts = (stage.artifacts || {}) as SyncDepsArtifacts;

  const run = async () => {
    setBusy(true);
    setErr(null);
    try {
      await api.runZStreamStage(version, stage.stage_key, {
        subKey: stage.sub_key,
        force: true,
      });
      setOpen(true);
      onChanged();
    } catch (e: any) {
      setErr(e.message || "Failed to start");
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="border border-terminal-border rounded-lg p-3 space-y-2">
      <div className="flex items-center justify-between gap-3 flex-wrap">
        <div>
          <div className="flex items-center gap-2">
            <span className="text-xs font-bold text-terminal-text">
              Sync deps · {component}
            </span>
            {stage.status !== "not_started" && statusBadge(stage.status)}
          </div>
          <p className="text-[10px] text-terminal-muted mt-0.5">
            {target
              ? `go get/tidy/vendor ${component} → v${target} on a new branch, then opens a PR.`
              : `No rebased ${component} target from Step 0 — nothing to sync yet.`}
          </p>
        </div>
        <div className="flex items-center gap-2">
          <button
            className={safeMode ? btnGhost : btnWarn}
            disabled={busy || stage.status === "running" || !target}
            title={
              !target
                ? "Run Step 0's rebase PR for this component first"
                : safeMode
                  ? "Safe mode is on — runs with --dry-run, nothing pushed"
                  : "Edits go.mod/go.sum/vendor on a new branch and opens a PR"
            }
            onClick={run}
          >
            {stage.status === "running" ? "Syncing…" : "Sync deps"}
          </button>
          <button className={btnGhost} onClick={() => setOpen((o) => !o)}>
            {open ? "Hide" : "Details"}
          </button>
        </div>
      </div>
      {err && <div className="text-xs text-terminal-red">{err}</div>}
      {open && (
        <>
          <SyncDepsResult artifacts={artifacts} />
          <LogView text={logText} />
        </>
      )}
    </div>
  );
}

/**
 * Step 0 — Rebase, driven by `rebase_automation.sh` (cert-manager-operator
 * PR #445). Inputs are the NEW_ and OLD_ version env vars; the OLD_ ones may
 * be left blank and the script auto-detects them from the Makefile.
 */
export default function VersionBumpPanel({
  run,
  stages,
  liveLogs,
  safeMode,
  onChanged,
}: {
  run: ZStreamRun;
  stages: ZStreamStage[];
  liveLogs: Record<string, string[]>;
  safeMode: boolean;
  onChanged: () => void;
}) {
  const dry = stages.find((s) => s.sub_key === "dry_run");
  const apply = stages.find((s) => s.sub_key === "apply");
  const pr = stages.find((s) => s.sub_key === "pr");
  const syncCertManager = stages.find((s) => s.sub_key === "sync_deps_cert-manager");
  const syncIstioCsr = stages.find((s) => s.sub_key === "sync_deps_istio-csr");

  const [form, setForm] = useState({
    upstream_version: run.upstream_version || "",
    istio_csr_version: run.istio_csr_version || "",
    previous_version: run.previous_version || "",
    previous_upstream_version: run.previous_upstream_version || "",
    previous_istio_csr_version: run.previous_istio_csr_version || "",
  });
  const [step, setStep] = useState("");
  // Versions come from the release tracker; overriding is the exception.
  const [override, setOverride] = useState(false);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const [tab, setTab] = useState<"dry_run" | "apply" | "pr">("dry_run");
  const [logs, setLogs] = useState<Record<string, string>>({});

  useEffect(() => {
    setForm({
      upstream_version: run.upstream_version || "",
      istio_csr_version: run.istio_csr_version || "",
      previous_version: run.previous_version || "",
      previous_upstream_version: run.previous_upstream_version || "",
      previous_istio_csr_version: run.previous_istio_csr_version || "",
    });
  }, [run.version]);

  // Pull persisted logs whenever either sub-stage settles.
  useEffect(() => {
    for (const s of stages) {
      api
        .getZStreamStageLog(run.version, s.stage_key, s.sub_key)
        .then((r) => setLogs((p) => ({ ...p, [s.sub_key]: r.log || "" })))
        .catch(() => {});
    }
  }, [run.version, dry?.status, apply?.status, pr?.status]);

  if (!dry || !apply || !pr) return null;

  const set = (k: keyof typeof form) => (e: React.ChangeEvent<HTMLInputElement>) =>
    setForm((f) => ({ ...f, [k]: e.target.value }));

  const bare = (v: string) => v.trim().replace(/^v/, "");
  // The script requires at least one NEW_* and validates strict X.Y.Z.
  const newVersions = [bare(run.version), bare(form.upstream_version), bare(form.istio_csr_version)];
  const badSemver = [
    ["Operator/bundle", bare(run.version)],
    ["cert-manager", bare(form.upstream_version)],
    ["istio-csr", bare(form.istio_csr_version)],
    ["Previous bundle", bare(form.previous_version)],
    ["Previous cert-manager", bare(form.previous_upstream_version)],
    ["Previous istio-csr", bare(form.previous_istio_csr_version)],
  ].filter(([, v]) => v && !SEMVER.test(v as string));
  const hasNew = newVersions.some(Boolean);
  const canRun = hasNew && badSemver.length === 0;

  const save = async () => {
    setBusy(true);
    setErr(null);
    try {
      await api.saveRebaseInputs(run.version, form);
      onChanged();
    } catch (e: any) {
      setErr(e.message || "Failed to save inputs");
    } finally {
      setBusy(false);
    }
  };

  const runStage = async (stage: ZStreamStage) => {
    setBusy(true);
    setErr(null);
    try {
      await api.saveRebaseInputs(run.version, form);
      // --step is a rebase_automation.sh flag; bump-operator-version.sh
      // rejects unknown arguments, so never send it to the PR step.
      const extra = step && stage.sub_key !== "pr" ? ["--step", step] : [];
      await api.runZStreamStage(run.version, stage.stage_key, {
        subKey: stage.sub_key,
        force: true,
        extraArgs: extra,
      });
      setTab(stage.sub_key as "dry_run" | "apply" | "pr");
      onChanged();
    } catch (e: any) {
      setErr(e.message || "Failed to start");
    } finally {
      setBusy(false);
    }
  };

  const byKey = { dry_run: dry, apply, pr };
  const active = byKey[tab];
  const live = liveLogs[`version_bump:${active.sub_key}`] || [];
  const logText = live.length > 0 ? live.join("\n") : logs[active.sub_key] || "";
  const artifacts = (active.artifacts || {}) as RebaseArtifacts;
  const dryOk = dry.status === "completed";
  // rebase_automation.sh ships in the operator repo (PR #445). Until it is
  // merged and the checkout is configured, the bump edits can't run.
  const automationMissing = !dry.script_available;
  // bump-operator-version.sh starts from origin/<operator_branch> on its own
  // branch and makes the operator-version edits itself, so it does NOT depend
  // on dry-run/apply. Those (#445) are only needed when an operand version
  // (cert-manager / istio-csr) actually changes.
  // Same "changed on the same X.Y line" test the backend's rebase_target()
  // uses — only then does sync-operand-deps.sh get a --to target.
  const sameLine = (a: string, b: string) =>
    a.split(".").slice(0, 2).join(".") === b.split(".").slice(0, 2).join(".");
  const certManagerTarget =
    bare(form.upstream_version) &&
    bare(form.upstream_version) !== bare(form.previous_upstream_version) &&
    sameLine(bare(form.upstream_version), bare(form.previous_upstream_version || bare(form.upstream_version)))
      ? bare(form.upstream_version)
      : "";
  const istioCsrTarget =
    bare(form.istio_csr_version) &&
    bare(form.istio_csr_version) !== bare(form.previous_istio_csr_version) &&
    sameLine(bare(form.istio_csr_version), bare(form.previous_istio_csr_version || bare(form.istio_csr_version)))
      ? bare(form.istio_csr_version)
      : "";
  const operandChange = !!certManagerTarget || !!istioCsrTarget;
  // apply leaves edits/commits on the checked-out branch, which the PR
  // script refuses (dirty tree) or ignores (starts from origin). Warn.
  const applyRan = apply.status === "completed" && !safeMode;

  return (
    <div className="space-y-4">
      <div>
        <div className="flex items-center gap-2 flex-wrap">
          <h2 className="text-base font-bold text-terminal-text">Version Bump</h2>
          {statusBadge(pr.status !== "not_started" ? pr.status : dry.status)}
        </div>
        <p className="text-xs text-terminal-muted mt-1">
          <span className="font-mono">bump-operator-version.sh</span> creates{" "}
          <span className="font-mono">zstream/cm-{bare(run.version)}-operator-version</span>{" "}
          from the release branch, bumps the operator version (Makefile, manager,
          CSVs incl. replaces/skipRange, package), runs the tag collision check and
          opens the version PR. It does not need the dry-run/apply steps.{" "}
          <span className="font-mono">rebase_automation.sh</span> (PR #445) is only
          for an operand rebase (cert-manager / istio-csr version change) and is
          reviewed as its own PR.
        </p>
      </div>

      {!operandChange && (
        <div className="px-3 py-2 rounded border border-terminal-border text-terminal-muted text-xs">
          No operand version change for this z-stream — skip dry-run/apply and use{" "}
          <strong>Open version PR</strong> directly.
        </div>
      )}

      {applyRan && (
        <div className="px-3 py-2 rounded border border-terminal-yellow/50 bg-terminal-yellow/10 text-terminal-yellow text-xs">
          Apply left changes on the operator checkout. Commit them as their own PR
          (or <span className="font-mono">git stash</span>) before opening the version
          PR — the PR script refuses a dirty checkout.
        </div>
      )}

      {/* ── Sync operand deps (sync-operand-deps.sh) ──────── */}
      {(syncCertManager || syncIstioCsr) && (
        <div className="space-y-2">
          <h3 className="text-xs font-bold text-terminal-muted uppercase tracking-wider">
            Sync dependencies <span className="normal-case font-normal">(optional)</span>
          </h3>
          <p className="text-[10px] text-terminal-muted">
            Bridges Step 0's operand rebase PR and the version bump: refreshes
            go.mod/go.sum/vendor for the component Step 0 rebased, on its own
            branch and PR.{" "}
            <span className="font-mono">bump-operator-version.sh</span> only
            edits version strings — it assumes vendoring is already correct.
          </p>
          {syncCertManager && (
            <SyncDepsRow
              stage={syncCertManager}
              component="cert-manager"
              target={certManagerTarget}
              safeMode={safeMode}
              liveLogs={liveLogs}
              version={run.version}
              onChanged={onChanged}
            />
          )}
          {syncIstioCsr && (
            <SyncDepsRow
              stage={syncIstioCsr}
              component="istio-csr"
              target={istioCsrTarget}
              safeMode={safeMode}
              liveLogs={liveLogs}
              version={run.version}
              onChanged={onChanged}
            />
          )}
        </div>
      )}

      {automationMissing && operandChange && (
        <div className="px-3 py-2 rounded border border-terminal-orange/50 bg-terminal-orange/10 text-terminal-orange text-xs space-y-1">
          <div>
            <strong>rebase_automation.sh not found</strong> — “Check rebase”
            still works, but dry-run and apply are disabled.
          </div>
          <div className="text-terminal-muted">
            It ships in{" "}
            <a
              href="https://github.com/openshift/cert-manager-operator/pull/445"
              target="_blank"
              rel="noopener noreferrer"
              className="underline hover:no-underline"
            >
              cert-manager-operator PR #445
            </a>
            , which is not merged yet. Point{" "}
            <span className="font-mono">zstream.repo_dirs.cert-manager-operator</span>{" "}
            at a checkout of that branch, or set an absolute path in{" "}
            <span className="font-mono">zstream.scripts.rebase_automation</span>.
          </div>
        </div>
      )}



      {/* ── Inputs ─────────────────────────────────────── */}
      <div className="border border-terminal-border rounded-lg p-4 space-y-3">
        <div className="flex items-start justify-between gap-3 flex-wrap">
          <div>
            <h3 className="text-xs font-bold text-terminal-muted uppercase tracking-wider">
              Versions
            </h3>
            <p className="text-[10px] text-terminal-muted mt-1">
              Inherited from the release tracker. Blank “previous” values are
              auto-detected from the Makefile by the script.
            </p>
          </div>
          <label className="flex items-center gap-2 text-[11px] text-terminal-muted cursor-pointer">
            <input
              type="checkbox"
              checked={override}
              onChange={(e) => setOverride(e.target.checked)}
            />
            Override for this run
          </label>
        </div>

        {/* Read-only summary of the inherited values */}
        {!override && (
          <div className="grid grid-cols-2 md:grid-cols-3 gap-2">
            {[
              ["Bundle", `${form.previous_version || "auto"} → ${bare(run.version)}`],
              [
                "cert-manager",
                form.upstream_version
                  ? `${form.previous_upstream_version || "auto"} → ${bare(form.upstream_version)}`
                  : "— not set —",
              ],
              [
                "istio-csr",
                form.istio_csr_version
                  ? `${form.previous_istio_csr_version || "auto"} → ${bare(form.istio_csr_version)}`
                  : "— not set —",
              ],
            ].map(([label, value]) => (
              <div key={label} className="bg-terminal-bg/50 rounded px-2 py-1.5">
                <div className="text-terminal-muted text-[10px] uppercase">{label}</div>
                <div className="text-xs font-mono text-terminal-text truncate">
                  {value}
                </div>
              </div>
            ))}
          </div>
        )}

        <div
          className={`grid grid-cols-1 sm:grid-cols-2 gap-3 ${override ? "" : "hidden"}`}
        >
          <div>
            <label className={labelCls}>
              NEW_BUNDLE_VERSION <span className="text-terminal-muted">(from run)</span>
            </label>
            <input className={`${inputCls} opacity-60`} value={bare(run.version)} readOnly />
          </div>
          <div>
            <label className={labelCls}>OLD_BUNDLE_VERSION</label>
            <input
              className={inputCls}
              placeholder="auto-detect"
              value={form.previous_version}
              onChange={set("previous_version")}
            />
          </div>
          <div>
            <label className={labelCls}>NEW_CERT_MANAGER_VERSION</label>
            <input
              className={inputCls}
              placeholder="1.19.6"
              value={form.upstream_version}
              onChange={set("upstream_version")}
            />
          </div>
          <div>
            <label className={labelCls}>OLD_CERT_MANAGER_VERSION</label>
            <input
              className={inputCls}
              placeholder="auto-detect"
              value={form.previous_upstream_version}
              onChange={set("previous_upstream_version")}
            />
          </div>
          <div>
            <label className={labelCls}>NEW_ISTIO_CSR_VERSION</label>
            <input
              className={inputCls}
              placeholder="0.16.0"
              value={form.istio_csr_version}
              onChange={set("istio_csr_version")}
            />
          </div>
          <div>
            <label className={labelCls}>OLD_ISTIO_CSR_VERSION</label>
            <input
              className={inputCls}
              placeholder="auto-detect"
              value={form.previous_istio_csr_version}
              onChange={set("previous_istio_csr_version")}
            />
          </div>
        </div>

        <div className="max-w-xs">
          <label className={labelCls}>Run only step (optional)</label>
          <select
            className={inputCls}
            value={step}
            onChange={(e) => setStep(e.target.value)}
          >
            <option value="">All steps (1–4)</option>
            <option value="1">1 · Bump deps</option>
            <option value="2">2 · Update Makefile</option>
            <option value="3">3 · Update CSV</option>
            <option value="4">4 · Manual replacements</option>
          </select>
        </div>

        {!hasNew && (
          <div className="text-xs text-terminal-yellow">
            At least one new version must be set (bundle, cert-manager or istio-csr).
          </div>
        )}
        {badSemver.length > 0 && (
          <div className="text-xs text-terminal-red">
            Must be plain semver X.Y.Z:{" "}
            {badSemver.map(([label, v]) => `${label} ("${v}")`).join(", ")}
          </div>
        )}
        {err && (
          <div className="bg-red-900/30 border border-terminal-red text-terminal-red px-2 py-1 rounded text-[11px]">
            {err}
          </div>
        )}

        <div className="flex gap-2 flex-wrap items-center">
          {override && (
            <button className={btnGhost} disabled={busy} onClick={save}>
              Save to tracker
            </button>
          )}
          <button
            className={btnPrimary}
            disabled={busy || dry.status === "running" || !canRun || automationMissing}
            title={
              automationMissing
                ? "rebase_automation.sh not found — see the notice above"
                : "Preview the rebase edits without writing anything"
            }
            onClick={() => runStage(dry)}
          >
            {dry.status === "running"
              ? "Running…"
              : dryOk
                ? "Re-run dry run"
                : "Dry run"}
          </button>
          <button
            className={safeMode ? btnGhost : btnWarn}
            disabled={
              busy ||
              apply.status === "running" ||
              !canRun ||
              !dryOk ||
              automationMissing
            }
            title={
              automationMissing
                ? "rebase_automation.sh not found — see the notice above"
                : !dryOk
                  ? "Run the dry run first"
                  : safeMode
                    ? "Safe mode is on — this still runs as a dry run"
                    : "Applies the version edits in the local checkout"
            }
            onClick={() => runStage(apply)}
          >
            {apply.status === "running" ? "Applying…" : "Apply bump"}
          </button>
          <button
            className={safeMode ? btnGhost : btnWarn}
            disabled={busy || pr.status === "running" || !bare(run.version)}
            title={
              safeMode
                ? "Safe mode is on — runs with --dry-run --skip-tag-check, no PR is opened"
                : "Runs the tag collision check and opens the version PR"
            }
            onClick={() => runStage(pr)}
          >
            {pr.status === "running" ? "Opening…" : "Open version PR"}
          </button>
          {safeMode && (
            <span className="text-[10px] text-terminal-green">
              safe mode: rebase --dry-run --skip-commit · PR --dry-run --skip-tag-check
            </span>
          )}
        </div>
      </div>

      {/* ── Output ─────────────────────────────────────── */}
      <div className="flex gap-1 items-center flex-wrap">
        {([
          ["dry_run", "Dry run"],
          ["apply", "Apply"],
          ["pr", "Version PR"],
        ] as const).map(([key, label]) => (
          <button
            key={key}
            onClick={() => setTab(key)}
            className={`flex items-center gap-1.5 px-3 py-1.5 text-xs rounded border transition ${
              tab === key
                ? "bg-terminal-accent/20 border-terminal-accent text-terminal-accent"
                : "bg-terminal-surface border-terminal-border text-terminal-muted hover:text-terminal-text"
            }`}
          >
            {label}
            {byKey[key].status !== "not_started" && statusBadge(byKey[key].status)}
          </button>
        ))}
        {active.completed_at && (
          <span className="ml-auto text-[10px] text-terminal-muted">
            {fmtTime(active.completed_at)}
            {active.exit_code !== null && ` · exit ${active.exit_code}`}
          </span>
        )}
      </div>

      {tab !== "pr" && <RebaseResult artifacts={artifacts} />}
      <LogView text={logText} />
    </div>
  );
}

