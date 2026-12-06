import Foundation

/// Meeting content a task can change. Search indexing waits until every task that writes a
/// meeting's content has settled, so it embeds the meeting once rather than after each step.
enum MeetingContent: Hashable, Sendable {
    case audio, transcript, speakerLabels, people, summary, todos
}

/// An edge to an earlier step. Every need waits for that step to settle; `succeeded` also
/// skips this step when the earlier one did not complete.
struct PipelineNeed: Hashable, Sendable {
    enum Release: Hashable, Sendable { case settled, succeeded }
    let kind: BackgroundJob.Kind
    let release: Release
    static func settled(_ kind: BackgroundJob.Kind) -> Self { .init(kind: kind, release: .settled) }
    static func succeeded(_ kind: BackgroundJob.Kind) -> Self { .init(kind: kind, release: .succeeded) }
}

/// What a step decides once its dependencies have settled.
enum PipelinePreparation: Equatable, Sendable {
    case run
    /// Committed content already provides this step's result, e.g. a finalized live transcript.
    case alreadySatisfied(String)
    /// The step has no input to work on.
    case skip(String)
}

/// Inputs a step reads to decide whether it runs.
struct PipelineStepInput {
    let task: ManagedTaskRecord
    let meeting: Meeting
    let dependencies: [ManagedTaskRecord]
    /// Reads private summary history; evaluated only by the step that needs it.
    let hasPreparedSummary: () throws -> Bool
}

/// Settings captured when a graph is admitted.
struct PipelineAdmission {
    let settings: AppSettings
    let transcribeAfter: Bool
}

/// One declared step. Execution remains with the managed-task scheduler; this states the
/// step's contract once: what it waits for, what it writes, and when it has nothing to do.
struct PipelineStep {
    let kind: BackgroundJob.Kind
    var needs: [PipelineNeed] = []
    var writes: Set<MeetingContent> = []
    var enabled: (PipelineAdmission) -> Bool = { _ in true }
    var provider: (AppSettings) -> UUID? = { _ in nil }
    /// Captures admission settings on the record.
    var configure: (inout ManagedTaskRecord, AppSettings) -> Void = { _, _ in }
    /// Applied after the record's initial queued transition, e.g. a root that is already running.
    var admitted: (inout ManagedTaskRecord) -> Void = { _ in }
    /// Why dependents that need this step to succeed are skipped when it does not.
    var unsuccessfulReason: String?
    var prepare: (PipelineStepInput) throws -> PipelinePreparation = { _ in .run }
    /// Outcome recorded when `prepare` does not run the step.
    var skippedOutcome: ([ManagedTaskRecord]) -> RecordingPipelineOutcome = { _ in .noData }
}

struct PipelineDefinition {
    /// Steps in admission order. Each need refers to an earlier step.
    let steps: [PipelineStep]

    func step(_ kind: BackgroundJob.Kind) -> PipelineStep? { steps.first { $0.kind == kind } }

    /// Task kinds that change meeting content, including standalone requests of the same kind.
    var contentWriters: Set<BackgroundJob.Kind> { Set(steps.filter { !$0.writes.isEmpty }.map(\.kind)) }

    /// Every step reachable through needs, for validation and diagnostics.
    func transitiveNeeds(of kind: BackgroundJob.Kind) -> Set<BackgroundJob.Kind> {
        var result: Set<BackgroundJob.Kind> = []
        var pending = step(kind)?.needs.map(\.kind) ?? []
        while let next = pending.popLast() {
            guard result.insert(next).inserted else { continue }
            pending += step(next)?.needs.map(\.kind) ?? []
        }
        return result
    }

    /// Unique kinds, needs that refer to earlier declared steps (which also rules out cycles),
    /// and no duplicate edges.
    var validationErrors: [String] {
        var errors: [String] = []
        var declared: Set<BackgroundJob.Kind> = []
        for step in steps {
            if declared.contains(step.kind) { errors.append("\(step.kind.rawValue) is declared twice.") }
            let kinds = step.needs.map(\.kind)
            if Set(kinds).count != kinds.count { errors.append("\(step.kind.rawValue) repeats a need.") }
            for need in kinds where !declared.contains(need) {
                errors.append("\(step.kind.rawValue) needs \(need.rawValue), which is not declared before it.")
            }
            if transitiveNeeds(of: step.kind).contains(step.kind) {
                errors.append("\(step.kind.rawValue) depends on itself.")
            }
            declared.insert(step.kind)
        }
        return errors
    }

    /// One journal batch for the whole graph. Settings and providers are captured now.
    func materialize(meeting: Meeting, admission: PipelineAdmission) -> [ManagedTaskRecord] {
        let run = UUID()
        let settings = admission.settings
        var ids: [BackgroundJob.Kind: UUID] = [:]
        var records: [ManagedTaskRecord] = []
        for step in steps {
            var task = ManagedTaskRecord(kind: step.kind, meetingID: meeting.id, meetingTitle: meeting.title)
            task.pipelineID = run
            task.dependencyIDs = step.needs.compactMap { ids[$0.kind] }
            let provider = step.provider(settings)
            task.providerID = provider
            task.providerName =
                provider == ThisMacProvider.id
                ? "This Mac"
                : settings.serviceProviders.first(where: { $0.id == provider })?.name
            task.isAutomatic = true
            task.extractTodosAfterSummary = false
            if step.enabled(admission) {
                task.progress = "Waiting for dependencies"
            }
            else {
                task.pipelineOutcome = .disabled
                task.progress = "Waiting for dependencies; this step is turned off."
            }
            step.configure(&task, settings)
            task.recordTransition(from: nil)
            step.admitted(&task)
            ids[step.kind] = task.id
            records.append(task)
        }
        return records
    }

    /// Why a settled step finishes without running, with the outcome to record; nil when it runs.
    func skip(_ input: PipelineStepInput) throws -> (reason: String, outcome: RecordingPipelineOutcome)? {
        guard input.task.pipelineID != nil, let step = step(input.task.kind) else { return nil }
        let reason: String
        if let unmet = unmetNeedReason(input.task, dependencies: input.dependencies) {
            reason = unmet
        }
        else {
            switch try step.prepare(input) {
            case .run: return nil
            case .alreadySatisfied(let text), .skip(let text): reason = text
            }
        }
        return (reason, step.skippedOutcome(input.dependencies))
    }

    /// The reason a settled `succeeded` need skips this step, if any.
    func unmetNeedReason(_ task: ManagedTaskRecord, dependencies: [ManagedTaskRecord]) -> String? {
        guard let step = step(task.kind) else { return nil }
        for need in step.needs where need.release == .succeeded {
            if dependencies.contains(where: { $0.kind == need.kind && $0.state != .completed }) {
                return self.step(need.kind)?.unsuccessfulReason ?? "Skipped because an earlier step did not finish."
            }
        }
        return nil
    }
}
