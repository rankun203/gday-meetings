import Foundation

/// Deterministic work counters for Notes editing and Markdown reading.
/// Tests bind a counter set to their task; release builds compile the calls away.
enum NotesWork: Hashable, Sendable {
    /// Document lines visited by whole-document or prefix scans.
    case lineVisits
    case markdownSerializations
    case textSerializations
    /// Lines visited by block normalization.
    case normalizedLines
    case regexCompilations
    /// Approximate bytes retained by registered Notes Undo actions.
    case undoRetainedBytes
    case imageReferenceParses
    /// Markdown reading blocks converted to attributed text.
    case renderedBlocks
    case readingRenders
    case thumbnailDecodes
    case codeBlockGeometryQueries
    case imagePreparationRequests
}

final class NotesWorkCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [NotesWork: Int] = [:]

    @TaskLocal static var current: NotesWorkCounters?

    subscript(_ kind: NotesWork) -> Int {
        lock.withLock { values[kind, default: 0] }
    }

    func reset() { lock.withLock { values.removeAll() } }

    fileprivate func add(_ kind: NotesWork, _ amount: Int) {
        lock.withLock { values[kind, default: 0] += amount }
    }

    @inline(__always) static func record(_ kind: NotesWork, _ amount: Int = 1) {
        #if DEBUG
            current?.add(kind, amount)
        #endif
    }
}
