import contextlib
import io
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path

import history


def stamp(second):
    return f"2026-01-01T00:{second // 60:02}:{second % 60:02}Z"


def call(second, key, message, command, **more):
    return {"type": "assistant", "timestamp": stamp(second), "message": {
        "id": message, "role": "assistant",
        "content": [{"type": "tool_use", "id": key, "name": "Bash", "input": {"command": command, **more}}]}}


def result(second, key):
    return {"type": "user", "timestamp": stamp(second), "message": {
        "role": "user", "content": [{"type": "tool_result", "tool_use_id": key}]}}


def prompt(second, text="go"):
    return {"type": "user", "timestamp": stamp(second), "message": {"role": "user", "content": text}}


def reply(second, text="done"):
    return {"type": "assistant", "timestamp": stamp(second), "message": {
        "id": f"r{second}", "role": "assistant", "content": [{"type": "text", "text": text}]}}


class HistoryTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def write(self, name, rows):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("".join(json.dumps(r) + "\n" for r in rows) + "{broken\n")
        return path

    def test_clock_counts_overlap_once_and_separates_the_user(self):
        path = self.write("s.jsonl", [
            prompt(0),
            call(5, "a", "m1", "grep x f"), call(5, "b", "m1", "swift build"),
            result(7, "a"), result(25, "b"),        # 20 s of clock, 22 s of calls
            reply(30), prompt(100),                 # 70 s belongs to the user
            call(104, "c", "m2", "ls"),             # never answered
        ])
        clock, done, pending, _ = history.measure(history.claude_rows(path), idle=600)
        self.assertEqual(dict(clock), {"model": 5 + 5 + 4, "tool": 20, "between turns": 70})
        self.assertEqual(done, [("search", 2), ("build", 20)])
        self.assertEqual(pending, 1)

    def test_long_silence_is_idle_not_model_time(self):
        path = self.write("s.jsonl", [call(0, "a", "m1", "ls"), result(1, "a"), call(901, "b", "m2", "ls")])
        clock = history.measure(history.claude_rows(path), idle=600)[0]
        self.assertEqual(dict(clock), {"tool": 1, "idle": 900})

    def test_only_adjacent_read_only_batches_count_as_batchable(self):
        path = self.write("s.jsonl", [
            call(0, "a", "m1", "grep x f"), result(1, "a"),
            call(4, "b", "m2", "cat f 2>/dev/null"), result(5, "b"),   # 3 s after a read
            call(9, "c", "m3", "cat f > g"), result(10, "c"),          # writes
            call(12, "d", "m4", "ls"), result(13, "d"),
            prompt(14), call(20, "e", "m5", "ls"), result(21, "e"),    # new request
        ])
        turns = history.measure(history.claude_rows(path), idle=600)[3]
        self.assertEqual(history.serial_reads(turns, 600), (1, 3.0))

    def test_command_kinds(self):
        for command, kind in [("swift test 2>&1 | grep fail", "test"), ("git log --oneline", "search"),
                              ("ssh host 'cat f'", "remote"), ("echo hi", "other shell")]:
            self.assertEqual(history.classify("Bash", command), kind, command)

    def test_coverage_and_search_find_archives_and_report_lost_sessions(self):
        self.write("claude/projects/x-demo/kept.jsonl", [prompt(0, "find the needle"), reply(1, "no")])
        self.write("claude/projects/x-other/kept2.jsonl", [prompt(0, "needle elsewhere")])
        self.write("claude/history.jsonl", [
            {"timestamp": 1767225600000, "project": "/x/demo", "sessionId": "kept", "display": "a"},
            {"timestamp": 1767225600000, "project": "/x/demo", "sessionId": "lost", "display": "needle"},
            {"timestamp": 1767225600000, "project": "/x/other", "sessionId": "kept2", "display": "needle"}])
        for name, cwd in [("sessions", "/x/other"), ("archived_sessions", "/x/demo")]:
            self.write(f"codex/{name}/{name}.jsonl", [
                {"timestamp": stamp(0), "payload": {"cwd": cwd}},
                {"timestamp": stamp(1), "payload": {"type": "message", "role": "user",
                                                    "content": [{"type": "input_text", "text": "needle"}]}},
                {"timestamp": stamp(2), "payload": {"type": "function_call", "call_id": "1", "name": "exec"}}])
        with contextlib.closing(sqlite3.connect(self.root / "t3.sqlite")) as db:
            db.executescript("""
                CREATE TABLE projection_projects(project_id, workspace_root);
                CREATE TABLE orchestration_v2_projection_threads(thread_id, project_id);
                CREATE TABLE orchestration_v2_projection_messages(thread_id, created_at, search_text);
                INSERT INTO projection_projects VALUES ('p', '/x/demo'), ('q', '/x/other');
                INSERT INTO orchestration_v2_projection_threads VALUES ('t1', 'p'), ('t2', 'q');
                INSERT INTO orchestration_v2_projection_messages VALUES
                    ('t1', '2026-01-01T00:00:00Z', 'a needle'), ('t2', '2026-01-01T00:00:00Z', 'needle');""")
        common = ["--project", "demo", "--claude", str(self.root / "claude"),
                  "--codex", str(self.root / "codex"), "--t3", str(self.root / "t3.sqlite")]
        out = self.run_tool(["coverage", *common])
        self.assertRegex(out, r"total +2 +1\n")
        self.assertIn("Codex: 1 transcripts", out)
        self.assertIn("T3 Code: 1 threads", out)
        out = self.run_tool(["search", "--term", "needle", *common])
        for source in ("claude", "codex", "t3", "prompts"):
            self.assertIn(f"{source}: 1 hits", out)
        self.assertNotIn("find the needle", out)
        self.assertIn("claude: 0 hits", self.run_tool(["search", "--term", "needle", "--since", "2026-02-01", *common]))

    def run_tool(self, argv):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            history.main(argv)
        return out.getvalue()


if __name__ == "__main__":
    unittest.main()
