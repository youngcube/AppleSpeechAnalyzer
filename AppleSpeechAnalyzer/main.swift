import Foundation

private enum CLIError: LocalizedError {
    case invalidArguments
    case invalidEngine(String)
    case unsupportedSystem

    var errorDescription: String? {
        switch self {
        case .invalidArguments:
            return "Usage: AppleSpeechAnalyzer <input-audio-path> <output-json-path> [locale] [--engine dictation|speech]"
        case let .invalidEngine(value):
            return "Unknown engine '\(value)'. Supported engines: dictation, speech."
        case .unsupportedSystem:
            return "Apple SpeechAnalyzer requires macOS 26 or later."
        }
    }
}

private struct CLIOptions {
    let inputURL: URL
    let outputURL: URL
    let locale: String
    let engine: RecognitionEngine
}

private func parseArguments(_ arguments: [String]) throws -> CLIOptions {
    var positional: [String] = []
    var explicitEngine: RecognitionEngine?
    var index = 1
    while index < arguments.count {
        let arg = arguments[index]
        if arg == "--engine" {
            guard explicitEngine == nil, index + 1 < arguments.count else { throw CLIError.invalidArguments }
            let rawValue = arguments[index + 1].lowercased()
            guard let parsed = RecognitionEngine(rawValue: rawValue) else {
                throw CLIError.invalidEngine(arguments[index + 1])
            }
            explicitEngine = parsed
            index += 2
        } else if arg.hasPrefix("--engine=") {
            guard explicitEngine == nil else { throw CLIError.invalidArguments }
            let rawValue = String(arg.dropFirst("--engine=".count))
            guard let parsed = RecognitionEngine(rawValue: rawValue.lowercased()) else {
                throw CLIError.invalidEngine(rawValue)
            }
            explicitEngine = parsed
            index += 1
        } else if arg.hasPrefix("-") {
            throw CLIError.invalidArguments
        } else {
            positional.append(arg)
            index += 1
        }
    }

    guard (2...4).contains(positional.count) else { throw CLIError.invalidArguments }
    let engine: RecognitionEngine
    if positional.count == 4 {
        guard explicitEngine == nil else { throw CLIError.invalidArguments }
        guard let parsed = RecognitionEngine(rawValue: positional[3].lowercased()) else {
            throw CLIError.invalidEngine(positional[3])
        }
        engine = parsed
    } else {
        engine = explicitEngine ?? .dictation
    }

    let inputURL = URL(fileURLWithPath: NSString(string: positional[0]).expandingTildeInPath)
    let outputURL = URL(fileURLWithPath: NSString(string: positional[1]).expandingTildeInPath)
    let locale = positional.count >= 3 ? positional[2] : "en-US"
    return CLIOptions(inputURL: inputURL, outputURL: outputURL, locale: locale, engine: engine)
}

private func writeDiagnostic(_ message: String) {
    FileHandle.standardError.write(Data("[AppleSpeechAnalyzer] \(message)\n".utf8))
}

private func run() async throws {
    let options = try parseArguments(CommandLine.arguments)
    guard #available(macOS 26.0, *) else { throw CLIError.unsupportedSystem }

    let result = try await SpeechRecognitionService().analyze(
        audioURL: options.inputURL,
        requestedLocaleIdentifier: options.locale,
        engine: options.engine
    ) { event in
        if case let .downloadingAssets(locale) = event {
            writeDiagnostic("Downloading Apple Speech assets for \(locale)...")
        }
    }
    try TranscriptExporter.write(result, to: options.outputURL, format: .json)
    writeDiagnostic("Recognized \(result.words.count) timed words using \(result.locale) (\(options.engine.rawValue)).")
}

do {
    try await run()
} catch {
    writeDiagnostic("Error: \(error.localizedDescription)")
    exit(EXIT_FAILURE)
}
