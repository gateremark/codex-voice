import Foundation

public enum SpeechOutputProvider: String, CaseIterable, Identifiable, Sendable {
    case apple
    case openAI

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .apple: return "Apple (on-device)"
        case .openAI: return "OpenAI natural voice"
        }
    }
}

public enum OpenAIVoice: String, CaseIterable, Identifiable, Sendable {
    case marin
    case cedar
    case alloy
    case ash
    case ballad
    case coral
    case echo
    case fable
    case nova
    case onyx
    case sage
    case shimmer
    case verse

    public var id: String { rawValue }

    public var displayName: String {
        rawValue.prefix(1).uppercased() + rawValue.dropFirst()
    }
}

/// The documented JSON body for `POST /v1/audio/speech`.
/// Authentication belongs in the HTTP header and is deliberately absent from
/// this value so requests and tests cannot accidentally serialize a key.
public struct OpenAISpeechRequest: Encodable, Equatable, Sendable {
    public let model: String
    public let input: String
    public let voice: String
    public let instructions: String
    public let responseFormat: String
    public let streamFormat: String
    public let speed: Double

    public init(
        input: String,
        voice: OpenAIVoice,
        model: String = "gpt-4o-mini-tts",
        instructions: String = Self.defaultInstructions,
        responseFormat: String = "pcm",
        streamFormat: String = "audio",
        speed: Double = 1.0
    ) {
        self.model = model
        self.input = input
        self.voice = voice.rawValue
        self.instructions = instructions
        self.responseFormat = responseFormat
        self.streamFormat = streamFormat
        self.speed = speed
    }

    public static let defaultInstructions = """
    Speak like a warm, capable working companion. Use natural pacing and varied \
    intonation without sounding theatrical. Keep technical names clear and do \
    not add, remove, or paraphrase content.
    """

    private enum CodingKeys: String, CodingKey {
        case model
        case input
        case voice
        case instructions
        case responseFormat = "response_format"
        case streamFormat = "stream_format"
        case speed
    }
}

/// Splits long responses below the Speech API's documented 4,096-character
/// input limit while preferring sentence and whitespace boundaries.
public enum SpeechTextChunker {
    public static let defaultMaximumCharacters = 4_000

    public static func chunks(
        _ source: String,
        maximumCharacters: Int = defaultMaximumCharacters
    ) -> [String] {
        precondition(maximumCharacters > 0)

        var remainder = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainder.isEmpty else { return [] }

        var result: [String] = []
        while remainder.count > maximumCharacters {
            let hardEnd = remainder.index(
                remainder.startIndex,
                offsetBy: maximumCharacters
            )
            let candidate = remainder[..<hardEnd]
            let sentenceFloor = candidate.index(
                candidate.startIndex,
                offsetBy: maximumCharacters / 3
            )
            let whitespaceFloor = candidate.index(
                candidate.startIndex,
                offsetBy: maximumCharacters / 2
            )

            let sentenceBoundary = candidate.indices.reversed().first { index in
                guard index >= sentenceFloor else { return false }
                return ".!?\n".contains(candidate[index])
            }
            let whitespaceBoundary = candidate.indices.reversed().first { index in
                guard index >= whitespaceFloor else { return false }
                return candidate[index].isWhitespace
            }

            let splitEnd: String.Index
            if let sentenceBoundary {
                splitEnd = candidate.index(after: sentenceBoundary)
            } else if let whitespaceBoundary {
                splitEnd = whitespaceBoundary
            } else {
                splitEnd = hardEnd
            }

            let chunk = remainder[..<splitEnd]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty {
                result.append(chunk)
            }
            remainder = remainder[splitEnd...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if !remainder.isEmpty {
            result.append(remainder)
        }
        return result
    }
}
