import Foundation

struct AgentToolCall: Sendable, Equatable {
    let id: String
    let name: String
    /// Raw JSON text as the model produced it; the loop parses and validates it.
    let arguments: String
}

struct AgentMessage: Sendable, Equatable {
    enum Role: String, Sendable { case system, user, assistant, tool }
    var role: Role
    var content: String
    var toolCalls: [AgentToolCall] = []
    /// Set on `.tool` messages: the call this result answers.
    var toolCallID: String? = nil
}

struct AgentUsage: Sendable, Equatable {
    var inputTokens = 0
    var outputTokens = 0
    var cachedInputTokens = 0

    static func + (left: AgentUsage, right: AgentUsage) -> AgentUsage {
        AgentUsage(
            inputTokens: left.inputTokens + right.inputTokens, outputTokens: left.outputTokens + right.outputTokens,
            cachedInputTokens: left.cachedInputTokens + right.cachedInputTokens)
    }
}

struct AgentModelRequest: Sendable {
    var messages: [AgentMessage]
    /// Empty in JSON reply mode, where the protocol is part of the system message.
    var tools: [AgentToolSpec]
    var maxOutputTokens: Int
    /// Describes the request for Data Privacy and the network log; never contains content.
    var bodies: [String]
    var purpose: String
}

struct AgentModelReply: Sendable {
    var content: String
    var toolCalls: [AgentToolCall]
    /// `stop`, `tool_calls`, `length`, or nil when the provider omitted it.
    var finishReason: String?
    var usage: AgentUsage?
    /// The transfer receipt; nil for clients that send nothing off the Mac, such as test doubles.
    var dataFlow: DataFlow?
}

enum AgentModelError: LocalizedError, Equatable {
    /// The provider rejected a request that declared tools; the loop retries with JSON replies.
    /// `detail` is the provider's error message, kept for the trace; it never contains request content.
    case toolsRejected(statusCode: Int, detail: String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .toolsRejected(let code, let detail): "The model rejected tool definitions (HTTP \(code)). \(detail)"
        case .invalidResponse(let detail): detail
        }
    }
}

/// One model turn. Implementations stream internally and return the complete reply.
protocol AgentModelClient: Sendable {
    func respond(_ request: AgentModelRequest) async throws -> AgentModelReply
}

/// The OpenAI-compatible connection a task uses. Callers build it from the configured
/// provider, applying any task-specific endpoint or model override.
struct AgentConnection: Sendable {
    var providerID: UUID
    var name: String
    var endpoint: String
    var apiKey: String
    var model: String
    /// `reasoning_effort` for reasoning models, such as "low". Nil leaves the provider default.
    var reasoningEffort: String? = nil
}

extension AgentConnection {
    init(provider: ServiceProvider, endpoint: String? = nil, model: String? = nil) {
        self.init(
            providerID: provider.id, name: provider.name, endpoint: endpoint ?? provider.endpoint,
            apiKey: provider.apiKey, model: model ?? provider.model)
    }
}

/// Chat Completions with `tools` and streamed tool-call deltas.
struct OpenAIAgentModelClient: AgentModelClient {
    let connection: AgentConnection

    func respond(_ request: AgentModelRequest) async throws -> AgentModelReply {
        let result = try await ProviderDataOperation.perform(
            targetID: connection.providerID, target: connection.name, endpoint: connection.endpoint,
            bodies: request.bodies, purpose: request.purpose
        ) { try await send(request) }
        var reply = result.value
        reply.dataFlow = result.dataFlow
        return reply
    }

    func body(_ request: AgentModelRequest) -> [String: Any] {
        var body: [String: Any] = [
            "model": connection.model, "stream": true, "stream_options": ["include_usage": true],
            "messages": request.messages.map(Self.encode),
        ]
        // OpenAI's own endpoint requires the newer field name; compatible servers
        // generally accept only the original one.
        let host = URL(string: connection.endpoint)?.host ?? ""
        body[host.hasSuffix("openai.com") ? "max_completion_tokens" : "max_tokens"] = request.maxOutputTokens
        if let effort = connection.reasoningEffort { body["reasoning_effort"] = effort }
        if !request.tools.isEmpty {
            body["tools"] = request.tools.map { tool in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name, "description": tool.description, "parameters": tool.parameters.foundation,
                    ] as [String: Any],
                ] as [String: Any]
            }
            body["parallel_tool_calls"] = true
        }
        return body
    }

    private static func encode(_ message: AgentMessage) -> [String: Any] {
        var value: [String: Any] = ["role": message.role.rawValue, "content": message.content]
        if !message.toolCalls.isEmpty {
            value["tool_calls"] = message.toolCalls.map {
                [
                    "id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments],
                ] as [String: Any]
            }
        }
        if let id = message.toolCallID { value["tool_call_id"] = id }
        return value
    }

    private func send(_ request: AgentModelRequest) async throws -> AgentModelReply {
        let base = try ProviderEndpoint.base(connection.endpoint)
        guard !connection.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ServiceError("Enter a model name for \(connection.name).")
        }
        let endpoint = base.path.hasSuffix("/chat/completions") ? base : base.appendingPathComponent("chat/completions")
        var urlRequest = try ServiceHTTP.request(endpoint, json: [:])
        // Sorted keys keep the tool list and system message byte-identical across turns,
        // which prompt caching requires. Unsorted dictionaries reorder between requests.
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body(request), options: [.sortedKeys])
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !connection.apiKey.isEmpty {
            urlRequest.setValue("Bearer \(connection.apiKey)", forHTTPHeaderField: "Authorization")
        }
        let declaresTools = !request.tools.isEmpty
        return try await ServiceHTTP.consumeStream(
            urlRequest, trace: .init(provider: connection.name, data: request.purpose + " agent turn")
        ) { bytes, response in
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if declaresTools, [400, 404, 422].contains(code) {
                    // The error body explains why, such as a model that allows tools only without reasoning.
                    var body = Data()
                    for try await byte in bytes {
                        body.append(byte)
                        if body.count >= 8192 { break }
                    }
                    let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                    let message = (object?["error"] as? [String: Any])?["message"] as? String ?? ""
                    throw AgentModelError.toolsRejected(statusCode: code, detail: String(message.prefix(300)))
                }
                throw ServiceHTTPStatusError(statusCode: code)
            }
            var decoder = AgentStreamDecoder()
            var received = 0
            if http.mimeType?.lowercased() == "application/json" {
                // Some compatible servers ignore stream=true; read that same response.
                var data = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    data.append(byte)
                    guard data.count <= AgentStreamDecoder.byteLimit else {
                        throw AgentModelError.invalidResponse("The model response is too large.")
                    }
                }
                return (try AgentStreamDecoder.decodeComplete(data), data.count)
            }
            for try await byte in bytes {
                try Task.checkCancellation()
                received += 1
                try decoder.receive(byte)
                if decoder.done { break }
            }
            try decoder.flush()
            return (try decoder.reply(), received)
        }
    }
}

/// Decodes Chat Completions server-sent events, accumulating content and tool-call
/// deltas by index. Transport chunks may split lines anywhere.
struct AgentStreamDecoder {
    static let byteLimit = 8 * 1024 * 1024
    private var line: [UInt8] = []
    private var fields: [String] = []
    private var byteCount = 0
    private(set) var done = false
    private var content = ""
    private var finishReason: String?
    private var usage: AgentUsage?
    private var calls: [(id: String, name: String, arguments: String)] = []
    private var slots: [Int: Int] = [:]

    mutating func receive(_ byte: UInt8) throws {
        byteCount += 1
        guard byteCount <= Self.byteLimit else {
            throw AgentModelError.invalidResponse("The model response is too large.")
        }
        guard !done else { return }
        guard byte == 10 else {
            line.append(byte)
            return
        }
        if line.last == 13 { line.removeLast() }
        guard var value = String(bytes: line, encoding: .utf8) else {
            throw AgentModelError.invalidResponse("The model stream contains invalid text.")
        }
        line.removeAll(keepingCapacity: true)
        if value.hasPrefix("\u{FEFF}") { value.removeFirst() }
        if value.isEmpty { return try dispatch() }
        if value.hasPrefix("data:") {
            var data = String(value.dropFirst(5))
            if data.first == " " { data.removeFirst() }
            fields.append(data)
        }
    }

    /// Dispatches a final event that arrived without a trailing blank line.
    mutating func flush() throws {
        if !line.isEmpty { try receive(10) }
        try dispatch()
    }

    private mutating func dispatch() throws {
        guard !fields.isEmpty else { return }
        let payload = fields.joined(separator: "\n")
        fields.removeAll(keepingCapacity: true)
        if payload == "[DONE]" {
            done = true
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
            throw AgentModelError.invalidResponse("The model stream contains an invalid event.")
        }
        try apply(object, streaming: true)
    }

    private mutating func apply(_ object: [String: Any], streaming: Bool) throws {
        if let error = object["error"] {
            let message = (error as? [String: Any])?["message"] as? String
            throw AgentModelError.invalidResponse(
                "The model returned an error" + (message.map { ": " + String($0.prefix(200)) } ?? "."))
        }
        if let usage = object["usage"] as? [String: Any] {
            let details = usage["prompt_tokens_details"] as? [String: Any]
            self.usage = AgentUsage(
                inputTokens: usage["prompt_tokens"] as? Int ?? 0, outputTokens: usage["completion_tokens"] as? Int ?? 0,
                cachedInputTokens: details?["cached_tokens"] as? Int ?? 0)
        }
        guard let choices = object["choices"] as? [[String: Any]],
            let choice = choices.first(where: { ($0["index"] as? Int ?? 0) == 0 })
        else { return }
        if let reason = choice["finish_reason"] as? String { finishReason = reason }
        guard let delta = choice[streaming ? "delta" : "message"] as? [String: Any] else { return }
        if let text = delta["content"] as? String { content += text }
        for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
            let function = call["function"] as? [String: Any]
            let id = call["id"] as? String
            // Index is optional in some compatible servers: a new id opens a new slot.
            let slot: Int
            if let index = call["index"] as? Int, let existing = slots[index] {
                slot = existing
            }
            else if let index = call["index"] as? Int {
                slot = calls.count
                slots[index] = slot
                calls.append(("", "", ""))
            }
            else if !streaming || id.map({ id in !calls.contains { $0.id == id } }) ?? calls.isEmpty {
                slot = calls.count
                calls.append(("", "", ""))
            }
            else {
                slot = id.flatMap { id in calls.firstIndex { $0.id == id } } ?? calls.count - 1
            }
            if let id, !id.isEmpty { calls[slot].id = id }
            if let name = function?["name"] as? String { calls[slot].name += name }
            if let arguments = function?["arguments"] as? String {
                calls[slot].arguments += arguments
            }
            else if let arguments = function?["arguments"] as? [String: Any],
                let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]),
                let text = String(data: data, encoding: .utf8)
            {
                calls[slot].arguments += text
            }
        }
    }

    func reply() throws -> AgentModelReply {
        guard done || finishReason != nil || !calls.isEmpty || !content.isEmpty else {
            throw AgentModelError.invalidResponse("The model stream ended before a reply arrived.")
        }
        return AgentModelReply(
            content: content,
            toolCalls: calls.enumerated().map { index, call in
                AgentToolCall(
                    id: call.id.isEmpty ? "call_\(index)" : call.id, name: call.name, arguments: call.arguments)
            },
            finishReason: finishReason, usage: usage, dataFlow: nil)
    }

    static func decodeComplete(_ data: Data) throws -> AgentModelReply {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgentModelError.invalidResponse("The model returned an invalid response.")
        }
        var decoder = AgentStreamDecoder()
        try decoder.apply(object, streaming: false)
        decoder.done = true
        return try decoder.reply()
    }
}
