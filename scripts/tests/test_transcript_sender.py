"""The transcript mirror sends each gap marker and line once. ssh is a stub."""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SENDER = Path(__file__).resolve().parents[1] / "personal-hub-sync-clawgate-transcripts.py"
STUB = """#!/bin/sh
cat > "$STUB_DIR/events"
[ -e "$STUB_DIR/fail" ] && exit 1
echo '{"created": 1, "duplicate": 0}'
"""


class TranscriptSenderTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        (self.root / "bin").mkdir()
        stub = self.root / "bin/ssh"
        stub.write_text(STUB)
        stub.chmod(0o755)
        self.now = time.time()

    def session(self, name, lines=(), reason="runtime_absent"):
        folder = self.root / "sessions" / name / "transcripts"
        folder.mkdir(parents=True)
        if reason:
            self.mark(name, reason)
        if lines:
            self.append(name, *lines)
        return folder

    def mark(self, name, reason, **more):
        marker = {"version": 1, "sessionID": name, "reason": reason, "recordedAt": "2026-01-01T00:00:00Z", **more}
        (self.root / "sessions" / name / "transcripts/hub-raw-gap.json").write_text(json.dumps(marker))

    def append(self, name, *texts, age=0, end="\n"):
        with open(self.root / "sessions" / name / "transcripts/raw.jsonl", "a") as out:
            for text in texts:
                out.write(json.dumps({"text": text, "capturedAt": self.now - age}) + end)

    def send(self, expect=0):
        """Return (counts, [what was sent]); a run with nothing new sends None."""
        events = self.root / "events"
        if events.exists():
            events.unlink()
        done = subprocess.run(
            [sys.executable, str(SENDER), "--sessions-root", str(self.root / "sessions"),
             "--checkpoint", str(self.root / "state/checkpoint.json"), "--remote-host", "example.invalid", "--apply"],
            env={**os.environ, "PATH": f"{self.root / 'bin'}:{os.environ['PATH']}", "STUB_DIR": str(self.root)},
            capture_output=True, text=True, timeout=30)
        self.assertEqual(done.returncode, expect, done.stderr)
        sent = None
        if events.exists():
            rows = [json.loads(line) for line in events.read_text().splitlines()]
            sent = [r["metadata"].get("text") or "gap:" + r["metadata"]["reason"] for r in rows]
        return (json.loads(done.stdout) if expect == 0 else done.stderr), sent

    def test_marker_and_lines_go_out_once(self):
        self.session("ctx-1", ["one", "two"])
        self.assertEqual(self.send()[1], ["gap:runtime_absent", "one", "two"])
        self.assertIsNone(self.send()[1], "an unchanged session is quiet")
        self.append("ctx-1", "three")
        self.assertEqual(self.send()[1], ["three"], "the marker is not sent again with new lines")

    def test_a_failed_send_forgets_nothing(self):
        self.session("ctx-1", ["one"])
        (self.root / "fail").touch()
        self.assertIn("checkpoint unchanged", self.send(expect=1)[0])
        (self.root / "fail").unlink()
        self.assertEqual(self.send()[1], ["gap:runtime_absent", "one"])

    def test_an_unfinished_line_waits_until_it_is_complete(self):
        self.session("ctx-1", ["one"])
        self.append("ctx-1", "half", end="")
        self.assertEqual(self.send()[1], ["gap:runtime_absent", "one"])
        with open(self.root / "sessions/ctx-1/transcripts/raw.jsonl", "a") as out:
            out.write("\n")
        self.assertEqual(self.send()[1], ["half"])

    def test_sessions_the_app_delivers_itself_are_left_alone(self):
        self.session("ctx-1", ["native"], reason=None)
        self.session("ctx-2", ["bad marker"])
        self.mark("ctx-2", "runtime_absent", sessionID="ctx-9")
        self.session("ctx-3", ["ok"])
        self.session("other", ["not a session"])
        counts, sent = self.send()
        self.assertEqual(sent, ["gap:runtime_absent", "ok"])
        self.assertEqual((counts["invalid_gap_markers"], counts["ungapped_sessions_skipped"], counts["sessions"]), (1, 2, 1))

    def test_lines_older_than_the_window_are_passed_over_for_good(self):
        self.session("ctx-1")
        self.append("ctx-1", "old", age=31 * 86400)
        self.append("ctx-1", "new")
        counts, sent = self.send()
        self.assertEqual((sent, counts["skipped_old"]), (["gap:runtime_absent", "new"], 1))
        self.assertIsNone(self.send()[1])

    def test_a_replaced_or_shortened_file_stops_the_run(self):
        folder = self.session("ctx-1", ["one"])
        self.send()
        raw = folder / "raw.jsonl"
        text = raw.read_text()
        raw.write_text(text[:5])
        self.assertIn("rotated or truncated", self.send(expect=1)[0])
        (folder / "copy").write_text(text)
        (folder / "copy").replace(raw)
        self.assertIn("rotated or truncated", self.send(expect=1)[0])


if __name__ == "__main__":
    unittest.main()
