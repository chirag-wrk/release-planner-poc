#!/usr/bin/env python3
"""Check whether a z-stream rebase is available for each cert-manager component.

Read-only discovery. For every configured component it reads the version
pinned downstream (Makefile on the release branch) and compares it with the
newest upstream release tag ON THE SAME X.Y LINE.

A z-stream never changes a component's minor version, so only patch releases
of the pinned line count as a rebase target. For cert-manager v1.18.6 only
v1.18.* tags are candidates; for istio-csr v0.14.2 only v0.14.*. A newer
minor (e.g. v1.21.3) is reported as information (`latest_any`) but never
sets `rebase_available` and is never written to the release tracker.

The line is, in order of precedence:
  1. --minor X.Y (with --component; applies to every checked component otherwise)
  2. zstream.rebase_repos.<name>.minor in config.json
  3. the X.Y of the version currently pinned downstream (default)

If the downstream version cannot be read and no line is configured, the
component is reported as "unknown" and no target version is suggested.

Usage:
  check_rebase.py --config config.json [--branch cert-manager-1.19]
                  [--component cert-manager] [--minor 1.19]

Emits:
  ::artifact:: {"components": [...], "rebase_available": true, ...}
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.request

GITHUB_API = "https://api.github.com"
SEMVER_TAG = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)$")


def log(msg: str) -> None:
    print(msg, flush=True)


def artifact(**kwargs) -> None:
    print(f"::artifact:: {json.dumps(kwargs)}", flush=True)


def _get(url: str, token: str) -> object | None:
    req = urllib.request.Request(url, headers={"Accept": "application/vnd.github+json"})
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.load(resp)
    except urllib.error.HTTPError as exc:
        log(f"[ERROR] GitHub {exc.code} for {url}")
    except Exception as exc:  # noqa: BLE001
        log(f"[ERROR] {type(exc).__name__}: {exc}")
    return None


def parse_semver(tag: str) -> tuple[int, int, int] | None:
    m = SEMVER_TAG.match(tag.strip())
    return (int(m.group(1)), int(m.group(2)), int(m.group(3))) if m else None


def line_of(version: str) -> str:
    """'v1.18.6' -> '1.18'; '' for anything that is not X.Y.Z."""
    parsed = parse_semver(version)
    return f"{parsed[0]}.{parsed[1]}" if parsed else ""


def normalize_line(minor: str) -> str:
    """Accept '1.18', 'v1.18' or '1.18.x' and return '1.18' ('' if invalid)."""
    m = re.match(r"^v?(\d+)\.(\d+)(?:\.x)?$", (minor or "").strip())
    return f"{m.group(1)}.{m.group(2)}" if m else ""


def fetch_tags(repo: str, token: str) -> list[str] | None:
    """Tag names for `repo` (first 100, newest first), or None on API error."""
    tags = _get(f"{GITHUB_API}/repos/{repo}/tags?per_page=100", token)
    if not isinstance(tags, list):
        return None
    return [t.get("name", "") for t in tags if isinstance(t, dict)]


def newest(tags: list[str], line: str = "") -> str:
    """Highest plain vX.Y.Z tag, optionally constrained to an X.Y line."""
    best: tuple[int, int, int] | None = None
    best_tag = ""
    for name in tags:
        parsed = parse_semver(name)
        if not parsed:
            continue
        if line and f"{parsed[0]}.{parsed[1]}" != line:
            continue
        if best is None or parsed > best:
            best, best_tag = parsed, name
    return best_tag


def latest_upstream(repo: str, token: str, minor: str = "") -> str:
    """Newest semver tag in `repo`, optionally constrained to a X.Y line."""
    tags = fetch_tags(repo, token)
    return newest(tags, normalize_line(minor)) if tags else ""


def evaluate(current: str, tags: list[str] | None, line_override: str = "") -> dict:
    """Decide the z-stream rebase result for one component.

    Pure function (no I/O) so it can be unit tested.
    """
    line = normalize_line(line_override) or line_of(current)
    latest_any = newest(tags) if tags else ""
    latest = newest(tags, line) if (tags and line) else ""

    cur_p, lat_p = parse_semver(current), parse_semver(latest)
    if not tags:
        state, available = "unknown", False
        reason = "upstream tags could not be read"
    elif not line:
        state, available = "unknown", False
        reason = "downstream version could not be read and no minor line is configured"
        latest = ""
    elif not cur_p:
        # Line is configured but the pinned version is unreadable: report the
        # candidate for information, but never claim a rebase is available.
        state, available = "unknown", False
        reason = "downstream version could not be read"
    elif not lat_p:
        state, available = "unknown", False
        reason = f"no upstream v{line}.* release found"
    elif lat_p > cur_p:
        state, available = "rebase available", True
        reason = ""
    else:
        state, available = "up to date", False
        reason = ""

    newer_minor = ""
    any_p = parse_semver(latest_any)
    if line and any_p and f"{any_p[0]}.{any_p[1]}" != line and (
        not lat_p or any_p > lat_p
    ):
        newer_minor = latest_any

    return {
        "line": line,
        "latest": latest,
        "latest_any": latest_any,
        "newer_minor": newer_minor,
        "state": state,
        "rebase_available": available,
        "reason": reason,
    }


def current_downstream(repo: str, branch: str, var: str, token: str) -> str:
    """Read a version variable out of the downstream Makefile."""
    url = f"{GITHUB_API}/repos/{repo}/contents/Makefile?ref={branch}"
    data = _get(url, token)
    if not isinstance(data, dict):
        return ""
    import base64

    try:
        text = base64.b64decode(data.get("content", "")).decode(errors="replace")
    except Exception:  # noqa: BLE001
        return ""
    m = re.search(rf"^{re.escape(var)}\s*[?:]?=\s*(\S+)", text, re.MULTILINE)
    return m.group(1).strip().strip('"') if m else ""


def main() -> int:
    ap = argparse.ArgumentParser(description="Check rebase availability")
    ap.add_argument("--config", default="", help="Path to config.json")
    ap.add_argument("--branch", default="", help="Downstream release branch")
    ap.add_argument("--minor", default="", help="Constrain upstream to X.Y line")
    ap.add_argument("--component", default="", help="Only check this component")
    args = ap.parse_args()

    if not args.config or not os.path.exists(args.config):
        log("[ERROR] --config path to config.json is required")
        return 2

    with open(args.config) as f:
        cfg = json.load(f)
    components = (cfg.get("zstream", {}).get("rebase_repos") or {})
    token = os.environ.get("GITHUB_TOKEN", "")

    if not components:
        log("[ERROR] No zstream.rebase_repos configured in config.json")
        return 2
    if not token:
        log("[WARNING] GITHUB_TOKEN not set — API rate limits are low")

    log(f"[INFO] Checking rebase availability (branch={args.branch or '-'})")
    results = []
    any_available = False

    for name, spec in components.items():
        if args.component and args.component != name:
            continue
        upstream = spec.get("upstream", "")
        downstream = spec.get("downstream", "")
        var = spec.get("makefile_var", "")
        branch = args.branch or spec.get("branch", "")
        minor = args.minor or spec.get("minor", "")

        if not upstream:
            log(f"[WARNING] {name}: no upstream repo configured, skipped")
            continue
        if minor and not normalize_line(minor):
            log(f"[ERROR] {name}: invalid minor line '{minor}' (want X.Y)")
            return 2

        current = (
            current_downstream(downstream, branch, var, token)
            if downstream and var and branch
            else ""
        )
        res = evaluate(current, fetch_tags(upstream, token), minor)
        any_available = any_available or res["rebase_available"]

        line_label = f"{res['line']}.x" if res["line"] else "?"
        log(
            f"[INFO]   {name:16} line={line_label:8} current={current or '?':12} "
            f"latest={res['latest'] or '?':12} "
            f"{res['state'].upper() if res['rebase_available'] else res['state']}"
        )
        if res["reason"]:
            log(f"[WARNING]   {name}: {res['reason']}")
        if res["newer_minor"]:
            log(
                f"[INFO]     {name}: newer minor {res['newer_minor']} exists "
                "(y-stream — not a z-stream rebase target, ignored)"
            )
        results.append({
            "name": name,
            "upstream_repo": upstream,
            "downstream_repo": downstream,
            "line": res["line"],
            "current": current.lstrip("v"),
            "latest": res["latest"].lstrip("v"),
            "latest_any": res["latest_any"].lstrip("v"),
            "newer_minor": res["newer_minor"].lstrip("v"),
            "state": res["state"],
            "rebase_available": res["rebase_available"],
        })

    if not results:
        log("[ERROR] No components checked")
        return 1

    unknown = [r["name"] for r in results if r["state"] == "unknown"]
    if any_available:
        summary = "z-stream rebase available"
    elif unknown:
        summary = f"no rebase found, but could not check: {', '.join(unknown)}"
    else:
        summary = "all up to date on their z-stream line"
    log(f"[SUCCESS] Checked {len(results)} component(s) — {summary}")
    artifact(components=results, rebase_available=any_available)
    return 0


if __name__ == "__main__":
    sys.exit(main())
