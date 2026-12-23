import Foundation

/// Wakes meetings whose parts are all written but whose overview pass was
/// parked. Parking only sets a time before which the queue skips the meeting;
/// without this, an idle app would not look at the queue again until a
/// reconnect or some unrelated request finished.
final class MeetingMinutesResumer {
    /// Longer than one parked wait plus the pass before it (up to about 30 s of
    /// unanswered reads), so a scan never lands just before the wait ends.
    static let intervalSeconds: TimeInterval = PetModel.minutesServiceRecoverySeconds + 60

    private let store: MeetingStore
    private let activeIDs: () -> Set<String>
    private let resume: (MeetingRecord) -> Void
    private let queue = DispatchQueue(label: "com.clawgate.minutes-resume", qos: .utility)
    private var timer: Timer?

    /// `activeIDs` and `resume` are called on the main thread.
    init(store: MeetingStore = MeetingStore(), activeIDs: @escaping () -> Set<String>,
         resume: @escaping (MeetingRecord) -> Void) {
        self.store = store; self.activeIDs = activeIDs; self.resume = resume
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.intervalSeconds, repeats: true) { [weak self] _ in
            self?.scan()
        }
    }

    func scan() {
        queue.async { [weak self] in
            guard let self else { return }
            let waiting = Self.waiting(store: self.store)
            guard !waiting.isEmpty else { return }
            DispatchQueue.main.async {
                let active = self.activeIDs()
                for record in waiting where !active.contains(record.id) { self.resume(record) }
            }
        }
    }

    static func waiting(store: MeetingStore) -> [MeetingRecord] {
        store.all().filter { record in
            guard record.minutesState == "pending", record.mergedIntoMeetingID == nil,
                  let job = MeetingMinutesJob.load(store: store, id: record.id),
                  !job.envelopes.isEmpty, job.next == nil else { return false }
            return !MeetingMinutesPreparation.hasIndexedOwner(store: store, id: record.id, job: job)
        }
    }
}
