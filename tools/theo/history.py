"""Local project history. Only feed pseudonymous, redacted transition exports."""
import argparse
import datetime
import json
import os
import sqlite3
import subprocess
import sys


def ingest(db, lines):
    for line in lines:
        row = json.loads(line)
        if set(row) != {"session", "at", "state", "summary"}:
            raise ValueError("expected session, at, state, summary only")
        if row["state"] not in ("running", "waiting_input", "stopped", "bootstrap", "disconnect"):
            raise ValueError("unknown transition")
        if type(row["at"]) is not int or not all(isinstance(row[k], str) for k in ("session", "summary")):
            raise ValueError("expected integer epoch seconds and text")
        # Replays are safe, contradictory events at the same instant are ambiguous.
        db.execute("INSERT OR IGNORE INTO events VALUES (?,?,?,?)",
                   (row["session"], row["at"], row["state"], row["summary"]))
        stored = db.execute("SELECT state,summary FROM events WHERE session=? AND at=?",
                            (row["session"], row["at"])).fetchone()
        if stored != (row["state"], row["summary"]):
            raise ValueError("conflicting events")


def waits(db):
    return db.execute("""
        WITH changes AS (
          SELECT *, lag(state) OVER (PARTITION BY session ORDER BY at) AS prev FROM events
        ), transitions AS (
          SELECT session, at, state,
                 lead(at) OVER w AS next_at, lead(state) OVER w AS next_state
          FROM changes WHERE prev IS NULL OR prev != state
          WINDOW w AS (PARTITION BY session ORDER BY at)
        )
        SELECT session,
               sum(CASE WHEN state='waiting_input' AND next_state IN ('running','stopped')
                        THEN next_at-at ELSE 0 END),
               sum(CASE WHEN state='waiting_input' AND
                         (next_state IS NULL OR next_state IN ('disconnect','bootstrap')) THEN 1 ELSE 0 END)
        FROM transitions GROUP BY session ORDER BY session
    """)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["import", "search", "waits"])
    parser.add_argument("--term", default="")
    parser.add_argument("--before", type=datetime.date.fromisoformat, default=datetime.date.max)
    args = parser.parse_args()
    os.umask(0o077)
    path = subprocess.check_output(["git", "rev-parse", "--git-path", "theo.sqlite"], text=True).strip()
    with sqlite3.connect(path) as db:
        db.execute("""CREATE TABLE IF NOT EXISTS events(
            session TEXT, at INTEGER, state TEXT, summary TEXT, PRIMARY KEY(session,at))""")
        if args.action == "import":
            ingest(db, sys.stdin)
        elif args.action == "waits":
            print("session seconds incomplete")
            for row in waits(db):
                print(*row)
        else:
            cutoff = (args.before - datetime.date(1970, 1, 1)).days * 86400
            for row in db.execute("SELECT session,at,state FROM events WHERE at<? AND instr(summary,?) ORDER BY at",
                                  (cutoff, args.term)):
                print(*row)
            log = subprocess.check_output(["git", "log", "--fixed-strings", "--grep=" + args.term,
                                           "--format=%H %ct"], text=True)
            for line in log.splitlines():
                if int(line.split()[1]) < cutoff:
                    print(line)


if __name__ == "__main__":
    main()
