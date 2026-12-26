// Which way of handing over a document costs least, including fixing mistakes?
//
//     swift tools/context-comparison/compare.swift [rounds]
//
// Needs macOS 27 with Apple Intelligence. Everything runs on this machine.
// The questions were written from the documents before any summary existed. The
// model writes the summaries without seeing the questions, and picks sections
// from the headings itself. A batch with a mistake is asked again with the whole
// document, and those tokens count too.
import Foundation
import FoundationModels

setlinebuf(stdout)

struct Quiz {
    let path: String
    let batches: [(questions: [String], answers: String)]
}

let quizzes = [
    Quiz(path: "docs/vision-failure-diagnostics.md", batches: [
        (["Does a failed Vision request change the delivery state?",
          "Is the recognized text written into the JSON snapshot?",
          "Can the same failure be logged again 90 seconds later?",
          "Does a failed snapshot write make the OCR pipeline fail?",
          "Does a crop 50 pixels wide and 40 pixels tall trigger the twofold scale?"], "NNYNY"),
        (["Does a crop 50 pixels wide and 60 pixels tall trigger the twofold scale?",
          "When the atlas is scaled, are its large crops scaled too?",
          "Does pinning the request to the CPU cure CRImageReaderError code 1?",
          "Does the failing poll record vision_error even if the helper then succeeds?",
          "Does the watcher failure tracker count incomplete_recognition?"], "NYNYY")]),
    Quiz(path: "docs/runbooks/direct-gateway-setup.md", batches: [
        (["Should the pet's Gateway URL be set to the bridge URL?",
          "Is 18789 the usual port of the Gateway host?",
          "Does the bridge HTTP API check a bearer token?",
          "Does a good health response prove that other routes are authorized?",
          "Does /v1/openclaw-info return a credential?"], "NYNNY"),
        (["Is apiUrl set in the OpenClaw configuration?",
          "Can PUT /v1/config still change the app's settings?",
          "Is a public reverse proxy an acceptable way to publish port 8765?",
          "Does the plugin still support a token option?",
          "Is federation required for this setup?"], "YNNYN")]),
    Quiz(path: "docs/audio-hub-producer.md", batches: [
        (["May an upload chunk be 8 MiB?",
          "Does successful delivery delete the local original?",
          "Does a recording whose file changed stay in the queue?",
          "Is a version 1 journal rewritten when it is opened?",
          "Does AudioHubOutbox have a default for maxMetadataBytes?"], "NNYYN"),
        (["Are records with an observed gap removed once the audio expires?",
          "Does a metadata-only transcript create an STT job?",
          "Is the approved control state budget 16 MiB?",
          "Is an unregistered nonempty raw file backfilled automatically?",
          "Does one pass scan at most 64 complete lines per session?"], "NNYNY")]),
]

@Generable
struct Answers {
    @Guide(description: "One boolean per question, in order. true means yes.", .count(5))
    var values: [Bool]
}

@Generable
struct Choice {
    @Guide(description: "Numbers of the sections needed to answer", .maximumCount(3))
    var sections: [Int]
}

let model = SystemLanguageModel.default
let rounds = CommandLine.arguments.dropFirst().first.flatMap { Int($0) } ?? 3

func options(_ seed: Int) -> GenerationOptions {
    GenerationOptions(samplingMode: .random(probabilityThreshold: 0.9, seed: UInt64(seed)))
}

/// The reply and the tokens of everything that crossed the model boundary.
func ask<T: Generable>(_ prompt: String, _ type: T.Type, seed: Int) async throws -> (T, Int) {
    let session = LanguageModelSession()
    let reply = try await session.respond(to: prompt, generating: type, options: options(seed))
    let tokens = try await model.tokenCount(for: Prompt(prompt)) + model.tokenCount(for: T.generationSchema)
        + model.tokenCount(for: Prompt(reply.rawContent.jsonString))
    return (reply.content, tokens)
}

func answer(_ material: String, _ questions: [String], seed: Int, hint: String = "") async throws -> (String, Int) {
    let list = questions.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    let (reply, tokens) = try await ask(
        "\(material)\n\nAnswer from the text above only.\(hint)\n\(list)", Answers.self, seed: seed)
    return (reply.values.map { $0 ? "Y" : "N" }.joined(), tokens)
}

struct Tally {
    var right = 0, asked = 0, passed = 0, batches = 0, fixed = 0, first = 0, repair = 0, setup = 0
}

var tallies: [String: Tally] = [:]

func record(_ name: String, _ given: String, _ expected: String, tokens: Int, setup: Int,
            document: String, questions: [String], seed: Int) async throws {
    var tally = tallies[name] ?? Tally()
    let right = zip(given, expected).filter { $0 == $1 }.count
    tally.right += right
    tally.asked += expected.count
    tally.batches += 1
    tally.first += tokens
    tally.setup += setup
    if given == expected {
        tally.passed += 1
    } else {
        let hint = " An earlier attempt answered \(given), and at least one of those is wrong."
        let (second, cost) = try await answer(document, questions, seed: seed + 500, hint: hint)
        tally.repair += cost
        if second == expected { tally.fixed += 1 }
    }
    tallies[name] = tally
}

/// Totals so far, so that a run that is stopped still leaves a result.
func report() {
    print("\nway                      right      batches passed  after a repair  tokens: prepare  answer  repair  total/batch")
    for name in ["whole document", "summary", "headings, then sections"] {
        guard let t = tallies[name] else { continue }
        print(name.padding(toLength: 24, withPad: " ", startingAt: 0),
              "\(t.right)/\(t.asked)", "  \(t.passed)/\(t.batches)", "  \(t.passed + t.fixed)/\(t.batches)",
              "  \(t.setup)", t.first, t.repair, (t.setup + t.first + t.repair) / t.batches)
    }
}

for round in 0..<rounds {
    for quiz in quizzes {
        let document = try String(contentsOfFile: quiz.path, encoding: .utf8)
        var sections: [String] = []
        for line in document.components(separatedBy: "\n") {
            if line.hasPrefix("#") || sections.isEmpty { sections.append(line) } else { sections[sections.count - 1] += "\n" + line }
        }
        let headings = sections.enumerated()
            .map { "\($0.offset). \($0.element.components(separatedBy: "\n")[0])" }.joined(separator: "\n")
        let session = LanguageModelSession()
        let request = "\(document)\n\nSummarize this document for an engineer who will work from the summary alone. "
            + "Keep limits, conditions, exceptions and prohibitions. Use at most 300 words."
        let summary = try await session.respond(to: request, options: options(round)).content
        let summaryCost = try await model.tokenCount(for: Prompt(request)) + model.tokenCount(for: Prompt(summary))
        for (number, batch) in quiz.batches.enumerated() {
            let seed = round * 100 + number
            let list = batch.questions.joined(separator: "\n")
            let (full, fullCost) = try await answer(document, batch.questions, seed: seed)
            try await record("whole document", full, batch.answers, tokens: fullCost, setup: 0,
                             document: document, questions: batch.questions, seed: seed)
            let (short, shortCost) = try await answer(summary, batch.questions, seed: seed)
            // One summary serves every batch of its document.
            try await record("summary", short, batch.answers, tokens: shortCost,
                             setup: number == 0 ? summaryCost : 0,
                             document: document, questions: batch.questions, seed: seed)
            let (choice, choiceCost) = try await ask(
                "Sections:\n\(headings)\n\nPick the sections needed to answer:\n\(list)", Choice.self, seed: seed)
            let picked = Set(choice.sections).sorted().filter(sections.indices.contains).map { sections[$0] }
            let (looked, lookedCost) = try await answer(picked.joined(separator: "\n"), batch.questions, seed: seed)
            try await record("headings, then sections", looked, batch.answers, tokens: lookedCost, setup: choiceCost,
                             document: document, questions: batch.questions, seed: seed)
            print(quiz.path, "round", round, "batch", number, "expected", batch.answers, "whole", full,
                  "summary", short, "sections", looked, Set(choice.sections).sorted())
        }
    }
    report()
}
