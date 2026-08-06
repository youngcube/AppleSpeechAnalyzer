import AVFoundation
import CoreMedia
import Foundation
import Speech

private struct WordResult: Codable, Sendable {
    let text: String
    let startMs: Int64
    let endMs: Int64
    let confidence: Double
}

private struct AnalysisResult: Codable, Sendable {
    let locale: String
    let transcript: String
    let words: [WordResult]
}

private struct TranscriptFragment: Sendable {
    let text: String
    let words: [WordResult]
}

private enum AnalyzerError: LocalizedError {
    case invalidArguments
    case unsupportedSystem
    case unavailable
    case unsupportedLocale(String)
    case missingInput(String)
    case noWords

    var errorDescription: String? {
        switch self {
        case .invalidArguments:
            return "Usage: AppleSpeechAnalyzer <input-audio-path> <output-json-path> [locale]"
        case .unsupportedSystem:
            return "Apple SpeechAnalyzer requires macOS 26 or later."
        case .unavailable:
            return "SpeechTranscriber is not available on this Mac."
        case let .unsupportedLocale(locale):
            return "SpeechTranscriber does not support locale \(locale)."
        case let .missingInput(path):
            return "Input audio file does not exist: \(path)"
        case .noWords:
            return "Apple Speech did not recognize any timed words."
        }
    }
}

@available(macOS 26.0, *)
private func analyze(audioURL: URL, requestedLocaleIdentifier: String) async throws -> AnalysisResult {
    guard SpeechTranscriber.isAvailable else {
        throw AnalyzerError.unavailable
    }

    let requestedLocale = Locale(identifier: requestedLocaleIdentifier)
    guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) else {
        throw AnalyzerError.unsupportedLocale(requestedLocaleIdentifier)
    }

    let transcriber = SpeechTranscriber(
        locale: supportedLocale,
        transcriptionOptions: [],
        reportingOptions: [],
        attributeOptions: [.audioTimeRange, .transcriptionConfidence]
    )

    let modules: [any SpeechModule] = [transcriber]
    if await AssetInventory.status(forModules: modules) != .installed,
       let installationRequest = try await AssetInventory.assetInstallationRequest(
           supporting: modules
       ) {
        writeDiagnostic("Downloading Apple Speech assets for \(supportedLocale.identifier)...")
        try await installationRequest.downloadAndInstall()
    }

    let audioFile = try AVAudioFile(forReading: audioURL)
    let analyzer = SpeechAnalyzer(modules: modules)
    try await analyzer.prepareToAnalyze(in: audioFile.processingFormat)

    let resultTask = Task<[TranscriptFragment], Error> {
        var fragments: [TranscriptFragment] = []
        for try await result in transcriber.results {
            let fragment = makeFragment(from: result.text)
            if !fragment.text.isEmpty || !fragment.words.isEmpty {
                fragments.append(fragment)
            }
        }
        return fragments
    }

    do {
        _ = try await analyzer.analyzeSequence(from: audioFile)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let fragments = try await resultTask.value
        let words = fragments
            .flatMap(\.words)
            .sorted {
                if $0.startMs == $1.startMs {
                    return $0.endMs < $1.endMs
                }
                return $0.startMs < $1.startMs
            }

        guard !words.isEmpty else {
            throw AnalyzerError.noWords
        }

        let transcript = fragments
            .map(\.text)
            .reduce(into: "", appendTranscriptFragment)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return AnalysisResult(
            locale: supportedLocale.identifier,
            transcript: transcript,
            words: words
        )
    } catch {
        resultTask.cancel()
        throw error
    }
}

@available(macOS 26.0, *)
private func makeFragment(from attributedText: AttributedString) -> TranscriptFragment {
    let fragmentText = String(attributedText.characters)
    var words: [WordResult] = []

    for run in attributedText.runs {
        guard let timeRange = run.audioTimeRange else {
            continue
        }

        let rawText = String(attributedText[run.range].characters)
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let startSeconds = CMTimeGetSeconds(timeRange.start)
        let durationSeconds = CMTimeGetSeconds(timeRange.duration)
        guard !text.isEmpty,
              startSeconds.isFinite,
              durationSeconds.isFinite,
              durationSeconds > 0 else {
            continue
        }

        let startMs = milliseconds(from: startSeconds)
        let endMs = max(startMs + 1, milliseconds(from: startSeconds + durationSeconds))
        words.append(
            WordResult(
                text: text,
                startMs: startMs,
                endMs: endMs,
                confidence: run.transcriptionConfidence ?? 0
            )
        )
    }

    return TranscriptFragment(text: fragmentText, words: words)
}

private func appendTranscriptFragment(_ transcript: inout String, _ fragment: String) {
    guard !fragment.isEmpty else {
        return
    }
    guard let previous = transcript.last, let next = fragment.first else {
        transcript.append(fragment)
        return
    }

    if !previous.isWhitespace,
       !next.isWhitespace,
       !next.isPunctuation,
       !previous.isPunctuation {
        transcript.append(" ")
    }
    transcript.append(fragment)
}

private func milliseconds(from seconds: Double) -> Int64 {
    max(0, Int64((seconds * 1_000).rounded()))
}

private func writeResult(_ result: AnalysisResult, to outputURL: URL) throws {
    let outputDirectory = outputURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(
        at: outputDirectory,
        withIntermediateDirectories: true
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(result)
    try data.write(to: outputURL, options: .atomic)
}

private func writeDiagnostic(_ message: String) {
    guard let data = "[AppleSpeechAnalyzer] \(message)\n".data(using: .utf8) else {
        return
    }
    FileHandle.standardError.write(data)
}

private func run() async throws {
    guard CommandLine.arguments.count == 3 || CommandLine.arguments.count == 4 else {
        throw AnalyzerError.invalidArguments
    }

    guard #available(macOS 26.0, *) else {
        throw AnalyzerError.unsupportedSystem
    }

    let inputPath = NSString(string: CommandLine.arguments[1]).expandingTildeInPath
    let outputPath = NSString(string: CommandLine.arguments[2]).expandingTildeInPath
    let localeIdentifier = CommandLine.arguments.count == 4
        ? CommandLine.arguments[3]
        : "en-US"

    guard FileManager.default.fileExists(atPath: inputPath) else {
        throw AnalyzerError.missingInput(inputPath)
    }

    let result = try await analyze(
        audioURL: URL(fileURLWithPath: inputPath),
        requestedLocaleIdentifier: localeIdentifier
    )
    try writeResult(result, to: URL(fileURLWithPath: outputPath))
    writeDiagnostic("Recognized \(result.words.count) timed words using \(result.locale).")
}

do {
    try await run()
} catch {
    writeDiagnostic("Error: \(error.localizedDescription)")
    exit(EXIT_FAILURE)
}
