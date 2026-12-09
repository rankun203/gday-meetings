import Foundation

/// The Smart Search sub-task on the agent core: instructions, tools, finish schema and
/// citation checks. The live evaluation harness builds its runs from these same values.
enum SmartSearchTask {
    static let name = "Smart Search"

    /// Citations per point: enough to support one finding. The number of points is left to the
    /// model, so an answer can cover every finding the search asks for.
    static let maxCitations = 3

    /// `experiments/agent-search/instructions/v15.md`. General rules only: the model is capable,
    /// and a case-specific rule narrows its behavior. Tool descriptions carry the rest.
    static let instructions = """
        Find the meetings that answer the person's search, and give an overview that answers it.

        - In your first turn, call search with 2-4 phrasings in queries (vary the wording; include both languages when the search mixes Chinese and English). Add grep for exact names, codes, numbers, or quoted phrases. Call independent tools together in one turn.
        - Mind the current time when the search mentions dates.
        - For dates, tags, or people, list meetings: each folder shows title, date, tags, and people.
        - Read summaries and transcript ranges whenever the answer needs more than the passages show.
        - When a topic spans meetings, cover it across time; later decisions supersede earlier ones.
        - Finish with the relevant meetings, best first. Each reason is at most 8 words. Return an empty list when nothing matches; don't return loosely related meetings.
        - When items are found, add an answer the person can take in at a glance and act on: a lead sentence that answers directly and makes its scope clear, then the points.
        - Make the points complete: combine what all the meetings say, merge duplicates, include what follows from the discussion, and say who and when where the meetings show it. Order them by importance and urgency.
        - Keep each point to a few words; its citations carry the detail. When the points can't hold everything, say what's left and where to find it.
        - Each point cites 1-3 kept passages that show its basis, including for anything inferred. Keep every passage the answer needs. Write about what the meetings say, not about your search. Omit answer when no passage answers the search.
        """

    static func input(query: String, time: AgentTimeContext, people: [PeopleNameRecord] = []) -> String {
        var text = (time.nowLine.map { $0 + "\n" } ?? "") + "Search: \(query)"
        if !people.isEmpty {
            // Person IDs let the model favor their speech in search without listing People first.
            text +=
                "\nPeople named in the search: "
                + people.map { "\($0.name) (person ID \($0.id.uuidString))" }.joined(separator: ", ")
        }
        return text
    }

    static func task(input: String, context: AgentContext, limits: AgentLimits, time: AgentTimeContext) -> AgentTask {
        AgentTask(
            name: name, context: context, instructions: instructions, input: input, limits: limits,
            labelsPassages: true, stagesPassages: true, time: time)
    }

    /// Shared library tools first, finish last: the order is part of the cached request prefix.
    static func tools(library: AgentLibrary, search: (any AgentSearchBackend)?) -> [any AgentTool] {
        AgentLibraryTools.standard(library: library, search: search) + [
            AgentCommitTool(), SmartSearchGlanceTool(library: library), finish(library: library),
        ]
    }

    static let pointSchema = AgentSchema.object(
        [
            "text": AgentSchema.string("A few words."),
            "cite": AgentSchema.strings("Labels of kept passages that support the point, such as p3."),
        ], required: ["text", "cite"])

    static let answerSchema = AgentSchema.object(
        [
            "lead": AgentSchema.string("One sentence."),
            "points": ["type": "array", "items": pointSchema, "description": "Best first."],
        ], required: ["lead", "points"])

    static func finish(library: AgentLibrary) -> AgentFinishTool {
        let item = AgentSchema.object(
            [
                "meeting": AgentSchema.string("Meeting folder, such as meetings/<folder>."),
                "reason": AgentSchema.string("A few words."),
                "start": AgentSchema.number("Seconds of the best passage, if any."),
            ], required: ["meeting", "reason"])
        return AgentFinishTool(
            description:
                "Return the meetings that answer the search, best first, with a short cited answer. Empty items when nothing matches.",
            parameters: AgentSchema.object(
                ["items": ["type": "array", "items": item], "answer": answerSchema], required: ["items"]),
            check: { arguments in try check(arguments, library: library, evidence: AgentRunContext.evidence) })
    }

    /// Key added to repaired finish arguments: citations removed because they didn't match a
    /// passage that was read. Never part of the model's schema.
    static let droppedKey = "droppedCitations"
    /// Key added to each kept answer point: its position in the model's list, so points keep
    /// their identity from the streamed draft to the checked answer. Never part of the schema.
    static let positionKey = "position"

    /// Checks meeting folders and citations. A point's meetings are those of its citations.
    /// Problems go back to the model while turns remain; the repaired arguments drop what
    /// failed, so a last-turn answer keeps what is supported.
    static func check(_ arguments: AgentJSON, library: AgentLibrary, evidence: AgentEvidence?) throws -> AgentJSON {
        var problems: [String] = []
        var unknownFolders: [String] = []
        var items: [AgentJSON] = []
        var folders: [String] = []
        for item in arguments["items"]?.arrayValue ?? [] {
            guard let folder = item["meeting"]?.stringValue.map(normalizedFolder) else { continue }
            guard (try? library.entry(folder))?.isDirectory == true else {
                unknownFolders.append(folder)
                continue
            }
            guard !folders.contains(folder) else { continue }
            folders.append(folder)
            var normalized = item.setting("meeting", .string(folder))
            // Playback seeks to the start; keep only a usable time.
            if item["start"] != nil, item["start"]?.doubleValue.map({ $0.isFinite && $0 >= 0 && $0 < 1e7 }) != true {
                normalized = normalized.removing("start")
            }
            items.append(normalized)
        }
        if !unknownFolders.isEmpty {
            problems.append(
                "No such meeting folder: \(unknownFolders.joined(separator: ", ")). Copy folder paths exactly.")
        }

        var dropped = 0
        var answer: AgentJSON? = nil
        if let given = arguments["answer"], given != .null {
            let lead = given["lead"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let points = given["points"]?.arrayValue ?? []
            if lead.isEmpty { problems.append("Add a lead sentence to the answer.") }
            var kept: [AgentJSON] = []
            for (position, point) in points.enumerated() {
                guard let text = point["text"]?.stringValue, !text.isEmpty else {
                    problems.append("Each point needs text.")
                    continue
                }
                var labels = (point["cite"]?.arrayValue ?? []).compactMap(\.stringValue)
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if labels.count > maxCitations {
                    problems.append("Cite at most \(maxCitations) passages per point.")
                    labels = Array(labels.prefix(maxCitations))
                }
                if labels.isEmpty { problems.append("Each point cites at least one passage label.") }
                var valid: [String] = []
                var pointFolders: [String] = []
                for label in labels where !valid.contains(label) {
                    guard let evidence else {
                        valid.append(label)
                        continue
                    }
                    guard let entry = evidence.entry(label) else {
                        problems.append("Unknown passage \(label).")
                        dropped += 1
                        continue
                    }
                    guard let folder = entry.meetingFolder, (try? library.entry(folder))?.isDirectory == true else {
                        problems.append("Passage \(label) isn't from a meeting.")
                        dropped += 1
                        continue
                    }
                    // In a run that stages passages, only kept passages count as evidence.
                    guard !evidence.commitsRequired || evidence.isCommitted(label) else {
                        problems.append(
                            "Passage \(label) wasn't kept. Keep it with commit first, or cite a kept passage.")
                        dropped += 1
                        continue
                    }
                    valid.append(label)
                    if !pointFolders.contains(folder) { pointFolders.append(folder) }
                }
                guard !valid.isEmpty else { continue }
                // Meetings an answer cites are results; keep the result list consistent with it.
                for folder in pointFolders where !folders.contains(folder) {
                    folders.append(folder)
                    items.append(["meeting": .string(folder), "reason": ""])
                }
                kept.append([
                    "text": .string(text), "cite": .array(valid.map(AgentJSON.string)),
                    positionKey: .number(Double(position)),
                ])
            }
            if !kept.isEmpty { answer = ["lead": .string(lead), "points": .array(kept)] }
        }

        var result: AgentJSON = ["items": .array(items)]
        if let answer { result = result.setting("answer", answer) }
        guard problems.isEmpty else {
            var repaired = result
            if dropped > 0 { repaired = repaired.setting(droppedKey, .number(Double(dropped))) }
            throw AgentFinishRejection(message: problems.joined(separator: " "), repaired: repaired)
        }
        return result
    }

    /// Accepts `meetings/<folder>`, `<folder>` and a trailing slash.
    static func normalizedFolder(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if text.hasPrefix("./") { text.removeFirst(2) }
        return text.hasPrefix(AgentLibrary.meetingsFolder + "/") ? text : AgentLibrary.meetingsFolder + "/" + text
    }
}

extension AgentJSON {
    /// A copy of this object with one key set.
    func setting(_ key: String, _ value: AgentJSON) -> AgentJSON {
        guard case .object(var object) = self else { return self }
        object[key] = value
        return .object(object)
    }

    /// A copy of this object without one key.
    func removing(_ key: String) -> AgentJSON {
        guard case .object(var object) = self else { return self }
        object[key] = nil
        return .object(object)
    }
}

/// Shows the person a first cited answer while the agent keeps searching. Its citations pass
/// the same checks as finish; the finish answer replaces it.
struct SmartSearchGlanceTool: AgentTool {
    let library: AgentLibrary
    var capability: AgentToolCapability { .read }
    var streamsArguments: Bool { true }
    var spec: AgentToolSpec {
        AgentToolSpec(
            name: "glance",
            description:
                "Show the person a first cited answer now, while you keep searching in the same turn. Finish replaces it.",
            parameters: SmartSearchTask.answerSchema)
    }
    func summarize(_ arguments: AgentJSON) -> String { "glance" }

    func execute(_ arguments: AgentJSON) async throws -> AgentToolResult {
        let checked: AgentJSON
        var problems: String?
        do {
            checked = try SmartSearchTask.check(
                ["items": [], "answer": arguments], library: library, evidence: AgentRunContext.evidence)
        }
        catch let rejection as AgentFinishRejection {
            checked = rejection.repaired ?? [:]
            problems = rejection.message
        }
        guard let answer = checked["answer"] else {
            throw AgentToolError("Nothing shown. " + (problems ?? "Cite passages you read."))
        }
        let shown = answer["points"]?.arrayValue?.count ?? 0
        var text = "Shown \(shown) \(shown == 1 ? "point" : "points"). Keep searching; finish replaces it."
        if let problems { text += " Not shown: " + problems }
        return AgentToolResult(text: text, summary: "Shown", count: shown, payload: ["answer": answer])
    }
}
