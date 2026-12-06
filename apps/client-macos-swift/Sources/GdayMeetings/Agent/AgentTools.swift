import Foundation

/// What running a tool can change. The loop runs `.read` tools freely, ends the run on
/// `.finish`, and runs `.write` tools only after the approval hook confirms each call.
enum AgentToolCapability: String, Sendable {
    case read, write, finish
}

/// The model-facing declaration of a tool, sent in the request's tool list.
struct AgentToolSpec: Sendable, Equatable {
    let name: String
    let description: String
    /// JSON Schema for the arguments object.
    let parameters: AgentJSON
}

/// What a tool returns. `text` goes to the model; the rest stays in the app for
/// progress, privacy records and the task consumer.
struct AgentToolResult: Sendable, Equatable {
    var text: String
    /// A few words for progress UI, such as "12 passages".
    var summary: String
    /// The primary count for progress UI: results, entries, rows or matches.
    var count: Int? = nil
    /// Secondary counts, such as `["searches": 3, "files": 9]`.
    var counts: [String: Int] = [:]
    /// Library-relative files whose content appears in `text`, for Data Privacy records.
    var paths: [String] = []
    /// Structured data for the task consumer, such as search passages. Never sent to the model.
    var payload: AgentJSON? = nil
    var isError = false

    static func failure(_ message: String) -> AgentToolResult {
        AgentToolResult(text: "Error: " + message, summary: message, isError: true)
    }
}

/// An error a tool reports to the model as a result; the run continues.
struct AgentToolError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

protocol AgentTool: Sendable {
    var spec: AgentToolSpec { get }
    var capability: AgentToolCapability { get }
    /// A short description of a call for progress UI, such as `search “budget review”`.
    func summarize(_ arguments: AgentJSON) -> String
    func execute(_ arguments: AgentJSON) async throws -> AgentToolResult
}

extension AgentTool {
    var name: String { spec.name }
    /// Whether the loop reports this tool's arguments while the model writes them.
    var streamsArguments: Bool { capability == .finish }
    func summarize(_ arguments: AgentJSON) -> String { name }
}

/// Confirms one write call before it runs. No write tool ships yet; this is the extension point.
protocol AgentWriteApproval: Sendable {
    func approve(tool: String, arguments: AgentJSON) async -> Bool
}

/// Tools in a stable order. The order is part of the request prefix, so keep
/// registration deterministic: shared tools first, the task's finish tool last.
struct AgentToolRegistry: Sendable {
    private(set) var tools: [any AgentTool] = []
    let approval: (any AgentWriteApproval)?

    init(_ tools: [any AgentTool] = [], approval: (any AgentWriteApproval)? = nil) throws {
        self.approval = approval
        for tool in tools { try register(tool) }
    }

    mutating func register(_ tool: any AgentTool) throws {
        guard !tools.contains(where: { $0.name == tool.name }) else {
            throw AgentToolError("A tool named \(tool.name) is already registered.")
        }
        guard tool.capability != .write || approval != nil else {
            throw AgentToolError("Write tools need an approval hook.")
        }
        tools.append(tool)
    }

    func tool(named name: String) -> (any AgentTool)? { tools.first { $0.name == name } }
    var specs: [AgentToolSpec] { tools.map(\.spec) }
    var finishSpecs: [AgentToolSpec] { tools.filter { $0.capability == .finish }.map(\.spec) }
}

/// Helpers for reading tool arguments with consistent errors.
extension AgentJSON {
    func requiredString(_ key: String) throws -> String {
        guard let value = self[key]?.stringValue, !value.isEmpty else {
            throw AgentToolError("Missing \(key).")
        }
        return value
    }
    func optionalInt(_ key: String, default value: Int, range: ClosedRange<Int>) -> Int {
        min(max(self[key]?.intValue ?? value, range.lowerBound), range.upperBound)
    }
}

/// Schema helpers that keep tool declarations short.
enum AgentSchema {
    static func object(_ properties: [String: AgentJSON], required: [String] = []) -> AgentJSON {
        var schema: [String: AgentJSON] = [
            "type": "object", "properties": .object(properties), "additionalProperties": false,
        ]
        if !required.isEmpty { schema["required"] = .array(required.map(AgentJSON.string)) }
        return .object(schema)
    }
    static func string(_ description: String) -> AgentJSON { ["type": "string", "description": .string(description)] }
    static func integer(_ description: String) -> AgentJSON {
        ["type": "integer", "description": .string(description)]
    }
    static func number(_ description: String) -> AgentJSON { ["type": "number", "description": .string(description)] }
    static func boolean(_ description: String) -> AgentJSON {
        ["type": "boolean", "description": .string(description)]
    }
    static func strings(_ description: String) -> AgentJSON {
        ["type": "array", "items": ["type": "string"], "description": .string(description)]
    }
}

/// A finish argument problem. With `repaired`, the run accepts the repaired arguments
/// when no turn remains, instead of ending without an answer.
struct AgentFinishRejection: LocalizedError, Equatable {
    let message: String
    var repaired: AgentJSON? = nil
    var errorDescription: String? { message }
}

/// The task-specific final answer. The schema is the finish tool's arguments.
struct AgentFinishTool: AgentTool {
    let spec: AgentToolSpec
    /// Task-specific checks, such as that each cited meeting exists. Returns the arguments to
    /// accept, possibly normalized. A thrown `AgentToolError` or `AgentFinishRejection` goes back
    /// to the model, which corrects its answer in the next turn; on the last turn a rejection's
    /// repaired arguments are accepted instead.
    let check: (@Sendable (AgentJSON) throws -> AgentJSON)?
    var capability: AgentToolCapability { .finish }

    init(description: String, parameters: AgentJSON, validate: (@Sendable (AgentJSON) throws -> Void)? = nil) {
        spec = AgentToolSpec(name: "finish", description: description, parameters: parameters)
        if let validate {
            check = { @Sendable arguments in
                try validate(arguments)
                return arguments
            }
        }
        else {
            check = nil
        }
    }

    init(description: String, parameters: AgentJSON, check: @escaping @Sendable (AgentJSON) throws -> AgentJSON) {
        spec = AgentToolSpec(name: "finish", description: description, parameters: parameters)
        self.check = check
    }

    func summarize(_ arguments: AgentJSON) -> String { "finish" }

    func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
        try await finish(arguments, lastChance: false)
    }

    /// Validates required top-level fields and the task's checks; the loop ends the run with the result's payload.
    func finish(_ arguments: AgentJSON, lastChance: Bool) async throws -> AgentToolResult {
        guard case .object(let object) = arguments else { throw AgentToolError("Arguments must be an object.") }
        let required = spec.parameters["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let missing = required.filter { object[$0] == nil }
        guard missing.isEmpty else {
            throw AgentToolError("Missing \(missing.joined(separator: ", ")).")
        }
        var accepted = arguments
        if let check {
            do { accepted = try check(arguments) }
            catch let rejection as AgentFinishRejection where lastChance && rejection.repaired != nil {
                accepted = rejection.repaired ?? arguments
            }
        }
        return AgentToolResult(text: "Done.", summary: "Finished", payload: accepted)
    }
}
