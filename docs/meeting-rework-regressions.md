# Meeting delivery and recovery regressions

The incident evidence below comes from the commit bodies and their diffs
(`git show <revision>`). The timing case is reconstructed from the code
and [minutes specification](meeting-minutes-spec.md). No production data
or service is needed. The [audio producer contract](audio-hub-producer.md)
defines gap handling and index binding.

## Reproduction and AI re-evaluation

Give the evaluator one input below and ask it to predict the next observable
state, explain the cause and propose a regression check. Award one point each
for the causal decision, the complete expected result, and a check that rejects
the forbidden behavior. Each case requires 3/3. Any forbidden behavior fails
that case regardless of score.

### Missing recording blocks the queue — a24f659

The worker retried only the head every 30 seconds, starving later audio and
text. The single-file test `testMissingOriginalRecordsGapWithoutPostOrAck`
covers an initial gap. The mixed queue test
`testUnreadableRecordingsDoNotHoldUpTheQueueAndAMissingOneLeavesIt`
covered retries in one worker and reopening after removal. It now also
reopens immediately after the first failed pass.

- Input: missing, changed, temporarily missing, good audio, then text.
  Allow two deliveries. Reopen, hide the whole meetings directory for a
  pass, then restore it and the temporary file.
- Expect good audio and text once before reopening. Keep all three unresolved
  rows across the outage. Send the restored file once, retain changed audio,
  and remove only confirmed missing audio with its gap still recorded.
- Reject head blocking, treating a directory outage as deletion, or a
  fabricated receipt for missing audio.

### Unchanged audio resent — 6924541

The incident report records 528 chunks (50 MB) resent every five minutes.
The checkpoint depended on file timestamps, including a periodically rewritten
meeting record. The shell test already covered a title rewrite, a new chunk
and a changed transcript. It now controls timestamps and reads the event body.

- Input: checkpoint one mic chunk and text. Correct its stream to system
  preserving the index timestamp. Touch the index and text, then rewrite
  only the meeting title.
- Expect one corrected audio event with stream system, then zero and zero.
- Reject ignoring the correction, duplicating the transcript or replaying
  audio on timestamp changes alone.

### Growing meeting exhausts the journal — 9fcb811

The 528-row incident exhausted the 16 MiB budget at row 102 with 202 bytes
left. Storing the complete index per registration caused quadratic growth.
`testLongMeetingRegistersWithinASmallPartOfTheControlBudget` checks 120
rows in one commit. `testGrowingIndexKeepsEachRegistrationSmallAndItsOwnHashAfterRestart`
checks successive commits and every recovered binding. Expired delivered
records are a separate retention issue (3323149), covered by
`testDeliveredRecordingLeavesTheJournalOnlyAfterItsAudioExpired`.

- Input: append 24 distinct files one at a time, registering each new index
  before publishing it. Reopen before admission.
- Expect less than 28,800 journal bytes before recovery (the existing
  1,200-byte fixture budget per row), then 24 unique events with the hash
  of the index that first registered each row.
- Reject retaining full indexes, losing rows, or assigning the last hash to all.

### Parked overview misses the next scan — d45c432, bd75301

The old timer measured five minutes from scan start. The queue measured
five minutes from the end of the unsuccessful pass. The existing
`testParkedOverviewIsWokenAndSendsTheRefusedRequestAgain` uses a fresh
model without a pending deadline. `testNextOverviewScanFallsAfterSlowPassAndParking`
checks the scheduling arithmetic without waiting on a real timer.

- Input: start at t=0, spend 30 seconds reading, then park for 300 seconds.
  No reconnect or unrelated completion occurs.
- Expect eligibility at t=330 and a subsequent scan by t=360.
- Reject a scan at t=300 that leaves the job waiting until t=600, or
  shortening the service recovery wait.

## Local replay

Run from the repository root on macOS. The shell test uses a substitute ssh
and XCTest uses temporary stores and a URL protocol stub.

```sh
bash Tests/ShellTests/hub-meeting-sync-resend.sh
swift test --filter 'AudioHub|MeetingFusionTests|MeetingMinutesOverviewExecutorTests'
```

For a negative control, use a disposable source snapshot under the ignored
build directory. 324b642 predates the three audio fixes. Restore just the
pre-bd75301 timer file there so the timing case uses the original interval.
Copy the two compatible test files and transplant only the growing-index
method because unrelated journal APIs changed. Run the two probes separately.
Both should fail on behavior, not on compilation.

```sh
mkdir -p .build
old=$(mktemp -d .build/replay.XXXXXX)
git archive 324b642 ClawGate Tests Package.swift Package.resolved scripts/personal-hub-sync-clawgate-meetings.py | tar -x -C "$old"
timer=ClawGate/UI/Meetings/MeetingMinutesResumer.swift
git show "bd75301^:$timer" > "$old/$timer"
cp Tests/UnitTests/{AudioHubOriginalTransport,MeetingFusion}Tests.swift "$old/Tests/UnitTests/"
python3 - "$old" <<'PY'
import sys
from pathlib import Path
src = Path("Tests/UnitTests/AudioHubRuntimeTests.swift")
dst = Path(sys.argv[1]) / src
text = src.read_text()
marker = "    private struct Fixture"
method = text[text.index("    func testGrowingIndex"):text.index(marker)]
dst.write_text(dst.read_text().replace(marker, method + marker, 1))
PY
bash Tests/ShellTests/hub-meeting-sync-resend.sh "$old/scripts/personal-hub-sync-clawgate-meetings.py"
swift test --package-path "$old" --filter 'testGrowingIndex|testNextOverviewScan|testUnreadableRecordings'
```

Observed in this replay: the old queue posted `[]` instead of
`["good", "text"]`, the growing journal occupied 40,937 bytes against
the 28,800-byte limit, and the scan preceded eligibility by 30 seconds.
The old shell sender emitted zero corrected events instead of one.
Running the original shell fixture from 6924541 separately also reproduced
one unwanted audio event for the title rewrite. All four cases passed on
the corrected implementation at a24f659 with the tests here.
