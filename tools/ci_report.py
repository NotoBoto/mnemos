"""How the CI of this repository was spent: runs per commit, durations, failures.

  python tools/ci_report.py [--limit 300] [--jobs 8] [--since 2026-12-20T12]

Asks GitHub through the gh CLI (the repository of the current folder), reads
only run and job metadata. Prints:
  - runs of the "CI" workflow by event and result, with median and total minutes;
  - commits checked twice (by push and by pull_request) and documents-only runs
    (the build jobs were skipped);
  - with --jobs N: average minutes of every job and of the Dart job's steps over
    the last N successful full runs, and the failed step of every failed
    pull-request run.
Standard library only.
"""

import argparse
import collections
import datetime
import json
import statistics
import subprocess
import sys

WORKFLOW = "CI"
DART_JOB = "Format, analyze, test (Dart)"


def gh(*args):
    r = subprocess.run(["gh", *args], capture_output=True, text=True, encoding="utf-8")
    if r.returncode != 0:
        sys.exit("ci_report: gh %s failed: %s" % (" ".join(args[:2]), r.stderr.strip()))
    return json.loads(r.stdout)


def when(s):
    return datetime.datetime.fromisoformat(s.replace("Z", "+00:00"))


def minutes(start, end):
    return (when(end) - when(start)).total_seconds() / 60


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--limit", type=int, default=300, help="how many of the latest workflow runs to read")
    p.add_argument("--since", default="", help="only runs created at or after this UTC time")
    p.add_argument("--jobs", type=int, default=0, help="read the jobs of this many successful full runs (one gh call each)")
    a = p.parse_args()

    fields = "databaseId,workflowName,event,conclusion,status,headSha,headBranch,createdAt,startedAt,updatedAt"
    runs = [
        r for r in gh("run", "list", "--limit", str(a.limit), "--json", fields)
        if r["workflowName"] == WORKFLOW and r["status"] == "completed" and r["createdAt"] >= a.since
    ]
    if not runs:
        sys.exit("ci_report: no completed %s runs in the window" % WORKFLOW)
    print("%s runs: %d, from %s to %s (UTC)" % (WORKFLOW, len(runs), runs[-1]["createdAt"][:16], runs[0]["createdAt"][:16]))

    groups = collections.defaultdict(list)
    for r in runs:
        groups[(r["event"], r["conclusion"])].append(minutes(r["startedAt"], r["updatedAt"]))
    for (event, conclusion), v in sorted(groups.items()):
        print("  %-13s %-10s %3d runs, median %4.1f min, total %5.0f min" % (event, conclusion, len(v), statistics.median(v), sum(v)))

    events = collections.defaultdict(set)
    for r in runs:
        if r["conclusion"] != "cancelled":
            events[r["headSha"]].add(r["event"])
    twice = sum(1 for e in events.values() if {"push", "pull_request"} <= e)
    print("Commits checked: %d; by both push and pull_request: %d" % (len(events), twice))

    if not a.jobs:
        return
    job_minutes = collections.defaultdict(list)
    step_minutes = collections.defaultdict(list)
    full = docs_only = 0
    for r in runs:
        if r["conclusion"] != "success" or full >= a.jobs:
            continue
        jobs = gh("run", "view", str(r["databaseId"]), "--json", "jobs")["jobs"]
        if any(j["name"] == DART_JOB and j["conclusion"] == "skipped" for j in jobs):
            docs_only += 1
            job_minutes["(documents-only run, whole)"].append(minutes(r["startedAt"], r["updatedAt"]))
            continue
        full += 1
        for j in jobs:
            if j.get("startedAt") and j.get("completedAt") and j["conclusion"] == "success":
                job_minutes[j["name"]].append(minutes(j["startedAt"], j["completedAt"]))
            if j["name"] == DART_JOB:
                for s in j["steps"]:
                    if s.get("startedAt") and s.get("completedAt"):
                        step_minutes[s["name"]].append(minutes(s["startedAt"], s["completedAt"]))
    print("\nAverage minutes per job (%d full runs; %d documents-only runs seen):" % (full, docs_only))
    for name, v in sorted(job_minutes.items(), key=lambda kv: -statistics.mean(kv[1])):
        print("  %5.1f  %s" % (statistics.mean(v), name))
    print("Steps of the Dart job, 0.2 min and longer:")
    for name, v in sorted(step_minutes.items(), key=lambda kv: -statistics.mean(kv[1])):
        if statistics.mean(v) >= 0.2:
            print("  %5.1f  %s" % (statistics.mean(v), name[:80]))

    print("Failed pull-request runs:")
    for r in runs:
        if r["conclusion"] == "failure" and r["event"] == "pull_request":
            bad = [
                "%s: %s" % (j["name"], "; ".join(s["name"] for s in j["steps"] if s["conclusion"] == "failure"))
                for j in gh("run", "view", str(r["databaseId"]), "--json", "jobs")["jobs"]
                if j["conclusion"] == "failure"
            ]
            print("  %s  %s  %s" % (r["createdAt"][:16], r["headBranch"], " | ".join(bad)))


if __name__ == "__main__":
    main()
