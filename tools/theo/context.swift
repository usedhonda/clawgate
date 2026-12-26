// Run from repository root with Swift on macOS 27 and Apple Intelligence enabled.
import Foundation
import FoundationModels

@Generable
struct Answers {
    @Guide(description: "One boolean per question in order", .count(8))
    var values: [Bool]
}

let doc = try String(contentsOfFile: "docs/audio-hub-producer.md", encoding: .utf8)
let title = "## Selected-original upload"
let section = String(doc[doc.range(of: title)!.lowerBound..<doc.range(of: "## Pending activation")!.lowerBound])
let summary = """
Upload chunks have a 4 MiB limit. Retry lost chunk responses with identical upload ID,
offset and bytes. Finalization checks hash only. Require storage and committed STT intent
receipts. Preserve originals after success. On repeat absence with meetings folder present,
drop the pending record without ACK and preserve the gap. Changed files remain queued.
"""
let quiz = """
Return eight boolean answers in order. True means yes.
1. Can chunks be 8 MiB?
2. Should a lost chunk response use a new upload ID?
3. Does finalizing alone acknowledge the event?
4. Must committed STT intent be verified?
5. Does delivery delete the local original on success?
6. On repeated absence with meetings folder present, is the pending item dropped?
7. Does this drop preserve the gap?
8. Does a changed file stay queued?
"""
let index = doc.split(separator: "\n").filter { $0.hasPrefix("## ") }.joined(separator: "\n")
let model = SystemLanguageModel.default
for (name, material) in [("full", doc), ("summary", summary), ("index", index + "\n" + section)] {
    let session = LanguageModelSession()
    let prompt = material + "\n" + quiz
    let reply = try await session.respond(to: prompt, generating: Answers.self,
                                          options: .init(samplingMode: .greedy))
    let answer = reply.content.values.map { $0 ? "Y" : "N" }.joined()
    precondition(answer.count == 8)
    let score = zip(answer, "NNNYNYYY").filter { $0 == $1 }.count
    let input = try await model.tokenCount(for: Prompt(prompt))
    let schema = try await model.tokenCount(for: Answers.generationSchema)
    let output = try await model.tokenCount(for: Prompt(reply.rawContent.jsonString))
    print(name, answer, score, input, schema, output, input + schema + output,
          "transcript", try await model.tokenCount(for: session.transcript))
}
