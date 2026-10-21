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
                        text: last.text + fragment.text, startMs: last.startMs,
                        endMs: last.endMs, confidence: last.confidence
                    ))
                } else {
                    prefix += fragment.text
                }
            } else {
                if !prefix.isEmpty {
                    let first = fragmentWords[0]
                    fragmentWords[0] = WordResult(
                        text: prefix + first.text, startMs: first.startMs,
                        endMs: first.endMs, confidence: first.confidence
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
    /// Preserve supplied whitespace; join timestamped words naturally for subtitles.
    static func append(_ transcript: inout String, _ fragment: String) {
        guard !fragment.isEmpty else { return }
        if let previous = transcript.last, let next = fragment.first,
           !previous.isWhitespace, !next.isWhitespace,
           (!next.isPunctuation || (isOpeningPunctuation(next, after: nil)
                && (next != "\"" && next != "'" || fragment.count > 1))),
           !"([{（【「『“‘".contains(previous),
           !isUnspacedCharacter(previous), !isUnspacedCharacter(next) {
            transcript.append(" ")
        }
        transcript.append(fragment)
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
}
