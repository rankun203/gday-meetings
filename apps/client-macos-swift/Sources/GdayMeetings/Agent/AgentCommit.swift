import Foundation

/// Keeps passages the model needs, by label, with what each adds. In a run that stages passages,
/// the loop replaces passages that weren't kept with their labels before the turn after next.
struct AgentCommitTool: AgentTool {
    var capability: AgentToolCapability { .read }
    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "commit",
            description:
                "Keep passages that help answer, each with what it adds. The person sees only kept passages, as results while you search, and only kept passages can be cited. Passages you don't keep shrink to their label after the next turn; committing a label restores it. Call it together with your other tools.",
            parameters: AgentSchema.object(
                [
                    "passages": [
                        "type": "array",
                        "description": "Passages to keep.",
                        "items": AgentSchema.object(
                            [
                                "label": AgentSchema.string("Passage label, such as p7."),
                                "reason": AgentSchema.string("What it adds, in a few words."),
                            ], required: ["label", "reason"]),
                    ]
                ], required: ["passages"]))
    }

    func summarize(_ arguments: AgentJSON) -> String {
        let count = arguments["passages"]?.arrayValue?.count ?? 0
        return "keep \(count) \(count == 1 ? "passage" : "passages")"
    }

    func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
        guard let evidence = AgentRunContext.evidence else { throw AgentToolError("This run has no passage labels.") }
        var items: [(label: String, reason: String)] = []
        for item in arguments["passages"]?.arrayValue ?? [] {
            guard let label = item["label"]?.stringValue?.trimmingCharacters(in: .whitespaces).lowercased(),
                !label.isEmpty
            else { continue }
            let reason = item["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !items.contains(where: { $0.label == label }) { items.append((label, reason)) }
        }
        guard !items.isEmpty else { throw AgentToolError("Name at least one passage label.") }
        // All or nothing, so a corrected call keeps the same set. Any passage the run has shown
        // can be kept, including one reduced to its label.
        let unknown = items.filter { evidence.entry($0.label) == nil }.map(\.label)
        guard unknown.isEmpty else {
            throw AgentToolError("Nothing kept. Unknown passage: \(unknown.joined(separator: ", ")).")
        }
        let missing = items.filter { $0.reason.isEmpty }.map(\.label)
        guard missing.isEmpty else {
            throw AgentToolError("Nothing kept. Add what each passage adds: \(missing.joined(separator: ", ")).")
        }
        // Kept passages the conversation no longer holds come back in this result, so no reread is needed.
        let added = items.filter { evidence.commit($0.label, reason: $0.reason) }
        var segments = [AgentTextSegment(label: nil, text: "Kept \(items.map(\.label).joined(separator: ", ")).")]
        for item in items {
            for part in evidence.unseenParts(item.label) {
                segments.append(
                    AgentTextSegment(
                        label: item.label, text: "\n" + part.text.trimmingCharacters(in: .newlines), range: part.range))
            }
        }
        return AgentToolResult(
            text: segments.map(\.text).joined(), summary: "Kept \(items.count)", count: added.count,
            payload: [
                "kept": .array(
                    items.map { ["label": .string($0.label), "reason": .string($0.reason)] })
            ],
            segments: segments, fitsFirst: true)
    }
}
