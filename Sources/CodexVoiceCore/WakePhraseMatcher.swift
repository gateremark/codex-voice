import Foundation

public struct WakePhraseMatch: Equatable, Sendable {
    /// Text spoken after the wake phrase. `nil` means the user said only the
    /// wake phrase and expects a fresh command-listening window.
    public let command: String?

    public init(command: String?) {
        self.command = command
    }
}

/// Conservative parser for the local wake phrase.
///
/// Recognition requests can accumulate room speech before the actual wake
/// phrase, so detection scans token boundaries rather than requiring the
/// phrase to be the first transcript token. Apple Speech can render this
/// unusual product name as “code X”, “codecs”, or “cortex”; those narrow
/// acoustic variants are accepted only after the greeting token.
public enum WakePhraseMatcher {
    public static func match(_ transcript: String) -> WakePhraseMatch? {
        var words: [(value: String, range: Range<String.Index>)] = []
        transcript.enumerateSubstrings(
            in: transcript.startIndex..<transcript.endIndex,
            options: [.byWords, .localized]
        ) { substring, range, _, _ in
            guard let substring else { return }
            words.append((
                value: substring.folding(
                    options: [.caseInsensitive, .diacriticInsensitive],
                    locale: Locale(identifier: "en_US_POSIX")
                ).lowercased(),
                range: range
            ))
        }

        var wakePhraseEnd: String.Index?
        for index in words.indices where words[index].value == "hey"
            || words[index].value == "hay" {
            let productIndex = words.index(after: index)
            guard productIndex < words.endIndex else { continue }

            if ["codex", "codecs", "cortex"].contains(words[productIndex].value) {
                wakePhraseEnd = words[productIndex].range.upperBound
                break
            }

            let xIndex = words.index(after: productIndex)
            if xIndex < words.endIndex,
               ["code", "could"].contains(words[productIndex].value),
               words[xIndex].value == "x" {
                wakePhraseEnd = words[xIndex].range.upperBound
                break
            }
        }
        guard let wakePhraseEnd else { return nil }

        var suffix = String(transcript[wakePhraseEnd...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let spokenSeparators = CharacterSet(charactersIn: ",;:!?")
        while let scalar = suffix.unicodeScalars.first,
              spokenSeparators.contains(scalar) {
            suffix.removeFirst()
            suffix = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return WakePhraseMatch(command: suffix.isEmpty ? nil : suffix)
    }
}
