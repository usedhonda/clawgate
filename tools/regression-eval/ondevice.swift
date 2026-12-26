// Answers one question from evaluate.py with the model built into macOS 27.
import Foundation
import FoundationModels

@Generable
struct Verdict {
    @Guide(description: "What each version does in the situation the requirement describes, in two sentences")
    var reasoning: String
    @Guide(description: "The version that meets the requirement", .anyOf(["A", "B"]))
    var version: String
}

let question = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
let reply = try await LanguageModelSession().respond(
    to: question, generating: Verdict.self, options: GenerationOptions(samplingMode: .greedy))
print(reply.content.version)
