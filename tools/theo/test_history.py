import json
import sqlite3
import unittest
from unittest.mock import patch
import tempfile
from pathlib import Path
import io

import history


class HistoryTest(unittest.TestCase):
    def test_reopen_and_disconnected_wait(self):
        with tempfile.TemporaryDirectory() as folder:
            path = str(Path(folder) / "history.sqlite")
            rows = [
                ("a", 11, "waiting_input"), ("a", 10, "waiting_input"),
                ("a", 20, "running"), ("a", 30, "waiting_input"),
                ("a", 32, "disconnect"), ("b", 50, "bootstrap"),
                ("b", 70, "waiting_input"), ("b", 71, "waiting_input"),
            ]
            data = "".join(json.dumps(dict(session=s, at=t, state=k, summary="fixture")) + "\n"
                           for s, t, k in rows)
            with patch("subprocess.check_output", return_value=path), \
                    patch("sys.argv", ["history", "import"]), patch("sys.stdin", io.StringIO(data * 2)):
                history.main()
            with sqlite3.connect(path) as db:
                self.assertEqual(list(history.waits(db)), [("a", 10, 1), ("b", 0, 1)])
                with self.assertRaises(ValueError):
                    history.ingest(db, [data.splitlines()[0].replace("waiting_input", "running")])
            with patch("subprocess.check_output", side_effect=[path, ""]), \
                    patch("sys.argv", ["history", "search", "--term", "fixture", "--before", "2026-06-26"]), \
                    patch("sys.stdout", new_callable=io.StringIO) as result:
                history.main()
                self.assertEqual(len(result.getvalue().splitlines()), len(rows))
