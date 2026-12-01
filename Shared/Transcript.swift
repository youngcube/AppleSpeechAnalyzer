import Foundation

struct WordResult: Codable, Sendable {
    let text: String
    let startMs: Int64
    let endMs: Int64
    let confidence: Double
}

struct AnalysisResult: Codable, Sendable {
    let locale: String
    let transcript: String
    let words: [WordResult]
}

struct TranscriptFragment: Sendable {
    let text: String
    let words: [WordResult]

    static func timedWords(in fragments: [TranscriptFragment]) -> [WordResult] {
        var words: [WordResult] = []
        var prefix = ""
        for fragment in fragments {
            var fragmentWords = fragment.words
            if fragmentWords.isEmpty {
                if let last = words.popLast() {
                    words.append(WordResult(
                        text: TranscriptText.normalizeSpacing(last.text + fragment.text),
                        startMs: last.startMs,
                        endMs: last.endMs,
                        confidence: last.confidence
                    ))
                } else {
                    prefix += fragment.text
                }
            } else {
                if !prefix.isEmpty {
                    let first = fragmentWords[0]
                    fragmentWords[0] = WordResult(
                        text: TranscriptText.normalizeSpacing(prefix + first.text),
                        startMs: first.startMs,
                        endMs: first.endMs,
                        confidence: first.confidence
                    )
                    prefix = ""
                }
                words.append(contentsOf: fragmentWords)
            }
        }
        return words
    }
}

enum TranscriptText {
    private static let cjkClosingPunctuation: Set<Character> = Set("，。！？；：、）】》〉」』")
    private static let cjkOpeningPunctuation: Set<Character> = Set("（【《〈「『")

    /// Remove stray horizontal spaces adjacent to full-width CJK punctuation
    /// (e.g. SpeechTranscriber's "你好 ，" -> "你好，").
    static func normalizeSpacing(_ text: String) -> String {
        guard text.contains(where: { cjkClosingPunctuation.contains($0) || cjkOpeningPunctuation.contains($0) }) else {
            return text
        }
        var result = ""
        result.reserveCapacity(text.count)
        var pendingSpaces = ""
        var afterOpening = false
        for character in text {
            if character == " " || character == "\t" {
                if !afterOpening {
                    pendingSpaces.append(character)
                }
                continue
            }
            if cjkClosingPunctuation.contains(character) {
                pendingSpaces.removeAll(keepingCapacity: true)
                result.append(character)
                afterOpening = false
            } else if cjkOpeningPunctuation.contains(character) {
                result.append(pendingSpaces)
                pendingSpaces.removeAll(keepingCapacity: true)
                result.append(character)
                afterOpening = true
            } else {
                result.append(pendingSpaces)
                pendingSpaces.removeAll(keepingCapacity: true)
                result.append(character)
                afterOpening = false
            }
        }
        result.append(pendingSpaces)
        return result
    }

    /// Preserve supplied whitespace; join timestamped words naturally for subtitles.
    static func append(_ transcript: inout String, _ fragment: String) {
        var piece = normalizeSpacing(fragment)
        guard !piece.isEmpty else { return }
        if let first = piece.first, cjkClosingPunctuation.contains(first) {
            while let last = transcript.last, last == " " || last == "\t" {
                transcript.removeLast()
            }
        }
        if let previous = transcript.last, cjkOpeningPunctuation.contains(previous) {
            while let first = piece.first, first == " " || first == "\t" {
                piece.removeFirst()
            }
            guard !piece.isEmpty else { return }
        }
        if let previous = transcript.last, let next = piece.first,
           !previous.isWhitespace, !next.isWhitespace,
           (!next.isPunctuation || (isOpeningPunctuation(next, after: nil)
                && (next != "\"" && next != "'" || piece.count > 1))),
           !"([{（【「『“‘".contains(previous),
           !isUnspacedCharacter(previous), !isUnspacedCharacter(next) {
            transcript.append(" ")
        }
        transcript.append(piece)
    }

    /// Approximate visual width for subtitle line sizing (CJK/full-width = 2, others = 1).
    static func visualWidth(_ text: String) -> Int {
        text.reduce(into: 0) { width, character in
            width += isFullWidthCharacter(character) ? 2 : 1
        }
    }

    static func isOpeningPunctuation(_ character: Character, after previous: Character?) -> Bool {
        if "([{（【「『“‘《〈".contains(character) { return true }
        if character == "\"" || character == "'" {
            guard let previous else { return true }
            return previous.isWhitespace || ",:;，：；([{（".contains(previous)
        }
        return false
    }

    private static func isUnspacedCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            switch $0.value {
            case 0x2E80...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF, 0xFF01...0xFF9F:
                return true
            default:
                return false
            }
        }
    }

    private static func isFullWidthCharacter(_ character: Character) -> Bool {
        if isUnspacedCharacter(character) { return true }
        return character.unicodeScalars.contains {
            (0xAC00...0xD7AF).contains($0.value)
        }
    }
}
