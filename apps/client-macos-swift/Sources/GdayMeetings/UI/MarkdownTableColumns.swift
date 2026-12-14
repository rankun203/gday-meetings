import AppKit
import CoreText

/// One rendered table: its cell blocks by column and the content widths measured
/// when it was rendered. Column widths depend on the view's width, so the view
/// sets them on the main actor; the renderer never reads them back.
final class MarkdownTableLayout: @unchecked Sendable {
    /// Horizontal space a cell uses outside its content width: padding on both
    /// sides and one collapsed border.
    static let cellChrome: CGFloat = 6 * 2 + 0.5

    let columns: [[NSTextTableBlock]]
    /// Single-line content width of each cell, by row then column.
    let natural: [[CGFloat]]
    /// The widest piece of each column that cannot wrap, such as a long word.
    let minimum: [CGFloat]
    /// Main actor only: the table width the current column widths fill.
    private(set) var fittedWidth: CGFloat?

    init(columns: [[NSTextTableBlock]], natural: [[CGFloat]], minimum: [CGFloat]) {
        self.columns = columns
        self.natural = natural
        self.minimum = minimum
    }

    /// Sets column widths for a table `width` points wide. TextKit insets each
    /// cell's text by the container's `linePadding` on both sides. Returns false
    /// when the widths already fit that width, so callers can skip relayout.
    @MainActor func fit(_ width: CGFloat, linePadding: CGFloat) -> Bool {
        guard width > 0, fittedWidth != width else { return false }
        fittedWidth = width
        // A point of slack keeps rounding from pushing the last column onto a new line.
        let chrome = Self.cellChrome + linePadding * 2
        let available = width - CGFloat(columns.count) * chrome - 1
        let widths = MarkdownTableColumns.widths(available: available, natural: natural, minimum: minimum)
        for (column, blocks) in columns.enumerated() {
            for block in blocks {
                block.setValue(widths[column] + linePadding * 2, type: .absoluteValueType, for: .width)
            }
        }
        return true
    }

    private final class Measurement {
        let natural: CGFloat
        let minimum: CGFloat
        init(_ natural: CGFloat, _ minimum: CGFloat) {
            self.natural = natural
            self.minimum = minimum
        }
    }
    /// Streaming re-renders a growing table on every update; finished rows hit
    /// this cache, so each update measures only changed cells. NSCache is thread-safe.
    nonisolated(unsafe) private static let measurements: NSCache<NSString, Measurement> = {
        let cache = NSCache<NSString, Measurement>()
        cache.countLimit = 4096
        return cache
    }()

    /// `measure`, remembered by the cell's Markdown source and font.
    static func measure(_ cell: NSAttributedString, source: String, font: NSFont)
        -> (natural: CGFloat, minimum: CGFloat)
    {
        let key = "\(font.fontName) \(font.pointSize)\u{0}\(source)" as NSString
        if let known = measurements.object(forKey: key) { return (known.natural, known.minimum) }
        let measured = measure(cell)
        measurements.setObject(Measurement(measured.natural, measured.minimum), forKey: key)
        return measured
    }

    /// Single-line width and widest unbreakable piece of one cell's text.
    /// Thread-safe: Core Text measures without a text view.
    static func measure(_ cell: NSAttributedString) -> (natural: CGFloat, minimum: CGFloat) {
        guard cell.length > 0 else { return (0, 0) }
        let line = CTLineCreateWithAttributedString(cell)
        let natural = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        // Lines may break at spaces and around CJK characters; measure the widest
        // run between break opportunities from caret offsets on the same line.
        // One enumeration collects every offset; querying each one is quadratic.
        let string = cell.string as NSString
        var offsets = [CGFloat](repeating: -1, count: string.length + 1)
        CTLineEnumerateCaretOffsets(line) { offset, index, leadingEdge, _ in
            if leadingEdge, index < offsets.count, offsets[index] < 0 { offsets[index] = offset }
        }
        offsets[string.length] = natural
        func offset(_ index: Int) -> CGFloat {
            offsets[index] >= 0 ? offsets[index] : CTLineGetOffsetForStringIndex(line, index, nil)
        }
        var minimum: CGFloat = 0
        var start = 0
        func close(_ end: Int) {
            guard end > start else { return }
            minimum = max(minimum, offset(end) - offset(start))
        }
        for index in 0..<string.length {
            let unit = string.character(at: index)
            if unit == 0x20 || unit == 0x09 || unit == 0x3000 {
                close(index)
                start = index + 1
            }
            else if breaksAround(unit) {
                close(index)
                start = index
                // A surrogate pair is one character.
                let end = UTF16.isLeadSurrogate(unit) ? min(string.length, index + 2) : index + 1
                close(end)
                start = end
            }
        }
        close(string.length)
        return (natural, minimum)
    }

    /// CJK characters, including the lead surrogates of supplementary ideographs.
    private static func breaksAround(_ unit: unichar) -> Bool {
        switch unit {
        case 0x2E80...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0xD840...0xD8BF: true
        default: false
        }
    }
}

enum MarkdownTableColumns {
    /// Content widths that add up to `available`, chosen so the table needs as
    /// few wrapped lines as possible. The first row is the header. Narrow columns such as numbers stay narrow;
    /// space goes where it removes the most lines.
    static func widths(available: CGFloat, natural: [[CGFloat]], minimum: [CGFloat]) -> [CGFloat] {
        let count = minimum.count
        guard count > 0 else { return [] }
        func cell(_ row: [CGFloat], _ column: Int) -> CGFloat { column < row.count ? row[column] : 0 }
        let widest = (0..<count).map { column in max(1, natural.reduce(0) { max($0, cell($1, column)) }) }
        // A header wraps only when it is wider than an equal share; a heading
        // broken between characters reads worse than one more wrapped line.
        let share = available / CGFloat(count)
        let header = natural.first ?? []
        let floor = (0..<count).map { min(max(1, minimum[$0], min(cell(header, $0), share)), widest[$0]) }
        guard available > floor.reduce(0, +) else {
            // Even unbreakable pieces do not fit; shrink every column alike.
            let scale = max(0, available) / floor.reduce(0, +)
            return floor.map { $0 * scale }
        }
        let widestTotal = widest.reduce(0, +)
        if widestTotal <= available {
            // Every cell fits on one line; share the rest so the table keeps its full width.
            return widest.map { $0 * available / widestTotal }
        }

        // Fractional lines keep every step's saving visible; whole lines would
        // hide savings behind plateaus where one more step changes nothing.
        func lines(_ content: CGFloat, _ width: CGFloat) -> CGFloat { max(1, content / width) }
        var widths = floor
        var budget = available - floor.reduce(0, +)
        // Greedy in fixed steps: each step widens the column that removes the
        // most lines. The step count bounds the work to steps × cells.
        let step = max(1, budget / 96)
        var highest = [CGFloat](repeating: 0, count: natural.count)
        var runnerUp = highest
        var owner = [Int](repeating: 0, count: natural.count)
        while budget > 0.01 {
            for (row, cells) in natural.enumerated() {
                highest[row] = 1
                runnerUp[row] = 1
                owner[row] = -1
                for column in 0..<count {
                    let value = lines(cell(cells, column), widths[column])
                    if value > highest[row] {
                        runnerUp[row] = highest[row]
                        highest[row] = value
                        owner[row] = column
                    }
                    else if value > runnerUp[row] {
                        runnerUp[row] = value
                    }
                }
            }
            var best: (column: Int, amount: CGFloat, saving: CGFloat)?
            for column in 0..<count where widths[column] < widest[column] {
                let amount = min(step, budget, widest[column] - widths[column])
                var saving: CGFloat = 0
                for (row, cells) in natural.enumerated() where owner[row] == column {
                    saving += highest[row] - max(runnerUp[row], lines(cell(cells, column), widths[column] + amount))
                }
                if saving > best?.saving ?? 0 { best = (column, amount, saving) }
            }
            guard let best else { break }
            widths[best.column] += best.amount
            budget -= best.amount
        }
        // Spread what no line saving can use. Columns that still wrap take it
        // first, since real word wrapping needs slightly more than the estimate.
        let wrapping = (0..<count).filter { widths[$0] < widest[$0] }
        let receivers = wrapping.isEmpty ? Array(0..<count) : wrapping
        let receiving = receivers.reduce(0) { $0 + widths[$1] }
        for column in receivers { widths[column] += budget * widths[column] / receiving }
        return widths
    }
}
