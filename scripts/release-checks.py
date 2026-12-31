#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: 2026 ugfugl.io

"""Require successful upstream verification for a reviewed commit."""

import argparse
from contextlib import contextmanager
from contextvars import ContextVar
from datetime import datetime
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from urllib.parse import quote

from release_progress import progress

REPO = "Se7enbrc/glimmer"
READ_DEADLINE = ContextVar("release_read_deadline", default=float("inf"))
REQUIRED = {
    ".github/workflows/verify.yml": {"macOS"},
}


class ChecksPending(ValueError):
    """Incomplete verification evidence may be retried within the caller deadline."""


@contextmanager
def read_budget(deadline):
    token = READ_DEADLINE.set(min(deadline, READ_DEADLINE.get()))
    try:
        yield
    finally:
        READ_DEADLINE.reset(token)


def api(path):
    deadline = min(time.monotonic() + 60, READ_DEADLINE.get())
    for attempt in range(3):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ValueError("GitHub check lookup failed (deadline); nothing authorized")
        try:
            result = subprocess.run(["gh", "api", "--paginate", "--slurp", f"repos/{REPO}/{path}"],
                                    capture_output=True, text=True, timeout=min(20, remaining))
        except subprocess.TimeoutExpired:
            transient, detail = True, "timeout"
        else:
            if not result.returncode:
                break
            status = re.search(r"\bHTTP ([1-5][0-9]{2})\b", result.stderr)
            if status:
                transient = 500 <= int(status[1]) <= 599
                detail = f"HTTP {status[1]}"
            else:
                transient = result.returncode == 1 and re.search(
                    r"timeout|timed out|connection|error connecting|network|no such host|temporary failure|\bEOF\b|TLS handshake",
                    result.stderr, re.I) is not None
                detail = "network failure" if transient else "command failure"
        delay = 0.25 * (2 ** attempt)
        if not transient or attempt == 2 or time.monotonic() + delay >= deadline:
            raise ValueError(f"GitHub check lookup failed ({detail}); nothing authorized")
        time.sleep(delay)
    try:
        pages = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise ValueError("GitHub check lookup returned invalid data") from error
    if not isinstance(pages, list) or not pages:
        raise ValueError("GitHub check lookup returned no data")
    return pages


def object_api(path):
    pages = api(path)
    if len(pages) != 1 or not isinstance(pages[0], dict):
        raise ValueError("unexpected GitHub object response")
    return pages[0]


def parse_timestamp(value):
    if not isinstance(value, str) or not re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", value):
        raise ValueError("workflow run has an invalid timestamp")
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")


def latest_run(runs, workflow, sha, workflow_id):
    eligible = [run for run in runs if run.get("head_sha") == sha
                and run.get("workflow_id") == workflow_id and run.get("path") == workflow
                and run.get("head_repository", {}).get("full_name") == REPO
                and run.get("event") in {"push", "pull_request", "workflow_dispatch"}]
    if not eligible:
        raise ValueError(f"missing checks: {workflow}")
    if any(item.get("status") != "completed" for item in eligible):
        raise ChecksPending(f"checks are pending: {workflow}")
    def execution(item):
        return max(parse_timestamp(item.get("run_started_at")),
                   parse_timestamp(item.get("updated_at")))
    newest = max(map(execution, eligible))
    latest = [item for item in eligible if execution(item) == newest]
    if any(item.get("conclusion") != "success" for item in latest):
        raise ValueError(f"checks are not green: {workflow}")
    run = max(latest, key=lambda item: (item.get("run_number", 0), item.get("run_attempt", 0)))
    if not all(type(run.get(key)) is int and run[key] > 0 for key in ("id", "run_attempt")):
        raise ValueError("check run has no execution identity")
    return run


def validate_jobs(jobs, required, sha, run):
    validated = {}
    for name in required:
        matches = [job for job in jobs if job.get("name") == name]
        if len(matches) != 1 or matches[0].get("head_sha") != sha:
            raise ValueError(f"missing exact-commit job: {name}")
        job = matches[0]
        if job.get("status") != "completed" or job.get("conclusion") != "success":
            raise ValueError(f"job is not green: {name}")
        if (job.get("run_id") != run["id"] or type(job.get("run_attempt")) is not int
                or not 1 <= job["run_attempt"] <= run["run_attempt"]):
            raise ValueError("job does not belong to the selected run and attempt")
        validated[name] = job
    return validated


def collect(sha):
    prerequisite_runs = []
    for workflow, required in REQUIRED.items():
        metadata = object_api(f"actions/workflows/{quote(workflow, safe='')}")
        if metadata.get("path") != workflow or metadata.get("state") != "active":
            raise ValueError("required workflow is not active")
        pages = api(f"actions/workflows/{metadata['id']}/runs?head_sha={sha}&per_page=100")
        if any(page.get("total_count", 0) >= 1000 for page in pages):
            raise ValueError("workflow run search may be truncated; nothing authorized")
        runs = [run for page in pages for run in page.get("workflow_runs", [])]
        run = latest_run(runs, workflow, sha, metadata["id"])
        prerequisite_runs.append({"workflow": workflow, "id": run["id"],
                                  "attempt": run["run_attempt"], "sha": sha})
        pages = api(f"actions/runs/{run['id']}/jobs?filter=latest&per_page=100")
        all_jobs = [job for page in pages for job in page.get("jobs", [])]
        validate_jobs(all_jobs, required, sha, run)
    return {"sha": sha, "runs": prerequisite_runs}


def require_candidate_ref(sha):
    ref = object_api("git/ref/heads/release-candidate")
    if ref.get("object", {}).get("sha") != sha or ref.get("object", {}).get("type") != "commit":
        raise ValueError("release-candidate moved or is missing; nothing authorized")


def check(sha, candidate=False, delivery=False):
    del delivery  # Retained for caller compatibility; workflow concurrency serializes delivery.
    if candidate:
        require_candidate_ref(sha)
    evidence = collect(sha)
    # Fail closed if main has unresolved CodeQL alerts.
    pages = api(f"code-scanning/alerts?tool_name=CodeQL&state=open&ref={quote('refs/heads/main', safe='')}&per_page=100")
    if any(page for page in pages):
        raise ValueError("open CodeQL alerts on main must be resolved before release")
    return evidence


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sha")
    parser.add_argument("--candidate", action="store_true", help="require release-candidate ref to match sha")
    parser.add_argument("--delivery", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    try:
        if not re.fullmatch(r"[0-9a-f]{40}", args.sha):
            raise ValueError("reviewed SHA must be a full lowercase commit SHA")
        timeout = 5 * 60
        label = f'required checks for {args.sha}: https://github.com/{REPO}/commit/{args.sha}/checks'
        with progress(label, timeout), read_budget(time.monotonic() + timeout):
            evidence = check(args.sha, candidate=args.candidate, delivery=args.delivery)
        if os.environ.get("RELEASE_CHECKS_FILE"):
            Path(os.environ["RELEASE_CHECKS_FILE"]).write_text(json.dumps(evidence) + "\n")
        if os.environ.get("GITHUB_STEP_SUMMARY"):
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
                summary.write(f"Prerequisites passed for `{args.sha}`:\n\n")
                for run in evidence["runs"]:
                    summary.write(f'- [{run["workflow"]}, attempt {run["attempt"]}]'
                                  f'(https://github.com/{REPO}/actions/runs/{run["id"]})\n')
    except ChecksPending as error:
        parser.exit(2, f"ERR: {error}\n")
    except (ValueError, KeyError, TypeError, subprocess.TimeoutExpired, OSError) as error:
        parser.exit(1, f"ERR: {error}\n")
    print("Reviewed commit passed Verify and code-scanning alert checks.", flush=True)


if __name__ == "__main__":
    main()
