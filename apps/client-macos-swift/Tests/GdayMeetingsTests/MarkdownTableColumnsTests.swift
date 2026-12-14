import AppKit
import Testing

@testable import GdayMeetings

@MainActor @Suite(.serialized)
struct MarkdownTableColumnsTests {
    /// Estimated wrapped lines, matching how the column chooser counts them.
    private func height(_ widths: [CGFloat], _ natural: [[CGFloat]]) -> Int {
        natural.reduce(0) { total, row in
            total + row.indices.map { max(1, Int((row[$0] / widths[$0] - 0.0001).rounded(.up))) }.max()!
        }
    }

    @Test func narrowColumnsStayNarrowAndSpaceGoesWhereItSavesLines() {
        let natural: [[CGFloat]] = [[28, 120, 260], [16, 900, 240], [16, 1100, 300], [16, 700, 420]]
        let widths = MarkdownTableColumns.widths(available: 520, natural: natural, minimum: [16, 30, 40])
        #expect(abs(widths.reduce(0, +) - 520) < 0.01)
        #expect(widths[0] >= 28 && widths[0] < 40, "A short header keeps its number column narrow")
        #expect(widths[1] > widths[2])
        let equal = Array(repeating: CGFloat(520) / 3, count: 3)
        #expect(height(widths, natural) < height(equal, natural))
    }

    @Test func cellsThatFitStayOnOneLine() {
        let natural: [[CGFloat]] = [[40, 60], [20, 200]]
        let widths = MarkdownTableColumns.widths(available: 500, natural: natural, minimum: [20, 40])
        #expect(abs(widths.reduce(0, +) - 500) < 0.01)
        #expect(widths[0] >= 40 && widths[1] >= 200)
    }

    @Test func unbreakablePiecesShrinkAlikeWhenSpaceRunsOut() {
        let widths = MarkdownTableColumns.widths(
            available: 90, natural: [[200, 200], [300, 300]], minimum: [100, 50])
        #expect(abs(widths[0] - 60) < 0.01 && abs(widths[1] - 30) < 0.01)
    }

    @Test func measuringFindsTheWidestPieceThatCannotWrap() {
        let font = NSFont.systemFont(ofSize: 14)
        func width(_ string: String) -> CGFloat {
            NSAttributedString(string: string, attributes: [.font: font]).size().width
        }
        let mixed = MarkdownTableLayout.measure(NSAttributedString(string: "示例 Tracking 数据", attributes: [.font: font]))
        #expect(abs(mixed.minimum - width("Tracking")) < 1)
        #expect(abs(mixed.natural - width("示例 Tracking 数据")) < 1)
        let cjk = MarkdownTableLayout.measure(NSAttributedString(string: "示例数据平台", attributes: [.font: font]))
        #expect(abs(cjk.minimum - width("示")) < 1, "CJK text can wrap between any two characters")
    }

    private func host(width: CGFloat) -> (NSWindow, MarkdownReadingTextView) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 600), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        scroll.autoresizingMask = [.width, .height]
        let text = MarkdownReadingTextView(usingTextLayoutManager: true)
        text.frame = scroll.bounds
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainerInset = NSSize(width: 18, height: 16)
        scroll.documentView = text
        window.contentView = scroll
        return (window, text)
    }

    /// Laid-out content width of each first-row data cell, left to right.
    private func columnWidths(_ text: MarkdownReadingTextView) -> [CGFloat] {
        guard let layout = text.layoutManager, let storage = text.textStorage else { return [] }
        layout.ensureLayout(for: text.textContainer!)
        var result: [CGFloat] = []
        storage.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: storage.length)) {
            value, range, _ in
            guard let block = (value as? NSParagraphStyle)?.textBlocks.first as? NSTextTableBlock,
                block.startingRow == 1
            else { return }
            let glyph = layout.glyphIndexForCharacter(at: range.location)
            result.append(layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).width)
        }
        return result
    }

    private let source = """
        Intro.

        | 编号 | Work | Days |
        | --- | --- | --- |
        | 12 | 示例工作内容需要很多文字来描述，包括平台迁移、数据验证与运营改进，以及后续的培训和支持安排。 | 5 / 5 / 3 |
        | 13 | 示例 Integration：通过示例服务发送邮件与推送，并接入画像搭建与模板编辑。 | 10 / 10 / 5；Live。 [03:36] |

        Closing.
        """

    @Test func readingViewFitsColumnsAndRefitsWhenItsWidthChanges() async {
        let (window, text) = host(width: 620)
        defer { window.close() }
        let options = MarkdownReadingOptions(
            timestamps: false, emptyMessage: "", directory: URL(fileURLWithPath: "/tmp"), interactiveTasks: false)
        text.requestRender(source, options: options)
        await text.waitForRender()
        let wide = columnWidths(text)
        #expect(wide.count == 3)
        #expect(wide[0] < 60, "The number column stays narrow")
        #expect(wide[1] > wide[2], "The longest text gets the most width")
        let container = text.textContainer!
        #expect(wide.reduce(0, +) <= container.size.width - container.lineFragmentPadding * 2)

        window.setContentSize(NSSize(width: 420, height: 600))
        let narrow = columnWidths(text)
        #expect(narrow[1] < wide[1])
        #expect(narrow.reduce(0, +) <= container.size.width - container.lineFragmentPadding * 2)
    }

    @Test func streamingFitsColumnsLikeAFullRender() async {
        let options = MarkdownReadingOptions(
            timestamps: false, emptyMessage: "", directory: URL(fileURLWithPath: "/tmp"), interactiveTasks: false)
        let (fullWindow, full) = host(width: 620)
        defer { fullWindow.close() }
        full.requestRender(source, options: options)
        await full.waitForRender()

        let (window, streamed) = host(width: 620)
        defer { window.close() }
        var end = source.startIndex
        while end < source.endIndex {
            end = source.index(end, offsetBy: 11, limitedBy: source.endIndex) ?? source.endIndex
            streamed.requestRender(String(source[..<end]), options: options)
            await streamed.waitForRender()
        }
        #expect(columnWidths(streamed) == columnWidths(full))
    }

    @Test func documentsWithoutTablesStayOnTextKit2() async {
        let (window, text) = host(width: 620)
        defer { window.close() }
        let options = MarkdownReadingOptions(
            timestamps: false, emptyMessage: "", directory: URL(fileURLWithPath: "/tmp"), interactiveTasks: false)
        text.requestRender("# Title\n\nA paragraph.\n\n- An item", options: options)
        await text.waitForRender()
        #expect(text.textLayoutManager != nil)
    }

    @Test func narrowHeadersStayOnOneLine() async throws {
        let (window, text) = host(width: 620)
        defer { window.close() }
        let options = MarkdownReadingOptions(
            timestamps: false, emptyMessage: "", directory: URL(fileURLWithPath: "/tmp"), interactiveTasks: false)
        text.requestRender(source, options: options)
        await text.waitForRender()
        let layout = try #require(text.layoutManager, "A table uses TextKit 1")
        layout.ensureLayout(for: text.textContainer!)
        // Cell text is inset by the line padding; the column width must include it.
        let header = (text.string as NSString).range(of: "编号")
        var lines = 0
        layout.enumerateLineFragments(
            forGlyphRange: layout.glyphRange(forCharacterRange: header, actualCharacterRange: nil)
        ) { _, _, _, _, _ in lines += 1 }
        #expect(lines == 1)
    }

}
