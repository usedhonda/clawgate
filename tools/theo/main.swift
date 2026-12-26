// Isolated fixed-queue microbenchmark. Never call a transport or open live state.
import Foundation
import Darwin

func sample(_ name: String, _ operation: () throws -> Void) rethrows {
    let start = DispatchTime.now().uptimeNanoseconds
    let cpu = clock()
    try operation()
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    let used = Double(clock() - cpu) / Double(CLOCKS_PER_SEC)
    var usage = rusage()
    precondition(getrusage(RUSAGE_SELF, &usage) == 0)
    print(name, "ms", Double(elapsed)/1e6, "CPU ms", used*1000, "peak bytes", usage.ru_maxrss)
}

let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
var queue: AudioHubOutbox!
try sample("open") { queue = try AudioHubOutbox(directory: root, maxMetadataBytes: 2_000_000) }
try sample("enqueue") {
    for i in 0..<64 {
        try queue.enqueue(sourceRecordRef: String(i), revision: "1") { _, _ in Data(repeating: 1, count: 1024) }
    }
}
for _ in 0..<5 {
    var ids = [String]()
    try sample("prefix") {
        var blocked = Set<String>()
        while let item = try queue.pending(limit: blocked.count + 1).first(where: { !blocked.contains($0.externalID) }) {
            ids.append(item.externalID)
            blocked.insert(item.externalID)
        }
    }
    try sample("snapshot") {
        let records = try queue.pending(limit: Int.max)
        precondition(ids.count == 64 && ids == records.map(\.externalID))
    }
}
sample("idle") { sleep(1) }
try sample("close and clean") {
    queue = nil
    try FileManager.default.removeItem(at: root)
}
