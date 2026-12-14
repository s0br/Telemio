import Foundation

/// The alias is part of the JSON request, never the destination. The only
/// configurable network component is the port on the numeric loopback address.
struct LocalModel: Sendable {
    enum Failure: String, LocalizedError {
        case setup = "Enter a port from 1 to 65535 and the alias of your loaded llama.cpp model."
        case offline = "Couldn’t reach the local model. Check that llama-server is running on this Mac and the port matches."
        case rejected = "The local server declined this request. Check the model alias and context size."
        case incomplete = "The local model returned an incomplete answer. Try a shorter selection."
        var errorDescription: String? { rawValue }
    }

    let endpoint: URL
    let model: String

    init(port: String, model: String) throws {
        let alias = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...5).contains(port.utf8.count), port.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = UInt16(port), number > 0,
              let endpoint = URL(string: "http://127.0.0.1:\(number)/v1/chat/completions"),
              !alias.isEmpty, alias.utf8.count <= 128,
              alias.rangeOfCharacter(from: .controlCharacters) == nil else { throw Failure.setup }
        self.endpoint = endpoint
        self.model = alias
    }

    func request(_ source: AssistantExcerpt, question: String, signals: AssistantSignals?,
                 topic: String? = nil) throws -> URLRequest {
        let content = try source.payload(question: question, signals: signals, topic: topic)
        let messages = [
            ["role": "system", "content": topic == nil ? AssistantExcerpt.instructions : AssistantWording.instructions],
            ["role": "user", "content": content]
        ]
        let body: [String: Any] = ["model": model, "messages": messages, "stream": false, "max_tokens": 1024]
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        return request
    }

    static func permits(_ request: URLRequest) -> Bool {
        guard let url = request.url, let port = url.port, (1...65535).contains(port),
              url.absoluteString == "http://127.0.0.1:\(port)/v1/chat/completions",
              request.httpMethod == "POST", !request.httpShouldHandleCookies else { return false }
        return (request.allHTTPHeaderFields ?? [:]).keys.allSatisfy {
            ["content-type", "accept"].contains($0.lowercased())
        }
    }

    static func answer(_ data: Data) throws -> String {
        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String }
                let message: Message
                let finish_reason: String
            }
            let choices: [Choice]
        }
        guard data.count <= 8_388_608, let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.choices.count == 1,
              let choice = reply.choices.first, choice.finish_reason == "stop",
              !choice.message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              choice.message.content.utf8.count <= 131_072 else { throw Failure.incomplete }
        return choice.message.content
    }

    static func complete(_ send: () async throws -> Data) async throws -> String {
        let bytes: Data
        do {
            bytes = try await send()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch AssistantError.response {
            throw Failure.incomplete
        } catch AssistantError.unavailable {
            throw Failure.offline
        } catch is AssistantError {
            throw Failure.rejected
        } catch {
            throw Failure.offline
        }
        try Task.checkCancellation()
        return try Self.answer(bytes)
    }
}
