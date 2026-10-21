import Foundation

enum TranscriptFormat: String, CaseIterable, Sendable {
    case json
    case srt
    case plainText = "txt"
}

struct SubtitleCue: Sendable {
    let startMs: Int64
    let endMs: Int64
    let text: String
}

enum TranscriptExporter {
    static func cues(for result: AnalysisResult) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var current: [WordResult] = []
        var currentText = ""

        func flush() {
            guard let first = current.first else { return }
            cues.append(SubtitleCue(
                startMs: max(0, first.startMs),
                endMs: max(first.startMs + 1, current.map(\.endMs).max() ?? first.endMs),
                text: currentText
            ))
            current.removeAll(keepingCapacity: true)
            currentText = ""
        }

        let words = result.words.sorted {
            $0.startMs == $1.startMs ? $0.endMs < $1.endMs : $0.startMs < $1.startMs
        }
        for word in words where !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let first = current.first, let last = current.last {
                let endsSentence = last.text.last.map { ".!?。！？；;".contains($0) } ?? false
                if word.startMs - last.endMs >= 1_200 || word.endMs - first.startMs > 5_500
                    || current.count >= 10 || currentText.count + word.text.count > 42 || endsSentence {
                    flush()
                }
            }
            current.append(word)
            TranscriptText.append(&currentText, word.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        flush()
        return cues
    }

    static func content(_ result: AnalysisResult, format: TranscriptFormat) throws -> String {
        switch format {
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(result), as: UTF8.self)
        case .srt:
            return cues(for: result).enumerated().map { index, cue in
                "\(index + 1)\n\(timestamp(cue.startMs)) --> \(timestamp(cue.endMs))\n\(cue.text)\n\n"
            }.joined()
        case .plainText:
            let lines = cues(for: result).map(\.text)
            return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
        }
    }

    static func write(_ result: AnalysisResult, to url: URL, format: TranscriptFormat) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content(result, format: format).write(to: url, atomically: true, encoding: .utf8)
    }

    private static func timestamp(_ milliseconds: Int64) -> String {
        let total = max(0, milliseconds)
        return String(format: "%02lld:%02lld:%02lld,%03lld",
                      total / 3_600_000, (total % 3_600_000) / 60_000,
                      (total % 60_000) / 1_000, total % 1_000)
    }
}
