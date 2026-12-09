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

/// What a request consumed, on which model and, when known, at what cost.
struct AgentUsage: Sendable, Equatable {
    var inputTokens = 0
    var outputTokens = 0
    var cachedInputTokens = 0
    /// The model the provider says answered, or the configured model when the reply omits it.
    var model: String? = nil
    /// Cost in USD: credits charged, as OpenRouter reports in `usage.cost`, or else an estimate
    /// from the model's stored price (`costIsEstimate`); nil when neither is known.
    var cost: Double? = nil
    /// The cost, or part of it, was computed from a stored price instead of reported.
    var costIsEstimate = false
    /// The reasoning effort the request sent, such as "low"; nil when it sent none.
    var reasoningEffort: String? = nil

    /// The start of a total: nothing used, nothing charged.
    static let zero = AgentUsage(cost: 0)

    /// A total's cost is known only when every part has one, so a partial sum is never shown as
    /// the whole; it is an estimate when any part is. The model is the latest reported.
    static func + (left: AgentUsage, right: AgentUsage) -> AgentUsage {
        AgentUsage(
            inputTokens: left.inputTokens + right.inputTokens, outputTokens: left.outputTokens + right.outputTokens,
            cachedInputTokens: left.cachedInputTokens + right.cachedInputTokens, model: right.model ?? left.model,
            cost: left.cost.flatMap { left in right.cost.map { left + $0 } },
            costIsEstimate: left.costIsEstimate || right.costIsEstimate,
            reasoningEffort: right.reasoningEffort ?? left.reasoningEffort)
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
    /// The provider answered with an error status. `message` is the error body's message, which
    /// never contains request content; `retryAfter` is the wait the provider asked for.
    case httpStatus(statusCode: Int, message: String, retryAfter: Duration?)
    /// The stream reported a failure, such as `response.failed`; `code` is the provider's error code.
    case providerFailed(code: String?, message: String)
    /// The stream stopped before its terminal event, so the reply may be incomplete.
    case streamEnded

    var errorDescription: String? {
        switch self {
        case .toolsRejected(let code, let detail): "The model rejected tool definitions (HTTP \(code)). \(detail)"
        case .invalidResponse(let detail): detail
        case .responsesUnsupported(let code): "This provider doesn’t support the Responses API (HTTP \(code))."
        case .httpStatus(let code, let message, _):
            Self.statusText(code) + (message.isEmpty || message.hasPrefix("<") ? "" : " " + message)
        case .providerFailed(_, let message):
            "The model returned an error" + (message.isEmpty ? "." : ": " + String(message.prefix(200)))
        case .streamEnded: "The model stream ended before the reply finished."
        }
    }

    /// What a status means for the person, such as a rejected key or a busy provider.
    private static func statusText(_ code: Int) -> String {
        switch code {
        case 401, 403: "The provider rejected the API key (HTTP \(code))."
        case 429: "The provider is limiting requests (HTTP \(code))."
        case 500...599: "The provider had a server error (HTTP \(code))."
        default: "The provider rejected the request (HTTP \(code))."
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
    /// The task's reasoning effort for the Responses API, such as "low"; nil leaves the provider
    /// default. Chat Completions uses `defaultReasoningEffort(model:)`, because tools there need it.
    var reasoningEffort: String? = AgentConnection.responsesReasoningEffort
    /// The effort the person chose in settings, which replaces the task's on both APIs; nil is Automatic.
    var selectedReasoningEffort: ReasoningEffort? = nil
    /// Store Requests from settings. Only OpenAI endpoints receive it; see `responsesStore`.
    var storesRequests = false
    var api: AgentAPIPreference = .automatic
    /// The configured model's stored price, for estimating replies that report no cost.
    var price: ModelPrice? = nil

    /// What the Responses API sends: the person's choice, else the task's.
    var responsesEffort: String? { selectedReasoningEffort?.rawValue ?? reasoningEffort }
    /// What Chat Completions sends: the person's choice, else what tools need there. A chosen
    /// effort other than None makes gpt-6 and gpt-5.6 reject tools, and the agent continues
    /// with JSON replies at that effort.
    var chatEffort: String? { selectedReasoningEffort?.rawValue ?? Self.defaultReasoningEffort(model: model) }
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
            apiKey: provider.apiKey, model: model ?? provider.model, selectedReasoningEffort: provider.reasoningEffort,
            storesRequests: provider.storesRequests == true)
    }

    var isOpenAI: Bool { ProviderEndpoint.isOpenAI(endpoint) }
    /// What the Responses API sends as `store`: the setting on OpenAI, else false, the only value
    /// some compatible hosts such as OpenRouter accept.
    var responsesStore: Bool { isOpenAI && storesRequests }
    /// What Chat Completions sends as `store`: the setting on OpenAI, else nothing, because other
    /// hosts may reject the field.
    var chatStore: Bool? { isOpenAI ? storesRequests : nil }
}

/// A response's status and the headers the agent reads.
struct AgentHTTPHead: Sendable {
    var status: Int
    var mimeType: String?
    /// The wait an error response asks for, from `Retry-After` or `retry-after-ms`.
    var retryAfter: Duration? = nil
}

/// Sends one HTTP request and hands the response to `consume`; tests substitute scripted responses.
protocol AgentHTTPTransport: Sendable {
    func exchange<T>(
        _ request: URLRequest, trace: NetworkTrace,
        consume: (_ head: AgentHTTPHead, _ bytes: AgentBytes) async throws -> (value: T, receivedBytes: Int)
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
        consume: (AgentHTTPHead, AgentBytes) async throws -> (value: T, receivedBytes: Int)
    ) async throws -> T {
        try await ServiceHTTP.consumeStream(request, trace: trace) { bytes, response in
            var iterator = bytes.makeAsyncIterator()
            let http = response as? HTTPURLResponse
            let head = AgentHTTPHead(
                status: http?.statusCode ?? 0, mimeType: http?.mimeType,
                retryAfter: AgentRetry.retryAfter(
                    seconds: http?.value(forHTTPHeaderField: "Retry-After"),
                    milliseconds: http?.value(forHTTPHeaderField: "retry-after-ms")))
            return try await consume(head, AgentBytes { try await iterator.next() })
        }
    }
}

/// OpenAI-compatible agent turns over the Responses API or Chat Completions, both streamed.
/// The Responses API carries encrypted reasoning between turns, so it never depends on stored
/// responses; `store` is false unless the person turns on Store Requests for an OpenAI endpoint.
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
            if reply.usage != nil, reply.usage?.model?.isEmpty ?? true { reply.usage?.model = connection.model }
            // A reported charge wins; otherwise estimate from the price of the model requested.
            if let usage = reply.usage, usage.cost == nil, let price = connection.price {
                reply.usage?.cost = price.cost(
                    inputTokens: usage.inputTokens, cachedInputTokens: usage.cachedInputTokens,
                    outputTokens: usage.outputTokens)
                reply.usage?.costIsEstimate = true
            }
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

    /// Some models reject reasoning settings; retry once without them and remember that. An effort
    /// the person chose is never dropped silently: it is always sent, and a rejection names it.
    private func responsesRemembering(_ request: AgentModelRequest, endpoint: URL) async throws -> AgentModelReply {
        let chosen = connection.selectedReasoningEffort
        let reasoning = chosen != nil || memory.choice(for: memoryKey) != .responses(reasoning: false)
        do {
            let reply = try await responses(request, endpoint: endpoint, reasoning: reasoning)
            memory.remember(.responses(reasoning: reasoning), for: memoryKey)
            return reply
        }
        catch AgentModelError.toolsRejected(let code, let detail)
        where reasoning && detail.lowercased().contains("reasoning") {
            _ = code
            if let chosen {
                throw ServiceError(
                    "\(connection.model) doesn’t accept Reasoning Effort \(chosen.title). Choose another effort in Service Providers."
                )
            }
            let reply = try await responses(request, endpoint: endpoint, reasoning: false)
            memory.remember(.responses(reasoning: false), for: memoryKey)
            return reply
        }
    }

    /// A rejection of the effort the person chose names that setting on every route. A rejection
    /// that concerns tools instead keeps its own handling, such as the JSON fallback.
    private func effortRejection(status: Int, message: String) -> ServiceError? {
        guard let chosen = connection.selectedReasoningEffort, [400, 422].contains(status) else { return nil }
        let text = message.lowercased()
        guard text.contains("reasoning"), !text.contains("tool"), !text.contains("function") else { return nil }
        return ServiceError(
            "\(connection.model) doesn’t accept Reasoning Effort \(chosen.title). Choose another effort in Service Providers."
        )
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
                // Item IDs refer to server-side state, which may not be stored; the encrypted content suffices.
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
            "model": connection.model, "stream": true, "store": connection.responsesStore, "input": input,
            "max_output_tokens": request.maxOutputTokens,
        ]
        if reasoning {
            body["include"] = ["reasoning.encrypted_content"]
            if let effort = connection.responsesEffort { body["reasoning"] = ["effort": effort] }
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
        ) { head, bytes in
            let status = head.status
            guard (200..<300).contains(status) else {
                let message = try await Self.errorMessage(bytes)
                if Self.responsesMissing(statusCode: status, message: message) {
                    throw AgentModelError.responsesUnsupported(statusCode: status)
                }
                if let rejection = effortRejection(status: status, message: message) { throw rejection }
                if declaresTools, [400, 422].contains(status) {
                    throw AgentModelError.toolsRejected(statusCode: status, detail: message)
                }
                throw AgentModelError.httpStatus(statusCode: status, message: message, retryAfter: head.retryAfter)
            }
            if head.mimeType?.lowercased() == "application/json" {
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
        .sentEffort(reasoning ? connection.responsesEffort : nil)
    }

    // MARK: Chat Completions

    func body(_ request: AgentModelRequest) -> [String: Any] {
        var body: [String: Any] = [
            "model": connection.model, "stream": true, "stream_options": ["include_usage": true],
            "messages": request.messages.map(Self.encode),
        ]
        // OpenAI's own endpoint requires the newer field name; compatible servers
        // generally accept only the original one.
        body[connection.isOpenAI ? "max_completion_tokens" : "max_tokens"] = request.maxOutputTokens
        if let effort = connection.chatEffort { body["reasoning_effort"] = effort }
        if let store = connection.chatStore { body["store"] = store }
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
        ) { head, bytes in
            let status = head.status
            guard (200..<300).contains(status) else {
                let message = try await Self.errorMessage(bytes)
                let failure = AgentModelError.httpStatus(
                    statusCode: status, message: message, retryAfter: head.retryAfter)
                guard declaresTools || connection.selectedReasoningEffort != nil, [400, 404, 422].contains(status)
                else { throw failure }
                if let rejection = effortRejection(status: status, message: message) { throw rejection }
                if declaresTools {
                    // The error body explains why, such as a model that allows tools only without reasoning.
                    throw AgentModelError.toolsRejected(statusCode: status, detail: message)
                }
                throw failure
            }
            if head.mimeType?.lowercased() == "application/json" {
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
        .sentEffort(connection.chatEffort)
    }
}

extension AgentModelReply {
    /// Notes on the usage which reasoning effort the request sent, so run details state what applied.
    fileprivate func sentEffort(_ effort: String?) -> Self {
        var reply = self
        reply.usage?.reasoningEffort = effort
        return reply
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
            throw AgentModelError.providerFailed(
                code: error["code"] as? String, message: error["message"] as? String ?? "")
        default:
            break
        }
    }

    private mutating func apply(response: [String: Any]) throws {
        if let error = response["error"] as? [String: Any] {
            throw AgentModelError.providerFailed(
                code: error["code"] as? String, message: error["message"] as? String ?? "")
        }
        if let usage = response["usage"] as? [String: Any] {
            let details = usage["input_tokens_details"] as? [String: Any]
            self.usage = AgentUsage(
                inputTokens: usage["input_tokens"] as? Int ?? 0, outputTokens: usage["output_tokens"] as? Int ?? 0,
                cachedInputTokens: details?["cached_tokens"] as? Int ?? 0, model: response["model"] as? String,
                cost: usage["cost"] as? Double)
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
            throw AgentModelError.streamEnded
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
    private var model: String?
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
            let error = error as? [String: Any]
            throw AgentModelError.providerFailed(
                code: error?["code"] as? String, message: error?["message"] as? String ?? "")
        }
        // Chunks name the model; the usage chunk may not, so keep the last one seen.
        if let name = object["model"] as? String, !name.isEmpty { model = name }
        if let usage = object["usage"] as? [String: Any] {
            let details = usage["prompt_tokens_details"] as? [String: Any]
            self.usage = AgentUsage(
                inputTokens: usage["prompt_tokens"] as? Int ?? 0, outputTokens: usage["completion_tokens"] as? Int ?? 0,
                cachedInputTokens: details?["cached_tokens"] as? Int ?? 0, model: model,
                cost: usage["cost"] as? Double)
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
            throw AgentModelError.streamEnded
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
