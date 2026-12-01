import AVFoundation
import CoreMedia
import Foundation
import Speech

enum RecognitionEngine: String, CaseIterable, Sendable {
    case dictation
    case speech

    var displayName: String {
        switch self {
        case .dictation: return "听写引擎（自动标点 · 推荐）"
        case .speech: return "通用转写（SpeechTranscriber）"
        }
    }

    var shortDisplayName: String {
        switch self {
        case .dictation: return "听写引擎"
        case .speech: return "通用转写"
        }
    }
}

enum RecognitionEvent: Sendable {
    case preparingAudio
    case downloadingAssets(String)
    case recognizing
    case fragment(String)
}

enum RecognitionError: LocalizedError {
    case unavailable(RecognitionEngine)
    case unsupportedLocale(String)
    case missingInput(String)
    case noWords

    var errorDescription: String? {
        switch self {
        case let .unavailable(engine): return "\(engine.shortDisplayName) 在这台 Mac 上不可用。"
        case let .unsupportedLocale(locale): return "当前识别引擎不支持识别语言：\(locale)。"
        case let .missingInput(path): return "找不到输入文件：\(path)"
        case .noWords: return "没有识别到带时间戳的文字，请检查文件内容和识别语言。"
        }
    }
}

@available(macOS 26.0, *)
private protocol TranscribedResult: SpeechModuleResult {
    var text: AttributedString { get }
}

@available(macOS 26.0, *)
extension SpeechTranscriber.Result: TranscribedResult {}

@available(macOS 26.0, *)
extension DictationTranscriber.Result: TranscribedResult {}

/// Shared by the CLI and AppKit targets. File work runs outside the UI actor.
@available(macOS 26.0, *)
actor SpeechRecognitionService {
    static func supportedLocales(for engine: RecognitionEngine = .dictation) async -> [Locale] {
        switch engine {
        case .dictation:
            return await DictationTranscriber.supportedLocales
        case .speech:
            guard SpeechTranscriber.isAvailable else { return [] }
            return await SpeechTranscriber.supportedLocales
        }
    }

    func analyze(
        audioURL: URL,
        requestedLocaleIdentifier: String,
        engine: RecognitionEngine = .dictation,
        onEvent: @escaping @Sendable (RecognitionEvent) -> Void = { _ in }
    ) async throws -> AnalysisResult {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw RecognitionError.missingInput(audioURL.path)
        }
        let requestedLocale = Locale(identifier: requestedLocaleIdentifier)

        switch engine {
        case .dictation:
            guard !(await DictationTranscriber.supportedLocales).isEmpty else {
                throw RecognitionError.unavailable(engine)
            }
            guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: requestedLocale) else {
                throw RecognitionError.unsupportedLocale(requestedLocaleIdentifier)
            }
            onEvent(.preparingAudio)
            let audioFile = try AVAudioFile(forReading: audioURL)
            try Task.checkCancellation()
            let transcriber = DictationTranscriber(
                locale: locale,
                contentHints: [],
                transcriptionOptions: [.punctuation],
                reportingOptions: [],
                attributeOptions: [.audioTimeRange, .transcriptionConfidence]
            )
            return try await runAnalysis(module: transcriber, locale: locale, audioFile: audioFile, onEvent: onEvent)

        case .speech:
            guard SpeechTranscriber.isAvailable else { throw RecognitionError.unavailable(engine) }
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) else {
                throw RecognitionError.unsupportedLocale(requestedLocaleIdentifier)
            }
            onEvent(.preparingAudio)
            let audioFile = try AVAudioFile(forReading: audioURL)
            try Task.checkCancellation()
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [],
                attributeOptions: [.audioTimeRange, .transcriptionConfidence]
            )
            return try await runAnalysis(module: transcriber, locale: locale, audioFile: audioFile, onEvent: onEvent)
        }
    }

    private func runAnalysis<Module: SpeechModule>(
        module: Module,
        locale: Locale,
        audioFile: AVAudioFile,
        onEvent: @escaping @Sendable (RecognitionEvent) -> Void
    ) async throws -> AnalysisResult where Module.Result: TranscribedResult {
        let modules: [any SpeechModule] = [module]
        if await AssetInventory.status(forModules: modules) != .installed,
           let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
            onEvent(.downloadingAssets(locale.identifier))
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await request.downloadAndInstall()
            } onCancel: {
                request.progress.cancel()
            }
        }
        try Task.checkCancellation()

        let analyzer = SpeechAnalyzer(modules: modules)
        let resultTask = Task<[TranscriptFragment], Error> {
            var fragments: [TranscriptFragment] = []
            for try await result in module.results {
                try Task.checkCancellation()
                guard result.isFinal else { continue }
                let fragment = Self.makeFragment(from: result.text)
                if !fragment.text.isEmpty || !fragment.words.isEmpty {
                    fragments.append(fragment)
                    onEvent(.fragment(fragment.text))
                }
            }
            return fragments
        }

        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await analyzer.prepareToAnalyze(in: audioFile.processingFormat)
                onEvent(.recognizing)
                _ = try await analyzer.analyzeSequence(from: audioFile)
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                let fragments = try await resultTask.value
                try Task.checkCancellation()
                let words = TranscriptFragment.timedWords(in: fragments).sorted {
                    $0.startMs == $1.startMs ? $0.endMs < $1.endMs : $0.startMs < $1.startMs
                }
                guard !words.isEmpty else { throw RecognitionError.noWords }
                let transcript = fragments.map(\.text).reduce(into: "", TranscriptText.append)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return AnalysisResult(locale: locale.identifier, transcript: transcript, words: words)
            } catch {
                resultTask.cancel()
                await analyzer.cancelAndFinishNow()
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            resultTask.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    nonisolated static func makeFragment(from attributedText: AttributedString) -> TranscriptFragment {
        // Timing attributes describe spoken words. Punctuation can live in separate
        // runs with no timing, or with a zero duration, so retain the text between
        // timed runs instead of rebuilding the transcript from those runs alone.
        let timedRuns = attributedText.runs.filter { run in
            guard let range = run.audioTimeRange else { return false }
            let start = CMTimeGetSeconds(range.start)
            let duration = CMTimeGetSeconds(range.duration)
            return start.isFinite && duration.isFinite && duration > 0
                && attributedText[run.range].characters.contains { !$0.isWhitespace && !$0.isPunctuation }
        }
        var words: [WordResult] = []
        var textStart = attributedText.startIndex
        for (index, run) in timedRuns.enumerated() {
            let timeRange = run.audioTimeRange!
            var textEnd = attributedText.endIndex
            if index + 1 < timedRuns.count {
                textEnd = timedRuns[index + 1].range.lowerBound
                // Opening quotes/brackets belong to the following word; closing
                // punctuation belongs to the word that precedes it.
                while textEnd > run.range.upperBound {
                    let previous = attributedText.characters.index(before: textEnd)
                    let character = attributedText.characters[previous]
                    let before = previous > attributedText.startIndex
                        ? attributedText.characters[attributedText.characters.index(before: previous)] : nil
                    guard character.isWhitespace || TranscriptText.isOpeningPunctuation(character, after: before) else { break }
                    textEnd = previous
                }
            }
            let text = TranscriptText.normalizeSpacing(
                String(attributedText[textStart..<textEnd].characters)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
            let start = CMTimeGetSeconds(timeRange.start)
            let duration = CMTimeGetSeconds(timeRange.duration)
            let startMs = max(0, Int64((start * 1_000).rounded()))
            words.append(WordResult(
                text: text, startMs: startMs,
                endMs: max(startMs + 1, Int64(((start + duration) * 1_000).rounded())),
                confidence: run.transcriptionConfidence ?? 0
            ))
            textStart = textEnd
        }
        return TranscriptFragment(
            text: TranscriptText.normalizeSpacing(String(attributedText.characters)),
            words: words
        )
    }
}
