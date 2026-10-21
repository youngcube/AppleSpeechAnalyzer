import Foundation

private enum CLIError: LocalizedError {
    case invalidArguments
    case unsupportedSystem

    var errorDescription: String? {
        switch self {
        case .invalidArguments:
            return "Usage: AppleSpeechAnalyzer <input-audio-path> <output-json-path> [locale]"
        case .unsupportedSystem:
            return "Apple SpeechAnalyzer requires macOS 26 or later."
        }
    }
}

private func writeDiagnostic(_ message: String) {
    FileHandle.standardError.write(Data("[AppleSpeechAnalyzer] \(message)\n".utf8))
}

private func run() async throws {
    guard CommandLine.arguments.count == 3 || CommandLine.arguments.count == 4 else {
        throw CLIError.invalidArguments
    }
    guard #available(macOS 26.0, *) else { throw CLIError.unsupportedSystem }

    let inputURL = URL(fileURLWithPath: NSString(string: CommandLine.arguments[1]).expandingTildeInPath)
    let outputURL = URL(fileURLWithPath: NSString(string: CommandLine.arguments[2]).expandingTildeInPath)
    let locale = CommandLine.arguments.count == 4 ? CommandLine.arguments[3] : "en-US"
    let result = try await SpeechRecognitionService().analyze(
        audioURL: inputURL, requestedLocaleIdentifier: locale
    ) { event in
        if case let .downloadingAssets(locale) = event {
            writeDiagnostic("Downloading Apple Speech assets for \(locale)...")
        }
    }
    try TranscriptExporter.write(result, to: outputURL, format: .json)
    writeDiagnostic("Recognized \(result.words.count) timed words using \(result.locale).")
}

do {
    try await run()
} catch {
    writeDiagnostic("Error: \(error.localizedDescription)")
    exit(EXIT_FAILURE)
}
