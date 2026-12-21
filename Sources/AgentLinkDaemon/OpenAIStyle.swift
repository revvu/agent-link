import Foundation

// Streaming a chat reply from any server that speaks OpenAI's chat/completions protocol.
// Why no library: the protocol is small (POST JSON, read `data:` lines until `[DONE]`), and the Swift clients'
// request types take no fields beyond their own. Text only: API sessions carry no tools.

/// One client for one OpenAI-style server and model.
public struct OpenAIStyleClient: Sendable {
    /// Whether a key and prompts may go to `url`: https anywhere; plain http only to this Mac, where nothing
    /// crosses a network.
    public static func isSecure(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": return url.host != nil
        case "http": return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host?.lowercased() ?? "")
        default: return false
        }
    }

    public let baseURL: URL
    public let model: String
    /// The bearer token; nil for a local server.
    let token: String?
    let session: URLSession

    public init(baseURL: URL, model: String, token: String?, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.model = model
        self.token = token
        self.session = session
    }

    func request(for messages: [[String: String]]) throws -> URLRequest {
        var req = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let body: [String: Any] = ["model": model, "stream": true, "messages": messages]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 60
        return req
    }

    /// The reply's text pieces in order; throws on an HTTP error, naming its status. The request runs in the
    /// task that iterates, with no task of its own, so cancelling that task cancels the request, and a task
    /// already cancelled never starts one.
    public func stream(messages: [[String: String]]) -> AsyncThrowingStream<String, Error> {
        let reader = ReplyReader(client: self, messages: messages)
        return AsyncThrowingStream { try await reader.next() }
    }

    func redact(_ text: String) -> String {
        guard let token, !token.isEmpty else { return text }
        return text.replacingOccurrences(of: token, with: "[key]")
    }
}

/// Reads one reply; `next` is called by one iterating task at a time.
final class ReplyReader: @unchecked Sendable {
    private let client: OpenAIStyleClient
    private let messages: [[String: String]]
    private var lines: AsyncLineSequence<URLSession.AsyncBytes>.AsyncIterator?
    /// Whether a choice's finish_reason came; with [DONE], the only signs that the reply is whole.
    private var finished = false
    private var over = false

    init(client: OpenAIStyleClient, messages: [[String: String]]) {
        self.client = client
        self.messages = messages
    }

    func next() async throws -> String? {
        do { return try await read() } catch let error as APIError {
            // A server may echo the key back in its error; it never leaves the daemon.
            throw APIError(client.redact(error.description))
        }
    }

    private func read() async throws -> String? {
        if over { return nil }
        if lines == nil {
            try Task.checkCancellation()
            let redirects = SecureRedirects()
            let (bytes, response) = try await client.session.bytes(for: client.request(for: messages), delegate: redirects)
            if let refused = redirects.refused {
                throw APIError("The server redirected to \(refused), which is not https; nothing was sent there.")
            }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                var text = ""
                for try await line in bytes.lines { text += line; if text.count > 500 { break } }
                // Redacted before shortening, so a key cut at the boundary cannot leave its start behind.
                throw APIError("HTTP \(http.statusCode): \(client.redact(text).prefix(300))")
            }
            lines = bytes.lines.makeAsyncIterator()
        }
        while let line = try await lines?.next() {
            switch try ServerSentEvents.read(line) {
            case .piece(let s, let done): finished = finished || done; return s
            case .finished: finished = true
            case .done: over = true; return nil
            case .none: break
            }
        }
        over = true
        if finished { return nil }
        throw TruncatedReply()
    }
}

/// Follows a redirect only to an address `isSecure` accepts; any other is refused before a byte goes to it, and
/// its scheme and host are kept for the error.
final class SecureRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var refusedURL: String?
    var refused: String? { lock.withLock { refusedURL } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, OpenAIStyleClient.isSecure(url) else {
            let shown = request.url.map { "\($0.scheme ?? "?")://\($0.host ?? "?")" } ?? "an address with no URL"
            lock.withLock { refusedURL = shown }
            return nil
        }
        return request
    }
}

/// The stream ended without the server saying the reply was finished.
public struct TruncatedReply: Error, CustomStringConvertible {
    public var description: String { "The reply ended before the server finished it." }
}

public struct APIError: Error, CustomStringConvertible {
    public let description: String
    init(_ d: String) { description = d }
}

/// Reads chat/completions stream lines: `data: {json}` carries a delta, `data: [DONE]` ends it, and anything else
/// (blank lines, `: keepalive` comments, `event:` lines) is skipped.
enum ServerSentEvents {
    /// A piece of text (with whether its chunk also finished the reply), a finish with no text, or [DONE].
    enum Line: Equatable { case piece(String, finished: Bool), finished, done }

    static func read(_ line: String) throws -> Line? {
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return .done }
        guard let data = payload.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let err = obj["error"] { throw APIError("\(err)") }
        guard let choices = obj["choices"] as? [[String: Any]], let first = choices.first else { return nil }
        let finished = (first["finish_reason"] as? String).map { !$0.isEmpty } ?? false
        if let content = (first["delta"] as? [String: Any])?["content"] as? String, !content.isEmpty {
            return .piece(content, finished: finished)
        }
        return finished ? .finished : nil
    }
}
