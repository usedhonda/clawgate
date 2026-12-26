"""What the meeting sender skips, counts, sends and remembers. ssh is a stub."""
import base64
import hashlib
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SENDER = Path(__file__).resolve().parents[1] / "personal-hub-sync-clawgate-meetings.py"
STUB = """#!/bin/sh
cat > "$STUB_DIR/events"
[ -e "$STUB_DIR/fail" ] && exit 1
echo '{"created": 7, "duplicate": 3}'
"""


class MeetingSenderTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.meetings = self.root / "meetings"
        self.meetings.mkdir()
        self.checkpoint = self.root / "new/state/checkpoint.json"
        (self.root / "bin").mkdir()
        stub = self.root / "bin/ssh"
        stub.write_text(STUB)
        stub.chmod(0o755)

    def meeting(self, name, chunks=None, transcript=None, record=None, audio=None):
        folder = self.meetings / name
        (folder / "audio").mkdir(parents=True)
        (folder / "meeting.json").write_text(json.dumps(record or {"id": name, "startedAt": 1000}))
        if chunks is not None:
            (folder / "audio/index.json").write_text(json.dumps(chunks))
        if transcript is not None:
            (folder / "transcript.json").write_text(json.dumps(transcript))
        for file, text in (audio or {}).items():
            (folder / "audio" / file).write_text(text)
        return folder

    def send(self, *options, expect=0):
        events = self.root / "events"
        if events.exists():
            events.unlink()
        done = subprocess.run(
            [sys.executable, str(SENDER), "--meetings-root", str(self.meetings), "--checkpoint", str(self.checkpoint),
             "--remote-host", "example.invalid", *options],
            env={**os.environ, "PATH": f"{self.root / 'bin'}:{os.environ['PATH']}", "STUB_DIR": str(self.root)},
            capture_output=True, text=True, timeout=30)
        self.assertEqual(done.returncode, expect, done.stderr)
        self.sent = [json.loads(line) for line in events.read_text().splitlines()] if events.exists() else None
        return json.loads(done.stdout) if expect == 0 else done.stderr

    def chunk(self, name, **more):
        return {"id": name, "source": "mic", "fileName": name, "startedAt": 1000, "endedAt": 1010, **more}

    def test_one_bad_entry_never_stops_the_ones_after_it(self):
        good = {"audio": {"ok": "sound"}, "chunks": [self.chunk("ok")]}
        (self.meetings / "a-file").write_text("not a meeting")
        (self.meetings / "b-link").symlink_to(self.meeting("z-real", **good))
        self.meeting("c-no-record", **good).joinpath("meeting.json").unlink()
        self.meeting("d-nothing-recorded")
        self.meeting("e-other-id", record={"id": "someone-else", "startedAt": 1}, **good)
        self.meeting("f-no-start", record={"id": "f-no-start"}, **good)
        self.meeting("g-bad-index", chunks={"not": "a list"})
        self.meeting("h-broken").joinpath("transcript.json").write_text("{")
        counts = self.send("--apply")
        self.assertEqual([e["metadata"]["meeting_id"] for e in self.sent], ["z-real"])
        self.assertEqual(counts, {"selected_meetings": 1, "audio_chunks": 1, "missing_audio": 0, "transcripts": 0,
                                  "unchanged_meetings": 0, "created": 7, "duplicate": 3})
        self.assertEqual(self.send("--apply")["unchanged_meetings"], 1)
        self.assertIsNone(self.sent, "nothing new opens no connection")

    def test_an_unchanged_meeting_does_not_hide_the_changed_one_after_it(self):
        self.meeting("a-old", transcript=[{"text": "old"}])
        self.send("--apply")
        self.meeting("b-new", transcript=[{"text": "new"}])
        self.assertEqual(self.send("--apply")["unchanged_meetings"], 1)
        self.assertEqual([e["metadata"]["meeting_id"] for e in self.sent], ["b-new"])

    def test_a_linked_folder_is_not_a_meeting(self):
        self.meeting("m", transcript=[{"text": "private"}]).rename(self.root / "m")
        (self.meetings / "m").symlink_to(self.root / "m")
        self.assertEqual(self.send("--apply")["selected_meetings"], 0)

    def test_the_same_transcript_keeps_its_id(self):
        folder = self.meeting("m", transcript=[{"text": "はい", "at": 1}])
        self.send("--apply")
        # The hub recognizes a resent transcript by this id. Another way of
        # computing it would import every past meeting a second time.
        self.assertEqual(self.sent[0]["external_id"], "clawgate:meeting:m:transcript:"
                         + hashlib.sha256('[{"at": 1, "text": "はい"}]'.encode()).hexdigest())
        (folder / "transcript.json").write_text(json.dumps([{"at": 1, "text": "はい"}]))
        self.assertEqual(self.send("--apply")["unchanged_meetings"], 1)

    def test_unusable_chunks_are_counted_and_the_next_one_is_sent(self):
        outside = self.root / "outside"
        outside.write_text("private")
        folder = self.meeting("m", audio={"ok": "sound", "no-id": "x", "no-start": "x"}, chunks=[
            "text", self.chunk("a", fileName=5), self.chunk("b", fileName="../meeting.json"),
            self.chunk("gone"), self.chunk("link"),
            {"fileName": "no-id", "startedAt": 1}, {"fileName": "no-start", "id": "x"}, self.chunk("ok")])
        (folder / "audio/link").symlink_to(outside)
        counts = self.send("--apply")
        self.assertEqual((counts["missing_audio"], counts["audio_chunks"]), (7, 1))
        self.assertEqual([base64.b64decode(e["payload_base64"]) for e in self.sent], [b"sound"])

    def test_transcript_event_says_whether_originals_are_missing(self):
        self.meeting("a-both", chunks=[self.chunk("ok")], audio={"ok": "sound"}, transcript=[{"text": "はい"}])
        self.meeting("b-text-only", transcript=[{"text": "はい"}])
        counts = self.send("--apply")
        flags = {e["metadata"]["meeting_id"]: e["metadata"]["missing_originals"]
                 for e in self.sent if e["kind"] == "selected-meeting-transcript"}
        self.assertEqual(flags, {"a-both": False, "b-text-only": True})
        self.assertEqual((counts["selected_meetings"], counts["transcripts"]), (2, 2))
        self.assertIn("はい", (self.root / "events").read_text(), "text is sent unescaped")

    def test_dry_run_counts_without_sending_or_remembering(self):
        self.meeting("m", chunks=[self.chunk("ok")], audio={"ok": "sound"}, transcript=[{"text": "hi"}])
        self.assertEqual(self.send(), {"selected_meetings": 1, "audio_chunks": 1, "missing_audio": 0,
                                       "transcripts": 1, "unchanged_meetings": 0})
        self.assertIsNone(self.sent)
        self.assertFalse(self.checkpoint.exists())

    def test_failed_import_is_retried_in_full(self):
        self.meeting("m", chunks=[self.chunk("ok")], audio={"ok": "sound"}, transcript=[{"text": "hi"}])
        (self.root / "fail").touch()
        self.assertIn("checkpoint unchanged", self.send("--apply", expect=1))
        self.assertFalse(self.checkpoint.exists())
        (self.root / "fail").unlink()
        self.send("--apply")
        self.assertEqual(len(self.sent), 2)

    def test_checkpoint_is_private_and_never_replaced_when_unreadable(self):
        self.meeting("m", transcript=[{"text": "hi"}])
        self.send("--apply")
        self.assertEqual(stat.S_IMODE(self.checkpoint.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.checkpoint.parent.stat().st_mode), 0o700)
        self.assertEqual([p.name for p in self.checkpoint.parent.iterdir()], [self.checkpoint.name])
        self.checkpoint.write_text("{")
        self.assertIn("no overwrite", self.send("--apply", expect=1))
        self.assertEqual(self.checkpoint.read_text(), "{")


if __name__ == "__main__":
    unittest.main()
