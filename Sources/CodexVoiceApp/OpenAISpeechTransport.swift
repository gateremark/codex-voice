import CodexVoiceCore
import Foundation

enum OpenAISpeechTransportError: LocalizedError, Equatable {
    case missingCredential
    case invalidInput
    case invalidSpeed
    case invalidResponse
    case httpStatus(Int)
    case unexpectedContentType
    case unexpectedRedirect
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .missingCredential:
            return "No OpenAI API key is configured."
        case .invalidInput:
            return "The speech text must contain between 1 and 4,096 characters."
        case .invalidSpeed:
            return "The OpenAI speech speed must be between 0.25 and 4.0."
        case .invalidResponse:
            return "OpenAI returned an invalid speech response."
        case let .httpStatus(status):
            switch status {
            case 401:
                return "OpenAI rejected the configured API key (HTTP 401)."
            case 403:
                return "This OpenAI project cannot use the selected speech model (HTTP 403)."
            case 429:
                return "OpenAI speech is temporarily rate limited (HTTP 429)."
            default:
                return "OpenAI speech failed with HTTP status \(status)."
            }
        case .unexpectedContentType:
            return "OpenAI returned a non-audio speech response."
        case .unexpectedRedirect:
            return "OpenAI speech attempted an unexpected network redirect."
        case .emptyResponse:
            return "OpenAI returned no speech audio."
        }
    }
}

struct OpenAISpeechTransport: Sendable {
    static let endpoint = URL(string: "https://api.openai.com/v1/audio/speech")!

    let apiKey: String

    func stream(
        request speechRequest: OpenAISpeechRequest
    ) throws -> AsyncThrowingStream<Data, Error> {
        let urlRequest = try makeURLRequest(for: speechRequest)

        return AsyncThrowingStream { continuation in
            let delegate = OpenAISpeechStreamDelegate(continuation: continuation)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false

            let delegateQueue = OperationQueue()
            delegateQueue.name = "CodexVoice.OpenAISpeechStream"
            delegateQueue.maxConcurrentOperationCount = 1
            delegateQueue.qualityOfService = .userInitiated

            let session = URLSession(
                configuration: configuration,
                delegate: delegate,
                delegateQueue: delegateQueue
            )
            delegate.start(session: session, request: urlRequest)

            continuation.onTermination = { @Sendable _ in
                delegate.cancel()
            }
        }
    }

    private func makeURLRequest(
        for speechRequest: OpenAISpeechRequest
    ) throws -> URLRequest {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw OpenAISpeechTransportError.missingCredential
        }
        guard !speechRequest.input.isEmpty, speechRequest.input.count <= 4_096 else {
            throw OpenAISpeechTransportError.invalidInput
        }
        guard (0.25...4.0).contains(speechRequest.speed) else {
            throw OpenAISpeechTransportError.invalidSpeed
        }

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(speechRequest)
        return request
    }
}

private final class OpenAISpeechStreamDelegate: NSObject,
    URLSessionDataDelegate,
    URLSessionTaskDelegate,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var responseError: Error?
    private var acceptedResponse = false
    private var receivedAudio = false
    private var finished = false

    init(continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
    }

    func start(session: URLSession, request: URLRequest) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            session.invalidateAndCancel()
            return
        }
        self.session = session
        let task = session.dataTask(with: request)
        self.task = task
        lock.unlock()
        task.resume()
    }

    func cancel() {
        let task: URLSessionDataTask?
        let session: URLSession?
        let continuation: AsyncThrowingStream<Data, Error>.Continuation?

        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        task = self.task
        session = self.session
        continuation = self.continuation
        self.task = nil
        self.session = nil
        self.continuation = nil
        lock.unlock()

        task?.cancel()
        session?.invalidateAndCancel()
        continuation?.onTermination = nil
        continuation?.finish(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse else {
            setResponseError(OpenAISpeechTransportError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(response.statusCode) else {
            setResponseError(OpenAISpeechTransportError.httpStatus(response.statusCode))
            completionHandler(.cancel)
            return
        }
        if let mimeType = response.mimeType?.lowercased(),
           mimeType.hasPrefix("text/") || mimeType.contains("json") {
            // Never interpret a proxy, gateway, or structured error payload as
            // signed 16-bit PCM; doing so would produce loud noise and also
            // incorrectly suppress the safe Apple fallback.
            setResponseError(OpenAISpeechTransportError.unexpectedContentType)
            completionHandler(.cancel)
            return
        }

        lock.lock()
        acceptedResponse = true
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        guard !data.isEmpty else { return }

        lock.lock()
        guard !finished, acceptedResponse, let continuation else {
            lock.unlock()
            return
        }
        receivedAudio = true
        lock.unlock()
        continuation.yield(data)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let isExpectedDestination = newRequest.url?.scheme == "https"
            && newRequest.url?.host == Self.expectedHost
        guard isExpectedDestination else {
            setResponseError(OpenAISpeechTransportError.unexpectedRedirect)
            completionHandler(nil)
            return
        }
        completionHandler(newRequest)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let result: Result<Void, Error>

        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        if let responseError {
            result = .failure(responseError)
        } else if let error {
            result = .failure(error)
        } else if !receivedAudio {
            result = .failure(OpenAISpeechTransportError.emptyResponse)
        } else {
            result = .success(())
        }
        let continuation = self.continuation
        self.continuation = nil
        self.task = nil
        self.session = nil
        lock.unlock()

        continuation?.onTermination = nil
        switch result {
        case .success:
            continuation?.finish()
        case let .failure(error):
            continuation?.finish(throwing: error)
        }
        session.finishTasksAndInvalidate()
    }

    private func setResponseError(_ error: Error) {
        lock.lock()
        responseError = error
        lock.unlock()
    }

    private static let expectedHost = OpenAISpeechTransport.endpoint.host
}
