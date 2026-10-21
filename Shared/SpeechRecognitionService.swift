import AVFoundation
import CoreMedia
import Foundation
import Speech

enum RecognitionEvent: Sendable {
    case preparingAudio
    case downloadingAssets(String)
    case recognizing
    case fragment(String)
}

enum RecognitionError: LocalizedError {
    case unavailable
    case unsupportedLocale(String)
    case missingInput(String)
    case noWords

    var errorDescription: String? {
        switch self {
        case .unavailable: return "SpeechTranscriber 在这台 Mac 上不可用。"
        case let .unsupportedLocale(locale): return "Apple Speech 不支持识别语言：\(locale)。"
        case let .missingInput(path): return "找不到输入文件：\(path)"
        case .noWords: return "没有识别到带时间戳的文字，请检查文件内容和识别语言。"
        }
    }
}

/// Shared by the CLI and AppKit targets. File work runs outside the UI actor.
@available(macOS 26.0, *)
actor SpeechRecognitionService {
    static func supportedLocales() async -> [Locale] {
        await SpeechTranscriber.supportedLocales
    }

    func analyze(
        audioURL: URL,
        requestedLocaleIdentifier: String,
        onEvent: @escaping @Sendable (RecognitionEvent) -> Void = { _ in }
    ) async throws -> AnalysisResult {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw RecognitionError.missingInput(audioURL.path)
        }
        guard SpeechTranscriber.isAvailable else { throw RecognitionError.unavailable }
        guard let locale = await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: requestedLocaleIdentifier)
        ) else { throw RecognitionError.unsupportedLocale(requestedLocaleIdentifier) }

        onEvent(.preparingAudio)
        let audioFile = try AVAudioFile(forReading: audioURL)
        try Task.checkCancellation()

        let transcriber = SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
        let modules: [any SpeechModule] = [transcriber]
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
            for try await result in transcriber.results {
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
                let words = fragments.flatMap(\.words).sorted {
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

    private static func makeFragment(from attributedText: AttributedString) -> TranscriptFragment {
        var words: [WordResult] = []
        for run in attributedText.runs {
            guard let timeRange = run.audioTimeRange else { continue }
            let text = String(attributedText[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
            let start = CMTimeGetSeconds(timeRange.start)
            let duration = CMTimeGetSeconds(timeRange.duration)
            guard !text.isEmpty, start.isFinite, duration.isFinite, duration > 0 else { continue }
            let startMs = max(0, Int64((start * 1_000).rounded()))
            words.append(WordResult(
                text: text, startMs: startMs,
                endMs: max(startMs + 1, Int64(((start + duration) * 1_000).rounded())),
                confidence: run.transcriptionConfidence ?? 0
            ))
        }
        return TranscriptFragment(text: String(attributedText.characters), words: words)
    }
}
