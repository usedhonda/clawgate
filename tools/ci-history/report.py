"""CI waiting, running and failure totals, and what each saving would have been.

    python3 tools/ci-history/report.py --repo OWNER/NAME --since 2026-09-26

Read-only calls through the gh command. Nothing is rerun. A rerun lists the
jobs it did not repeat with their old times, so those are counted once.
"""
import argparse
import collections
import concurrent.futures
import datetime
import json
import math
import statistics
import subprocess

MAC = "swift-test"


def api(path, *more):
    return subprocess.run(["gh", "api", path, *more], check=True, capture_output=True, text=True).stdout


def seconds(start, end):
    read = datetime.datetime.fromisoformat
    return (read(end.replace("Z", "+00:00")) - read(start.replace("Z", "+00:00"))).total_seconds()


def load(repo, workflow, since, until):
    found = api(f"repos/{repo}/actions/workflows/{workflow}/runs?created={since}..{until}&per_page=100",
                "--paginate", "-q", ".workflow_runs[] | {id, event, head_sha, head_branch, conclusion, created_at, run_attempt}")
    runs = [json.loads(line) for line in found.splitlines()]

    def jobs(item):
        run, attempt = item
        rows = json.loads(api(f"repos/{repo}/actions/runs/{run['id']}/attempts/{attempt}/jobs?per_page=100"))["jobs"]
        return run, rows
    tries = [(run, n) for run in runs for n in range(1, run["run_attempt"] + 1)]
    with concurrent.futures.ThreadPoolExecutor(6) as pool:
        return runs, list(pool.map(jobs, tries))


def summarize(runs, tries):
    seen, rows = set(), []
    for run, jobs in tries:
        for job in jobs:
            if not job["started_at"] or not job["completed_at"] or not job["steps"]:
                continue
            key = (run["id"], job["name"], job["started_at"], job["completed_at"])
            if key in seen:
                continue
            seen.add(key)
            failed = [s["name"] for s in job["steps"] if s["conclusion"] == "failure"]
            rows.append({"run": run["id"], "month": run["created_at"][:7], "name": job["name"], "failed": failed,
                         "conclusion": job["conclusion"], "start": job["started_at"], "created": job["created_at"],
                         "took": max(0, seconds(job["started_at"], job["completed_at"])),
                         "steps": {s["name"]: seconds(s["started_at"], s["completed_at"]) for s in job["steps"]
                                   if s["started_at"] and s["completed_at"]}})
    return rows


def changed_files(runs):
    """Files each run was about, from local history: {run: names or None}."""
    def git(*command):
        done = subprocess.run(["git", *command], capture_output=True, text=True)
        return done.stdout.splitlines() if done.returncode == 0 else None
    pushed, out = {}, {}
    for run in sorted(runs, key=lambda r: r["created_at"]):
        if run["event"] == "push":
            base = pushed.get(run["head_branch"])
            pushed[run["head_branch"]] = run["head_sha"]
        else:
            base = (git("merge-base", "origin/main", run["head_sha"]) or [None])[0]
        out[run["id"]] = git("diff", "--name-only", base, run["head_sha"]) if base else None
    return out


def savings(rows, files):
    """macOS seconds each change would have saved, replayed over the real runs."""
    out = collections.defaultdict(collections.Counter)
    by_run = collections.defaultdict(list)
    for row in rows:
        by_run[row["run"]].append(row)
    for run, jobs in by_run.items():
        names = files.get(run)
        # Unknown or empty (a branch since merged) counts as a Swift change.
        swift = not names or any(
            n.endswith(".swift") or n.startswith(("ClawGate/", "Tests/", "Package.", ".github/")) for n in names)
        lint_failed = any(j["name"] == "lint" and j["conclusion"] == "failure" for j in jobs)
        for job in jobs:
            if job["name"] == MAC:
                out["swift-test only after lint passes"][job["month"]] += job["took"] if lint_failed else 0
                out["no swift-test without Swift changes"][job["month"]] += 0 if swift else job["took"]
                out["both"][job["month"]] += job["took"] if lint_failed or not swift else 0
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--workflow", default="ci.yml")
    parser.add_argument("--since", required=True)
    parser.add_argument("--until", default=datetime.date.today().isoformat())
    args = parser.parse_args()
    runs, tries = load(args.repo, args.workflow, args.since, args.until)
    rows = summarize(runs, tries)
    months = sorted({r["month"] for r in rows})
    print(f"{len(runs)} runs, {len(rows)} jobs, {args.since} to {args.until}")
    print("conclusions", dict(collections.Counter(r["conclusion"] for r in runs)))

    waits = sorted(max(0, seconds(r["created"], r["start"])) for r in rows)
    print(f"job wait for a runner: median {statistics.median(waits):.0f} s, "
          f"p95 {waits[math.ceil(len(waits) * .95) - 1]:.0f} s, max {waits[-1]:.0f} s")

    print("\nminutes on runners " + "".join(f"{m:>10}" for m in months))
    for name in sorted({r["name"] for r in rows}):
        print(f"{name:19}" + "".join(
            f"{sum(r['took'] for r in rows if r['name'] == name and r['month'] == m) / 60:10.1f}" for m in months))
    print(f"{'runs':19}" + "".join(f"{len({r['run'] for r in rows if r['month'] == m}):10}" for m in months))

    print("\nfailed steps")
    failed = collections.Counter((r["month"], r["name"], step) for r in rows for step in r["failed"])
    for (month, name, step), count in sorted(failed.items()):
        print(f"  {month}  {name} / {step}: {count}")

    print("\nmacOS minutes saved if in force           " + "".join(f"{m:>10}" for m in months))
    for change, saved in savings(rows, changed_files(runs)).items():
        print(f"{change:42}" + "".join(f"{saved[m] / 60:10.1f}" for m in months))


if __name__ == "__main__":
    main()
