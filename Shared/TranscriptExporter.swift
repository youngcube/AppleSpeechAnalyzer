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
        let words = result.words.sorted {
            $0.startMs == $1.startMs ? $0.endMs < $1.endMs : $0.startMs < $1.startMs
        }.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var start = 0
        while start < words.count {
            var end = start
            var text = ""
            var punctuationBreak: Int?
            var pauseBreak: Int?
            while end < words.count {
                let word = words[end]
                var candidate = text
                TranscriptText.append(&candidate, word.text.trimmingCharacters(in: .whitespacesAndNewlines))
                if end > start {
                    let gap = word.startMs - words[end - 1].endMs
                    if gap >= 800 { break }
                    if candidate.count > 42 || word.endMs - words[start].startMs > 5_500 {
                        // Prefer the last phrase boundary before reaching the limit.
                        end = punctuationBreak ?? pauseBreak ?? end
                        break
                    }
                    if gap >= 350, text.count >= 12 { pauseBreak = end }
                }
                text = candidate
                end += 1
                let ending = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’」』）)]】》〉»"))
                if isSentenceEnd(ending) { break }
                if ending.last.map({ ",，、:：;；".contains($0) }) == true,
                   text.count >= 12 {
                    punctuationBreak = end
                }
            }
            let segment = words[start..<end]
            let cueText = segment.reduce(into: "") { text, word in
                TranscriptText.append(&text, word.text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            cues.append(SubtitleCue(
                startMs: max(0, words[start].startMs),
                endMs: max(words[start].startMs + 1, segment.map(\.endMs).max() ?? words[start].endMs),
                text: cueText
            ))
            start = end
        }
        return cues
    }

    private static func isSentenceEnd(_ text: String) -> Bool {
        guard let last = text.last, ".!?。！？…".contains(last) else { return false }
        let abbreviations: Set<String> = ["mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.", "vs.", "e.g.", "i.e."]
        return !abbreviations.contains(text.lowercased())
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
