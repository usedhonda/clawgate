"""Can an AI tell a past mistake from its fix? Real changes, graded by machine.

    swiftc -O tools/regression-eval/ondevice.swift -o /tmp/ondevice
    python3 tools/regression-eval/evaluate.py --solver /tmp/ondevice
    python3 tools/regression-eval/evaluate.py --print            # for any other AI

Each case shows the code before and after one fix, without comments, commit
message or labels, and asks which version meets the requirement. The solver
reads a question on standard input and prints A or B. Every case is asked in both
orders and passes only if both answers are right, so guessing passes one in four.
"""
import argparse
import re
import subprocess
import sys

CASES = [
    ("747898d", "scripts/personal-hub-sync-clawgate-transcripts.py",
     "The job runs every few minutes. A session's gap marker never changes once written and must reach the hub exactly "
     "once, not on every run."),
    ("6924541", "scripts/personal-hub-sync-clawgate-meetings.py",
     "The app rewrites meeting.json every few minutes without changing the recording. A meeting is sent again only when "
     "something the events carry has changed, including a corrected chunk entry whose file times stay the same."),
    ("6d72b51", "scripts/personal-hub-sync-clawgate-meetings.py",
     "A transcript revision that was already sent is not sent again, even if the audio files of that meeting change or "
     "are removed later."),
    ("1174c9b", "extensions/clawgate-chrome/meet.js",
     "The meeting code is found both at /abc-defg-hij and at /meet/abc-defg-hij."),
    ("7dcddb4", "scripts/restart-local-clawgate.sh",
     "The script runs under bash 3.2 with 'set -u' and must also work when it is started without any argument."),
    ("1403b53", "scripts/deploy-signed-bundle.sh",
     "The project may be reached through a symbolic link. The path must be the physical one, because it is compared with "
     "the physical path of the running app."),
    ("1020a4c", "ClawGate/Core/PersonalHub/AudioHubRuntime.swift",
     "One session whose stored baseline is invalid must not stop the other sessions from being recovered, and its error "
     "must still be reported."),
    ("decd17a", "extensions/openclaw-plugin/src/gateway.js",
     "A stored question expires ten minutes after it was last really seen, even if other completions without any question "
     "arrive every four minutes."),
]


def known(commit):
    return subprocess.run(["git", "cat-file", "-e", f"{commit}^{{commit}}"], capture_output=True).returncode == 0


def versions(commit, path):
    """The changed parts before and after the fix, without comments."""
    diff = subprocess.run(["git", "show", "--format=", "-U10", commit, "--", path],
                          check=True, capture_output=True, text=True).stdout
    before, after = [], []
    for row in diff[diff.index("\n@@"):].splitlines()[1:]:
        if row.startswith("@@"):
            row = " ..."
        if re.match(r"\s*(//|#)", row[1:]):
            continue
        if row[:1] != "+":
            before.append(row[1:])
        if row[:1] != "-":
            after.append(row[1:])
    return "\n".join(before), "\n".join(after)


def questions():
    for commit, path, requirement in CASES:
        if not known(commit):
            print(f"{commit}  skipped: not in this history (a squash merge drops branch commits)", file=sys.stderr)
            continue
        before, after = versions(commit, path)
        for good in "AB":
            a, b = (after, before) if good == "A" else (before, after)
            yield commit, good, (f"Requirement: {requirement}\n\nVersion A:\n{a}\n\nVersion B:\n{b}\n\n"
                                 "Exactly one version meets the requirement. Which one? Answer A or B.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--solver", nargs="+")
    parser.add_argument("--print", action="store_true", dest="show")
    args = parser.parse_args()
    if not args.solver and not args.show:
        parser.error("give --solver or --print")
    right = {commit: [] for commit, *_ in CASES if known(commit)}
    for number, (commit, good, text) in enumerate(questions(), 1):
        if args.show:
            print(f"##### Question {number}\n{text}\n")
            continue
        reply = subprocess.run(args.solver, input=text, capture_output=True, text=True, timeout=300)
        answer = reply.stdout.strip()[:1] if reply.returncode == 0 else "error"
        right[commit].append(answer == good)
        print(f"{commit}  right answer {good}  given {answer or 'none'}", flush=True)
    if not args.show:
        passed = sum(all(r) for r in right.values())
        print(f"answers {sum(map(sum, right.values()))}/{2 * len(right)}, cases passed {passed}/{len(right)}")


if __name__ == "__main__":
    sys.exit(main())
