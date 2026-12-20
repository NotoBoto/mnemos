"""Token usage of the development sessions of this repository (plan/README.md,
section 9): where the tokens went, by day, context size, role and model.

  python tools/usage_report.py [--since 2026-12-18] [--top 15] [--titles]

Reads only the usage counters, timestamps and message kinds of the session
transcripts the coding assistant keeps on this machine
(~/.claude/projects/<project>*/*.jsonl and the subagent transcripts next to
them); the text of the conversations is not read or printed. The project is
found from the path of this repository's main folder; --root and --project
override that. Session titles are printed only with --titles: the report is
often pasted into a pull request of a public repository.

Unit: "weighted tokens" = input + 0.1 x cache read + 2 x cache write
+ 5 x output. An approximation of relative price, not a bill.
Roles are guessed from session titles (ROLES below). Standard library only.
"""

import argparse
import collections
import glob
import json
import os
import re
import statistics
import subprocess
import sys
from pathlib import Path

# Role -> words looked for in the lower-cased session title; the first match wins.
ROLES = [
    ("dispatcher", ["диспетчер", "dispatcher"]),
    ("review", ["ревью", "review", "противник", "adversar", "сверка"]),
    ("design", ["дизайн", "макет", "design", "логотип"]),
    ("user checks", ["проверки пользователя", "ручн"]),
]
# Titles with these words are work on review findings, not a review.
NOT_REVIEW = ["исправлен", "правки", "fix"]
# Context sizes (tokens of one call) the cost is split by; 250k is the context threshold
# of plan/README.md, section 9 (62.5 % of a 400k window; the ceiling is 300k).
BANDS = [(100_000, "under 100k"), (250_000, "100k-250k"), (float("inf"), "over 250k")]
# What started the turn a call belongs to.
TRIGGERS = [
    ("<cross-session-message", "session message"),
    ("<side-sessions-event", "side session event"),
    ("<task-notification", "task notification"),
    ("<ci-monitor-event", "CI event"),
]


def weighted(u):
    return (
        (u.get("input_tokens") or 0)
        + 0.1 * (u.get("cache_read_input_tokens") or 0)
        + 2 * (u.get("cache_creation_input_tokens") or 0)
        + 5 * (u.get("output_tokens") or 0)
    )


def context(u):
    return (
        (u.get("input_tokens") or 0)
        + (u.get("cache_read_input_tokens") or 0)
        + (u.get("cache_creation_input_tokens") or 0)
    )


def role_of(title):
    t = (title or "").lower()
    for role, words in ROLES:
        if any(w in t for w in words):
            if role == "review" and any(w in t for w in NOT_REVIEW):
                continue
            return role
    return "work"


def scan(path):
    """One transcript -> (title, calls, compactions).

    A call is (usage, trigger, model, timestamp); a streamed message is written
    several times under one id, the last copy has the final counters.
    """
    title = None
    calls = {}
    trigger = "start"
    compactions = 0
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            try:
                o = json.loads(line)
            except ValueError:
                continue
            kind = o.get("type")
            if kind == "custom-title":
                title = o.get("customTitle")
            elif kind == "system" and "compact" in str(o.get("subtype", "")):
                compactions += 1
            elif kind == "user":
                if o.get("isCompactSummary"):
                    compactions += 1
                content = (o.get("message") or {}).get("content")
                if isinstance(content, list):
                    if any(isinstance(x, dict) and x.get("type") == "tool_result" for x in content):
                        continue
                    content = " ".join(
                        x.get("text", "") for x in content if isinstance(x, dict) and x.get("type") == "text"
                    )
                if isinstance(content, str) and content.strip():
                    trigger = next((name for mark, name in TRIGGERS if mark in content), "user")
            elif kind == "assistant":
                m = o.get("message") or {}
                calls[m.get("id")] = (m.get("usage") or {}, trigger, m.get("model"), o.get("timestamp") or "")
    return title, list(calls.values()), compactions


def default_project():
    """The transcript folder prefix of this repository: its main folder's path
    with everything but letters and digits replaced by "-" (worktrees share it)."""
    try:
        common = subprocess.run(
            ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
            capture_output=True, text=True, check=True, cwd=Path(__file__).resolve().parent,
        ).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return None
    return re.sub(r"[^A-Za-z0-9]", "-", str(Path(common).parent))


def millions(x):
    return "%.1fM" % (x / 1e6)


def share(x, total):
    return "%.0f%%" % (100 * x / total) if total else "-"


def short(model):
    """Model id without the vendor prefix: the report goes into pull requests,
    whose text must not name the assistant (tools/pr_rules.sh)."""
    return model.split("-", 1)[1] if model.count("-") >= 2 else model


def table(counter, total):
    return ", ".join("%s %s (%s)" % (k, millions(v), share(v, total)) for k, v in counter.most_common())


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--root", default=str(Path.home() / ".claude" / "projects"), help="folder with the transcripts")
    p.add_argument("--project", help="transcript folder name prefix (default: from this repository's path)")
    p.add_argument("--since", default="", help="only sessions started at or after this UTC time, e.g. 2026-12-18 or 2026-12-18T15")
    p.add_argument("--top", type=int, default=15, help="how many of the most expensive sessions to list")
    p.add_argument("--titles", action="store_true", help="print session titles (they may hold private text)")
    a = p.parse_args()

    project = a.project or default_project()
    if not project:
        sys.exit("usage_report: cannot find the repository; pass --project")
    files = glob.glob(os.path.join(glob.escape(a.root), glob.escape(project) + "*", "*.jsonl"))
    if not files:
        sys.exit("usage_report: no transcripts for this project under --root; pass --root or --project")

    sessions = []
    by_model_sub = collections.Counter()
    count_model_sub = collections.Counter()
    for path in files:
        title, calls, compactions = scan(path)
        if not calls or min(c[3] for c in calls) < a.since:
            continue
        sub_cost = 0.0
        subs = glob.glob(os.path.join(glob.escape(path[: -len(".jsonl")]), "**", "*.jsonl"), recursive=True)
        by_day = collections.Counter()
        for sub in subs:
            _, sub_calls, _ = scan(sub)
            cost = sum(weighted(c[0]) for c in sub_calls)
            sub_cost += cost
            models = {c[2] for c in sub_calls if c[2] and "synthetic" not in c[2]}
            for m in models:
                by_model_sub[short(m)] += cost / len(models)
                count_model_sub[short(m)] += 1
            for c in sub_calls:
                by_day[c[3][:10]] += weighted(c[0])
        for c in calls:
            by_day[c[3][:10]] += weighted(c[0])
        sessions.append(
            dict(
                title=title, calls=calls, compactions=compactions, sub_cost=sub_cost, subs=len(subs), by_day=by_day,
                own=sum(weighted(c[0]) for c in calls), start=min(c[3] for c in calls), role=role_of(title),
                peak=max(context(c[0]) for c in calls),
            )
        )
    if not sessions:
        sys.exit("usage_report: no sessions started at or after " + a.since)

    total = sum(s["own"] + s["sub_cost"] for s in sessions)
    n_calls = sum(len(s["calls"]) for s in sessions)
    print("Sessions: %d, model calls: %d, weighted tokens: %s" % (len(sessions), n_calls, millions(total)))

    days = collections.Counter()
    for s in sessions:
        days.update(s["by_day"])
    print("By day (UTC): " + ", ".join("%s %s" % (d, millions(v)) for d, v in sorted(days.items())))

    parts = collections.Counter()
    bands = collections.Counter()
    triggers = collections.Counter()
    for s in sessions:
        parts["subagents"] += s["sub_cost"]
        for u, trigger, _, _ in s["calls"]:
            parts["cache read"] += 0.1 * (u.get("cache_read_input_tokens") or 0)
            parts["cache write"] += 2 * (u.get("cache_creation_input_tokens") or 0)
            parts["output"] += 5 * (u.get("output_tokens") or 0)
            parts["input"] += u.get("input_tokens") or 0
            bands[next(name for limit, name in BANDS if context(u) < limit)] += weighted(u)
            triggers[trigger] += weighted(u)
    print("What the cost is made of: " + table(parts, total))
    print("Main-session cost by context size of the call: " + table(bands, total))
    print("Main-session cost by what started the turn: " + table(triggers, total))
    print(
        "Peak context: %d of %d sessions went over 250k, %d over 350k; compactions: %d in %d sessions"
        % (
            sum(s["peak"] > 250_000 for s in sessions), len(sessions), sum(s["peak"] > 350_000 for s in sessions),
            sum(s["compactions"] for s in sessions), sum(s["compactions"] > 0 for s in sessions),
        )
    )
    firsts = [context(s["calls"][0][0]) for s in sessions]
    later = [context(s["calls"][min(25, len(s["calls"]) - 1)][0]) for s in sessions]
    print("Context at the first call: median %dk; at call 25: median %dk" % (statistics.median(firsts) / 1000, statistics.median(later) / 1000))

    roles = collections.Counter()
    role_n = collections.Counter()
    for s in sessions:
        roles[s["role"]] += s["own"] + s["sub_cost"]
        role_n[s["role"]] += 1
    print("By role: " + ", ".join("%s %s (%s, %d sessions)" % (k, millions(v), share(v, total), role_n[k]) for k, v in roles.most_common()))

    models = collections.Counter()
    for s in sessions:
        for u, _, model, _ in s["calls"]:
            if model and "synthetic" not in model:
                models[short(model)] += weighted(u)
    print("Main sessions by model: " + table(models, total))
    print("Subagents by model: " + ", ".join("%s %s (%d agents)" % (k, millions(v), count_model_sub[k]) for k, v in by_model_sub.most_common()))

    print("\nMost expensive sessions:")
    print("  total  share  subagents  calls  peak ctx  started (UTC)  role" + ("  title" if a.titles else ""))
    for s in sorted(sessions, key=lambda s: -(s["own"] + s["sub_cost"]))[: a.top]:
        row = "  %6s  %4s  %6s n%-3d  %5d  %6dk   %s  %s" % (
            millions(s["own"] + s["sub_cost"]), share(s["own"] + s["sub_cost"], total), millions(s["sub_cost"]),
            s["subs"], len(s["calls"]), s["peak"] / 1000, s["start"][:16], s["role"],
        )
        print(row + ("  " + (s["title"] or "(untitled)") if a.titles else ""))


if __name__ == "__main__":
    main()
