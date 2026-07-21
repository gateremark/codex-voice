import Foundation

/// A conservative decision about speech observed while Codex audio is
/// playing. The gate deliberately prefers a missed interruption to treating
/// speaker echo as a user command.
public enum BargeInDecision: Equatable, Sendable {
    case keepObserving
    case ignoreEcho
    case commitHumanSpeech(String)
}

/// Confirms that a transcript heard during playback is sustained human speech
/// rather than a fragment of the text currently coming from the speakers.
///
/// One gate belongs to one narration (`speechEpoch`) and one spoken reference.
/// Callers should replace or reset it whenever a new narration begins.
public struct BargeInGate: Sendable {
    public static let minimumConfirmationDuration: TimeInterval = 0.250
    public static let minimumReferenceTokenCount = 4
    public static let minimumReferenceLetterCount = 16

    public private(set) var spokenReference: String
    public private(set) var speechEpoch: UInt64

    private var referenceTokens: [String]
    private var collapsedReference: String
    private var observation: Observation?

    public init(spokenReference: String, speechEpoch: UInt64) {
        self.spokenReference = spokenReference
        self.speechEpoch = speechEpoch
        self.referenceTokens = Self.tokens(in: spokenReference)
        self.collapsedReference = referenceTokens.joined()
    }

    /// Resets all temporal evidence and binds the gate to new playback.
    public mutating func reset(
        spokenReference: String,
        speechEpoch: UInt64
    ) {
        self.spokenReference = spokenReference
        self.speechEpoch = speechEpoch
        self.referenceTokens = Self.tokens(in: spokenReference)
        self.collapsedReference = referenceTokens.joined()
        observation = nil
    }

    /// Short replies finish faster than a reliable echo-versus-human decision
    /// can be made. Keep those replies half-duplex instead of risking a false
    /// self-interruption from a tiny ASR hypothesis.
    public static func supportsPassiveMonitoring(
        spokenReference: String
    ) -> Bool {
        let referenceTokens = tokens(in: spokenReference)
        let letterCount = referenceTokens.joined().unicodeScalars.filter {
            CharacterSet.letters.contains($0)
        }.count
        return referenceTokens.count >= minimumReferenceTokenCount
            && letterCount >= minimumReferenceLetterCount
    }

    /// Observes an incremental recognition result for this gate's narration.
    public mutating func observe(
        transcript: String,
        at timestamp: TimeInterval
    ) -> BargeInDecision {
        observe(
            transcript: transcript,
            speechEpoch: speechEpoch,
            at: timestamp
        )
    }

    /// The epoch-bearing overload makes late recognition callbacks harmless.
    public mutating func observe(
        transcript: String,
        speechEpoch observedSpeechEpoch: UInt64,
        at timestamp: TimeInterval
    ) -> BargeInDecision {
        guard observedSpeechEpoch == speechEpoch else {
            return .keepObserving
        }

        let candidate = Candidate(transcript)
        guard !candidate.tokens.isEmpty else {
            observation = nil
            return .keepObserving
        }

        let strictStop = candidate.normalized == "stop"
        if isProbableEcho(candidate.tokens) {
            observation = nil
            return .ignoreEcho
        }

        guard var existing = observation,
              timestamp >= existing.firstObservedAt,
              Self.isCompatibleGrowth(
                from: existing.normalizedTokens,
                to: candidate.tokens
              )
        else {
            observation = Observation(
                normalizedTokens: candidate.tokens,
                firstObservedAt: timestamp,
                observationCount: 1
            )
            return .keepObserving
        }

        existing.normalizedTokens = candidate.tokens
        existing.observationCount += 1
        observation = existing

        let sustainedLongEnough =
            timestamp - existing.firstObservedAt
            >= Self.minimumConfirmationDuration
        let hasTwoObservations = existing.observationCount >= 2
        let hasEnoughLanguage = candidate.meaningfulWordCount >= 2
            && candidate.alphabeticCharacterCount >= 6

        guard hasTwoObservations,
              sustainedLongEnough,
              strictStop || hasEnoughLanguage
        else {
            return .keepObserving
        }

        observation = nil
        return .commitHumanSpeech(candidate.displayText)
    }

    /// A final recognition result may be the only callback produced for a
    /// one-word local safety command. The caller decides whether the text is
    /// an exact local command; the gate still refuses it when it resembles the
    /// assistant's current speech.
    public mutating func finalize(
        transcript: String,
        speechEpoch observedSpeechEpoch: UInt64,
        allowingExactLocalCommand: Bool
    ) -> BargeInDecision {
        guard observedSpeechEpoch == speechEpoch else {
            return .keepObserving
        }
        let candidate = Candidate(transcript)
        guard !candidate.tokens.isEmpty else {
            observation = nil
            return .keepObserving
        }
        if isProbableEcho(candidate.tokens) {
            observation = nil
            return .ignoreEcho
        }
        guard allowingExactLocalCommand else {
            return .keepObserving
        }
        observation = nil
        return .commitHumanSpeech(candidate.displayText)
    }

    /// Stable normalization used for echo and incremental-transcript matching.
    /// The committed payload still preserves the recognizer's original case.
    public static func normalizeCandidate(_ transcript: String) -> String {
        tokens(in: transcript).joined(separator: " ")
    }

    private func isProbableEcho(_ candidateTokens: [String]) -> Bool {
        guard !referenceTokens.isEmpty else { return false }

        let collapsedCandidate = candidateTokens.joined()
        if collapsedCandidate.count >= 4,
           collapsedReference.contains(collapsedCandidate) {
            return true
        }

        if Self.containsContiguous(
            needle: candidateTokens,
            haystack: referenceTokens
        ) {
            return true
        }

        if Self.containsApproximatelyContiguous(
            needle: candidateTokens,
            haystack: referenceTokens
        ) {
            return true
        }

        let referenceCounts = Self.counts(referenceTokens)
        var remaining = referenceCounts
        var overlapCount = 0
        for token in candidateTokens {
            guard let count = remaining[token], count > 0 else { continue }
            overlapCount += 1
            remaining[token] = count - 1
        }

        guard candidateTokens.count >= 2, overlapCount >= 2 else {
            return false
        }
        return Double(overlapCount) / Double(candidateTokens.count) >= 0.70
    }

    private static func containsApproximatelyContiguous(
        needle: [String],
        haystack: [String]
    ) -> Bool {
        guard needle.count >= 2, needle.count <= haystack.count else {
            return false
        }
        for start in 0...(haystack.count - needle.count) {
            let window = Array(haystack[start..<(start + needle.count)])
            let allTokensMatch = zip(needle, window).allSatisfy { candidate, reference in
                tokenSimilarity(candidate, reference) >= 0.74
            }
            if allTokensMatch { return true }
        }
        return false
    }

    private static func tokenSimilarity(_ left: String, _ right: String) -> Double {
        if left == right { return 1 }
        guard max(left.count, right.count) >= 4 else { return 0 }
        let distance = editDistance(Array(left), Array(right))
        return 1 - (Double(distance) / Double(max(left.count, right.count)))
    }

    private static func editDistance(_ left: [Character], _ right: [Character]) -> Int {
        if left.isEmpty { return right.count }
        if right.isEmpty { return left.count }

        var previous = Array(0...right.count)
        for (leftIndex, leftCharacter) in left.enumerated() {
            var current = Array(repeating: 0, count: right.count + 1)
            current[0] = leftIndex + 1
            for (rightIndex, rightCharacter) in right.enumerated() {
                let insertion = current[rightIndex] + 1
                let deletion = previous[rightIndex + 1] + 1
                let substitution = previous[rightIndex]
                    + (leftCharacter == rightCharacter ? 0 : 1)
                current[rightIndex + 1] = min(insertion, deletion, substitution)
            }
            previous = current
        }
        return previous[right.count]
    }

    private static func isCompatibleGrowth(
        from previous: [String],
        to current: [String]
    ) -> Bool {
        guard current.count >= previous.count else { return false }
        return current.prefix(previous.count).elementsEqual(previous)
    }

    private static func containsContiguous(
        needle: [String],
        haystack: [String]
    ) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else {
            return false
        }
        if needle.count == haystack.count {
            return needle == haystack
        }
        for start in 0...(haystack.count - needle.count) {
            if haystack[start..<(start + needle.count)].elementsEqual(needle) {
                return true
            }
        }
        return false
    }

    private static func counts(_ tokens: [String]) -> [String: Int] {
        tokens.reduce(into: [:]) { result, token in
            result[token, default: 0] += 1
        }
    }

    private static func tokens(in text: String) -> [String] {
        let locale = Locale(identifier: "en_US_POSIX")
        let folded = text
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .folding(
                options: [.diacriticInsensitive, .widthInsensitive],
                locale: locale
            )
            .lowercased(with: locale)

        return folded
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}

private extension BargeInGate {
    struct Observation: Sendable {
        var normalizedTokens: [String]
        let firstObservedAt: TimeInterval
        var observationCount: Int
    }

    struct Candidate: Sendable {
        private static let noiseWords: Set<String> = [
            "ah", "eh", "er", "erm", "hm", "hmm", "mm", "uh", "um", "umm"
        ]

        let displayText: String
        let tokens: [String]
        let normalized: String
        let meaningfulWordCount: Int
        let alphabeticCharacterCount: Int

        init(_ transcript: String) {
            displayText = transcript
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            tokens = BargeInGate.tokens(in: transcript)
            normalized = tokens.joined(separator: " ")

            let meaningful = tokens.filter { token in
                guard !Self.noiseWords.contains(token) else { return false }
                let letters = token.unicodeScalars.filter {
                    CharacterSet.letters.contains($0)
                }.count
                return letters >= 2 || token == "a" || token == "i"
            }
            meaningfulWordCount = meaningful.count
            alphabeticCharacterCount = meaningful.reduce(into: 0) { count, token in
                count += token.unicodeScalars.filter {
                    CharacterSet.letters.contains($0)
                }.count
            }
        }
    }
}
