"""Read-only view of the AI tool history kept on this machine for one project.

coverage  which months of sessions still have a transcript, and which are gone
search    find a word in Claude Code, Codex and T3 Code conversations
waits     where the time in those sessions went

Nothing is copied, sent or changed. Output holds counts, times and shortened
session ids. Conversation text appears only with `search --show`: do not paste
that into this repository, which is public.
"""
import argparse
import collections
import datetime
import json
import re
import sqlite3
import statistics
import sys
import time
from pathlib import Path

# First match wins, so a build that also greps its log counts as a build.
KINDS = [
    ("test", r"\bswift test\b|\bnode\b[^|;&]*--test\b|\bunittest\b|\bpytest\b|\bxcodebuild\b[^|;&]*\btest\b|Tests/ShellTests/"),
    ("build", r"\bswift build\b|\bswiftc\b|\bxcodebuild\b"),
    ("deploy", r"post-task-restart|restart-local-clawgate|restart-macmini|release-usual|release\.sh|codesign|notarytool"),
    ("remote", r"\bssh\b|\brsync\b|\bscp\b|\bcurl\b|\bgh (?:run|pr|api|release|issue)\b|\bgit (?:push|fetch|pull)\b"),
    ("wait", r"^\s*sleep\b|\buntil\b.*\bsleep\b|\bwhile\b.*\bsleep\b"),
    ("search", r"\brg\b|\bgrep\b|\bfind\b|\bgit (?:log|grep|blame)\b|\bmdfind\b|\blog show\b"),
    ("read", r"\bcat\b|\bsed -n\b|\bhead\b|\btail\b|\bls\b|\bgit (?:show|diff|status)\b|\bwc\b|\bjq\b"),
]
READ_TOOLS = {"Read": "read", "Grep": "search", "Glob": "search"}
ASK_TOOLS = {"AskUserQuestion", "ExitPlanMode", "request_user_input"}
MUTATES = re.compile(
    r"(?<![0-9&])>(?!\s*/dev/null|&)|\btee\b|\bsed -i|\brm\b|\bmv\b|\bcp\b|\bmkdir\b"
    r"|\bgit (?:add|commit|checkout|reset|restore|switch|merge|rebase|stash|worktree)\b|\bkill\b|\bpython3?\b|\bnode\b")


def epoch(text):
    return datetime.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


def classify(tool, command):
    if tool in ASK_TOOLS:
        return "question"
    if tool in READ_TOOLS:
        return READ_TOOLS[tool]
    if tool in ("sleep", "wait"):
        return "wait"
    if tool in ("Bash", "exec"):
        for kind, pattern in KINDS:
            if re.search(pattern, command):
                return kind
        return "other shell"
    return "other tool"


def claude_rows(path):
    """Yield (time, event, id, tool, command, batch) in file order."""
    with open(path, encoding="utf-8", errors="replace") as lines:
        for line in lines:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            message, stamp = row.get("message"), row.get("timestamp")
            if row.get("isSidechain") or not stamp or not isinstance(message, dict):
                continue
            content = message.get("content")
            at = epoch(stamp)
            if isinstance(content, str):
                if row.get("type") == "user" and not row.get("isMeta"):
                    yield at, "prompt", None, "", "", None
                continue
            for block in content or []:
                kind = block.get("type")
                if kind == "tool_use":
                    data = block.get("input") or {}
                    yield (at, "call", block["id"], block["name"], str(data.get("command", "")),
                           (message.get("id"), bool(data.get("run_in_background"))))
                elif kind == "tool_result":
                    yield at, "result", block["tool_use_id"], "", "", None
                elif kind == "text" and row.get("type") == "assistant":
                    yield at, "text", None, "", "", None
                elif kind == "text" and not row.get("isMeta"):
                    yield at, "prompt", None, "", "", None


def codex_rows(path):
    with open(path, encoding="utf-8", errors="replace") as lines:
        for line in lines:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            item, stamp = row.get("payload"), row.get("timestamp")
            if not stamp or not isinstance(item, dict):
                continue
            kind, at = item.get("type"), epoch(stamp)
            if kind in ("custom_tool_call", "function_call"):
                text = str(item.get("input") or item.get("arguments") or "")
                yield at, "call", item["call_id"], item.get("name", ""), text, (item["call_id"], False)
            elif kind in ("custom_tool_call_output", "function_call_output"):
                yield at, "result", item["call_id"], "", "", None
            elif kind == "task_started":
                yield at, "prompt", None, "", "", None
            elif kind == "task_complete":
                yield at, "text", None, "", "", None


def codex_files(root, project):
    # Codex moves threads it has archived out of sessions/.
    for path in sorted(p for name in ("sessions", "archived_sessions") for p in (root / name).rglob("*.jsonl")):
        with open(path, encoding="utf-8", errors="replace") as lines:
            try:
                cwd = json.loads(lines.readline())["payload"].get("cwd") or ""
            except (ValueError, KeyError, AttributeError):
                continue
        if project in cwd:
            yield path


def claude_files(root, project):
    for folder in sorted(root.iterdir()):
        if project in folder.name:
            yield from sorted(folder.rglob("*.jsonl"))


def measure(rows, idle):
    """Split one session's clock into tool, model, question and idle time.

    Overlapping calls count once in the clock. Per-kind seconds are per call.
    """
    calls, open_calls, done = {}, set(), []
    clock = collections.Counter()
    turns = []            # one entry per batch of calls the model sent together
    last = None
    waiting_for_user = False
    for at, event, key, tool, command, batch in rows:
        if last is not None and at > last:
            gap = at - last
            if open_calls:
                asked = any(calls[k][1] == "question" for k in open_calls)
                clock["question" if asked else "tool"] += gap
            elif waiting_for_user and event == "prompt":
                clock["between turns"] += gap
            elif gap > idle:
                clock["idle"] += gap
            else:
                clock["model"] += gap
        last = at if last is None else max(last, at)
        waiting_for_user = event == "text" or (waiting_for_user and event != "call")
        if event == "call":
            kind = classify(tool, command)
            calls[key] = (at, kind, command)
            open_calls.add(key)
            pure = kind in ("search", "read") and not MUTATES.search(command)
            if turns and turns[-1]["batch"] == batch[0]:
                turns[-1]["calls"] += 1
                turns[-1]["pure"] &= pure
            else:
                turns.append({"batch": batch[0], "calls": 1, "pure": pure, "at": at, "end": at})
            if batch[1]:
                calls[key] = (at, "background", command)
        elif event == "result" and key in calls:
            start, kind, _ = calls[key]
            open_calls.discard(key)
            done.append((kind, at - start))
            if turns:
                turns[-1]["end"] = max(turns[-1]["end"], at)
        elif event == "prompt" and turns:
            turns.append({"batch": None, "calls": 0, "pure": False, "at": at, "end": at})
    return clock, done, len(open_calls), turns


def serial_reads(turns, idle):
    """Read-only turns that directly follow another one, and the model time between.

    This is a ceiling for batching, since some of them needed the earlier answer.
    """
    count, seconds = 0, 0.0
    for before, after in zip(turns, turns[1:]):
        gap = after["at"] - before["end"]
        if before["pure"] and after["pure"] and 0 <= gap <= idle:
            count += 1
            seconds += gap
    return count, seconds


def quantile(values, q):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, max(0, -(-len(ordered) * q // 100) - 1))]


def show_waits(args):
    sources = [("Claude Code", claude_rows, claude_files(args.claude / "projects", args.project)),
               ("Codex", codex_rows, codex_files(args.codex, args.project))]
    for name, reader, files in sources:
        clock, by_kind = collections.Counter(), collections.defaultdict(list)
        sessions = unresolved = serial = batches = multi = 0
        saved = 0.0
        for path in files:
            c, done, pending, turns = measure(reader(path), args.idle)
            if not done:
                continue
            sessions += 1
            clock.update(c)
            unresolved += pending
            for kind, seconds in done:
                by_kind[kind].append(seconds)
            n, s = serial_reads(turns, args.idle)
            serial, saved = serial + n, saved + s
            batches += sum(t["calls"] > 0 for t in turns)
            multi += sum(t["calls"] > 1 for t in turns)
        print(f"\n{name}: {sessions} sessions, {unresolved} calls without a result")
        for kind, seconds in clock.most_common():
            print(f"  clock  {kind:14} {seconds / 3600:8.2f} h")
        print(f"  {'kind':14} {'calls':>6} {'hours':>7} {'median s':>9} {'p95 s':>8} {'max s':>8}")
        for kind, values in sorted(by_kind.items(), key=lambda kv: -sum(kv[1])):
            print(f"  {kind:14} {len(values):6} {sum(values) / 3600:7.2f} {statistics.median(values):9.2f} "
                  f"{quantile(values, 95):8.1f} {max(values):8.0f}")
        print(f"  batches with two or more calls: {multi} of {batches}")
        print(f"  read-only batch straight after another: {serial}, model time between them {saved / 3600:.2f} h (ceiling)")


def show_coverage(args):
    on_disk = {p.stem for p in (args.claude / "projects").glob("*/*.jsonl")}
    months = collections.defaultdict(set)
    with open(args.claude / "history.jsonl", encoding="utf-8", errors="replace") as lines:
        for line in lines:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if args.project in str(row.get("project")) and row.get("sessionId"):
                month = datetime.datetime.fromtimestamp(row["timestamp"] / 1000).strftime("%Y-%m")
                months[month].add(row["sessionId"])
    print("Claude Code sessions named in the prompt history, by month")
    print("month    sessions  transcript kept")
    for month in sorted(months):
        print(f"{month}  {len(months[month]):8}  {len(months[month] & on_disk):15}")
    everything = set().union(*months.values()) if months else set()
    print(f"total    {len(everything):8}  {len(everything & on_disk):15}")

    def span(name, files, reader):
        first = [next(iter(reader(p)), None) for p in files]
        times = [f[0] for f in first if f]
        oldest = datetime.date.fromtimestamp(min(times)) if times else "none"
        print(f"{name}: {len(times)} transcripts, oldest entry {oldest}")
    span("Claude Code", claude_files(args.claude / "projects", args.project), claude_rows)
    span("Codex", codex_files(args.codex, args.project), codex_rows)
    with t3(args) as db:
        row = db.execute("""SELECT count(DISTINCT t.thread_id), min(m.created_at) FROM
            orchestration_v2_projection_messages m JOIN orchestration_v2_projection_threads t USING(thread_id)
            JOIN projection_projects p ON p.project_id = t.project_id
            WHERE instr(p.workspace_root, ?)""", (args.project,)).fetchone()
    print(f"T3 Code: {row[0]} threads, oldest message {(row[1] or 'none')[:10]}")


def t3(args):
    return sqlite3.connect(f"file:{args.t3}?mode=ro", uri=True)


def said(path, codex):
    """Yield (stamp, text) of what people and models wrote, without tool output."""
    with open(path, encoding="utf-8", errors="replace") as lines:
        for line in lines:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            body = row.get("payload") if codex else row.get("message")
            if not isinstance(body, dict) or body.get("role") not in ("user", "assistant"):
                continue
            content = body.get("content")
            texts = [content] if isinstance(content, str) else [
                b["text"] for b in content or [] if isinstance(b, dict) and isinstance(b.get("text"), str)]
            for text in texts:
                yield row.get("timestamp", ""), text


def show_search(args):
    def report(source, session, hits):
        print(f"{source:7} {session[-12:]}  hits {len(hits):4}  {hits[0][0][:10]} to {hits[-1][0][:10]}")
        for stamp, text in hits[:3] if args.show else []:
            at = text.find(args.term)
            print("    ", stamp[:16], " ".join(text[max(0, at - 40):at + 80].split()))
    for source, files, codex in [("claude", claude_files(args.claude / "projects", args.project), False),
                                 ("codex", codex_files(args.codex, args.project), True)]:
        begin, total = time.monotonic(), 0
        for path in files:
            hits = [(s, t) for s, t in said(path, codex) if args.term in t and args.since <= s[:10] <= args.until]
            total += len(hits)
            if hits:
                report(source, path.stem, hits)
        print(f"{source}: {total} hits in {time.monotonic() - begin:.1f} s")
    begin, found = time.monotonic(), collections.defaultdict(list)
    with t3(args) as db:
        for thread, stamp, text in db.execute("""SELECT t.thread_id, m.created_at, m.search_text FROM
                orchestration_v2_projection_messages m JOIN orchestration_v2_projection_threads t USING(thread_id)
                JOIN projection_projects p ON p.project_id = t.project_id
                WHERE instr(p.workspace_root, ?) AND instr(m.search_text, ?)
                AND substr(m.created_at, 1, 10) BETWEEN ? AND ? ORDER BY m.created_at""",
                                                 (args.project, args.term, args.since, args.until)):
            found[thread].append((stamp, text))
    for thread, hits in found.items():
        report("t3", thread, hits)
    print(f"t3: {sum(map(len, found.values()))} hits in {time.monotonic() - begin:.1f} s")
    begin, prompts = time.monotonic(), []
    with open(args.claude / "history.jsonl", encoding="utf-8", errors="replace") as lines:
        for line in lines:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            stamp = datetime.datetime.fromtimestamp(row.get("timestamp", 0) / 1000).isoformat()
            if (args.project in str(row.get("project")) and args.term in str(row.get("display"))
                    and args.since <= stamp[:10] <= args.until):
                prompts.append((stamp, row["display"]))
    if prompts:
        report("prompts", "history", prompts)
    print(f"prompts: {len(prompts)} hits in {time.monotonic() - begin:.1f} s (typed prompts only, no replies)")


def main(argv=None):
    home = Path.home()
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", choices=["coverage", "search", "waits"])
    parser.add_argument("--project", default="clawgate", help="part of the project folder name")
    parser.add_argument("--claude", type=Path, default=home / ".claude")
    parser.add_argument("--codex", type=Path, default=home / ".codex")
    parser.add_argument("--t3", type=Path, default=home / ".t3/userdata/statev2.sqlite")
    parser.add_argument("--term", default="")
    parser.add_argument("--since", default="0000")
    parser.add_argument("--until", default="9999")
    parser.add_argument("--show", action="store_true", help="print matching text (private)")
    parser.add_argument("--idle", type=float, default=600, help="longest gap counted as model time, seconds")
    args = parser.parse_args(argv)
    if args.action == "search" and not args.term:
        parser.error("search needs --term")
    {"coverage": show_coverage, "search": show_search, "waits": show_waits}[args.action](args)


if __name__ == "__main__":
    sys.exit(main())
