import XCTest
@testable import ClawGate

/// The outbox must refuse saved state it did not write, and stay usable or shut
/// down in a defined way when a write is refused.
final class AudioHubOutboxRejectionTests: XCTestCase {
    private var root: URL!
    private var folder: URL { root.appendingPathComponent("outbox") }
    private var stateURL: URL { folder.appendingPathComponent("state.json") }
    private let uuid = "00000000-0000-4000-8000-000000000001"
    private let audioHash = String(repeating: "a", count: 64)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func open(max: Int = 1 << 20) throws -> AudioHubOutbox {
        try AudioHubOutbox(directory: folder, maxMetadataBytes: max, sourceUUID: uuid)
    }

    private func add(_ outbox: AudioHubOutbox, _ ref: String, body: String = "body",
                     original: AudioHubOutbox.OriginalReference? = nil) throws -> String {
        try outbox.enqueue(sourceRecordRef: ref, revision: "1", original: original) { _, _ in Data(body.utf8) }
    }

    private func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    private func assertThrows(_ expected: AudioHubOutbox.Error, _ label: String = "", line: UInt = #line,
                              _ work: () throws -> Void) {
        XCTAssertThrowsError(try work(), label, line: line) { XCTAssertEqual($0 as? AudioHubOutbox.Error, expected, label, line: line) }
    }

    /// Saves state with one record, lets `change` edit the JSON, and writes it back.
    private func rewrite(_ change: (inout [String: Any], inout [String: Any]) -> Void) throws {
        try? FileManager.default.removeItem(at: folder)
        _ = try add(open(), "one", original: .init(sourceRelativePath: "meetings/m/audio/a.wav", sha256: audioHash, byteLength: 0))
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any])
        var record = try XCTUnwrap((state["pending"] as? [[String: Any]])?.first)
        state["pending"] = nil
        change(&state, &record)
        if state["pending"] == nil { state["pending"] = [record] }
        try JSONSerialization.data(withJSONObject: state).write(to: stateURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
    }

    func testSavedStateThatDoesNotAddUpIsRefused() throws {
        try rewrite { _, _ in }
        XCTAssertEqual(try open().pending(limit: 9).count, 1, "an untouched copy opens")
        func original(_ record: inout [String: Any], _ key: String, _ value: Any) {
            var kept = record["original"] as! [String: Any]
            kept[key] = value
            record["original"] = kept
        }
        let emptyRef = AudioHubOutbox.externalID(sourceUUID: uuid, sourceRecordRef: "", revision: "1")
        let emptyRevision = AudioHubOutbox.externalID(sourceUUID: uuid, sourceRecordRef: "one", revision: "")
        let changes: [(String, (inout [String: Any], inout [String: Any]) -> Void)] = [
            ("version", { state, _ in state["version"] = 2 }),
            ("owner", { state, _ in state["sourceUUID"] = "nobody" }),
            ("twice", { state, record in state["pending"] = [record, record] }),
            ("id", { _, record in record["externalID"] = "other" }),
            ("empty reference", { _, record in record["sourceRecordRef"] = ""; record["externalID"] = emptyRef }),
            ("empty revision", { _, record in record["revision"] = ""; record["externalID"] = emptyRevision }),
            ("body", { _, record in record["envelope"] = Data("changed".utf8).base64EncodedString() }),
            ("original path", { _, record in original(&record, "sourceRelativePath", "meetings/m/a.wav") }),
            ("original hash length", { _, record in original(&record, "sha256", "aa") }),
            ("original hash digits", { _, record in original(&record, "sha256", String(repeating: "z", count: 64)) }),
            ("original size", { _, record in original(&record, "byteLength", -1) }),
        ]
        for (label, change) in changes {
            try rewrite(change)
            assertThrows(.corruptState, label) { _ = try open() }
        }
    }

    func testStateFileOfAnotherKindOrAccessIsRefused() throws {
        _ = try open()
        let size = try Data(contentsOf: stateURL).count
        XCTAssertNoThrow(try open(max: size), "the limit itself is allowed")
        assertThrows(.corruptState, "too large") { _ = try open(max: size - 1) }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stateURL.path)
        assertThrows(.corruptState, "readable by others") { _ = try open() }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        let moved = root.appendingPathComponent("moved.json")
        try FileManager.default.moveItem(at: stateURL, to: moved)
        try FileManager.default.createSymbolicLink(at: stateURL, withDestinationURL: moved)
        assertThrows(.corruptState, "link") { _ = try open() }
    }

    func testLockOfAnotherKindOrAccessIsRefused() throws {
        _ = try open()
        let lock = folder.appendingPathComponent(".state.lock")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lock.path)
        assertThrows(.ioFailure, "readable by others") { _ = try open() }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path)
        let held = Darwin.open(lock.path, O_RDWR)
        defer { close(held) }
        XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)
        assertThrows(.ioFailure, "held elsewhere") { _ = try open() }
    }

    func testARefusedLockStopsTheInstanceUntilItIsReopened() throws {
        let outbox = try open()
        let first = try add(outbox, "one")
        let held = Darwin.open(folder.appendingPathComponent(".state.lock").path, O_RDWR)
        XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)
        assertThrows(.ioFailure) { _ = try add(outbox, "two") }
        close(held)
        assertThrows(.ioFailure, "read") { _ = try outbox.pending(limit: 1) }
        assertThrows(.ioFailure, "add") { _ = try add(outbox, "two") }
        assertThrows(.ioFailure, "remove") { try outbox.discard(externalID: first, expectedEnvelope: Data("body".utf8)) }
        XCTAssertEqual(try open().pending(limit: 9).map(\.externalID), [first])
    }

    func testChangeByAnotherInstanceIsNoticedBeforeAnythingIsWritten() throws {
        let stale = try open(), current = try open()
        let id = try add(current, "one")
        assertThrows(.conflict, "read") { _ = try stale.pending(limit: 1) }
        assertThrows(.conflict, "add") { _ = try add(stale, "two") }
        assertThrows(.conflict, "remove") { try stale.discard(externalID: id, expectedEnvelope: Data("body".utf8)) }
        XCTAssertEqual(try open().pending(limit: 9).map(\.externalID), [id])
    }

    func testAFullOutboxRefusesTheNewRecordAndKeepsWorking() throws {
        let outbox = try open(max: 2_000)
        let first = try add(outbox, "one")
        assertThrows(.capacityExceeded) { _ = try add(outbox, "big", body: String(repeating: "x", count: 2_000)) }
        XCTAssertEqual(try outbox.pending(limit: 9).map(\.externalID), [first])
        XCTAssertNoThrow(try add(outbox, "two"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), [".state.lock", "state.json"])
    }

    func testRecordsAreValidatedPrivateAndReadBackWhole() throws {
        for bad in [0, -1, Int.max] { assertThrows(.invalidMaxMetadataBytes) { _ = try open(max: bad) } }
        assertThrows(.invalidSourceRecord, "owner") {
            _ = try AudioHubOutbox(directory: folder, maxMetadataBytes: 1_000, sourceUUID: uuid.uppercased() + "A")
        }
        let outbox = try open()
        assertThrows(.invalidSourceRecord, "reference") { _ = try add(outbox, "") }
        assertThrows(.invalidSourceRecord, "revision") {
            _ = try outbox.enqueue(sourceRecordRef: "one", revision: "") { _, _ in Data() }
        }
        // Longer than one 64 KiB read.
        let long = String(repeating: "0123456789", count: 20_000)
        let first = try add(outbox, "one", body: long), second = try add(outbox, "two")
        XCTAssertEqual(try add(outbox, "one", body: long), first, "the same record again is not a second one")
        assertThrows(.conflict, "body") { _ = try add(outbox, "one", body: "other") }
        assertThrows(.conflict, "original") {
            _ = try add(outbox, "one", body: long,
                        original: .init(sourceRelativePath: "meetings/m/audio/a.wav", sha256: audioHash, byteLength: 1))
        }
        XCTAssertEqual(try open().pending(limit: 9).map(\.envelope), [Data(long.utf8), Data("body".utf8)])
        XCTAssertEqual(try outbox.pending(limit: 1).map(\.externalID), [first])
        XCTAssertEqual(try outbox.pending(limit: -1), [])
        XCTAssertNotEqual(first, second)
        XCTAssertEqual([try mode(folder), try mode(stateURL)], [0o700, 0o600])
    }

    func testOriginalsOutsideTheSelectedMeetingAudioAreRefused() throws {
        func make(_ path: String, _ sha: String, _ size: Int64) throws -> AudioHubOutbox.OriginalReference {
            try .init(sourceRelativePath: path, sha256: sha, byteLength: size)
        }
        XCTAssertEqual(try make("meetings/m/audio/a.wav", audioHash.uppercased(), 0).sha256, audioHash)
        for path in ["/meetings/m/audio", "meetings/m/audio", "meetings/m/audio/a/b", "other/m/audio/a", "meetings/m/video/a",
                     "meetings//audio/a", "meetings/./audio/a", "meetings/../audio/a", "meetings/m/audio/", "meetings/m/audio/a\\b",
                     "/m/audio/a"] {
            assertThrows(.invalidOriginalReference, path) { _ = try make(path, audioHash, 0) }
        }
        assertThrows(.invalidOriginalReference, "short") { _ = try make("meetings/m/audio/a", "aa", 0) }
        assertThrows(.invalidOriginalReference, "digits") { _ = try make("meetings/m/audio/a", String(repeating: "z", count: 64), 0) }
        assertThrows(.invalidOriginalReference, "size") { _ = try make("meetings/m/audio/a", audioHash, -1) }
    }
}
