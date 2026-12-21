import Foundation

// Streaming a chat reply from any server that speaks OpenAI's
// chat/completions protocol. The protocol is small: POST JSON, read `data:` lines until `[DONE]`. Text only here;
// an app's tools reach Claude through its MCP servers, and API sessions carry none.

/// One client for one OpenAI-style server and model.
public struct OpenAIStyleClient: Sendable {
    public let baseURL: URL
    public let model: String
    /// The bearer token, read from the Keychain by the caller; nil for a local server.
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

    /// The reply's text pieces in order; throws on an HTTP error, naming its status.
    public func stream(messages: [[String: String]]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request(for: messages))
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var text = ""
                        for try await line in bytes.lines { text += line; if text.count > 500 { break } }
                        throw APIError("HTTP \(http.statusCode): \(text.prefix(300))")
                    }
                    for try await line in bytes.lines {
                        switch try ServerSentEvents.read(line) {
                        case .piece(let s): continuation.yield(s)
                        case .done: continuation.finish(); return
                        case .none: break
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

public struct APIError: Error, CustomStringConvertible {
    public let description: String
    init(_ d: String) { description = d }
}

/// Reads chat/completions stream lines: `data: {json}` carries a delta, `data: [DONE]` ends it, and anything else
/// (blank lines, `: keepalive` comments, `event:` lines) is skipped.
enum ServerSentEvents {
    enum Line: Equatable { case piece(String), done }

    static func read(_ line: String) throws -> Line? {
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return .done }
        guard let data = payload.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let err = obj["error"] { throw APIError("\(err)") }
        guard let choices = obj["choices"] as? [[String: Any]], let first = choices.first,
              let content = (first["delta"] as? [String: Any])?["content"] as? String, !content.isEmpty else { return nil }
        return .piece(content)
    }
}
