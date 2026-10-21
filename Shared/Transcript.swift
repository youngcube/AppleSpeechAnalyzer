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
}

enum TranscriptText {
    /// Preserve supplied whitespace; join timestamped words naturally for subtitles.
    static func append(_ transcript: inout String, _ fragment: String) {
        guard !fragment.isEmpty else { return }
        if let previous = transcript.last, let next = fragment.first,
           !previous.isWhitespace, !next.isWhitespace,
           !next.isPunctuation, !"([{（【「『“‘".contains(previous),
           !isUnspacedCharacter(previous), !isUnspacedCharacter(next) {
            transcript.append(" ")
        }
        transcript.append(fragment)
    }

    private static func isUnspacedCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            switch $0.value {
            case 0x2E80...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF, 0xFF66...0xFF9F:
                return true
            default:
                return false
            }
        }
    }
}
