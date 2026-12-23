# Native audio Hub admission foundation

Status: explicit-manifest runtime. Source-only credentials do not activate it.
The production caller requires a private owner-agreed manifest; without one,
no source scan or upload occurs. No local original deletion is implemented.

## Ownership and scope

The native client owns durable outbound envelopes and validated receipts. The
Hub owner owns historical migration adapters, storage, STT jobs and MCP readers.
L1/L2 ambient summaries are not substitutes for the persisted raw transcript
segments. Six-hour rolling capture and wholesale audio-archive collection are
outside this route. Originals are restricted to selected meeting audio.

## Current local retention evidence

| Source | Existing behavior |
| --- | --- |
| Rolling capture | Six-hour age pruning; excluded from this route |
| General compressed audio archive | Seven-day age pruning; not wholesale admitted |
| Selected meeting audio | Thirty days from audio index modification time |
| Session raw transcripts | Not removed by rolling pruning; explicit deletion |

These are age policies, not byte quotas. The current Ambient/Config code has no
matching native Hub outbox byte budget or preflight free-space gate. Raw append
now surfaces persistence failures before downstream admission; archive errors
are logged. None of that is
proof of durable Hub delivery or permission for unbounded additional storage.

## Durable outbound metadata

`AudioHubOutbox` requires an explicit positive `maxMetadataBytes`, with no
production default. Its single private state contains a source UUID created
once, immutable request bytes, their SHA-256, source record/revision references,
optional original-file references and the latest acknowledgement. The full
encoded state must fit the supplied cap. Failure preserves pending records;
there is no age-based eviction. The one exception is a recording whose file is
gone for good (see "Selected-original upload and missing-source handling").
Audio bytes are not copied into this state.

Native IDs use `clawgate:native:v1:<source UUID>:<reference/revision digest>`.
The digest uses length-prefixed UTF-8 fields, not an ambiguous delimiter. Old
session/chunk identities remain provenance, never overwritten with different
metadata under an old mirror ID. Retry reuses the exact stored envelope.
The original reference only accepts `meetings/<id>/audio/<file>`; the loader
enforces containment, rejects symlinks and verifies hash/length before upload.
A path reference alone proves neither bytes nor current coverage.

State writes use private atomic replacement and file/directory synchronization.
An ambiguous storage error prevents further mutation until reopen. A matching
snapshot is required to acknowledge a record. The latest saved receipt is
bounded evidence, not an unlimited historical ledger. Missing originals produce
explicit gaps, never fabricated ACKs. Runtime source selection and activation
still require the agreed boundaries below.

## Inactive control journal and metadata transport

`AudioHubControlStore` requires a separately supplied positive `maxControlBytes`,
without a default. Its private, atomically synchronized journal records each
source reference/revision as either `enqueued` or `excluded`. `enqueued` means
the immutable envelope was durably admitted to the outbound queue, not delivered
to the Hub. `excluded` records `source_clock_unknown` with no transcript text,
or `covered_by_mirror` (see the journal format below).
Replay of the same reference/revision is idempotent; revisions are distinct.

The control-state budget is checked before enqueuing. If queue persistence
fails, no admission checkpoint is written. If the queue succeeds but control
persistence fails, the pending bytes survive and control mutation is refused
until reopen. Replay then reuses the same native ID and envelope. A failed gap
write cannot advance a checkpoint or be reported as an ACK. There is no implicit
receipt success or source-file scan advancement, and no control record is
evicted except as described under "Removing delivered recordings".

The journal format is version 2. Version 1 stored the whole meeting index in
every selected registration, one per recording, so its size grew with the
square of the meeting length: a 528-recording meeting filled the 16 MiB budget
at its 102nd recording and stopped all new audio, transcripts included. Version
2 keeps only the index SHA-256. A version 1 journal is rewritten once, when it
is opened. Every registration, gap, checkpoint and upload is kept. Registrations
still waiting in it are closed as `excluded` with `covered_by_mirror`: the
historical mirror has delivered those recordings under its own IDs, and the Hub
would date and transcribe a late native copy as a new recording. One with a gap
observation stays waiting. An app from before version 2 refuses the new file.

Records of delivered recordings go once the meeting's audio has expired; see
"Removing delivered recordings" below.

`AudioHubMetadataTransport` sends one persisted `clawgate.audio-transcript.v1`
record only when explicitly called. It checks the source UUID, source/revision
binding and envelope hash, then verifies authenticated source-specific HTTPS
capabilities before posting the unchanged bytes. It rejects redirects, original
references and blob/payload fields; this is not an audio-original uploader.
The request limit is 20 MiB, response streaming stops above 64 KiB, and request
and resource timeouts are 30 seconds. Only a 200/201 response with the matching
metadata receipt returns an acknowledgement. Transport never dequeues by itself,
logs content/credentials, or falls back to Gateway. The explicit-manifest runtime below is its sole background caller.

## Removing delivered recordings

A recording costs about 2 KB in the journal, so the budget holds roughly 8,000
of them. Its records stop it from being sent again under a new identity, which
is possible only while a copy of the audio is left. `recover()` therefore drops
the registration, checkpoint and upload of a recording, in one write, when

- it was delivered: its upload has a saved receipt binding and nothing is left
  in the queue, or it is closed as `covered_by_mirror`;
- no gap was observed for its registration;
- it ended longer ago than meeting audio is kept (thirty days); and
- the meeting's `audio/index.json` does not exist, while the meetings folder
  does. An unreadable index or a missing meetings folder removes nothing.

Everything that shows missing coverage stays: undelivered recordings, gaps,
`source_clock_unknown` exclusions and registration failures. Session cursors
stay as well. The Hub's copy and the local files are never touched.

## Receipt boundary

`HubAudioAdmission` validates source/external ID, event UUID, blob SHA-256 and
length, version and positive ingest sequence. Metadata-only transcripts need
storage receipt only and cannot acknowledge an original.

Originals additionally need version-1 processing receipt with committed intent,
a valid job ID, matching original event ID and the advertised pipeline version.
Repeated receipt bindings must preserve event/job/pipeline. Processing state is
a mutable hint and does not prove successful STT. No helper here deletes an
original. The Hub repository's `docs/contracts/stt-jobs.md` remains normative.

## Raw transcript wire

The inactive transcript builder uses `source=clawgate`, `domain=audio` and
`kind=clawgate.audio-transcript.v1`. It preserves every JSON attribute in
`metadata.raw_segment`; `metadata.text` is exactly `raw_segment.text`, without
trimming, summarization or normalization. Hub literal search and full-text
readers use that explicit text field. The envelope has unknown identity, and
speaker labels remain source observations with unverified identity.

`metadata.session_id` uses the `clawgate:session:` namespace;
`source_session_id` retains the original source value. `source_record_ref` is
the exact historical mirror external ID, `clawgate:session:<id>:raw:<line>`,
with a one-based physical line number. `revision_ref` hashes the exact initial
raw line bytes supplied to the builder as `sha256:<hex>`, not re-encoded JSON.
`schema_version=1` and the outbox's persistent `source_uuid` bind the metadata
to this native schema and producer. The future scanner
must preserve those bytes, including the file's line terminator. New native IDs
and immutable envelopes never overwrite the historical mirror's metadata.

`occurred_at` comes only from the raw segment's Unix `capturedAt`. Missing or
invalid clocks produce a body-free control-gap result with
`reason=source_clock_unknown` and `coverage=excluded`, not an event dated at
processing time. The pure builder result is not durable; the control journal
persists that exclusion before returning admission success. It is still not a
delivery ACK or a scan-position cursor. If quota or physical storage prevents
the write, the producer must surface failure and keep scan positions unadvanced.

Absent source privacy flags remain JSON null (unknown); observed flags are
preserved, never replaced with an invented clear state. Downstream authorization
to read unknown-privacy content is a separate consumer policy decision.
Metadata-only transcripts do not create STT jobs; originals do.

## Bounded raw-line reader

The source controller now treats raw JSONL persistence as the boundary before
downstream admission and successful-segment counting. Encoding, directory or
append failure sets a body-free persistence diagnostic and stops that batch's
downstream work. Appends use a locked, nontruncating regular-file descriptor
and sync before returning success. Existing unterminated tails are preserved
and rejected, not silently joined to the next JSON record. Partial writes can
leave bytes on disk; failure never claims the entire batch was saved and does
not automatically replay or truncate it. The derived markdown export remains
independent of raw success. This is local source persistence, not a Hub ACK.

`AudioHubRawTranscriptReader` reads one complete physical line with explicit
caller-supplied read and line byte limits. It preserves LF/CRLF and blank lines
as source bytes and counts physical lines. An unterminated tail is held without
advancing the position. It rejects symlinks, non-owned directories/files,
non-regular files, replacement, truncation and invalid line-boundary cursors.
New cursor snapshots include the persistent volume UUID; an admitted cursor also
retains the preceding physical line's SHA-256. A device-number change is not a
file replacement when volume UUID, inode, nonshrinking length and line boundary
still match. Legacy snapshots additionally require an existing journal line hash
or a verified activation-prefix hash (an empty source has no historical bytes).
Missing or contradictory proof remains stale. The UUID query is checked against
the already-open descriptor; both source and session root must share that volume.
It assumes append-only input; inode/length checks cannot detect an arbitrary
in-place rewrite of unread bytes on the same inode. Cursor persistence remains
caller-owned through the reconciliation callback; the reader does
not parse JSON, enumerate sessions, enqueue records or enable a runtime route.

## Explicit scanner and delivery orchestration (inactive)

`AudioHubTranscriptScanner` requires an explicit session and initial physical
line/byte checkpoint with device, inode, length and, for new snapshots, volume UUID. There is no implicit zero
start, directory enumeration or historical backfill. Reopening must supply the
same initial boundary; the durable current position wins. One `step()` freezes
one complete raw line in the private control state, admits its immutable event
or clock exclusion, then advances the cursor. A crash between those writes
replays the frozen bytes and source/revision ID, not a fresh read of that line.
The staged bytes, cursor and admission journal share the caller's one control
byte budget; staging failure cannot advance the cursor or enqueue a new record.
Verified identity reconciliation is persisted atomically even at EOF, without
changing the offset, physical line or immutable original registration boundary.
The control store permits that legacy boundary only alongside the reader-verified
volume identity. It does not reset the scan or re-admit an acknowledged record.

Existing queue admission is reconciled by immutable ID/body. A journaled
admission that was delivered before cursor recovery is not re-enqueued. Invalid
JSON and blank physical lines remain staged with an explicit error; they are
not silently skipped. Torn tails remain unread until complete. After recovering
a frozen line, subsequent reads still enforce the original inode/shrink checks;
the scanner does not silently move to a rotated source. In-place rewriting of
unread source bytes remains outside the append-only reader's guarantees.

`AudioHubTranscriptDelivery.deliverOne()` explicitly sends one metadata-only
pending envelope via the existing transport, revalidates its storage receipt,
then writes the receipt and removal in one atomic outbox state. A send or
receipt failure retains pending ID/body. Ambiguous persistence failures require
reopen. File locks and durable-state comparison reject stale writers rather than
letting an old scan/delivery instance overwrite a newer queue or cursor state.
These helpers are called by the explicit-manifest runtime below, not by construction alone.

## Selected-original upload and missing-source handling (inactive)

`AudioHubOriginalReader` opens only the explicit selected-meeting reference,
walks owned directories without following symlinks, requires a regular owned
file, and streams its full SHA-256/length check. Each bounded read reopens the
path and checks inode/size/change times before and after reading. Removal,
replacement and mutation fail; no open handle silently extends source retention.
No original bytes are copied into the queue or a new retained audio archive.

`AudioHubOriginalTransport` requires an already frozen event envelope containing
the matching blob hash and source/revision binding. The manifest coordinator is its only runtime
caller. Explicit delivery checks authenticated storage/STT capabilities, binds
the pipeline, then persists upload ID and offsets in the existing capped control
state. Chunks are at most 4 MiB. Lost chunk responses replay the same upload ID,
offset and bytes; next-offset replies must match exactly. Finalization is
replayable and verifies the full hash, but is not event acknowledgement.
A lost upload-creation response can leave an unused server upload: no known ID
is fabricated, and a later explicit attempt can create a new upload. Cleanup of
remote orphan uploads belongs to the Hub owner, not this client.

Only posting the unchanged event and validating both storage and committed STT
intent receipts can release the pending queue record. The event/job/pipeline
binding is persisted before dequeue and must not change on retry. Processing
state does not mean transcription has finished. Local originals are never
deleted by delivery, including after success. If the source has disappeared,
the capped control state records `source_original_missing`/`coverage=excluded`
and the pending record remains non-ACKed. When a later pass finds the file still
absent, while the meetings folder exists, the record is dropped from the queue:
its frozen hash can never be met again. The registration, checkpoint and gap
stay in the journal, so it is neither ACKed nor queued again. If a selected original's content or
identity changes after its reference was frozen, it records
`source_original_changed`/`coverage=excluded` with the same non-ACK behavior.
These are observations, not proof that the cause was age pruning or any other
retention policy. Permission or unsafe-path failures are not mislabeled as
missing or changed. The existing thirty-day pruning is unchanged.

A recording that cannot be read never holds up the queue. Each pass goes on to
the records behind it and reports the first such failure at the end. Only a
missing file leads to removal; a changed or unreadable one stays queued.

## Pending activation decisions

### Runtime activation boundary

`AudioHubRuntime` is the bounded coordinator. Version-2 private activation
configuration contains immutable verified raw baselines and committed-original
coverage, never a list of historical originals to upload. Each raw baseline
includes the committed offset/physical line, device/inode/length and SHA-256 of
that exact prefix. Scanner start rechecks the prefix and inode; it never replaces
the initial boundary with EOF, wall-clock time or a newer mirror checkpoint.
Committed originals are compared by exact source chunk/hash/length and are not
re-admitted under native IDs. There is no automatic directory discovery or
backfill of unlisted historical sources.

`recover()` isolates each baseline and registered-scanner failure: a baseline
that fails verification (for example a volume/inode or prefix mismatch) stays
unadmitted and is never rebound, while independent registered sources and
selected-original recovery still run. The first source error is rethrown after
the loop so `source_admission_failed` remains visible. Unreadable control state
still fails the whole recovery.

`/v1/ambient/status` keeps `audioHubLastError` (last stage to write wins) and
adds body-free fields that stay separate: `audioHubRecoverFailure`,
`audioHubScanFailure` (fixed codes such as `stale_cursor`, `truncated_cursor`,
`unsafe_path`, `runtime_state`, `control_capacity_exceeded`,
`control_storage_failed`, `control_stale_writer`, `control_state`, `other`),
`audioHubScanFailedSessions` and `audioHubScannerCount`. Counts and codes never carry paths, session IDs or text.

The approved budgets are one metadata state of 128 MiB and one control state of
16 MiB. Activation bytes are deducted from control capacity. Future registration,
frozen index hashes, scanner state and existing upload/control journals share that
same control budget, not per-source allowances.

For a new raw source, the source writer invokes registration while holding its
file lock, before writing the first raw line. Only an actual empty inode may
register an unlisted source at line zero/offset zero. Registration is durable
before source append; restart restores registered scanners without resetting the
cursor. An unregistered nonempty file is rejected, not silently backfilled.

For a new explicitly selected asset, the writer freezes the exact index hash and
safely inspected row/hash/length references before atomic index commit. Recovery
requires matching actual committed index rows before admission. A crash before
index commit leaves pending registration, not successful delivery; a crash after
commit recovers the same immutable intent. Reorder/unrelated index additions do
not create another asset registration. Already admitted registrations do not
re-read pruned source indexes; pending original upload still enforces the existing
missing/changed gap and receipt rules. No audio copy is made.

Each future original has its own immutable registration, so a missing asset does
not strand other originals in the same selected index. After committed-index
validation, disappearance or content change before outbox admission records a
durable body-free `source_original_missing` or `source_original_changed` gap in
the same control budget. The first observed reason is retained; it is neither
an expiry diagnosis nor an ACK. Failure to save that gap remains an explicit
failure, with no successful admission or cursor advancement.

Registration inspects and persists each explicit index row independently. A
missing, unreadable or unsafe row cannot prevent later healthy rows from being
registered; the call still returns aggregate failure after visiting all rows.
Before a verified original reference exists, failures contain only meeting ID,
index/row SHA-256 identities and a fixed reason, never invented original hash,
length, bytes, receipts or successful checkpoints. They share the control cap
and retain the first observation per row across retries/reopen. Unsafe/read
failures are distinct from missing/changed and never diagnose expiry. A full
journal records no per-row failure, since those rows would take the space that
other sources still need; the call fails with `capacityExceeded`.
Historical committed-original failures may retain the manifest's already
verified reference as diagnostics only; they never become upload registrations.
Existing registered rows reuse their first asset/index binding on index-only
updates. Failure-observation persistence errors remain explicit non-success;
no admission or delivery ACK is fabricated.

If registration fails, the Hub lane records an explicit failure and cannot claim
coverage/ACK. Local raw/index persistence and the existing actuator remain intact;
registration failure never discards the user's source recording. Unregistered
retained data requires an explicit reconciled boundary, not a retry at guessed EOF.

Startup and successful source writes wake one coalesced background worker. Each
pass scans at most 64 complete lines per registered session and drains at most 64
records; full batches continue and failures retain bytes with 30-second backoff.
The existing source-specific private provision/independent HTTPS route remains
unchanged; only matching durable receipts dequeue. No Gateway fallback exists.
Owned no-follow descriptor walks and bounded index reads protect admission.
Ambient status exposes configured/error state, never source text or credentials.
The thirty-day selected-original policy is unchanged.

Originals use `selected-meeting-original` with explicit source provenance.
`AudioHubSelectedMeetingAdmission` accepts only caller-supplied selected index
rows and never discovers or backfills meeting directories. Its source reference
is `clawgate:meeting:<meeting-id>:audio:<index-row-id>`; row attributes plus the
verified original hash/length define the immutable revision. Index reorder or
unrelated append replays the first envelope and native ID. Unknown row clocks
are durable excluded gaps, never processing-time timestamps.
Metadata/control byte budgets remain mandatory manifest fields and must match
the approved values. Installing a manifest is a separate activation step after
source/mirror checkpoint agreement; source compilation is not that agreement. Missing-source gaps do not authorize file restoration
or retention extension. Helper crash proofs are not natural source-to-Hub
delivery or consumer acceptance.

Native start requires a source-verified and Hub-verified baseline. Mirror final
checkpoints are separately agreed after native consumer acceptance; never infer
either boundary from timestamps or record counts.
Historical mirror data is not rewritten or deleted. The mirror owner stops its
route only after source ACK, MCP read and required consumer acceptance. No helper
enables a background scan or delivery route merely by being constructed.

## Unregistered raw sessions

When the first registration of a raw session fails (runtime absent, control
store full or failing, or a non-empty unregistered file), local persistence
continues and the session directory gets a body-free `hub-raw-gap.json`
(`version`, `sessionID`, `reason`, `recordedAt`). A full journal is recorded as
`registration_capacityExceeded`. The first reason wins. It is
independent of the control store, never retries, backfills or uploads, and
marks the session as not covered by the native producer. If the marker cannot
be saved (including when an existing marker is corrupt or belongs to another
session), the save returns non-success and the controller emits only a
body-free diagnostic; local raw persistence still continues.
