import Foundation
import os

/// Turns the owner's own in-person calendar events into meetings once the
/// retained audio shows that people actually talked. Meet calls have their own
/// record; anything unclear is left for the owner to create by hand.
final class MeetingAutoCreator {
    struct Plan: Equatable {
        let candidate: MeetingCandidate
        let start: Date
        let end: Date
    }

    static let settleSeconds = 600.0
    static let minimumSeconds = 600.0
    /// A real conversation runs near 300 microphone characters a minute; a room
    /// with music or stray words stays below 20.
    static let minimumCharactersPerMinute = 60.0
    static let minimumTurnsPerSide = 5
    static let maximumAttempts = 2

    typealias Create = (Plan, @escaping (Bool) -> Void) -> Void

    private static let log = Logger(subsystem: "com.clawgate", category: "meeting-auto")
    private let store: MeetingStore
    private let ledgerURL: URL
    private let speech: (Double, Double) -> [TranscriptSegment]
    private let isRecordingMeeting: () -> Bool
    private let create: Create
    private let queue = DispatchQueue(label: "com.clawgate.meeting-auto", qos: .utility)
    /// Main thread only.
    private var busy = false

    init(store: MeetingStore = MeetingStore(),
         ledgerURL: URL = AmbientStorage.ambientRoot.appendingPathComponent("meeting-auto-attempts.json"),
         speech: @escaping (Double, Double) -> [TranscriptSegment] = { AmbientStorage.segmentsInRange(start: $0, end: $1) },
         isRecordingMeeting: @escaping () -> Bool = { false },
         create: @escaping Create) {
        self.store = store; self.ledgerURL = ledgerURL; self.speech = speech
        self.isRecordingMeeting = isRecordingMeeting; self.create = create
    }

    /// Call on the main thread. Creates at most one meeting at a time; the next
    /// calendar refresh picks up the rest.
    func consider(_ candidates: [MeetingCandidate], now: Date = Date()) {
        guard !busy, !candidates.isEmpty, !isRecordingMeeting() else { return }
        busy = true
        queue.async { [self] in
            let plan = nextPlan(candidates, now: now)
            // Recorded before the work: a crash must not retry forever.
            let reserved = plan.map { recordAttempt($0.candidate.id) } ?? false
            DispatchQueue.main.async { [self] in
                guard let plan, reserved else { busy = false; return }
                Self.log.notice("creating an in-person meeting from retained audio")
                create(plan) { [self] succeeded in
                    queue.async { [self] in
                        if succeeded { finish(plan.candidate.id) }
                        Self.log.notice("in-person meeting created=\(succeeded, privacy: .public)")
                        DispatchQueue.main.async { self.busy = false }
                    }
                }
            }
        }
    }

    func nextPlan(_ candidates: [MeetingCandidate], now: Date) -> Plan? {
        let attempts: [String: Int]
        do { attempts = try loadAttempts() } catch { return nil }
        let records = store.all()
        return candidates.sorted { $0.start < $1.start }.lazy
            .filter { attempts[$0.id, default: 0] < Self.maximumAttempts }
            .compactMap { self.plan($0, among: candidates, records: records, now: now) }.first
    }

    private func plan(_ candidate: MeetingCandidate, among all: [MeetingCandidate],
                      records: [MeetingRecord], now: Date) -> Plan? {
        guard candidate.isOwnEvent == true, candidate.matchStatus == "suggested",
              candidate.matchingMeetingIDs.isEmpty,
              var start = candidate.proposedStart, var end = candidate.proposedEnd,
              now.timeIntervalSince(max(candidate.end, end)) >= Self.settleSeconds,
              MeetingWorkspace.associatedRecord(candidate: candidate, records: records) == nil,
              !records.contains(where: { $0.calendarEventID == candidate.calendarEventID &&
                  $0.calendarEventStart == candidate.start.timeIntervalSince1970 }) else { return nil }

        // Back-to-back meetings are one unbroken conversation in the audio.
        let next = all.filter {
            $0.isOwnEvent == true && $0.id != candidate.id && $0.start >= candidate.end &&
                ($0.humanAttendeeCount ?? 0) >= 2
        }.map(\.start).min()
        if let next { end = min(end, next) }
        for record in records where record.mergedIntoMeetingID == nil {
            let from = Date(timeIntervalSince1970: record.startedAt)
            let to = record.endedAt.map(Date.init(timeIntervalSince1970:)) ?? now
            guard from < end, to > start else { continue }
            // An earlier meeting that ran up to this one only trims it.
            guard from < candidate.start, to < candidate.end else { return nil }
            start = max(start, to)
        }

        let seconds = end.timeIntervalSince(start)
        let scheduled = candidate.end.timeIntervalSince(candidate.start)
        let overlap = min(end, candidate.end).timeIntervalSince(max(start, candidate.start))
        guard seconds >= Self.minimumSeconds, overlap >= min(seconds, scheduled) / 2 else { return nil }

        let mic = speech(start.timeIntervalSince1970, end.timeIntervalSince1970).filter { $0.stream != "system" }
        let characters = mic.reduce(0) { $0 + $1.text.count }
        guard Double(characters) / (seconds / 60) >= Self.minimumCharactersPerMinute else { return nil }
        if (candidate.humanAttendeeCount ?? 0) < 2 {
            guard mic.filter({ $0.speaker == "self" }).count >= Self.minimumTurnsPerSide,
                  mic.filter({ $0.speaker == "other" }).count >= Self.minimumTurnsPerSide else { return nil }
        }
        return Plan(candidate: candidate, start: start, end: end)
    }

    // MARK: - Attempts

    /// An unreadable ledger stops automatic creation instead of repeating it.
    private func loadAttempts() throws -> [String: Int] {
        guard FileManager.default.fileExists(atPath: ledgerURL.path) else { return [:] }
        return try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: ledgerURL))
    }

    private func recordAttempt(_ id: String) -> Bool { update(id) { $0 + 1 } }
    private func finish(_ id: String) { _ = update(id) { _ in Self.maximumAttempts } }

    private func update(_ id: String, _ change: (Int) -> Int) -> Bool {
        do {
            var attempts = try loadAttempts()
            attempts[id] = change(attempts[id, default: 0])
            try FileManager.default.createDirectory(at: ledgerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(attempts).write(to: ledgerURL, options: .atomic)
            return true
        } catch {
            Self.log.error("could not record an automatic meeting attempt")
            return false
        }
    }
}
