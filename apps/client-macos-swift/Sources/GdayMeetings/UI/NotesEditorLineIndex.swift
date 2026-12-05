import Foundation

/// UTF-16 line offsets for layout queries, shared with the document's prefix sums.
struct NotesEditorLineIndex {
    /// Line starts followed by the document length.
    private let starts: [Int]
    let latestTimestamp: TimeInterval

    init(_ document: NotesDocument) {
        starts = document.lineStarts
        latestTimestamp = document.latestTime
    }

    func line(at offset: Int) -> Int {
        var lower = 0
        var upper = starts.count - 1
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if offset < starts[middle + 1] {
                upper = middle
            }
            else {
                lower = middle + 1
            }
        }
        return min(lower, max(0, starts.count - 2))
    }

    func start(of line: Int) -> Int { starts[line] }
}
