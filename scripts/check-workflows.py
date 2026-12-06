#!/usr/bin/env python3
"""Sanity-check workflow files before pushing.

GitHub reports an invalid workflow as a run with **zero jobs and no log**, which
is slow to diagnose through the API, so catch the usual mistakes locally:

* the file must declare `name`, `on` and `jobs`
* no `secrets.*` inside a job-level `if` (GitHub rejects it at validation time)
* every job must have `runs-on`
* tabs are illegal in YAML indentation

Uses PyYAML when importable for a real parse, and falls back to structural
checks otherwise (so it works on a bare Python install).
"""
from __future__ import annotations

import pathlib
import re
import sys

WF_DIR = pathlib.Path(__file__).resolve().parent.parent / ".github" / "workflows"

try:  # optional
    import yaml  # type: ignore
except ModuleNotFoundError:  # pragma: no cover
    yaml = None


def structural_checks(text: str) -> list[str]:
    problems: list[str] = []
    if "\t" in text:
        problems.append("tab characters present")
    for key in ("name:", "on:", "jobs:"):
        if not re.search(rf"(?m)^{re.escape(key)}", text):
            problems.append(f"missing top-level {key}")
    for match in re.finditer(r"(?m)^\s*if:\s*(.+)$", text):
        if "secrets." in match.group(1):
            problems.append("secrets referenced in an if expression")
    runs_on = len(re.findall(r"(?m)^\s*runs-on:", text))
    if runs_on == 0:
        problems.append("no runs-on found")
    return problems


def parse_checks(text: str) -> list[str]:
    doc = yaml.safe_load(text)
    problems: list[str] = []
    jobs = doc.get("jobs") or {}
    if not jobs:
        problems.append("no jobs")
    for name, job in jobs.items():
        if not isinstance(job, dict):
            problems.append(f"{name}: job is not a mapping")
            continue
        if "runs-on" not in job:
            problems.append(f"{name}: missing runs-on")
        if "secrets." in str(job.get("if", "")):
            problems.append(f"{name}: secrets in job-level if")
        for step in job.get("steps") or []:
            if not isinstance(step, dict) or ("run" not in step and "uses" not in step):
                problems.append(f"{name}: step without run/uses")
    return problems


def main() -> int:
    files = sorted(WF_DIR.glob("*.y*ml"))
    if not files:
        print(f"no workflow files under {WF_DIR}")
        return 1

    ok = True
    for path in files:
        text = path.read_text(encoding="utf-8")
        problems = structural_checks(text)
        if yaml is not None:
            try:
                problems += parse_checks(text)
            except Exception as exc:               # noqa: BLE001
                problems.append(f"yaml parse error: {exc}")
        if problems:
            ok = False
            print(f"FAIL {path.name}: " + "; ".join(sorted(set(problems))))
        else:
            mode = "parsed" if yaml is not None else "structural"
            print(f"OK   {path.name} ({mode})")

    if yaml is None:
        print("note: PyYAML not installed, ran structural checks only")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
