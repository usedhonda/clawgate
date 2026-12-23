import Foundation
import Darwin
import CryptoKit

/// Inactive source-admission journal and explicit scanner checkpoint.
/// Not a delivery ACK. Staged source bytes consume this same control budget.
/// A caller must supply a separately agreed control budget before using it.
final class AudioHubControlStore {
    struct Checkpoint: Codable, Equatable {
        let sourceRecordRef: String
        let revisionRef: String
        let disposition: String
        let externalID: String?
        let reason: String?
        let coverage: String?
    }

    enum Failure: Error, Equatable {
        case invalidBudget, invalidState, capacityExceeded, storageFailed, wrongSource, staleWriter
    }

    struct Scan: Codable, Equatable {
        let initial: AudioHubRawTranscriptReader.Checkpoint
        var cursor: AudioHubRawTranscriptReader.Checkpoint
        var staged: AudioHubRawTranscriptReader.ReadResult?
    }

    /// Immutable, explicit selected-meeting intent. The registration is
    /// durable before any index/outbox admission and is never replaced by a
    /// later revision. The index is frozen by hash only: every recording of a
    /// meeting has its own registration, so keeping the index bytes in each one
    /// grew with the square of the meeting length and filled the journal.
    struct SelectedRegistration: Codable, Equatable {
        let meetingID: String
        let indexSHA256: String
        let assets: [AudioHubSelectedMeetingAdmission.ManifestAsset]
    }

    /// Version 1 journals hold the whole index in each registration.
    private struct LegacySelectedRegistration: Codable {
        let meetingID: String
        let indexData: Data
        let assets: [AudioHubSelectedMeetingAdmission.ManifestAsset]
    }

    /// Body-free observation when no new asset could be registered. Hashes
    /// identify the supplied index/row, not unread original bytes. Historical
    /// coverage may retain its already verified reference without upload intent.
    struct SelectedRegistrationFailure: Codable, Equatable {
        let meetingID: String
        let indexSHA256: String
        let rowSHA256: String
        let reason: String
        let knownOriginal: AudioHubOutbox.OriginalReference?
    }

    struct Upload: Codable, Equatable {
        let sourceRecordRef: String
        let revision: String
        let bodySHA256: String
        let original: AudioHubOutbox.OriginalReference
        let pipeline: String
        var uploadID: String?
        var offset: Int64
        var finalized: Bool
        var binding: HubAudioAdmission.Binding?
        var gapReason: String?
        var gapCoverage: String?
    }

    private typealias State = Journal<SelectedRegistration>

    private struct Journal<Registration: Codable>: Codable {
        let version: Int
        let sourceUUID: String
        var checkpoints: [Checkpoint]
        var scans: [String: Scan]?
        var uploads: [String: Upload]?
        var selectedRegistrations: [String: Registration]?
        var selectedGapReasons: [String: String]?
        var selectedRegistrationFailures: [String: SelectedRegistrationFailure]?
    }

    static let coveredByMirror = "covered_by_mirror"

    private let stateURL: URL
    private let maxControlBytes: Int
    private let lock = NSLock()
    private var state: State
    private var storageFailed = false
    private var persistedHash: String?

    init(directory: URL, sourceUUID: String, maxControlBytes: Int) throws {
        guard maxControlBytes > 0, maxControlBytes < Int.max else { throw Failure.invalidBudget }
        guard UUID(uuidString: sourceUUID)?.uuidString.lowercased() == sourceUUID else { throw Failure.wrongSource }
        self.maxControlBytes = maxControlBytes
        stateURL = directory.appendingPathComponent("control.json")
        state = State(version: 2, sourceUUID: sourceUUID, checkpoints: [], scans: nil, uploads: nil,
                      selectedRegistrations: nil, selectedGapReasons: nil)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var directoryInfo = stat()
        guard lstat(directory.path, &directoryInfo) == 0, directoryInfo.st_mode & S_IFMT == S_IFDIR,
              directoryInfo.st_uid == getuid(), chmod(directory.path, 0o700) == 0 else { throw Failure.invalidState }
        let descriptor = open(stateURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if descriptor >= 0 {
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_mode & 0o777 == 0o600,
                  info.st_size <= maxControlBytes else { throw Failure.invalidState }
            let data = try file.read(upToCount: maxControlBytes + 1) ?? Data()
            guard data.count <= maxControlBytes, let version = Self.version(of: data) else { throw Failure.invalidState }
            let loaded = version == 1 ? try Self.migrated(data) : try? JSONDecoder().decode(State.self, from: data)
            guard let loaded, loaded.version == 2, loaded.sourceUUID == sourceUUID,
                  Self.valid(loaded) else { throw Failure.invalidState }
            state = loaded
            persistedHash = Self.hash(data)
            // Journals written before compaction existed can sit at the cap.
            let compacted = Self.compacted(loaded)
            if version == 1 || compacted.checkpoints.count != loaded.checkpoints.count { try replace(compacted) }
        } else {
            guard errno == ENOENT else { throw Failure.invalidState }
            try persist(try encode(state))
        }
    }

    private static func version(of data: Data) -> Int? {
        struct Header: Decodable { let version: Int }
        return (try? JSONDecoder().decode(Header.self, from: data))?.version
    }

    /// Replace the index bytes of each version 1 registration by their hash.
    /// Every registration and its gap observation is kept, under the identity
    /// of the new form.
    ///
    /// A registration still waiting in such a journal was stranded when it
    /// filled up. The historical mirror has delivered those recordings since,
    /// and the Hub would date and transcribe a late second copy as a new one,
    /// so they are closed as covered instead of being sent after the fact.
    private static func migrated(_ data: Data) throws -> State {
        guard let old = try? JSONDecoder().decode(Journal<LegacySelectedRegistration>.self, from: data) else {
            throw Failure.invalidState
        }
        var registrations: [String: SelectedRegistration] = [:]
        var gaps: [String: String] = [:]
        var checkpoints = old.checkpoints
        for (key, legacy) in old.selectedRegistrations ?? [:] {
            guard try identity(of: legacy) == key,
                  let rows = try? JSONDecoder().decode([MeetingAudioArchive.Chunk].self, from: legacy.indexData),
                  legacy.assets.allSatisfy({ rows.contains($0.row) }) else { throw Failure.invalidState }
            let registration = SelectedRegistration(meetingID: legacy.meetingID, indexSHA256: hash(legacy.indexData),
                                                    assets: legacy.assets)
            let newKey = try identity(of: registration)
            registrations[newKey] = registration
            gaps[newKey] = old.selectedGapReasons?[key]
            guard gaps[newKey] == nil else { continue }
            for asset in legacy.assets.map(\.asset) where !AudioHubSelectedMeetingAdmission.isAdmitted(
                meetingID: legacy.meetingID, asset: asset, checkpoints: checkpoints) {
                checkpoints.append(.init(
                    sourceRecordRef: AudioHubSelectedMeetingAdmission.sourceRef(meetingID: legacy.meetingID, rowID: asset.row.id),
                    revisionRef: AudioHubSelectedMeetingAdmission.revision(for: asset),
                    disposition: "excluded", externalID: nil, reason: coveredByMirror, coverage: "excluded"))
            }
        }
        guard registrations.count == (old.selectedRegistrations ?? [:]).count,
              gaps.count == (old.selectedGapReasons ?? [:]).count else { throw Failure.invalidState }
        return State(version: 2, sourceUUID: old.sourceUUID, checkpoints: checkpoints, scans: old.scans,
                     uploads: old.uploads,
                     selectedRegistrations: old.selectedRegistrations == nil ? nil : registrations,
                     selectedGapReasons: old.selectedGapReasons == nil ? nil : gaps,
                     selectedRegistrationFailures: old.selectedRegistrationFailures)
    }

    /// No default start position or implicit backfill. Reopen must name the
    /// identical initial boundary; the persisted cursor takes precedence.
    func startScan(sessionID: String, initial: AudioHubRawTranscriptReader.Checkpoint) throws {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        guard Self.validCursor(initial), Self.validSession(sessionID) else { throw Failure.invalidState }
        if let existing = state.scans?[sessionID] {
            guard existing.initial == initial else { throw Failure.invalidState }
            return
        }
        var candidate = state
        var scans = candidate.scans ?? [:]
        scans[sessionID] = Scan(initial: initial, cursor: initial, staged: nil)
        candidate.scans = scans
        try replace(candidate)
    }

    func scan(sessionID: String) throws -> Scan {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        guard let scan = state.scans?[sessionID] else { throw Failure.invalidState }
        return scan
    }

    /// All persisted scanner state, including the initial and current cursor.
    func registeredScans() throws -> [String: Scan] {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        return state.scans ?? [:]
    }

    /// The reader has verified volume/inode/boundary and historical content.
    /// Persist only identity metadata: never move or reset the durable cursor.
    func reconcileCursor(sessionID: String, expected: AudioHubRawTranscriptReader.Checkpoint,
                         replacement: AudioHubRawTranscriptReader.Checkpoint) throws {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        guard var scan = state.scans?[sessionID], scan.cursor == expected, scan.staged == nil,
              replacement.offset == expected.offset, replacement.physicalLine == expected.physicalLine,
              replacement.snapshot?.inode == expected.snapshot?.inode,
              let volume = replacement.snapshot?.volumeUUID, UUID(uuidString: volume) != nil,
              expected.snapshot?.volumeUUID.map({ $0.lowercased() == volume.lowercased() }) ?? true,
              expected.previousLineSHA256 == nil || replacement.previousLineSHA256 == expected.previousLineSHA256,
              replacement.snapshot!.length >= expected.snapshot!.length else { throw Failure.invalidState }
        scan.cursor = replacement
        guard Self.validScan(scan) else { throw Failure.invalidState }
        var candidate = state; candidate.scans?[sessionID] = scan
        try replace(candidate)
    }

    /// Persist a frozen selected-meeting intent. The exact sorted JSON bytes
    /// define its identity, so identical retries are idempotent while later
    /// revisions remain available under distinct identities.
    func registerSelected(_ registration: SelectedRegistration) throws {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed, Self.validSelectedRegistration(registration) else { throw Failure.invalidState }
        let identity = try Self.identity(of: registration)
        if let existing = state.selectedRegistrations?[identity] {
            guard existing == registration else { throw Failure.invalidState }
            return
        }
        var candidate = state
        var registrations = candidate.selectedRegistrations ?? [:]
        registrations[identity] = registration
        candidate.selectedRegistrations = registrations
        guard Self.valid(candidate) else { throw Failure.invalidState }
        try replace(candidate)
    }

    func selectedRegistrations() throws -> [SelectedRegistration] {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        let registrations = state.selectedRegistrations ?? [:]
        return try registrations.keys.sorted().map {
            guard let registration = registrations[$0] else { throw Failure.invalidState }
            return registration
        }
    }

    /// Record a body-free source gap observed after the frozen index intent
    /// was committed but before outbox admission. This never creates an ACK,
    /// checkpoint, or scan advancement. The first observed reason wins.
    func recordSelectedGap(registration: SelectedRegistration, reason: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed,
              reason == "source_original_missing" || reason == "source_original_changed",
              Self.validSelectedRegistration(registration),
              let identity = try? Self.identity(of: registration),
              state.selectedRegistrations?[identity] == registration else { throw Failure.invalidState }
        if state.selectedGapReasons?[identity] != nil { return }
        var candidate = state
        var gaps = candidate.selectedGapReasons ?? [:]
        gaps[identity] = reason
        candidate.selectedGapReasons = gaps
        guard Self.valid(candidate) else { throw Failure.invalidState }
        try replace(candidate)
    }

    func selectedGapReasons() throws -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        return state.selectedGapReasons ?? [:]
    }

    func recordSelectedRegistrationFailure(_ failure: SelectedRegistrationFailure) throws {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        guard Self.validSelectedFailure(failure) else { throw Failure.invalidState }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        // Reason/index changes must not multiply an observation for the same row.
        let identity = Self.hash(try encoder.encode([failure.meetingID, failure.rowSHA256]))
        if state.selectedRegistrationFailures?[identity] != nil { return }
        var candidate = state
        var failures = candidate.selectedRegistrationFailures ?? [:]
        failures[identity] = failure
        candidate.selectedRegistrationFailures = failures
        try replace(candidate)
    }

    func selectedRegistrationFailures() throws -> [SelectedRegistrationFailure] {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        return (state.selectedRegistrationFailures ?? [:]).sorted { $0.key < $1.key }.map(\.value)
    }

    /// Drop the registration, checkpoint and upload of each delivered recording
    /// that ended before `cutoff` and whose meeting audio is gone. Until then
    /// they stop the recording from being sent again under a new identity;
    /// afterwards no copy is left to send, and keeping them fills the journal.
    ///
    /// Delivered means a saved receipt binding with nothing left in the queue,
    /// or covered by the mirror. Gaps, exclusions and undelivered recordings are
    /// the only trace of missing coverage, so they stay.
    @discardableResult
    func removeDelivered(endedBefore cutoff: Double, outbox: AudioHubOutbox,
                         audioIsGone: (String) -> Bool) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        guard outbox.sourceUUID == state.sourceUUID else { throw Failure.wrongSource }
        let registrations = state.selectedRegistrations ?? [:]
        var gone: [String: Bool] = [:]
        let expired = registrations.filter { key, registration in
            guard state.selectedGapReasons?[key] == nil,
                  registration.assets.allSatisfy({ $0.row.endedAt < cutoff }) else { return false }
            let known = gone[registration.meetingID] ?? audioIsGone(registration.meetingID)
            gone[registration.meetingID] = known
            return known
        }
        guard !expired.isEmpty else { return 0 }

        func externalID(_ checkpoint: Checkpoint) -> String {
            AudioHubOutbox.externalID(sourceUUID: state.sourceUUID, sourceRecordRef: checkpoint.sourceRecordRef,
                                      revision: checkpoint.revisionRef)
        }
        func externalIDs(_ registration: SelectedRegistration) -> [String] {
            registration.assets.map(\.asset).map {
                AudioHubOutbox.externalID(sourceUUID: state.sourceUUID,
                    sourceRecordRef: AudioHubSelectedMeetingAdmission.sourceRef(meetingID: registration.meetingID, rowID: $0.row.id),
                    revision: AudioHubSelectedMeetingAdmission.revision(for: $0))
            }
        }
        let pending = Set(try outbox.pending(limit: Int.max).map(\.externalID))
        let delivered = Set(state.checkpoints.compactMap { checkpoint -> String? in
            let id = externalID(checkpoint)
            if checkpoint.reason == Self.coveredByMirror { return id }
            return state.uploads?[id]?.binding != nil && !pending.contains(id) ? id : nil
        })
        let removed = expired.filter { externalIDs($0.value).allSatisfy(delivered.contains) }
        guard !removed.isEmpty else { return 0 }
        let kept = registrations.filter { removed[$0.key] == nil }
        // One recording can be registered under two indexes. Without its
        // checkpoint a remaining registration would wait for it again.
        let dropped = Set(removed.values.flatMap(externalIDs)).subtracting(kept.values.flatMap(externalIDs))
        var candidate = state
        candidate.selectedRegistrations = kept
        candidate.checkpoints.removeAll { dropped.contains(externalID($0)) }
        candidate.uploads = candidate.uploads?.filter { !dropped.contains($0.key) }
        guard Self.valid(candidate) else { throw Failure.invalidState }
        try replace(candidate)
        return removed.count
    }

    /// Freeze the exact first-read bytes before queue/journal admission.
    func stage(sessionID: String, expected: AudioHubRawTranscriptReader.Checkpoint,
               line: AudioHubRawTranscriptReader.ReadResult) throws {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        guard var scan = state.scans?[sessionID], scan.cursor == expected else { throw Failure.invalidState }
        if let existing = scan.staged {
            guard existing == line else { throw Failure.invalidState }
            return
        }
        scan.staged = line
        guard Self.validScan(scan) else { throw Failure.invalidState }
        var candidate = state; candidate.scans?[sessionID] = scan
        try replace(candidate)
    }

    /// Admission may already have committed before a crash. A saved journal
    /// entry, including an excluded clock gap, is mandatory before advancing.
    func advance(sessionID: String, expectedLine: AudioHubRawTranscriptReader.ReadResult,
                 checkpoint: Checkpoint) throws {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        guard var scan = state.scans?[sessionID], scan.staged == expectedLine,
              state.checkpoints.contains(checkpoint) else { throw Failure.invalidState }
        let prepared = try AudioHubTranscriptWire.prepare(raw: expectedLine.rawLine,
            sourceSessionID: sessionID, line: Int(expectedLine.physicalLine))
        guard checkpoint.sourceRecordRef == prepared.sourceRecordRef,
              checkpoint.revisionRef == prepared.revisionRef else { throw Failure.invalidState }
        scan.cursor = .init(offset: expectedLine.nextOffset, physicalLine: expectedLine.nextPhysicalLine,
                            snapshot: expectedLine.snapshot, previousLineSHA256: Self.hash(expectedLine.rawLine))
        scan.staged = nil
        var candidate = state; candidate.scans?[sessionID] = scan
        try replace(Self.compacted(candidate))
    }

    /// A transcript line's checkpoint is needed only until its session cursor
    /// has moved past it: replay starts at the cursor, and the scanner's proof
    /// reads the line at the cursor itself. Older lines are already queued or
    /// excluded, and the Hub deduplicates by external ID, so keeping them only
    /// grows the journal until it reaches its byte cap and blocks all new audio.
    static func compactedCheckpoints(_ checkpoints: [Checkpoint],
                                     cursors: [String: UInt64]) -> [Checkpoint] {
        checkpoints.filter { checkpoint in
            let ref = checkpoint.sourceRecordRef
            guard ref.hasPrefix("clawgate:session:"),
                  let rawRange = ref.range(of: ":raw:", options: .backwards),
                  let line = UInt64(ref[rawRange.upperBound...]) else { return true }
            let sessionID = String(ref[ref.index(ref.startIndex, offsetBy: 17)..<rawRange.lowerBound])
            guard let cursor = cursors[sessionID] else { return true }
            return line >= cursor
        }
    }

    private static func compacted(_ value: State) -> State {
        var result = value
        let cursors = (value.scans ?? [:]).mapValues { $0.cursor.physicalLine }
        result.checkpoints = compactedCheckpoints(value.checkpoints, cursors: cursors)
        return result
    }

    private func replace(_ candidate: State) throws {
        let data = try encode(candidate)
        do { try persist(data) } catch { storageFailed = true; throw error }
        state = candidate
    }

    /// This is upload progress, not event delivery. The caller's control cap
    /// includes these records; no separate or unbounded progress file exists.
    func startUpload(record: AudioHubOutbox.PendingRecord, pipeline: String) throws -> Upload {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        guard let original = record.original, original.byteLength > 0, !pipeline.isEmpty,
              Self.hash(record.envelope) == record.bodySHA256,
              AudioHubOutbox.externalID(sourceUUID: state.sourceUUID, sourceRecordRef: record.sourceRecordRef,
                                       revision: record.revision) == record.externalID else { throw Failure.invalidState }
        if let old = state.uploads?[record.externalID] {
            guard old.sourceRecordRef == record.sourceRecordRef, old.revision == record.revision,
                  old.bodySHA256 == record.bodySHA256, old.original == original,
                  old.pipeline == pipeline else { throw Failure.invalidState }
            return old
        }
        let upload = Upload(sourceRecordRef: record.sourceRecordRef, revision: record.revision,
            bodySHA256: record.bodySHA256, original: original, pipeline: pipeline,
            uploadID: nil, offset: 0, finalized: false, binding: nil, gapReason: nil)
        var candidate = state; var uploads = candidate.uploads ?? [:]
        uploads[record.externalID] = upload; candidate.uploads = uploads
        guard Self.valid(candidate) else { throw Failure.invalidState }
        try replace(candidate)
        return upload
    }

    func upload(externalID: String) throws -> Upload? {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        return state.uploads?[externalID]
    }

    func updateUpload(externalID: String, expected: Upload, uploadID: String? = nil,
                      offset: Int64? = nil, finalized: Bool = false,
                      binding: HubAudioAdmission.Binding? = nil, missing: Bool = false,
                      changed: Bool = false) throws -> Upload {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        guard var upload = state.uploads?[externalID], upload == expected else { throw Failure.invalidState }
        if let uploadID {
            guard upload.uploadID == nil || upload.uploadID == uploadID else { throw Failure.invalidState }
            upload.uploadID = uploadID
        }
        if let offset {
            guard offset >= upload.offset, offset <= upload.original.byteLength else { throw Failure.invalidState }
            upload.offset = offset
        }
        if finalized { upload.finalized = true }
        if let binding {
            guard upload.finalized, upload.binding == nil || upload.binding == binding else { throw Failure.invalidState }
            upload.binding = binding
        }
        if missing { upload.gapReason = "source_original_missing"; upload.gapCoverage = "excluded" }
        if changed { upload.gapReason = "source_original_changed"; upload.gapCoverage = "excluded" }
        // A gap found again on every attempt must not rewrite the journal.
        if upload == expected { return upload }
        var candidate = state; candidate.uploads?[externalID] = upload
        guard Self.valid(candidate) else { throw Failure.invalidState }
        try replace(candidate)
        return upload
    }

    func checkpoints() throws -> [Checkpoint] {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        return state.checkpoints
    }

    /// Admit an immutable selected-original envelope after queue persistence.
    /// Replay reuses an existing pending record (queue-before-journal crash) or
    /// the existing journal checkpoint without rebuilding bytes.
    @discardableResult
    func admitOriginal(sourceRecordRef: String, revision: String, original: AudioHubOutbox.OriginalReference,
                       into outbox: AudioHubOutbox,
                       make: (String, String) throws -> Data) throws -> Checkpoint {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed, !sourceRecordRef.isEmpty, !revision.isEmpty,
              outbox.sourceUUID == state.sourceUUID else { throw Failure.invalidState }
        if let existing = state.checkpoints.first(where: { $0.sourceRecordRef == sourceRecordRef && $0.revisionRef == revision }) {
            return existing
        }
        let externalID = AudioHubOutbox.externalID(sourceUUID: state.sourceUUID,
                                                   sourceRecordRef: sourceRecordRef, revision: revision)
        let existing = try outbox.pending(limit: Int.max).first(where: { $0.externalID == externalID })
        if let existing {
            guard existing.sourceRecordRef == sourceRecordRef, existing.revision == revision,
                  existing.original == original else { throw Failure.invalidState }
        }
        let checkpoint = Checkpoint(sourceRecordRef: sourceRecordRef, revisionRef: revision,
                                    disposition: "enqueued", externalID: externalID, reason: nil, coverage: nil)
        var candidate = state; candidate.checkpoints.append(checkpoint)
        guard Self.valid(candidate) else { throw Failure.invalidState }
        let encoded = try encode(candidate)
        if existing == nil {
            _ = try outbox.enqueue(sourceRecordRef: sourceRecordRef, revision: revision, original: original, make: make)
        }
        do { try persist(encoded) } catch { storageFailed = true; throw error }
        state = candidate
        return checkpoint
    }

    @discardableResult
    func excludeOriginal(sourceRecordRef: String, revision: String) throws -> Checkpoint {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed, !sourceRecordRef.isEmpty, !revision.isEmpty else { throw Failure.invalidState }
        if let existing = state.checkpoints.first(where: { $0.sourceRecordRef == sourceRecordRef && $0.revisionRef == revision }) { return existing }
        let checkpoint = Checkpoint(sourceRecordRef: sourceRecordRef, revisionRef: revision,
                                    disposition: "excluded", externalID: nil,
                                    reason: "source_clock_unknown", coverage: "excluded")
        var candidate = state; candidate.checkpoints.append(checkpoint)
        guard Self.valid(candidate) else { throw Failure.invalidState }
        do { try persist(try encode(candidate)) } catch { storageFailed = true; throw error }
        state = candidate
        return checkpoint
    }

    /// Persist a clock gap, or enqueue immutable bytes before recording admission.
    /// Replay after queue-commit/journal-failure uses the same source/revision ID.
    /// No scan offset is advanced and no item is marked delivered by this helper.
    @discardableResult
    func admit(_ prepared: AudioHubTranscriptWire.PreparedRecord, into outbox: AudioHubOutbox) throws -> Checkpoint {
        lock.lock(); defer { lock.unlock() }
        guard !storageFailed else { throw Failure.storageFailed }
        guard outbox.sourceUUID == state.sourceUUID else { throw Failure.wrongSource }
        if let existing = state.checkpoints.first(where: {
            $0.sourceRecordRef == prepared.sourceRecordRef && $0.revisionRef == prepared.revisionRef
        }) { return existing }

        let externalID = AudioHubOutbox.externalID(sourceUUID: state.sourceUUID,
                                                   sourceRecordRef: prepared.sourceRecordRef, revision: prepared.revisionRef)
        let checkpoint = Checkpoint(sourceRecordRef: prepared.sourceRecordRef, revisionRef: prepared.revisionRef,
                                    disposition: prepared.isGap ? "excluded" : "enqueued",
                                    externalID: prepared.isGap ? nil : externalID,
                                    reason: prepared.isGap ? "source_clock_unknown" : nil,
                                    coverage: prepared.isGap ? "excluded" : nil)
        var candidate = state
        candidate.checkpoints.append(checkpoint)
        // Refuse a full journal before admitting any new outbound bytes.
        let encoded = try encode(candidate)
        if !prepared.isGap {
            _ = try outbox.enqueue(sourceRecordRef: prepared.sourceRecordRef, revision: prepared.revisionRef) { source, id in
                guard let envelope = try prepared.envelope(sourceUUID: source, externalID: id) else { throw Failure.invalidState }
                return envelope
            }
        }
        do { try persist(encoded) }
        catch { storageFailed = true; throw error }
        state = candidate
        return checkpoint
    }

    private func encode(_ value: State) throws -> Data {
        let encoded = try JSONEncoder().encode(value)
        guard encoded.count <= maxControlBytes else { throw Failure.capacityExceeded }
        return encoded
    }

    private static func valid(_ value: State) -> Bool {
        guard (value.scans ?? [:]).allSatisfy({ validSession($0.key) && validScan($0.value) }) else { return false }
        guard (value.selectedRegistrations ?? [:]).allSatisfy({ key, registration in
            guard let expected = try? identity(of: registration), expected == key else { return false }
            return validSelectedRegistration(registration)
        }) else { return false }
        guard (value.selectedGapReasons ?? [:]).allSatisfy({ key, reason in
            (value.selectedRegistrations ?? [:])[key] != nil &&
            (reason == "source_original_missing" || reason == "source_original_changed")
        }) else { return false }
        guard (value.selectedRegistrationFailures ?? [:]).allSatisfy({ key, failure in
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            guard let bytes = try? encoder.encode([failure.meetingID, failure.rowSHA256]) else { return false }
            return key == hash(bytes) && validSelectedFailure(failure)
        }) else { return false }
        for (id, u) in value.uploads ?? [:] {
            guard !u.sourceRecordRef.isEmpty, !u.revision.isEmpty, !u.pipeline.isEmpty,
                  u.bodySHA256.count == 64, u.bodySHA256.allSatisfy({ $0.isHexDigit }),
                  u.original.byteLength > 0,
                  (try? AudioHubOutbox.OriginalReference(sourceRelativePath: u.original.sourceRelativePath,
                      sha256: u.original.sha256, byteLength: u.original.byteLength)) == u.original,
                  AudioHubOutbox.externalID(sourceUUID: value.sourceUUID, sourceRecordRef: u.sourceRecordRef,
                                           revision: u.revision) == id,
                  u.offset >= 0, u.offset <= u.original.byteLength,
                  (u.gapReason == nil && u.gapCoverage == nil) ||
                    ((u.gapReason == "source_original_missing" || u.gapReason == "source_original_changed") &&
                     u.gapCoverage == "excluded") else { return false }
            if let uploadID = u.uploadID {
                guard UUID(uuidString: uploadID)?.uuidString.lowercased() == uploadID else { return false }
            } else if u.offset != 0 || u.finalized { return false }
            if u.finalized && u.offset != u.original.byteLength { return false }
            if let binding = u.binding {
                guard u.finalized, UUID(uuidString: binding.eventID)?.uuidString.lowercased() == binding.eventID,
                      let job = binding.jobID, UUID(uuidString: job)?.uuidString.lowercased() == job,
                      binding.pipelineVersion == u.pipeline else { return false }
            }
        }
        var ids = Set<String>()
        for checkpoint in value.checkpoints {
            guard !checkpoint.sourceRecordRef.isEmpty,
                  checkpoint.revisionRef.hasPrefix("sha256:"), checkpoint.revisionRef.count == 71,
                  checkpoint.revisionRef.dropFirst(7).allSatisfy({ $0.isHexDigit }) else { return false }
            let id = AudioHubOutbox.externalID(sourceUUID: value.sourceUUID,
                                               sourceRecordRef: checkpoint.sourceRecordRef, revision: checkpoint.revisionRef)
            guard ids.insert(id).inserted else { return false }
            switch checkpoint.disposition {
            case "enqueued":
                guard checkpoint.externalID == id, checkpoint.reason == nil, checkpoint.coverage == nil else { return false }
            case "excluded":
                guard checkpoint.externalID == nil,
                      checkpoint.reason == "source_clock_unknown" || checkpoint.reason == coveredByMirror,
                      checkpoint.coverage == "excluded" else { return false }
            default: return false
            }
        }
        return true
    }

    private static func validSelectedFailure(_ failure: SelectedRegistrationFailure) -> Bool {
        guard validSession(failure.meetingID),
              [failure.indexSHA256, failure.rowSHA256].allSatisfy({
                  $0.count == 64 && $0.allSatisfy({ "0123456789abcdef".contains($0) })
              }), ["source_original_missing", "source_original_changed", "source_original_unsafe",
                   "source_original_read_failed", "selected_registration_failed"].contains(failure.reason) else { return false }
        guard let original = failure.knownOriginal else { return true }
        return original.sourceRelativePath.hasPrefix("meetings/\(failure.meetingID)/audio/") &&
            original.byteLength > 0 &&
            (try? AudioHubOutbox.OriginalReference(sourceRelativePath: original.sourceRelativePath,
                sha256: original.sha256, byteLength: original.byteLength)) == original
    }

    private static func validSelectedRegistration(_ registration: SelectedRegistration) -> Bool {
        guard validSession(registration.meetingID), registration.indexSHA256.count == 64,
              registration.indexSHA256.allSatisfy({ "0123456789abcdef".contains($0) }),
              !registration.assets.isEmpty else { return false }
        var assetIDs = Set<String>()
        for asset in registration.assets {
            guard assetIDs.insert(asset.row.id).inserted,
                  validSession(asset.row.id), validSession(asset.row.fileName),
                  asset.original.sourceRelativePath == "meetings/\(registration.meetingID)/audio/\(asset.row.fileName)",
                  (try? AudioHubOutbox.OriginalReference(sourceRelativePath: asset.original.sourceRelativePath,
                      sha256: asset.original.sha256, byteLength: asset.original.byteLength)) == asset.original,
                  asset.original.byteLength > 0 else { return false }
        }
        return true
    }

    private static func identity<Registration: Encodable>(of registration: Registration) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(registration)
        return hash(bytes)
    }

    private static func validSession(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.unicodeScalars.contains {
            $0 == "/" || $0 == "\\" || $0 == ":" || CharacterSet.controlCharacters.contains($0)
        }
    }

    private static func validCursor(_ value: AudioHubRawTranscriptReader.Checkpoint) -> Bool {
        guard let snapshot = value.snapshot, snapshot.length <= UInt64(Int64.max),
              value.offset <= snapshot.length, value.physicalLine < UInt64(Int.max) else { return false }
        if let volume = snapshot.volumeUUID, UUID(uuidString: volume) == nil { return false }
        if let anchor = value.previousLineSHA256,
           value.offset == 0 || anchor.count != 64 || !anchor.allSatisfy({ "0123456789abcdef".contains($0) }) {
            return false
        }
        return value.offset == 0 ? value.physicalLine == 0 : value.physicalLine > 0 && value.physicalLine <= value.offset
    }

    private static func validScan(_ scan: Scan) -> Bool {
        guard validCursor(scan.initial), validCursor(scan.cursor),
              scan.cursor.offset >= scan.initial.offset,
              scan.cursor.physicalLine >= scan.initial.physicalLine,
              sameFile(scan.initial.snapshot!, scan.cursor.snapshot!, legacyInitial: true),
              scan.cursor.snapshot?.inode == scan.initial.snapshot?.inode else { return false }
        guard let line = scan.staged else { return true }
        return !line.rawLine.isEmpty && line.rawLine.last == 0x0A &&
            line.rawLine.dropLast().contains(0x0A) == false &&
            line.physicalLine == scan.cursor.physicalLine + 1 &&
            line.nextPhysicalLine == line.physicalLine && line.physicalLine < UInt64(Int.max) &&
            line.nextOffset > scan.cursor.offset &&
            line.nextOffset - scan.cursor.offset == UInt64(line.rawLine.count) &&
            line.nextOffset <= line.snapshot.length && line.snapshot.length <= UInt64(Int64.max) &&
            line.snapshot.length >= (scan.cursor.snapshot?.length ?? 0) &&
            sameFile(line.snapshot, scan.cursor.snapshot!)
    }

    private static func sameFile(_ a: AudioHubRawTranscriptReader.Snapshot,
                                 _ b: AudioHubRawTranscriptReader.Snapshot, legacyInitial: Bool = false) -> Bool {
        guard a.inode == b.inode else { return false }
        if let volume = a.volumeUUID, let other = b.volumeUUID { return volume.lowercased() == other.lowercased() }
        // The immutable registration boundary stays byte-for-byte unchanged.
        // Only reconcileCursor can bridge its legacy identity to a verified UUID.
        if legacyInitial, a.volumeUUID == nil, b.volumeUUID != nil { return true }
        return a.device == b.device
    }

    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func persist(_ data: Data) throws {
        let lockURL = stateURL.deletingLastPathComponent().appendingPathComponent(".control.lock")
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Failure.storageFailed }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o600,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.storageFailed }
        defer { flock(fd, LOCK_UN) }
        let currentFD = open(stateURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        var currentHash: String?
        if currentFD >= 0 {
            let current = FileHandle(fileDescriptor: currentFD, closeOnDealloc: true)
            defer { try? current.close() }
            guard fstat(currentFD, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_mode & 0o777 == 0o600,
                  info.st_size <= maxControlBytes else { throw Failure.invalidState }
            let bytes = try current.read(upToCount: maxControlBytes + 1) ?? Data()
            guard bytes.count <= maxControlBytes else { throw Failure.invalidState }
            currentHash = Self.hash(bytes)
        } else if errno != ENOENT { throw Failure.storageFailed }
        guard currentHash == persistedHash else { throw Failure.staleWriter }
        let temporary = stateURL.deletingLastPathComponent().appendingPathComponent(".control-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Failure.storageFailed }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close(); try? FileManager.default.removeItem(at: temporary) }
        try file.write(contentsOf: data)
        guard fsync(descriptor) == 0, rename(temporary.path, stateURL.path) == 0 else { throw Failure.storageFailed }
        let directory = open(stateURL.deletingLastPathComponent().path, O_RDONLY)
        guard directory >= 0 else { throw Failure.storageFailed }
        defer { close(directory) }
        guard fsync(directory) == 0 else { throw Failure.storageFailed }
        persistedHash = Self.hash(data)
    }
}
