import XCTest
import CryptoKit
@testable import ClawGate

final class AudioHubOriginalTransportTests: XCTestCase {
    private final class Stub: URLProtocol {
        static var handler: ((URLRequest, Data) throws -> (Int, Data))!
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            do {
                var body = request.httpBody ?? Data()
                if let stream = request.httpBodyStream {
                    stream.open(); defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 65536)
                    while stream.hasBytesAvailable {
                        let n = stream.read(&buffer, maxLength: buffer.count)
                        if n <= 0 { break }; body.append(contentsOf: buffer.prefix(n))
                    }
                }
                let (code, data) = try Self.handler(request, body)
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code,
                    httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
        override func stopLoading() {}
    }
    private let source = "00000000-0000-4000-8000-000000000010"
    private let uploadID = "00000000-0000-4000-8000-000000000020"
    private let eventID = "00000000-0000-4000-8000-000000000030"
    private let jobID = "00000000-0000-4000-8000-000000000040"
    private var root: URL!
    private var file: URL { root.appendingPathComponent("originals/meetings/example/audio/clip.bin") }
    private var queueRoot: URL { root.appendingPathComponent("queue") }
    private var controlRoot: URL { root.appendingPathComponent("control") }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { Stub.handler = nil; try? FileManager.default.removeItem(at: root) }
    private func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
    private func queue() throws -> AudioHubOutbox { try .init(directory: queueRoot, maxMetadataBytes: 32_000, sourceUUID: source) }
    private func control() throws -> AudioHubControlStore { try .init(directory: controlRoot, sourceUUID: source, maxControlBytes: 16_000) }
    private func transport() throws -> AudioHubOriginalTransport {
        let provision = try HubProducerProvision.parse(json([
            "schema_version": 1, "source": "clawgate", "base_url": "https://hub.example.invalid/",
            "bearer_token": "original-fixture-token", "allowed_domains": ["audio"]]), source: "clawgate")
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [Stub.self]
        return .init(provision: provision, configuration: config)
    }
    private func caps() throws -> Data { try json([
        "version": 1, "source": "clawgate", "domains": ["audio"], "storage_receipt_version": 1,
        "max_event_bytes": 20 * 1024 * 1024, "max_chunk_bytes": 4 * 1024 * 1024, "finalize_replay_safe": true,
        "processing_receipt_version": 1, "processing_pipeline": "fixture-v1", "audio_original_kinds": ["selected-meeting-original"]]) }
    private func enqueue(_ bytes: Data, into queue: AudioHubOutbox) throws -> AudioHubOutbox.PendingRecord {
        try bytes.write(to: file)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let original = try AudioHubOutbox.OriginalReference(sourceRelativePath: "meetings/example/audio/clip.bin", sha256: sha, byteLength: Int64(bytes.count))
        _ = try queue.enqueue(sourceRecordRef: "selected-fixture", revision: "sha256:" + sha, original: original) { uuid, id in
            try self.json(["source": "clawgate", "domain": "audio", "kind": "selected-meeting-original",
                "external_id": id, "occurred_at": "2020-01-01T00:00:00Z", "blob_sha256": sha,
                "metadata": ["source_uuid": uuid, "source_record_ref": "selected-fixture", "revision_ref": "sha256:" + sha, "privacy_flags": NSNull()]])
        }
        return try XCTUnwrap(queue.pending(limit: 1).first)
    }
    private func receipt(_ record: AudioHubOutbox.PendingRecord, includeIntent: Bool = true, job: String? = nil) throws -> Data {
        var body: [String: Any] = ["storage_receipt": ["receipt_version": 1, "source": "clawgate",
            "external_id": record.externalID, "event_id": eventID, "sha256": record.original!.sha256,
            "byte_length": record.original!.byteLength, "ingest_sequence": 1]]
        if includeIntent { body["processing_receipt"] = ["receipt_version": 1, "intent_committed": true,
            "job_id": job ?? jobID, "original_event_id": eventID, "pipeline_version": "fixture-v1", "state": "pending"] }
        return try json(body)
    }

    func testLostChunkReplyReplaysSameUploadAndRequiresBothReceipts() async throws {
        var q = try queue(); var c = try control()
        let data = Data(repeating: 42, count: 4 * 1024 * 1024 + 3)
        let record = try enqueue(data, into: q)
        var stored = Data(); var lost = false; var intents = false; var creates = 0; var puts: [Int64] = []
        Stub.handler = { request, body in
            let path = request.url!.path
            if path == "/v1/capabilities" { return (200, try self.caps()) }
            if path == "/v1/uploads" { creates += 1; return (201, try self.json(["upload_id": self.uploadID])) }
            if request.httpMethod == "PUT" {
                let offset = Int64(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first!.value!)!
                puts.append(offset); XCTAssertLessThanOrEqual(body.count, 4 * 1024 * 1024)
                if Int(offset) == stored.count { stored.append(body) }
                else { XCTAssertEqual(Data(stored[Int(offset)..<(Int(offset) + body.count)]), body) }
                if !lost { lost = true; throw URLError(.networkConnectionLost) }
                return (200, try self.json(["next_offset": stored.count]))
            }
            if path.hasSuffix("/finalize") { XCTAssertEqual(stored, data); return (200, try self.json(["blob_sha256": record.original!.sha256])) }
            XCTAssertEqual(path, "/v1/events"); XCTAssertEqual(body, record.envelope)
            return (201, try self.receipt(record, includeIntent: intents))
        }
        do { _ = try await transport().deliverOne(outbox: q, control: c, originalsRoot: root.appendingPathComponent("originals")); XCTFail("lost reply") } catch { }
        XCTAssertEqual(try q.pending(limit: 1).first, record)
        q = try queue(); c = try control()
        do { _ = try await transport().deliverOne(outbox: q, control: c, originalsRoot: root.appendingPathComponent("originals")); XCTFail("missing intent") }
        catch { XCTAssertEqual(error as? AudioHubOriginalTransport.Failure, .invalidReceipt) }
        XCTAssertEqual(try q.pending(limit: 1).first, record)
        q = try queue(); c = try control(); intents = true
        let delivered = try await transport().deliverOne(outbox: q, control: c, originalsRoot: root.appendingPathComponent("originals"))
        XCTAssertTrue(delivered); XCTAssertEqual(creates, 1); XCTAssertEqual(puts, [Int64(0), Int64(0), Int64(4 * 1024 * 1024)])
        XCTAssertTrue(try queue().pending(limit: 1).isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testMissingOriginalRecordsGapWithoutPostOrAck() async throws {
        let q = try queue(); let c = try control(); let record = try enqueue(Data("fixture".utf8), into: q)
        try FileManager.default.removeItem(at: file)
        Stub.handler = { request, _ in XCTAssertEqual(request.httpMethod, "GET"); return (200, try self.caps()) }
        do { _ = try await transport().deliverOne(outbox: q, control: c, originalsRoot: root.appendingPathComponent("originals")); XCTFail("missing source") }
        catch { XCTAssertEqual(error as? AudioHubOriginalReader.Error, .missingOriginal) }
        let saved = try control().startUpload(record: record, pipeline: "fixture-v1")
        XCTAssertEqual(saved.gapReason, "source_original_missing"); XCTAssertNil(saved.binding)
        XCTAssertEqual(saved.gapCoverage, "excluded")
        XCTAssertEqual(try queue().pending(limit: 1).first, record)
    }

    /// Recordings that cannot be read are first in the queue. What is behind
    /// them is still sent, and one whose file stays missing leaves the queue.
    func testUnreadableRecordingsDoNotHoldUpTheQueueAndAMissingOneLeavesIt() async throws {
        let files = FileManager.default
        let originals = root.appendingPathComponent("originals"), sessions = root.appendingPathComponent("sessions")
        let manifest = AudioHubActivationManifest(version: 2,
            maxMetadataBytes: AudioHubActivationManifest.approvedMetadataBytes,
            maxControlBytes: AudioHubActivationManifest.approvedControlBytes, sessions: [],
            committedOriginals: [.init(meetingID: "other", chunkID: "old", sha256: String(repeating: "a", count: 64),
                byteLength: 1, sourceChunk: .init(id: "old", source: "mic", startedAt: 1, endedAt: 2))])
        let manifestFile = root.appendingPathComponent("activation.json")
        try JSONEncoder().encode(manifest).write(to: manifestFile)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestFile.path)
        func open() throws -> AudioHubRuntime {
            try XCTUnwrap(AudioHubRuntime(manifestURL: manifestFile, sessionsRoot: sessions, meetingsRoot: originals,
                runtimeRoot: root.appendingPathComponent("runtime"), provisionLoader: { nil }))
        }
        var runtime = try open()
        let audio = file.deletingLastPathComponent()
        var rows: [MeetingAudioArchive.Chunk] = []
        for name in ["gone", "changed", "back", "good"] {
            try Data(name.utf8).write(to: audio.appendingPathComponent(name))
            rows.append(.init(id: name, source: "mic", startedAt: 1, endedAt: 2, fileName: name))
            let index = try JSONEncoder().encode(rows)
            try runtime.registerSelectedCommit(meetingID: "example", indexData: index)
            try index.write(to: audio.appendingPathComponent("index.json"), options: .atomic)
            try runtime.recover()
        }
        let raw = sessions.appendingPathComponent("live/transcripts/raw.jsonl")
        try files.createDirectory(at: raw.deletingLastPathComponent(), withIntermediateDirectories: true)
        var segment = TranscriptSegment(startSeconds: 0, endSeconds: 1, text: "fixture")
        segment.capturedAt = 1_700_000_000
        try AmbientRawTranscriptAppender.append([segment], to: raw) { try? runtime.registerRawWriter(sessionID: "live", snapshot: $0) }
        _ = try runtime.scanAvailable()
        func names() throws -> [String] {
            try runtime.pendingRecords().map { $0.original.map { ($0.sourceRelativePath as NSString).lastPathComponent } ?? "text" }
        }
        XCTAssertEqual(try names(), ["gone", "changed", "back", "good", "text"])
        try files.removeItem(at: audio.appendingPathComponent("gone"))
        try Data("CHANGED".utf8).write(to: audio.appendingPathComponent("changed"))
        try files.moveItem(at: audio.appendingPathComponent("back"), to: root.appendingPathComponent("back"))

        let all = try runtime.pendingRecords()
        var posted: [String] = []
        Stub.handler = { request, body in
            let path = request.url!.path
            if path == "/v1/capabilities" { return (200, try self.caps()) }
            if path == "/v1/uploads" { return (201, try self.json(["upload_id": self.uploadID])) }
            if request.httpMethod == "PUT" { return (200, try self.json(["next_offset": body.count])) }
            if path.hasSuffix("/finalize") {
                let sha = (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["sha256"] ?? ""
                return (200, try self.json(["blob_sha256": sha]))
            }
            let record = try XCTUnwrap(all.first { $0.envelope == body })
            posted.append((record.original!.sourceRelativePath as NSString).lastPathComponent)
            return (201, try self.receipt(record))
        }
        func pass(limit: Int = 64) async throws -> AudioHubOriginalReader.Error? {
            do {
                _ = try await runtime.drain(metadataSender: { record in
                    posted.append("text")
                    return try HubAudioAdmission.validate(response: self.json(["storage_receipt": ["receipt_version": 1,
                        "source": "clawgate", "external_id": record.externalID, "event_id": self.eventID,
                        "sha256": NSNull(), "byte_length": 0, "ingest_sequence": 1]]),
                        externalID: record.externalID, sha256: nil, byteLength: 0, pipeline: nil)
                }, originalTransport: transport(), limit: limit)
                return nil
            } catch let error as AudioHubOriginalReader.Error { return error }
        }
        // Skipped recordings do not use up the batch either.
        var failure = try await pass(limit: 2)
        XCTAssertEqual(failure, .missingOriginal)
        XCTAssertEqual(posted, ["good", "text"])
        XCTAssertEqual(try names(), ["gone", "changed", "back"])

        // The next worker must find the first pass's gaps on disk, even
        // if the process ended before it could retry the missing files.
        runtime = try open()
        try runtime.recover()
        XCTAssertEqual(try names(), ["gone", "changed", "back"])
        XCTAssertEqual(posted, ["good", "text"])

        // A missing meetings folder proves nothing about a single file.
        let meetings = originals.appendingPathComponent("meetings"), aside = root.appendingPathComponent("aside")
        try files.moveItem(at: meetings, to: aside)
        failure = try await pass()
        XCTAssertEqual(failure, .missingOriginal)
        XCTAssertEqual(try names(), ["gone", "changed", "back"])
        try files.moveItem(at: aside, to: meetings)

        try files.moveItem(at: root.appendingPathComponent("back"), to: audio.appendingPathComponent("back"))
        failure = try await pass()
        XCTAssertEqual(failure, .contentMismatch)
        XCTAssertEqual(posted, ["good", "text", "back"])
        XCTAssertEqual(try names(), ["changed"])
        // Finding the same gap again leaves the journal file alone.
        let journalPath = root.appendingPathComponent("runtime/control/control.json").path
        let inode = try files.attributesOfItem(atPath: journalPath)[.systemFileNumber] as? Int
        _ = try await pass()
        XCTAssertEqual(try files.attributesOfItem(atPath: journalPath)[.systemFileNumber] as? Int, inode)

        // The gap stays on record and the recording is not queued again.
        runtime = try open()
        try runtime.recover()
        XCTAssertEqual(try names(), ["changed"])
        let journal = try XCTUnwrap(JSONSerialization.jsonObject(with:
            Data(contentsOf: root.appendingPathComponent("runtime/control/control.json"))) as? [String: Any])
        XCTAssertEqual((journal["selectedRegistrations"] as? [String: Any])?.count, 4)
        let upload = try XCTUnwrap((journal["uploads"] as? [String: Any])?[all[0].externalID] as? [String: Any])
        XCTAssertEqual(upload["gapReason"] as? String, "source_original_missing")
        XCTAssertNil(upload["binding"])
    }

    func testChangedOriginalRecordsDurableGapWithoutPostOrAck() async throws {
        let q = try queue(); let c = try control(); let record = try enqueue(Data("fixture".utf8), into: q)
        try Data("changed".utf8).write(to: file)
        Stub.handler = { request, _ in
            XCTAssertEqual(request.httpMethod, "GET")
            return (200, try self.caps())
        }
        do {
            _ = try await transport().deliverOne(outbox: q, control: c, originalsRoot: root.appendingPathComponent("originals"))
            XCTFail("changed source")
        } catch {
            XCTAssertEqual(error as? AudioHubOriginalReader.Error, .contentMismatch)
        }
        let saved = try control().startUpload(record: record, pipeline: "fixture-v1")
        XCTAssertEqual(saved.gapReason, "source_original_changed")
        XCTAssertEqual(saved.gapCoverage, "excluded")
        XCTAssertNil(saved.binding)
        XCTAssertEqual(try queue().pending(limit: 1).first, record)
    }

    func testReplacementDuringChunkWaitRecordsSourceChangedGap() async throws {
        let q = try queue(); let c = try control()
        let data = Data(repeating: 7, count: 4 * 1024 * 1024 + 1)
        let record = try enqueue(data, into: q)
        var replaced = false
        Stub.handler = { request, body in
            let path = request.url!.path
            if path == "/v1/capabilities" { return (200, try self.caps()) }
            if path == "/v1/uploads" { return (201, try self.json(["upload_id": self.uploadID])) }
            if request.httpMethod == "PUT" {
                XCTAssertEqual(body.count, 4 * 1024 * 1024)
                if !replaced {
                    replaced = true
                    let replacement = self.file.deletingLastPathComponent().appendingPathComponent("replacement.bin")
                    try data.write(to: replacement)
                    try FileManager.default.removeItem(at: self.file)
                    try FileManager.default.moveItem(at: replacement, to: self.file)
                }
                return (200, try self.json(["next_offset": Int64(body.count)]))
            }
            XCTFail("no finalize/event after source replacement")
            return (500, Data())
        }
        do {
            _ = try await transport().deliverOne(outbox: q, control: c, originalsRoot: root.appendingPathComponent("originals"))
            XCTFail("changed source")
        } catch {
            XCTAssertEqual(error as? AudioHubOriginalReader.Error, .sourceChanged)
        }
        let saved = try control().startUpload(record: record, pipeline: "fixture-v1")
        XCTAssertEqual(saved.gapReason, "source_original_changed")
        XCTAssertEqual(saved.gapCoverage, "excluded")
        XCTAssertEqual(try queue().pending(limit: 1).first, record)
    }

    func testChangedGapCapacityFailureKeepsPendingAndNoGap() async throws {
        let q = try queue(); let c = try control(); let record = try enqueue(Data("fixture".utf8), into: q)
        _ = try c.startUpload(record: record, pipeline: "fixture-v1")
        let stateURL = controlRoot.appendingPathComponent("control.json")
        let exactSize = try FileManager.default.attributesOfItem(atPath: stateURL.path)[.size] as! NSNumber
        let limited = try AudioHubControlStore(directory: controlRoot, sourceUUID: source, maxControlBytes: exactSize.intValue)
        try Data("changed".utf8).write(to: file)
        Stub.handler = { request, _ in
            XCTAssertEqual(request.httpMethod, "GET")
            return (200, try self.caps())
        }
        do {
            _ = try await transport().deliverOne(outbox: q, control: limited, originalsRoot: root.appendingPathComponent("originals"))
            XCTFail("changed source")
        } catch {
            XCTAssertEqual(error as? AudioHubControlStore.Failure, .capacityExceeded)
        }
        let reopened = try control()
        let saved = try reopened.startUpload(record: record, pipeline: "fixture-v1")
        XCTAssertNil(saved.gapReason)
        XCTAssertEqual(try queue().pending(limit: 1).first, record)
    }

    func testPersistedIntentBindingCannotChangeOnRetry() async throws {
        let q = try queue(); let c = try control(); let record = try enqueue(Data("fixture".utf8), into: q)
        var nextJob = jobID
        Stub.handler = { request, _ in
            switch request.url!.path {
            case "/v1/capabilities": return (200, try self.caps())
            case "/v1/uploads": return (201, try self.json(["upload_id": self.uploadID]))
            case "/v1/events": return (200, try self.receipt(record, job: nextJob))
            default:
                if request.httpMethod == "PUT" { return (200, try self.json(["next_offset": record.original!.byteLength])) }
                return (200, try self.json(["blob_sha256": record.original!.sha256]))
            }
        }
        // Receipt committed to control, crash before outbox acknowledge.
        _ = try await transport().send(record, control: c, originalsRoot: root.appendingPathComponent("originals"))
        nextJob = "00000000-0000-4000-8000-000000000099"
        do { _ = try await transport().deliverOne(outbox: queue(), control: control(), originalsRoot: root.appendingPathComponent("originals")); XCTFail("changed job") }
        catch { XCTAssertEqual(error as? AudioHubOriginalTransport.Failure, .invalidReceipt) }
        XCTAssertEqual(try queue().pending(limit: 1).first, record)
    }
}
