import Foundation
import NaturalLanguage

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
    private static let maxVisualWidth = 44
    private static let maxDurationMs: Int64 = 5_500
    private static let hardPauseMs: Int64 = 800
    private static let softPauseMs: Int64 = 250
    private static let minPunctuationBreakWidth = 8
    private static let minPauseBreakWidth = 12
    private static let softClauseBreakWidth = 28

    static func cues(for result: AnalysisResult) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let words = result.words.sorted {
            $0.startMs == $1.startMs ? $0.endMs < $1.endMs : $0.startMs < $1.startMs
        }.compactMap { word -> WordResult? in
            let cleaned = TranscriptText.normalizeSpacing(
                word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            guard !cleaned.isEmpty else { return nil }
            return WordResult(
                text: cleaned, startMs: word.startMs,
                endMs: word.endMs, confidence: word.confidence
            )
        }
        guard !words.isEmpty else { return [] }

        let validBreakIndices = wordBoundaryIndices(in: words, localeIdentifier: result.locale)
        var start = 0
        while start < words.count {
            var end = start
            var text = ""
            var punctuationBreak: Int?
            var pauseBreak: Int?
            var wordBreak: Int?
            while end < words.count {
                let word = words[end]
                var candidate = text
                TranscriptText.append(&candidate, word.text)
                let candidateWidth = TranscriptText.visualWidth(candidate)
                if end > start {
                    let gap = word.startMs - words[end - 1].endMs
                    if gap >= hardPauseMs { break }
                    let isBoundary = validBreakIndices.contains(end)
                    if candidateWidth > maxVisualWidth || word.endMs - words[start].startMs > maxDurationMs {
                        // Prefer the last punctuation, pause, or word boundary before reaching the limit.
                        let fallback = isBoundary ? end : (wordBreak ?? end)
                        end = punctuationBreak ?? pauseBreak ?? fallback
                        break
                    }
                    let currentWidth = TranscriptText.visualWidth(text)
                    if gap >= softPauseMs, currentWidth >= minPauseBreakWidth, isBoundary {
                        pauseBreak = end
                    }
                    if isBoundary {
                        wordBreak = end
                    }
                }
                text = candidate
                end += 1
                let ending = word.text
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’」』）)]】》〉»"))
                if isSentenceEnd(ending) { break }
                if let last = ending.last, ",，、:：;；".contains(last) {
                    if candidateWidth >= softClauseBreakWidth, last != "、" {
                        break
                    }
                    if candidateWidth >= minPunctuationBreakWidth {
                        punctuationBreak = end
                    }
                }
            }
            if end == start { end = min(start + 1, words.count) }
            let segment = words[start..<end]
            let cueText = segment.reduce(into: "") { text, word in
                TranscriptText.append(&text, word.text)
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

    private static func wordBoundaryIndices(in words: [WordResult], localeIdentifier: String) -> Set<Int> {
        guard words.count > 1 else { return [] }
        var joined = ""
        var wordStarts: [String.Index] = []
        wordStarts.reserveCapacity(words.count)
        for word in words {
            TranscriptText.append(&joined, word.text)
            let start = joined.index(
                joined.endIndex, offsetBy: -word.text.count, limitedBy: joined.startIndex
            ) ?? joined.startIndex
            wordStarts.append(start)
        }

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = joined
        if let language = nlLanguage(for: localeIdentifier) {
            tokenizer.setLanguage(language)
        }
        var tokenRanges: [Range<String.Index>] = []
        tokenizer.enumerateTokens(in: joined.startIndex..<joined.endIndex) { range, _ in
            tokenRanges.append(range)
            return true
        }

        var boundaries = Set<Int>()
        var tokenIndex = 0
        for index in 1..<words.count {
            let position = wordStarts[index]
            while tokenIndex < tokenRanges.count, tokenRanges[tokenIndex].upperBound <= position {
                tokenIndex += 1
            }
            let insideToken = tokenIndex < tokenRanges.count
                && tokenRanges[tokenIndex].lowerBound < position
                && position < tokenRanges[tokenIndex].upperBound
            if !insideToken && !splitsNumericSequence(previous: words[index - 1].text, next: words[index].text) {
                boundaries.insert(index)
            }
        }
        return boundaries
    }

    private static func nlLanguage(for localeIdentifier: String) -> NLLanguage? {
        let locale = Locale(identifier: localeIdentifier)
        guard let code = locale.language.languageCode?.identifier.lowercased() else { return nil }
        if code == "zh" {
            let script = locale.language.script?.identifier.lowercased()
            let region = locale.region?.identifier.lowercased()
            if script == "hant" || region == "tw" || region == "hk" || region == "mo" {
                return .traditionalChinese
            }
            return .simplifiedChinese
        }
        return NLLanguage(rawValue: code)
    }

    private static func splitsNumericSequence(previous: String, next: String) -> Bool {
        guard let prevLast = previous.last, let nextFirst = next.first else { return false }
        let isPrevNumber = (prevLast.isASCII && prevLast.isNumber)
            || "零〇一二两三四五六七八九十百千万亿".contains(prevLast)
        let isNextNumericPart = (nextFirst.isASCII && nextFirst.isNumber) || nextFirst == "%" || nextFirst == "."
        return isPrevNumber && isNextNumericPart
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
