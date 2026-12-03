#!/usr/bin/env python3
"""Analyze chai-bot CVE comments and emit the triage output (Step 2).

Reads the CVEs selected in the dashboard (--cve-ids), pulls each tracker's
chai-bot analysis from Jira, then follows the `zstream-cve-triage` skill to:

  * categorize EVERY selected CVE into exactly one fix bucket, and
  * produce the prompt another agent runs to raise the PR(s) to `main`.

The LLM is driven by a dedicated system prompt + the skill (config `llm.*`,
see src/core/config.py). The API key is left empty in config.json.template; fill
`llm.api_key` in config.json (or set LLM_API_KEY) and `llm.enabled: true`. When
the LLM is not configured, this script falls back to deterministic local
bucketing so the pipeline still completes.

The dashboard consumes the final artifact line:

    ::artifact:: {"chaibot_prompt": "...", "buckets": {...}, "pr_prompts": [...]}
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

# Scripts run with cwd=scripts/; add the project root so `import src...` works.
_PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(_PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(_PROJECT_ROOT))

from _common import artifact, base_parser, log

BUCKET_KEYS = [
    "version-bump",
    "trivial-backport",
    "non-trivial-backport",
    "needs-review",
    "not-affected",
]


def _empty_buckets() -> dict[str, list[str]]:
    return {k: [] for k in BUCKET_KEYS}

def _gather_chaibot_context(cve_ids: list[str], branch: str) -> dict[str, dict]:
    """Best-effort: pull Jira Vulnerability data + chai-bot comments per CVE.

    Returns {cve_id: {jira_key, severity, cvss_score, status, affected_image,
    upstream_component, comments}}. Network/credential failures degrade to an
    empty context so the script still runs offline.
    """
    context: dict[str, dict] = {c: {} for c in cve_ids}
    try:
        import asyncio

        from src.services.jira_discovery import (
            _VULN_FIELDS,
            _get_jira_credentials,
            _query_jira_rest,
            parse_vulnerability_ticket,
        )
    except Exception as exc:  # noqa: BLE001 - offline / import issues are non-fatal
        log(f"[cve-analysis] Jira context unavailable ({exc}); using CVE IDs only")
        return context

    jira_url, api_token, email = _get_jira_credentials()
    if not (jira_url and api_token and email):
        log("[cve-analysis] Jira credentials not set; using CVE IDs only")
        return context

    # Request the comment field too so we can read the chai-bot analysis.
    fields = list(_VULN_FIELDS) + ["comment"]
    quoted = ", ".join(f'"{c}"' for c in cve_ids)
    jql = f"issuetype = Vulnerability AND summary ~ ({quoted})"
    if branch:
        jql += f' AND summary ~ "{branch}"'

    async def _run() -> list:
        return await _query_jira_rest(
            jql, jira_url, api_token, email, max_results=200, fields=fields,
        )

    try:
        issues = asyncio.run(_run())
    except Exception as exc:  # noqa: BLE001 - surface but keep going with no context
        log(f"[cve-analysis] Jira query failed ({exc}); using CVE IDs only")
        return context

    for issue in issues:
        ticket = parse_vulnerability_ticket(issue)
        if ticket is None or ticket.cve_id not in context:
            continue
        comments = _extract_comments(issue)
        context[ticket.cve_id] = {
            "jira_key": ticket.jira_key,
            "severity": ticket.severity,
            "cvss_score": ticket.cvss_score,
            "status": ticket.status,
            "affected_image": ticket.affected_image,
            "upstream_component": ticket.upstream_component,
            "comments": comments,
        }
    return context


def _extract_comments(issue: dict) -> str:
    """Flatten Jira ADF comment bodies to plain text (chai-bot analysis)."""
    fields = issue.get("fields", {}) if isinstance(issue, dict) else {}
    comment_field = fields.get("comment") or {}
    comments = comment_field.get("comments", []) if isinstance(comment_field, dict) else []
    texts: list[str] = []
    for c in comments:
        body = c.get("body") if isinstance(c, dict) else None
        texts.append(_adf_to_text(body))
    return "\n".join(t for t in texts if t).strip()


def _adf_to_text(node) -> str:
    """Recursively extract text from an Atlassian Document Format node."""
    if node is None:
        return ""
    if isinstance(node, str):
        return node
    if isinstance(node, list):
        return "".join(_adf_to_text(n) for n in node)
    if isinstance(node, dict):
        if node.get("type") == "text":
            return str(node.get("text", ""))
        return _adf_to_text(node.get("content"))
    return ""


def _build_user_message(args, cve_ids: list[str], context: dict[str, dict]) -> str:
    """Assemble the user turn: release metadata + per-CVE chai-bot analysis."""
    lines = [
        "Triage the following CVEs for a cert-manager-operator z-stream release.",
        f"Operator version: {args.version or '<unknown>'}",
        f"Release branch:   {args.branch or '<unknown>'}",
        f"OLM channel:      {args.channel or '<unknown>'}",
        f"Release tracker:  {args.jira_key or '<unknown>'}",
        "",
        f"Selected CVEs ({len(cve_ids)}):",
    ]
    for cve in cve_ids:
        ctx = context.get(cve, {})
        header = f"- {cve}"
        if ctx.get("jira_key"):
            header += f" ({ctx['jira_key']})"
        if ctx.get("severity"):
            header += f" severity={ctx['severity']}"
        if ctx.get("cvss_score") is not None:
            header += f" cvss={ctx['cvss_score']}"
        if ctx.get("upstream_component"):
            header += f" component={ctx['upstream_component']}"
        lines.append(header)
        comments = ctx.get("comments")
        if comments:
            lines.append("  chai-bot analysis:")
            for cl in comments.splitlines():
                lines.append(f"    {cl}")
        else:
            lines.append("  chai-bot analysis: (none available)")
    return "\n".join(lines)


def _parse_llm_artifact(text: str) -> dict | None:
    """Pull the `::artifact:: {...}` JSON the LLM emitted, if present."""
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("::artifact::"):
            payload = line[len("::artifact::"):].strip()
            try:
                parsed = json.loads(payload)
                if isinstance(parsed, dict):
                    return parsed
            except json.JSONDecodeError:
                return None
    return None


def _normalize_buckets(raw: dict, cve_ids: list[str]) -> dict[str, list[str]]:
    """Force the LLM buckets onto all 5 keys with 100% coverage, no duplicates."""
    buckets = _empty_buckets()
    seen: set[str] = set()
    for key in BUCKET_KEYS:
        for cve in raw.get(key, []) or []:
            if cve in cve_ids and cve not in seen:
                buckets[key].append(cve)
                seen.add(cve)
    # Any CVE the model forgot lands in needs-review so nothing is dropped.
    for cve in cve_ids:
        if cve not in seen:
            buckets["needs-review"].append(cve)
    return buckets



def _run_with_llm(args, cve_ids: list[str], context: dict[str, dict]) -> dict | None:
    """Call the triage LLM via the dedicated system prompt + skill."""
    try:
        from src.services import llm_client
    except Exception as exc:  # noqa: BLE001
        log(f"[cve-analysis] LLM client import failed ({exc}); using fallback")
        return None

    if not llm_client.is_configured():
        log("[cve-analysis] LLM not configured (set llm.enabled + llm.api_key + "
            "llm.model); using deterministic fallback")
        return None

    log("[cve-analysis] calling triage LLM with the zstream-cve-triage skill")
    system_message = llm_client.build_system_message()
    user_message = _build_user_message(args, cve_ids, context)
    try:
        reply = llm_client.complete(system_message, user_message)
    except Exception as exc:  # noqa: BLE001 - never fail the stage on LLM errors
        log(f"[cve-analysis] LLM call failed ({exc}); using deterministic fallback")
        return None

    parsed = _parse_llm_artifact(reply)
    if not parsed:
        log("[cve-analysis] LLM reply had no valid ::artifact:: line; using fallback")
        return None

    buckets = _normalize_buckets(parsed.get("buckets", {}), cve_ids)
    prompt = parsed.get("chaibot_prompt") or reply.strip()
    pr_prompts = parsed.get("pr_prompts", []) or []
    log("[cve-analysis] triage LLM returned buckets + PR prompts")
    return {"chaibot_prompt": prompt, "buckets": buckets, "pr_prompts": pr_prompts}


def _fallback(args, cve_ids: list[str], context: dict[str, dict]) -> dict:
    """Deterministic bucketing when no LLM is configured.

    Without the model we cannot read the chai-bot verdict reliably, so every CVE
    goes to `needs-review` (the safe, human-decision bucket) with a clear note.
    Coverage stays 100%.
    """
    log("[cve-analysis] building deterministic fallback triage (no LLM)")
    buckets = _empty_buckets()
    buckets["needs-review"] = list(cve_ids)

    bucket_lines = "\n".join(
        f"- {name}: {', '.join(ids) if ids else '(none)'}"
        for name, ids in buckets.items()
    )
    prompt = (
        f"[FALLBACK — LLM not configured. Set llm.enabled, llm.api_key and "
        f"llm.model in config.json for full skill-driven triage.]\n\n"
        f"cert-manager-operator {args.version or '<version>'} "
        f"(branch {args.branch or '<branch>'}, channel {args.channel or '<channel>'}, "
        f"tracker {args.jira_key or '<jira-key>'}).\n\n"
        f"Selected CVEs bucketed (needs manual review):\n{bucket_lines}\n\n"
        f"Next: configure the triage LLM, then re-run Analyze to categorize these "
        f"CVEs per the zstream-cve-triage skill and generate the PR-to-main prompt."
    )
    return {"chaibot_prompt": prompt, "buckets": buckets, "pr_prompts": []}


def main() -> int:
    args = base_parser("Analyze CVE comments and build the chai-bot prompt").parse_args()
    cve_ids = [c.strip() for c in args.cve_ids.split(",") if c.strip()]

    log(f"[cve-analysis] version={args.version or '-'} branch={args.branch or '-'}")
    if not cve_ids:
        log("[cve-analysis] ERROR: no CVEs selected. Pick CVEs first, then run.")
        return 2

    log(f"[cve-analysis] analyzing {len(cve_ids)} selected CVE(s)")
    context = _gather_chaibot_context(cve_ids, args.branch)
    for i, cve in enumerate(cve_ids, 1):
        has = "comments" in context.get(cve, {}) and bool(context[cve].get("comments"))
        log(f"[cve-analysis] ({i}/{len(cve_ids)}) {cve} "
            f"chai-bot analysis {'found' if has else 'not found'}")

    result = _run_with_llm(args, cve_ids, context) or _fallback(args, cve_ids, context)

    covered = sum(len(v) for v in result["buckets"].values())
    log(f"[cve-analysis] bucketed {covered}/{len(cve_ids)} CVEs into "
        f"{len([k for k, v in result['buckets'].items() if v])} active bucket(s)")

    artifact(
        chaibot_prompt=result["chaibot_prompt"],
        buckets=result["buckets"],
        pr_prompts=result["pr_prompts"],
        cve_count=len(cve_ids),
    )
    log("[cve-analysis] done")
    return 0




if __name__ == "__main__":
    sys.exit(main())
