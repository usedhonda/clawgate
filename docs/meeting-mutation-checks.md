# Meeting delivery mutation checks

The baseline is a24f659 plus the four test files from PR #14 (e9bd4f9).
The PR was open at measurement time. Neither its changes nor mutations are
part of the application in this branch. Scope is the selected suites below.
A kill requires a behavioral mismatch on a green baseline. Compilation errors,
timeouts and unrelated failures do not count.

## Replay on macOS

From this branch, with the PR #14 commit available locally, create a private
snapshot. Run once without any mutations. For each row below, change only the
named expression in the snapshot, run its suite, then restore that file from
the snapshot revision before continuing. Use the same directory for SwiftPM
incremental builds. Repeat survivors after copying in the extra tests.

```sh
mkdir -p .build
probe=$(mktemp -d .build/meeting.XXXXXX)
git archive e9bd4f9 ClawGate Tests Package.swift Package.resolved scripts/personal-hub-sync-clawgate-meetings.py | tar -x -C "$probe"
swift_cases() {
  swift test --package-path "$probe" -j 5 --filter 'AudioHub|MeetingFusionTests|MeetingMinutesOverviewExecutorTests|MeetingMinutesRetryTests|MeetingRecoveryTimingTests'
}
shell_cases() {
  bash "$probe/Tests/ShellTests/hub-meeting-sync-resend.sh" &&
  bash Tests/ShellTests/hub-meeting-audio-change.sh "$probe/scripts/personal-hub-sync-clawgate-meetings.py"
}
# Baseline
swift_cases
bash "$probe/Tests/ShellTests/hub-meeting-sync-resend.sh"
# After testing the baseline mutations
cp Tests/UnitTests/MeetingRecoveryTimingTests.swift "$probe/Tests/UnitTests/"
swift_cases
shell_cases
```

Use temporary stores, stub URL sessions and fake ssh only. The shell test
checks outgoing events, not acceptance or replacement on a real hub.
For example, to repeat the same-size replacement probe after the clean run:

```sh
sender=scripts/personal-hub-sync-clawgate-meetings.py
sed -i '' 's/, stat.st_mtime_ns//' "$probe/$sender"
shell_cases  # expected failure for "two"
git show "e9bd4f9:$sender" > "$probe/$sender"
```

## Results

The timing probes target bd75301 and the [minutes specification](meeting-minutes-spec.md).
The queue and journal probes target a24f659 and 9fcb811 respectively.

Each sender mutation changes the checkpoint comparison or descriptor in
`personal-hub-sync-clawgate-meetings.py` (6924541). The other rows use Swift.

| Single change | Baseline observation | Added coverage |
| --- | --- | --- |
| AudioHubRuntime.drain: read only 1 instead of unreadable.count + 1 | Posted [] instead of ["good", "text"] | Already detected |
| AudioHubSelectedMeetingAdmission: set raw_index_sha256 to asset.original.sha256 instead of indexSHA256 | All 24 recovered bindings differed from their registration hashes | Already detected |
| MeetingMinutesResumer: change the interval offset from +60 to +0 | Scan at 300 preceded eligibility at 330 | Already detected |
| PetModel: change minutesServiceRecoverySeconds from 300 to 240 | All 110 passed. Eligibility and scan moved together. | New timing test requires eligibility at 330 and scan at 360 |
| Sender: replace chunk in descriptor with chunk["id"] | Stream correction sent 0 instead of 1 | Already detected |
| Sender: omit stat.st_mtime_ns | Survived | Same-size replacement "two" produced [] instead of one original |
| Sender: omit stat.st_size | Survived | Preserved-time replacement "longer" produced [] instead of one original |
| Sender: swap the operands of checkpoint equality | Passed | Equivalent for JSON checkpoint values and string digest. Neither operand has side effects. Excluded from score. |

The baseline caught four of seven non-equivalent changes. The additional
tests caught all three survivors. This is a targeted sample, not a score for
the whole repository. The growing-index probe changes the binding, not the
journal size. The historical size regression is covered separately by PR #14.

The two replacements keep the index and transcript fixed. The new test
decodes the payload, checks that only audio was emitted and repeats each sync
to reject duplicates. Same-size, same-time content changes are outside this
probe because neither file attribute would change.

## Document delivery comparison (06)

Use the parked overview input from the PR #14 rubric, with no reconnect.
Compare the following packets at a24f659, excluding the rubric answers from
both. Sizes are UTF-8 bytes concatenated in table order without separators.

| File | Full packet | Focused packet (inclusive lines) |
| --- | --- | --- |
| ClawGate/UI/Pet/PetModel.swift | all | 3410, 4218, 4242–4245 |
| ClawGate/UI/Meetings/MeetingMinutesResumer.swift | all | 7–10, 24–29 |
| docs/meeting-minutes-spec.md | all | 341–352 |

Both packets (346,804 and 1,670 bytes) supported all three rubric items in
a deterministic evidence check:

1. Verify the deadline is assigned at park time, the eligibility guard uses
   that deadline and the repeating timer uses the scan interval.
2. Read the wait and interval offset. With a 30-second pass, eligibility is
   30 + 300 = 330 seconds and the next scan is at 300 + 60 = 360 seconds.
3. Require a five-minute wait independently of the timer and a scan after
   eligibility by 360 seconds. Substituting a 240-second wait yielded
   (270, 300) and removing the offset yielded (330, 300). Both were rejected
   for both packets. Testing only relative order misses the shortened wait.

This measures sufficiency for one known question. The excerpts were manually
selected with the answer known. There were no independent model runs, so
this provides no estimate of AI accuracy, latency or general superiority.
