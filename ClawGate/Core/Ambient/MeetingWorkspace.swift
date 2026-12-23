import Foundation
import CryptoKit

/// Calendar identity is independent of audio overlap. A candidate may suggest
/// audio for review, but that suggestion cannot attach an existing document.
enum MeetingWorkspace {
    static func associatedRecord(candidate: MeetingCandidate, records: [MeetingRecord]) -> MeetingRecord? {
        let active = records.filter { $0.mergedIntoMeetingID == nil }
        // Exact calendar identity survives integration. Ignoring merged records
        // here lets a refresh recreate their deterministic ID without the merge.
        let explicit = records.filter {
            $0.materialCandidateID == candidate.id ||
            ($0.calendarEventID == candidate.calendarEventID && $0.calendarID == candidate.calendarID &&
             abs(($0.calendarEventStart ?? $0.startedAt) - candidate.start.timeIntervalSince1970) < 1)
        }
        if explicit.count == 1 { return explicit[0] }
        guard explicit.isEmpty else { return nil }
        if let code = candidate.conferenceCode, !code.isEmpty {
            let matching = active.filter {
                $0.conferenceCode == code && $0.startedAt < candidate.end.timeIntervalSince1970 &&
                ($0.endedAt ?? $0.startedAt) > candidate.start.timeIntervalSince1970
            }
            if matching.count == 1 { return matching[0] }
        }
        return unclaimedSpeechMatch(candidate: candidate, records: active)
    }

    /// Meet records do not always carry a conference code, so the code match
    /// above can miss the call that the event describes. Accept the record that
    /// the speech boundary picked only when it is the sole candidate, is not
    /// attached to another event, and mostly lies within the scheduled time.
    private static func unclaimedSpeechMatch(candidate: MeetingCandidate, records: [MeetingRecord]) -> MeetingRecord? {
        guard candidate.matchStatus == "suggested", let id = candidate.matchedMeetingID,
              candidate.matchingMeetingIDs.count <= 1,
              let record = records.first(where: { $0.id == id }),
              record.source == "meet", record.calendarEventID == nil else { return nil }
        let start = candidate.start.timeIntervalSince1970, end = candidate.end.timeIntervalSince1970
        let finish = record.endedAt ?? record.startedAt
        let overlap = min(finish, end) - max(record.startedAt, start)
        let shorter = min(finish - record.startedAt, end - start)
        return shorter > 0 && overlap > shorter / 2 ? record : nil
    }

    /// A Meet record overlaps the event, but which one it belongs to is
    /// unclear. Creating a separate calendar record would duplicate minutes.
    static func holdsForReview(candidate: MeetingCandidate) -> Bool {
        candidate.matchStatus == "ambiguous" && !candidate.matchingMeetingIDs.isEmpty
    }

    /// Failures that only say the words were not there yet. Must match what
    /// `PetModel` stores.
    static let missingSpeechErrors = [
        "この会議には文字起こしがありません",
        "Meet・Google資料を読み取れませんでした。資料のアクセス権と取得状態を確認してください。素材なしとは判定していません。旧議事録は保持しています。",
    ]

    /// Google's transcript often arrives long after the call. Without local
    /// recording the first attempt has already failed by then, and a failed
    /// meeting is not requested again, so reopen it once the words are there.
    /// Any other failure stays failed: it had speech and needs a person.
    static func reopensForArrivedTranscript(_ record: MeetingRecord,
                                            material: MeetingGoogleMaterials.Snapshot?) -> Bool {
        record.minutesState == "failed" && record.mergedIntoMeetingID == nil &&
            missingSpeechErrors.contains(record.minutesError ?? "") &&
            material?.status == .available && !(material?.segments.isEmpty ?? true)
    }

    static func record(candidate: MeetingCandidate, existing: MeetingRecord?,
                       material: (String) -> MeetingGoogleMaterials.Snapshot? = { MeetingGoogleMaterials.load(candidateID: $0) })
        -> MeetingRecord {
        let hash = SHA256.hash(data: Data(candidate.id.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        var record = existing ?? MeetingRecord(id: "mtg-calendar-" + hash, source: "calendar",
            startedAt: candidate.start.timeIntervalSince1970, endedAt: candidate.end.timeIntervalSince1970,
            timeZone: TimeZone.current.identifier, title: candidate.title,
            conferenceCode: candidate.conferenceCode, participants: [], minutesState: "none", minutesError: nil)
        record.calendarID = candidate.calendarID
        record.calendarEventID = candidate.calendarEventID
        record.calendarEventStart = candidate.start.timeIntervalSince1970
        record.calendarEventEnd = candidate.end.timeIntervalSince1970
        record.materialCandidateID = candidate.id
        if record.minutesState == "failed", reopensForArrivedTranscript(record, material: material(candidate.id)) {
            record.minutesState = "none"
            record.minutesError = nil
        }
        return record
    }

    private static var cacheURL: URL {
        MeetingGoogleMaterials.defaultCacheDirectory().appendingPathComponent("calendar-candidates.json")
    }

    static func cachedCandidates() -> [MeetingCandidate] {
        guard let data = try? Data(contentsOf: cacheURL) else { return [] }
        return (try? JSONDecoder().decode([MeetingCandidate].self, from: data)) ?? []
    }

    static func saveCandidates(_ candidates: [MeetingCandidate]) throws {
        try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(candidates).write(to: cacheURL, options: .atomic)
    }
}
