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
    /// Set on `.assistant` messages from the Responses API: the turn's reasoning items, with
    /// encrypted content, sent back so the model keeps its reasoning without server-side state.
    var reasoning: [AgentJSON] = []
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
    /// Called with each tool call's name as soon as the stream reveals it, before its arguments finish.
    var onToolCall: (@Sendable (String) -> Void)? = nil
    /// Called with a call's position, name and arguments so far as they stream, so a caller
    /// can show an answer while the model writes it. The arguments are usually incomplete JSON.
    var onToolArguments: (@Sendable (_ index: Int, _ name: String, _ arguments: String) -> Void)? = nil
    /// Called with a receipt when a request that may have left the Mac fails or is cancelled,
    /// so Data Privacy still lists the meetings it carried.
    var onUnfinishedTransfer: (@Sendable (DataFlow) -> Void)? = nil
}

struct AgentModelReply: Sendable {
    var content: String
    var toolCalls: [AgentToolCall]
    /// `stop`, `tool_calls`, `length`, or nil when the provider omitted it.
    var finishReason: String?
    var usage: AgentUsage?
    /// The transfer receipt; nil for clients that send nothing off the Mac, such as test doubles.
    var dataFlow: DataFlow?
    /// Responses API reasoning items to keep with the assistant message.
    var reasoning: [AgentJSON] = []
}

enum AgentModelError: LocalizedError, Equatable {
    /// The provider rejected a request that declared tools; the loop retries with JSON replies.
    /// `detail` is the provider's error message, kept for the trace; it never contains request content.
    case toolsRejected(statusCode: Int, detail: String)
    case invalidResponse(String)
    /// The endpoint has no Responses API; automatic selection falls back to Chat Completions.
    case responsesUnsupported(statusCode: Int)

    var errorDescription: String? {
        switch self {
        case .toolsRejected(let code, let detail): "The model rejected tool definitions (HTTP \(code)). \(detail)"
        case .invalidResponse(let detail): detail
        case .responsesUnsupported(let code): "This provider doesn’t support the Responses API (HTTP \(code))."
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
    /// Reasoning effort for the Responses API, such as "low"; nil leaves the provider default.
    /// Chat Completions uses `defaultReasoningEffort(model:)`, because tools there need it.
    var reasoningEffort: String? = AgentConnection.responsesReasoningEffort
    var api: AgentAPIPreference = .automatic
}

/// Which model API a connection uses. Automatic tries the Responses API and falls back to
/// Chat Completions when the endpoint doesn't offer it.
enum AgentAPIPreference: String, Sendable, Codable, CaseIterable {
    case automatic, responses, chatCompletions
}

/// What each endpoint and model accepted. The app seeds it with the API saved in settings, and
/// a request that finds the saved API wrong reports the correction through `onAPIChange`.
final class AgentAPIMemory: @unchecked Sendable {
    enum Choice: Equatable, Sendable {
        case responses(reasoning: Bool)
        case chatCompletions

        var api: ModelAPI {
            if case .responses = self { return .responses }
            return .chatCompletions
        }
    }
    static let shared = AgentAPIMemory()
    private let lock = NSLock()
    private var choices: [String: Choice] = [:]
    private var onAPIChange: (@Sendable (_ key: String, _ api: ModelAPI) -> Void)?
    func choice(for key: String) -> Choice? { lock.withLock { choices[key] } }
    func remember(_ choice: Choice, for key: String) {
        let report: (@Sendable (String, ModelAPI) -> Void)? = lock.withLock {
            defer { choices[key] = choice }
            return choices[key]?.api == choice.api ? nil : onAPIChange
        }
        report?(key, choice.api)
    }
    /// Adopts saved APIs, keyed by base endpoint and model, keeping what this session learned
    /// for keys whose API matches.
    func seed(_ apis: [String: ModelAPI]) {
        lock.withLock {
            for (key, api) in apis where choices[key]?.api != api {
                choices[key] = api == .responses ? .responses(reasoning: true) : .chatCompletions
            }
        }
    }
    func onAPIChange(_ handler: (@Sendable (_ key: String, _ api: ModelAPI) -> Void)?) {
        lock.withLock { onAPIChange = handler }
    }
}

extension AgentConnection {
    /// The starting effort for agent tasks; the evaluation in experiments/agent-search tunes it.
    static let responsesReasoningEffort = "low"

    /// gpt-6 and gpt-5.6 models reject function tools on Chat Completions unless reasoning is
    /// off (experiments/agent-search). Other models keep the provider default.
    /// Used only on Chat Completions; the Responses API takes `reasoningEffort`.
    static func defaultReasoningEffort(model: String) -> String? {
        let name = model.lowercased().split(separator: "/").last.map(String.init) ?? ""
        return name.hasPrefix("gpt-6") || name.hasPrefix("gpt-5.6") ? "none" : nil
    }

    init(provider: ServiceProvider, endpoint: String? = nil, model: String? = nil) {
        self.init(
            providerID: provider.id, name: provider.name, endpoint: endpoint ?? provider.endpoint,
            apiKey: provider.apiKey, model: model ?? provider.model)
    }
}

/// Sends one HTTP request and hands the response to `consume`; tests substitute scripted responses.
protocol AgentHTTPTransport: Sendable {
    func exchange<T>(
        _ request: URLRequest, trace: NetworkTrace,
        consume: (_ status: Int, _ mimeType: String?, _ bytes: AgentBytes) async throws -> (
            value: T, receivedBytes: Int
        )
    ) async throws -> T
}

/// A response body read one byte at a time.
final class AgentBytes: @unchecked Sendable {
    private let nextByte: () async throws -> UInt8?
    init(_ next: @escaping () async throws -> UInt8?) { nextByte = next }
    convenience init(_ data: Data) {
        var index = data.startIndex
        self.init {
            guard index < data.endIndex else { return nil }
            defer { index = data.index(after: index) }
            return data[index]
        }
    }
    func next() async throws -> UInt8? { try await nextByte() }
}

struct URLSessionAgentTransport: AgentHTTPTransport {
    func exchange<T>(
        _ request: URLRequest, trace: NetworkTrace,
        consume: (Int, String?, AgentBytes) async throws -> (value: T, receivedBytes: Int)
    ) async throws -> T {
        try await ServiceHTTP.consumeStream(request, trace: trace) { bytes, response in
            var iterator = bytes.makeAsyncIterator()
            let http = response as? HTTPURLResponse
            return try await consume(http?.statusCode ?? 0, http?.mimeType, AgentBytes { try await iterator.next() })
        }
    }
}

/// OpenAI-compatible agent turns over the Responses API or Chat Completions, both streamed.
/// The Responses API runs statelessly (`store: false`), carrying encrypted reasoning between turns.
struct OpenAIAgentModelClient: AgentModelClient {
    let connection: AgentConnection
    var transport: any AgentHTTPTransport = URLSessionAgentTransport()
    var memory: AgentAPIMemory = .shared

    func respond(_ request: AgentModelRequest) async throws -> AgentModelReply {
        let started = Date()
        do {
            let result = try await ProviderDataOperation.perform(
                targetID: connection.providerID, target: connection.name, endpoint: connection.endpoint,
                bodies: request.bodies, purpose: request.purpose
            ) { try await send(request) }
            var reply = result.value
            reply.dataFlow = result.dataFlow
            return reply
        }
        catch {
            // Whether the body left the Mac is unknown after a failure; record it as sent.
            let host = URL(string: connection.endpoint)?.host
            let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host ?? "")
            request.onUnfinishedTransfer?(
                DataFlow(
                    location: local ? .local : .remote, targetID: connection.providerID, targetName: connection.name,
                    domain: host, startedAt: started, endedAt: Date(), bodies: request.bodies,
                    purpose: request.purpose))
            throw error
        }
    }

    var memoryKey: String {
        ((try? ProviderEndpoint.base(connection.endpoint).absoluteString) ?? connection.endpoint) + "|"
            + connection.model
    }

    private func send(_ request: AgentModelRequest) async throws -> AgentModelReply {
        guard !connection.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ServiceError("Enter a model name for \(connection.name).")
        }
        let base = try ProviderEndpoint.base(connection.endpoint)
        // A base URL that already names an API selects it.
        if base.path.hasSuffix("/chat/completions") { return try await chat(request, endpoint: base) }
        if base.path.hasSuffix("/responses") { return try await responses(request, endpoint: base, reasoning: true) }
        let chatEndpoint = base.appendingPathComponent("chat/completions")
        let responsesEndpoint = base.appendingPathComponent("responses")
        switch connection.api {
        case .chatCompletions:
            return try await chat(request, endpoint: chatEndpoint)
        case .responses:
            return try await responsesRemembering(request, endpoint: responsesEndpoint)
        case .automatic:
            if memory.choice(for: memoryKey) == .chatCompletions {
                return try await chat(request, endpoint: chatEndpoint)
            }
            do { return try await responsesRemembering(request, endpoint: responsesEndpoint) }
            catch AgentModelError.responsesUnsupported {
                memory.remember(.chatCompletions, for: memoryKey)
                return try await chat(request, endpoint: chatEndpoint)
            }
        }
    }

    /// Some models reject reasoning settings; retry once without them and remember that.
    private func responsesRemembering(_ request: AgentModelRequest, endpoint: URL) async throws -> AgentModelReply {
        let reasoning = memory.choice(for: memoryKey) != .responses(reasoning: false)
        do {
            let reply = try await responses(request, endpoint: endpoint, reasoning: reasoning)
            memory.remember(.responses(reasoning: reasoning), for: memoryKey)
            return reply
        }
        catch AgentModelError.toolsRejected(let code, let detail)
        where reasoning && detail.lowercased().contains("reasoning") {
            _ = code
            let reply = try await responses(request, endpoint: endpoint, reasoning: false)
            memory.remember(.responses(reasoning: false), for: memoryKey)
            return reply
        }
    }

    private func urlRequest(_ endpoint: URL, body: [String: Any]) throws -> URLRequest {
        var urlRequest = try ServiceHTTP.request(endpoint, json: [:])
        // Sorted keys keep the tool list and system message byte-identical across turns,
        // which prompt caching requires. Unsorted dictionaries reorder between requests.
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !connection.apiKey.isEmpty {
            urlRequest.setValue("Bearer \(connection.apiKey)", forHTTPHeaderField: "Authorization")
        }
        return urlRequest
    }

    /// Reads up to 8 KB of an error body for its message; it never contains request content.
    private static func errorMessage(_ bytes: AgentBytes) async throws -> String {
        var body = Data()
        while let byte = try await bytes.next() {
            body.append(byte)
            if body.count >= 8192 { break }
        }
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let message = (object?["error"] as? [String: Any])?["message"] as? String ?? object?["error"] as? String
        return String((message ?? String(decoding: body.prefix(300), as: UTF8.self)).prefix(300))
    }

    /// Reads a whole JSON body, for servers that ignore `stream: true`.
    private static func complete(_ bytes: AgentBytes) async throws -> Data {
        var data = Data()
        while let byte = try await bytes.next() {
            try Task.checkCancellation()
            data.append(byte)
            guard data.count <= AgentSSEParser.byteLimit else {
                throw AgentModelError.invalidResponse("The model response is too large.")
            }
        }
        return data
    }

    // MARK: Responses API

    func responsesBody(_ request: AgentModelRequest, reasoning: Bool = true) -> [String: Any] {
        var input: [[String: Any]] = []
        for message in request.messages {
            switch message.role {
            case .system, .user:
                input.append(["role": message.role.rawValue, "content": message.content])
            case .assistant:
                // Item IDs refer to server-side state, which `store: false` never keeps.
                if reasoning {
                    for item in message.reasoning {
                        guard case .object(var fields) = item else { continue }
                        fields["id"] = nil
                        input.append(AgentJSON.object(fields).foundation as? [String: Any] ?? [:])
                    }
                }
                if !message.content.isEmpty { input.append(["role": "assistant", "content": message.content]) }
                for call in message.toolCalls {
                    input.append([
                        "type": "function_call", "call_id": call.id, "name": call.name, "arguments": call.arguments,
                    ])
                }
            case .tool:
                input.append([
                    "type": "function_call_output", "call_id": message.toolCallID ?? "", "output": message.content,
                ])
            }
        }
        var body: [String: Any] = [
            "model": connection.model, "stream": true, "store": false, "input": input,
            "max_output_tokens": request.maxOutputTokens,
        ]
        if reasoning {
            body["include"] = ["reasoning.encrypted_content"]
            if let effort = connection.reasoningEffort { body["reasoning"] = ["effort": effort] }
        }
        if !request.tools.isEmpty {
            body["tools"] = request.tools.map { tool in
                [
                    "type": "function", "name": tool.name, "description": tool.description,
                    "parameters": tool.parameters.foundation, "strict": false,
                ] as [String: Any]
            }
            body["parallel_tool_calls"] = true
        }
        return body
    }

    /// Tells a missing Responses API apart from a rejected request: only the first falls back.
    static func responsesMissing(statusCode: Int, message: String) -> Bool {
        if [404, 405, 501].contains(statusCode) { return true }
        guard [400, 422].contains(statusCode) else { return false }
        let text = message.lowercased()
        return [
            "unknown url", "unrecognized request url", "no route", "not found", "unsupported endpoint", "/responses",
        ]
        .contains { text.contains($0) }
    }

    private func responses(_ request: AgentModelRequest, endpoint: URL, reasoning: Bool) async throws
        -> AgentModelReply
    {
        let urlRequest = try urlRequest(endpoint, body: responsesBody(request, reasoning: reasoning))
        let declaresTools = !request.tools.isEmpty
        return try await transport.exchange(
            urlRequest, trace: .init(provider: connection.name, data: request.purpose + " agent turn")
        ) { status, mimeType, bytes in
            guard (200..<300).contains(status) else {
                let message = try await Self.errorMessage(bytes)
                if Self.responsesMissing(statusCode: status, message: message) {
                    throw AgentModelError.responsesUnsupported(statusCode: status)
                }
                if declaresTools, [400, 422].contains(status) {
                    throw AgentModelError.toolsRejected(statusCode: status, detail: message)
                }
                throw ServiceHTTPStatusError(statusCode: status)
            }
            if mimeType?.lowercased() == "application/json" {
                let data = try await Self.complete(bytes)
                return (try AgentResponsesDecoder.decodeComplete(data), data.count)
            }
            var decoder = AgentResponsesDecoder()
            var received = 0
            var reporter = AgentStreamReporter(request: request)
            while let byte = try await bytes.next() {
                try Task.checkCancellation()
                received += 1
                if try decoder.receive(byte) { reporter.report(decoder.calls) }
                if decoder.done { break }
            }
            try decoder.flush()
            return (try decoder.reply(), received)
        }
    }

    // MARK: Chat Completions

    func body(_ request: AgentModelRequest) -> [String: Any] {
        var body: [String: Any] = [
            "model": connection.model, "stream": true, "stream_options": ["include_usage": true],
            "messages": request.messages.map(Self.encode),
        ]
        // OpenAI's own endpoint requires the newer field name; compatible servers
        // generally accept only the original one.
        let host = URL(string: connection.endpoint)?.host ?? ""
        body[host.hasSuffix("openai.com") ? "max_completion_tokens" : "max_tokens"] = request.maxOutputTokens
        if let effort = AgentConnection.defaultReasoningEffort(model: connection.model) {
            body["reasoning_effort"] = effort
        }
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

    private func chat(_ request: AgentModelRequest, endpoint: URL) async throws -> AgentModelReply {
        let urlRequest = try urlRequest(endpoint, body: body(request))
        let declaresTools = !request.tools.isEmpty
        return try await transport.exchange(
            urlRequest, trace: .init(provider: connection.name, data: request.purpose + " agent turn")
        ) { status, mimeType, bytes in
            guard (200..<300).contains(status) else {
                if declaresTools, [400, 404, 422].contains(status) {
                    // The error body explains why, such as a model that allows tools only without reasoning.
                    throw AgentModelError.toolsRejected(statusCode: status, detail: try await Self.errorMessage(bytes))
                }
                throw ServiceHTTPStatusError(statusCode: status)
            }
            if mimeType?.lowercased() == "application/json" {
                let data = try await Self.complete(bytes)
                return (try AgentStreamDecoder.decodeComplete(data), data.count)
            }
            var decoder = AgentStreamDecoder()
            var received = 0
            var reporter = AgentStreamReporter(request: request)
            while let byte = try await bytes.next() {
                try Task.checkCancellation()
                received += 1
                if try decoder.receive(byte) { reporter.report(decoder.calls) }
                if decoder.done { break }
            }
            try decoder.flush()
            return (try decoder.reply(), received)
        }
    }
}

/// Reports each call's name once and its arguments as they grow, after each stream event.
struct AgentStreamReporter {
    let request: AgentModelRequest
    private var announced = 0
    private var reportedLengths: [Int] = []
    init(request: AgentModelRequest) { self.request = request }

    mutating func report(_ calls: [(id: String, name: String, arguments: String)]) {
        if let onName = request.onToolCall {
            while announced < calls.count, !calls[announced].name.isEmpty {
                onName(calls[announced].name)
                announced += 1
            }
        }
        guard let onArguments = request.onToolArguments else { return }
        if reportedLengths.count < calls.count {
            reportedLengths += Array(repeating: 0, count: calls.count - reportedLengths.count)
        }
        for (index, call) in calls.enumerated() where call.arguments.utf8.count != reportedLengths[index] {
            reportedLengths[index] = call.arguments.utf8.count
            onArguments(index, call.name, call.arguments)
        }
    }
}

/// Splits a server-sent event stream into event payloads. Transport chunks may split lines anywhere.
struct AgentSSEParser {
    static let byteLimit = 8 * 1024 * 1024
    private var line: [UInt8] = []
    private var fields: [String] = []
    private var byteCount = 0

    /// Returns a complete event's data, if this byte ended one.
    mutating func receive(_ byte: UInt8) throws -> String? {
        byteCount += 1
        guard byteCount <= Self.byteLimit else {
            throw AgentModelError.invalidResponse("The model response is too large.")
        }
        guard byte == 10 else {
            line.append(byte)
            return nil
        }
        if line.last == 13 { line.removeLast() }
        guard var value = String(bytes: line, encoding: .utf8) else {
            throw AgentModelError.invalidResponse("The model stream contains invalid text.")
        }
        line.removeAll(keepingCapacity: true)
        if value.hasPrefix("\u{FEFF}") { value.removeFirst() }
        if value.isEmpty { return dispatch() }
        if value.hasPrefix("data:") {
            var data = String(value.dropFirst(5))
            if data.first == " " { data.removeFirst() }
            fields.append(data)
        }
        return nil
    }

    /// The final event, when it arrived without a trailing blank line.
    mutating func flush() throws -> String? {
        if !line.isEmpty, let event = try receive(10) { return event }
        return dispatch()
    }

    private mutating func dispatch() -> String? {
        guard !fields.isEmpty else { return nil }
        defer { fields.removeAll(keepingCapacity: true) }
        return fields.joined(separator: "\n")
    }
}

/// Decodes Responses API stream events. The completed response's output is authoritative;
/// deltas only serve progress.
struct AgentResponsesDecoder {
    private var parser = AgentSSEParser()
    private(set) var done = false
    /// A `response.completed` or `response.incomplete` event arrived.
    private var completed = false
    private var content = ""
    private var finishReason: String?
    private var usage: AgentUsage?
    private var reasoning: [AgentJSON] = []
    private(set) var calls: [(id: String, name: String, arguments: String)] = []
    /// Output index → call slot.
    private var slots: [Int: Int] = [:]

    /// Returns true when an event was applied.
    mutating func receive(_ byte: UInt8) throws -> Bool {
        guard !done, let payload = try parser.receive(byte) else { return false }
        try dispatch(payload)
        return true
    }

    mutating func flush() throws {
        guard !done, let payload = try parser.flush() else { return }
        try dispatch(payload)
    }

    private mutating func dispatch(_ payload: String) throws {
        if payload == "[DONE]" {
            done = true
            return
        }
        guard let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
            throw AgentModelError.invalidResponse("The model stream contains an invalid event.")
        }
        let index = event["output_index"] as? Int ?? 0
        switch event["type"] as? String ?? "" {
        case "response.output_item.added":
            if let item = event["item"] as? [String: Any], item["type"] as? String == "function_call" {
                slots[index] = calls.count
                calls.append(
                    (
                        item["call_id"] as? String ?? "", item["name"] as? String ?? "",
                        item["arguments"] as? String ?? ""
                    ))
            }
        case "response.function_call_arguments.delta":
            if let slot = slots[index], let delta = event["delta"] as? String { calls[slot].arguments += delta }
        case "response.function_call_arguments.done":
            if let slot = slots[index], let arguments = event["arguments"] as? String {
                calls[slot].arguments = arguments
            }
        case "response.output_text.delta":
            if let delta = event["delta"] as? String { content += delta }
        case "response.output_item.done":
            guard let item = event["item"] as? [String: Any] else { break }
            if item["type"] as? String == "reasoning" { reasoning.append(AgentJSON(foundation: item)) }
            if item["type"] as? String == "function_call", let slot = slots[index] {
                calls[slot] = (
                    item["call_id"] as? String ?? calls[slot].id, item["name"] as? String ?? calls[slot].name,
                    item["arguments"] as? String ?? calls[slot].arguments
                )
            }
        case "response.completed", "response.incomplete":
            try apply(response: event["response"] as? [String: Any] ?? [:])
            completed = true
            done = true
        case "response.failed", "error":
            let error =
                (event["response"] as? [String: Any])?["error"] as? [String: Any] ?? event["error"] as? [String: Any]
                ?? event
            let message = error["message"] as? String
            throw AgentModelError.invalidResponse(
                "The model returned an error" + (message.map { ": " + String($0.prefix(200)) } ?? "."))
        default:
            break
        }
    }

    private mutating func apply(response: [String: Any]) throws {
        if let error = response["error"] as? [String: Any] {
            throw AgentModelError.invalidResponse(
                "The model returned an error: " + String((error["message"] as? String ?? "").prefix(200)))
        }
        if let usage = response["usage"] as? [String: Any] {
            let details = usage["input_tokens_details"] as? [String: Any]
            self.usage = AgentUsage(
                inputTokens: usage["input_tokens"] as? Int ?? 0, outputTokens: usage["output_tokens"] as? Int ?? 0,
                cachedInputTokens: details?["cached_tokens"] as? Int ?? 0)
        }
        if response["status"] as? String == "incomplete" {
            let reason = (response["incomplete_details"] as? [String: Any])?["reason"] as? String
            finishReason = reason == "max_output_tokens" ? "length" : (reason ?? "length")
        }
        guard let output = response["output"] as? [[String: Any]], !output.isEmpty else { return }
        var outputCalls: [(id: String, name: String, arguments: String)] = []
        var outputReasoning: [AgentJSON] = []
        var outputText = ""
        for item in output {
            switch item["type"] as? String {
            case "function_call":
                outputCalls.append(
                    (
                        item["call_id"] as? String ?? "", item["name"] as? String ?? "",
                        item["arguments"] as? String ?? ""
                    ))
            case "reasoning":
                outputReasoning.append(AgentJSON(foundation: item))
            case "message":
                for part in item["content"] as? [[String: Any]] ?? [] where part["type"] as? String == "output_text" {
                    outputText += part["text"] as? String ?? ""
                }
            default:
                break
            }
        }
        calls = outputCalls
        reasoning = outputReasoning
        content = outputText
    }

    func reply() throws -> AgentModelReply {
        // Without a terminal event the stream was cut off; its calls may be incomplete and must not run.
        guard completed else {
            throw AgentModelError.invalidResponse("The model stream ended before the reply finished.")
        }
        return AgentModelReply(
            content: content,
            toolCalls: calls.enumerated().map { index, call in
                AgentToolCall(
                    id: call.id.isEmpty ? "call_\(index)" : call.id, name: call.name, arguments: call.arguments)
            },
            finishReason: finishReason ?? (calls.isEmpty ? "stop" : "tool_calls"), usage: usage, dataFlow: nil,
            reasoning: reasoning)
    }

    static func decodeComplete(_ data: Data) throws -> AgentModelReply {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgentModelError.invalidResponse("The model returned an invalid response.")
        }
        var decoder = AgentResponsesDecoder()
        try decoder.apply(response: object)
        decoder.completed = true
        decoder.done = true
        return try decoder.reply()
    }
}

/// Decodes Chat Completions server-sent events, accumulating content and tool-call
/// deltas by index.
struct AgentStreamDecoder {
    static let byteLimit = AgentSSEParser.byteLimit
    private var parser = AgentSSEParser()
    private(set) var done = false
    private var content = ""
    private var finishReason: String?
    private var usage: AgentUsage?
    private(set) var calls: [(id: String, name: String, arguments: String)] = []
    private var slots: [Int: Int] = [:]
    /// Tool call names decoded so far, in call order.
    var callNames: [String] { calls.map(\.name) }

    /// Returns true when an event was applied.
    @discardableResult
    mutating func receive(_ byte: UInt8) throws -> Bool {
        guard !done, let payload = try parser.receive(byte) else { return false }
        try dispatch(payload)
        return true
    }

    /// Dispatches a final event that arrived without a trailing blank line.
    mutating func flush() throws {
        guard !done, let payload = try parser.flush() else { return }
        try dispatch(payload)
    }

    private mutating func dispatch(_ payload: String) throws {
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
        // [DONE] or a finish reason ends a reply; a stream cut off before either must not run its calls.
        guard done || finishReason != nil else {
            throw AgentModelError.invalidResponse("The model stream ended before the reply finished.")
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
