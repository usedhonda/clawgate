import CryptoKit
import Foundation
import XCTest
@testable import ClawGate

final class AudioHubSourceRegistrationTests: XCTestCase {
    private let source = "00000000-0000-4000-8000-000000000001"

    private func row(_ id: String, fileName: String = "clip.m4a") -> MeetingAudioArchive.Chunk {
        MeetingAudioArchive.Chunk(id: id, source: "mic", startedAt: 1, endedAt: 2, fileName: fileName)
    }

    private func registration(id: String, bytes: Data, original: AudioHubOutbox.OriginalReference) throws -> AudioHubControlStore.SelectedRegistration {
        let item = row(id, fileName: URL(fileURLWithPath: original.sourceRelativePath).lastPathComponent)
        return .init(meetingID: "m1", indexSHA256: Self.hash(try JSONEncoder().encode([item])),
                     assets: [.init(row: item, original: original)])
    }

    func testSelectedRegistrationReopensAndDuplicateIsIdempotent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let controlURL = root.appendingPathComponent("control")
        let original = try AudioHubOutbox.OriginalReference(sourceRelativePath: "meetings/m1/audio/clip.m4a",
                                                              sha256: String(repeating: "a", count: 64), byteLength: 1)
        let value = try registration(id: "row-1", bytes: Data("x".utf8), original: original)
        let control = try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: 8_000)
        try control.registerSelected(value)
        try control.registerSelected(value)
        try control.recordSelectedGap(registration: value, reason: "source_original_missing")
        try control.recordSelectedGap(registration: value, reason: "source_original_changed") // first observation wins
        let reopened = try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: 8_000)
        XCTAssertEqual(try reopened.selectedRegistrations(), [value])
        XCTAssertEqual(try reopened.selectedGapReasons().count, 1)
        XCTAssertEqual(try reopened.selectedGapReasons().values.first, "source_original_missing")
    }

    func testSelectedGapRequiresRegisteredIntent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try AudioHubOutbox.OriginalReference(sourceRelativePath: "meetings/m1/audio/clip.m4a",
                                                              sha256: String(repeating: "a", count: 64), byteLength: 1)
        let value = try registration(id: "row-1", bytes: Data("x".utf8), original: original)
        let control = try AudioHubControlStore(directory: root.appendingPathComponent("control"), sourceUUID: source, maxControlBytes: 8_000)
        XCTAssertThrowsError(try control.recordSelectedGap(registration: value, reason: "source_original_missing")) {
            XCTAssertEqual($0 as? AudioHubControlStore.Failure, .invalidState)
        }
        XCTAssertThrowsError(try control.recordSelectedGap(registration: value, reason: "other")) {
            XCTAssertEqual($0 as? AudioHubControlStore.Failure, .invalidState)
        }
    }

    func testCapacityFailurePreservesExistingRegistration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let controlURL = root.appendingPathComponent("control")
        let original = try AudioHubOutbox.OriginalReference(sourceRelativePath: "meetings/m1/audio/clip.m4a",
                                                              sha256: String(repeating: "a", count: 64), byteLength: 1)
        let first = try registration(id: "row-1", bytes: Data("x".utf8), original: original)
        let control = try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: 1_200)
        try control.registerSelected(first)
        let huge = try registration(id: String(repeating: "r", count: 500), bytes: Data("x".utf8), original: original)
        XCTAssertThrowsError(try control.registerSelected(huge)) { XCTAssertEqual($0 as? AudioHubControlStore.Failure, .capacityExceeded) }
        XCTAssertEqual(try control.selectedRegistrations(), [first])
    }

    func testUnknownRowFailureIsBoundedBodyFreeAndDurable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let controlURL = root.appendingPathComponent("control")
        let failure = AudioHubControlStore.SelectedRegistrationFailure(meetingID: "m1",
            indexSHA256: String(repeating: "a", count: 64), rowSHA256: String(repeating: "b", count: 64),
            reason: "source_original_read_failed", knownOriginal: nil)
        let control = try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: 600)
        try control.recordSelectedRegistrationFailure(failure)
        try control.recordSelectedRegistrationFailure(failure)
        XCTAssertTrue(try control.selectedRegistrations().isEmpty)
        XCTAssertTrue(try control.checkpoints().isEmpty)
        let second = AudioHubControlStore.SelectedRegistrationFailure(meetingID: "m1",
            indexSHA256: failure.indexSHA256, rowSHA256: String(repeating: "c", count: 64),
            reason: "source_original_missing", knownOriginal: nil)
        XCTAssertThrowsError(try control.recordSelectedRegistrationFailure(second)) {
            XCTAssertEqual($0 as? AudioHubControlStore.Failure, .capacityExceeded)
        }
        let reopened = try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: 600)
        XCTAssertEqual(try reopened.selectedRegistrationFailures(), [failure])
    }

    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// The shape of the journal that filled up: `count` recordings of one
    /// meeting, each holding the whole meeting index. The first `admitted` ones
    /// were delivered before it was full.
    private func legacyJournal(count: Int, admitted: Int, gapAt: Int?, repeatedUnderOlderIndex: Int? = nil) throws
        -> (data: Data, rows: [MeetingAudioArchive.Chunk], index: Data) {
        struct Legacy: Encodable {
            let meetingID: String; let indexData: Data
            let assets: [AudioHubSelectedMeetingAdmission.ManifestAsset]
        }
        struct Journal: Encodable {
            let version = 1; let sourceUUID: String
            var checkpoints: [AudioHubControlStore.Checkpoint] = []
            var selectedRegistrations: [String: Legacy] = [:]
            var selectedGapReasons: [String: String] = [:]
        }
        let rows = (0..<count).map { row("row-\($0)", fileName: "clip-\($0).m4a") }
        let index = try JSONEncoder().encode(rows)
        let sorted = JSONEncoder(); sorted.outputFormatting = [.sortedKeys]
        var journal = Journal(sourceUUID: source)
        for (n, row) in rows.enumerated() {
            let original = try AudioHubOutbox.OriginalReference(sourceRelativePath: "meetings/m1/audio/\(row.fileName)",
                sha256: String(repeating: "a", count: 64), byteLength: 1)
            let entry = Legacy(meetingID: "m1", indexData: index, assets: [.init(row: row, original: original)])
            let key = Self.hash(try sorted.encode(entry))
            journal.selectedRegistrations[key] = entry
            if n == repeatedUnderOlderIndex {
                let older = Legacy(meetingID: "m1", indexData: try JSONEncoder().encode([row]), assets: entry.assets)
                journal.selectedRegistrations[Self.hash(try sorted.encode(older))] = older
            }
            if n == gapAt { journal.selectedGapReasons[key] = "source_original_missing" }
            guard n < admitted else { continue }
            let ref = AudioHubSelectedMeetingAdmission.sourceRef(meetingID: "m1", rowID: row.id)
            let revision = AudioHubSelectedMeetingAdmission.revision(for: .init(row: row, original: original))
            journal.checkpoints.append(.init(sourceRecordRef: ref, revisionRef: revision, disposition: "enqueued",
                externalID: AudioHubOutbox.externalID(sourceUUID: source, sourceRecordRef: ref, revision: revision),
                reason: nil, coverage: nil))
        }
        return (try JSONEncoder().encode(journal), rows, index)
    }

    func testFullLegacyJournalOpensSmallerKeepsEveryRegistrationAndAcceptsNewWrites() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let controlURL = root.appendingPathComponent("control"), file = controlURL.appendingPathComponent("control.json")
        try FileManager.default.createDirectory(at: controlURL, withIntermediateDirectories: true)
        let legacy = try legacyJournal(count: 60, admitted: 40, gapAt: 59)
        try legacy.data.write(to: file)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        // The cap leaves no room for a single further record in the old form.
        let cap = legacy.data.count + 100
        var control = try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: cap)
        XCTAssertLessThan(try Data(contentsOf: file).count, legacy.data.count / 4)

        control = try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: cap)
        let kept = try control.selectedRegistrations()
        XCTAssertEqual(Set(kept.flatMap { $0.assets.map(\.row.id) }), Set(legacy.rows.map(\.id)))
        XCTAssertEqual(kept.count, 60)
        XCTAssertEqual(Set(kept.map(\.indexSHA256)), [Self.hash(legacy.index)])
        XCTAssertEqual(Array(try control.selectedGapReasons().values), ["source_original_missing"])

        // Delivered rows keep their admission, stranded ones are closed as
        // covered, and the one with a gap observation still waits.
        let checkpoints = try control.checkpoints()
        XCTAssertEqual(checkpoints.filter { $0.disposition == "enqueued" }.count, 40)
        XCTAssertEqual(checkpoints.filter { $0.reason == AudioHubControlStore.coveredByMirror }.count, 19)
        let waiting = kept.filter { registration in
            registration.assets.contains { !AudioHubSelectedMeetingAdmission.isAdmitted(meetingID: "m1", asset: $0.asset, checkpoints: checkpoints) }
        }
        XCTAssertEqual(waiting.flatMap { $0.assets.map(\.row.id) }, ["row-59"])
        try control.recordSelectedGap(registration: XCTUnwrap(waiting.first), reason: "source_original_changed")

        let original = try AudioHubOutbox.OriginalReference(sourceRelativePath: "meetings/m1/audio/new.m4a",
                                                              sha256: String(repeating: "b", count: 64), byteLength: 1)
        try control.registerSelected(registration(id: "new", bytes: Data(), original: original))
        XCTAssertEqual(try control.selectedRegistrations().count, 61)
    }

    func testRecordingRegisteredUnderTwoLegacyIndexesIsClosedOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let controlURL = root.appendingPathComponent("control"), file = controlURL.appendingPathComponent("control.json")
        try FileManager.default.createDirectory(at: controlURL, withIntermediateDirectories: true)
        try legacyJournal(count: 2, admitted: 0, gapAt: nil, repeatedUnderOlderIndex: 1).data.write(to: file)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        let control = try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: 64_000)
        XCTAssertEqual(try control.selectedRegistrations().count, 3)
        XCTAssertEqual(try control.checkpoints().count, 2)
    }

    /// Without proof of delivery a record is the only trace of a missing
    /// recording: here one admission without a receipt and one gap.
    func testRemovalTakesMirroredRecordingsButNotUnprovenOnesOrGaps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let controlURL = root.appendingPathComponent("control"), file = controlURL.appendingPathComponent("control.json")
        try FileManager.default.createDirectory(at: controlURL, withIntermediateDirectories: true)
        try legacyJournal(count: 4, admitted: 1, gapAt: 3).data.write(to: file)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        let outbox = try AudioHubOutbox(directory: root.appendingPathComponent("outbox"), maxMetadataBytes: 64_000, sourceUUID: source)
        var control = try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: 64_000)
        let failure = AudioHubControlStore.SelectedRegistrationFailure(meetingID: "m1",
            indexSHA256: String(repeating: "a", count: 64), rowSHA256: String(repeating: "b", count: 64),
            reason: "source_original_missing", knownOriginal: nil)
        try control.recordSelectedRegistrationFailure(failure)
        XCTAssertEqual(try control.removeDelivered(endedBefore: 3, outbox: outbox) { _ in false }, 0)
        XCTAssertEqual(try control.removeDelivered(endedBefore: 3, outbox: outbox) { $0 == "m1" }, 2)
        XCTAssertEqual(try control.removeDelivered(endedBefore: 3, outbox: outbox) { _ in true }, 0)
        control = try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: 64_000)
        XCTAssertEqual(Set(try control.selectedRegistrations().flatMap { $0.assets.map(\.row.id) }), ["row-0", "row-3"])
        XCTAssertEqual(try control.checkpoints().map(\.sourceRecordRef), ["clawgate:meeting:m1:audio:row-0"])
        XCTAssertEqual(try control.selectedGapReasons().count, 1)
        XCTAssertEqual(try control.selectedRegistrationFailures(), [failure])
    }

    func testRemovalKeepsClockExclusionsAndACheckpointAnotherRegistrationNeeds() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let controlURL = root.appendingPathComponent("control"), file = controlURL.appendingPathComponent("control.json")
        try FileManager.default.createDirectory(at: controlURL, withIntermediateDirectories: true)
        // row-0 is registered under two indexes; the newer one has a gap.
        try legacyJournal(count: 2, admitted: 0, gapAt: 0, repeatedUnderOlderIndex: 0).data.write(to: file)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        let outbox = try AudioHubOutbox(directory: root.appendingPathComponent("outbox"), maxMetadataBytes: 64_000, sourceUUID: source)
        let control = try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: 64_000)
        let original = try AudioHubOutbox.OriginalReference(sourceRelativePath: "meetings/m1/audio/undated.m4a",
                                                              sha256: String(repeating: "c", count: 64), byteLength: 1)
        let undated = try registration(id: "undated", bytes: Data(), original: original)
        try control.registerSelected(undated)
        _ = try control.excludeOriginal(sourceRecordRef: AudioHubSelectedMeetingAdmission.sourceRef(meetingID: "m1", rowID: "undated"),
            revision: AudioHubSelectedMeetingAdmission.revision(for: undated.assets[0].asset))
        XCTAssertEqual(try control.removeDelivered(endedBefore: 3, outbox: outbox) { _ in true }, 2)
        let checkpoints = try control.checkpoints()
        XCTAssertEqual(Set(checkpoints.map(\.reason)), [AudioHubControlStore.coveredByMirror, "source_clock_unknown"])
        let kept = try control.selectedRegistrations()
        XCTAssertEqual(kept.count, 2)
        XCTAssertTrue(kept.allSatisfy { AudioHubSelectedMeetingAdmission.isAdmitted(meetingID: "m1", asset: $0.assets[0].asset, checkpoints: checkpoints) })
    }

    func testLegacyJournalWithAlteredRegistrationIsRefusedUnchanged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let controlURL = root.appendingPathComponent("control"), file = controlURL.appendingPathComponent("control.json")
        try FileManager.default.createDirectory(at: controlURL, withIntermediateDirectories: true)
        let legacy = try legacyJournal(count: 2, admitted: 0, gapAt: nil)
        let damaged = Data(String(decoding: legacy.data, as: UTF8.self)
            .replacingOccurrences(of: "\"byteLength\":1", with: "\"byteLength\":2").utf8)
        XCTAssertNotEqual(damaged, legacy.data)
        try damaged.write(to: file)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        XCTAssertThrowsError(try AudioHubControlStore(directory: controlURL, sourceUUID: source, maxControlBytes: 64_000)) {
            XCTAssertEqual($0 as? AudioHubControlStore.Failure, .invalidState)
        }
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }

    func testInspectReturnsActualSafeAssetReference() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = root.appendingPathComponent("meetings/m1/audio/clip.m4a")
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data("safe-audio".utf8)
        try bytes.write(to: audio)
        let reference = try AudioHubOriginalReader.inspect(root: root, relativePath: "meetings/m1/audio/clip.m4a")
        XCTAssertEqual(reference.sourceRelativePath, "meetings/m1/audio/clip.m4a")
        XCTAssertEqual(reference.byteLength, Int64(bytes.count))
        XCTAssertEqual(reference.sha256.count, 64)
    }
}
