import Foundation
import Testing

@testable import GdayMeetings

/// Grep output is bounded by an estimated-token budget: a few matches come back whole, many
/// come back as counts per meeting plus lines spread across meetings, with a cursor for more.
struct AgentGrepToolTests {
    /// Meeting `i` holds `i + 1` matching lines among filler, so match counts rank the meetings.
    static func crowdedFixture(line: (Int, Int) -> String) throws -> AgentLibraryFixture {
        let fixture = try AgentLibraryFixture()
        // Only the crowded meetings match, so counts are exact.
        for folder in [fixture.meeting, fixture.other] {
            try? FileManager.default.removeItem(at: fixture.root.appendingPathComponent(folder))
        }
        for meeting in 0..<12 {
            let folder = "meetings/synthetic-\(meeting)"
            try fixture.write(
                folder + "/metadata.json",
                #"{"title":"Synthetic meeting \#(meeting)","createdAt":\#(800_000_000 + meeting * 86_400)}"#)
            var lines: [String] = []
            for row in 0..<(meeting + 1) {
                lines.append("Filler line \(row) without the term.")
                lines.append(line(meeting, row))
            }
            try fixture.write(folder + "/notes.md", lines.joined(separator: "\n"))
        }
        return fixture
    }

    /// The (path, line number) pairs a result shows.
    static func shownLines(_ text: String) -> [String] {
        var path = ""
        var shown: [String] = []
        for line in text.split(separator: "\n") {
            if line.hasPrefix("meetings/"), !line.contains("  ") {
                path = String(line)
            }
            else if line.hasPrefix("  "), let colon = line.firstIndex(of: ":"), Int(line[..<colon].dropFirst(2)) != nil
            {
                shown.append(path + "#" + line[..<colon].dropFirst(2))
            }
        }
        return shown
    }

    @Test func fewMatchesKeepFileOrderWithoutOverview() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let result = try await fixture.run("grep", ["pattern": "budget"])
        #expect(result.text.hasPrefix("3 matching lines in 3 files\n"))
        #expect(!result.text.contains("Matches by meeting"))
        #expect(result.counts["shown"] == 3)
    }

    @Test(arguments: [false, true])
    func manyMatchesLeadWithAnOverviewWithinTheBudget(cjk: Bool) async throws {
        let fixture = try Self.crowdedFixture { meeting, row in
            cjk
                ? "第\(meeting)次会议第\(row)行：预算评审需要在周五之前完成，并同步给所有相关负责人确认。"
                : "Meeting \(meeting) row \(row): the budget review must finish before Friday and reach every owner."
        }
        defer { fixture.remove() }
        let pattern = cjk ? "预算评审" : "budget review"
        let result = try await fixture.run("grep", ["pattern": .string(pattern)])
        let total = (1...12).reduce(0, +)
        #expect(result.count == total)
        #expect(result.text.utf8.count <= AgentGrepTool.tokens * AgentLoop.bytesPerToken)
        let lines = result.text.split(separator: "\n")
        #expect(lines[1] == "Matches by meeting, most first:")
        // Most matches first; the title and date come from the meeting's metadata.
        #expect(lines[2].hasPrefix("  meetings/synthetic-11/  12  Synthetic meeting 11"))
        // Lines come from several meetings, not only the first one.
        let shown = Self.shownLines(result.text)
        let meetings = Set(shown.map { $0.split(separator: "#")[0] })
        #expect(meetings.count >= 6)
        #expect(result.counts["shown"] == shown.count)
        #expect(result.text.contains("More: cursor \"\(shown.count)\""))

    }

    @Test func cursorsPageThroughEveryMatchOnce() async throws {
        let fixture = try Self.crowdedFixture { meeting, row in
            "Row \(meeting)-\(row) mentions the budget review that every owner signs off before Friday."
        }
        defer { fixture.remove() }
        var seen: [String] = []
        var cursor = 0
        for _ in 0..<50 {
            let page = try await fixture.run("grep", ["pattern": "budget", "cursor": .string(String(cursor))])
            #expect(page.text.contains("Matches by meeting") == (cursor == 0))
            let shown = Self.shownLines(page.text)
            #expect(!shown.isEmpty)
            seen += shown
            cursor += shown.count
            guard page.text.contains("More: cursor \"\(cursor)\"") else { break }
        }
        #expect(seen.count == 78)
        #expect(Set(seen).count == seen.count)
        let past = try await fixture.run("grep", ["pattern": "budget", "cursor": "400"])
        #expect(past.text.contains("none after cursor 400"))
    }

    /// A common term stops being counted at a fixed number, newest meetings first, so every page
    /// of one search sees the same order.
    @Test func countingStopsAtAFixedNumberNewestFirst() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        for folder in [fixture.meeting, fixture.other] {
            try? FileManager.default.removeItem(at: fixture.root.appendingPathComponent(folder))
        }
        // 30 days with 10 matching lines each; folder names begin with their date.
        for day in 1...30 {
            let folder = "meetings/202611" + String(format: "%02d", day) + "_synthetic"
            let rows = (0..<10).map { "Day \(day) row \($0) mentions the budget." }
            try fixture.write(folder + "/notes.md", rows.joined(separator: "\n"))
        }
        let first = try await fixture.run("grep", ["pattern": "budget"])
        #expect(first.count == AgentGrepTool.countLimit)
        #expect(first.text.hasPrefix("At least 200 matching lines in 20 files; counting stopped in the newest "))
        #expect(first.text.contains("meetings/20261130_synthetic/"))
        #expect(!first.text.contains("meetings/20261110_synthetic"))
        let shown = Self.shownLines(first.text)
        let second = try await fixture.run("grep", ["pattern": "budget", "cursor": .string(String(shown.count))])
        #expect(Set(Self.shownLines(second.text)).isDisjoint(with: shown))
    }

    @Test func longLinesShowTheTextAroundTheirMatch() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let filler = String(repeating: "长篇无关的讨论内容。", count: 300)
        try fixture.write(fixture.meeting + "/notes.md", filler + "预算评审改到周五" + filler)
        let result = try await fixture.run("grep", ["pattern": "预算评审", "name": "notes.md"])
        let line = try #require(result.text.split(separator: "\n").first { $0.contains("预算评审") })
        #expect(line.hasPrefix("  1: …"))
        #expect(line.hasSuffix("…"))
        #expect(line.utf8.count <= AgentGrepTool.lineLimit + 20)
        #expect(AgentGrepTool.excerpt("short", around: nil) == "short")
    }

    @Test func secretsStayUncountedAmongManyMatches() async throws {
        let fixture = try Self.crowdedFixture { meeting, row in
            row == 0 ? #"{"apiKey":"sk-budgetabcdefghijklmnopqrstu"}"# : "Row \(meeting)-\(row) mentions the budget."
        }
        defer { fixture.remove() }
        let result = try await fixture.run("grep", ["pattern": "budget"])
        #expect(result.count == 78 - 12)
        #expect(!result.text.contains("sk-budget"))
    }

    /// An identical call reuses the first scan, even concurrently, but still returns the whole
    /// output: the loop may have cut the first copy to fit the context.
    @Test func identicalCallsInARunShareOneScanAndKeepTheirOutput() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let tool = fixture.tool("grep")
        try await AgentRunContext.$evidence.withValue(AgentEvidence()) {
            let first = try await tool.execute(["pattern": "budget"])
            let again = try await tool.execute(["pattern": "budget", "path": ""])
            #expect(again.text == first.text)
            #expect(again.paths == first.paths)
            #expect(first.counts["repeated"] == nil)
            #expect(again.counts["repeated"] == 1)
            // Other arguments are a different call.
            let markdown = try await tool.execute(["pattern": "budget", "name": "*.md"])
            #expect(markdown.count == 2)
            #expect(markdown.counts["repeated"] == nil)
            #expect(tool.summarize(["pattern": "budget", "name": "*.md"]) == "grep “budget” *.md")

            // Of two identical calls running together, one scans and the other waits for it.
            async let left = tool.execute(["pattern": "sample"])
            async let right = tool.execute(["pattern": "sample"])
            let pair = try await [left, right]
            #expect(pair.filter { $0.counts["repeated"] == 1 }.count == 1)
            #expect(pair[0].text == pair[1].text)
        }
        // Outside a run, nothing is shared.
        let plain = try await tool.execute(["pattern": "budget"])
        #expect(plain.count == 3)
        #expect(plain.counts["repeated"] == nil)
    }

    /// A fixture whose meetings each hold `rows` matching lines of `filler` padding, newest last
    /// in `rows`; folder names begin with their date.
    static func datedFixture(_ rows: [Int], filler: String = "") throws -> AgentLibraryFixture {
        let fixture = try AgentLibraryFixture()
        for folder in [fixture.meeting, fixture.other] {
            try? FileManager.default.removeItem(at: fixture.root.appendingPathComponent(folder))
        }
        for (day, count) in rows.enumerated() {
            let folder = "meetings/202611" + String(format: "%02d", day + 1) + "_synthetic"
            let lines = (0..<count).map { "Day \(day + 1) row \($0) mentions the budget.\(filler)" }
            try fixture.write(folder + "/notes.md", lines.joined(separator: "\n"))
        }
        return fixture
    }

    /// Pages that cross the count limit continue the same order: the next block adds older
    /// meetings without reordering lines already paged.
    @Test func pagesStayStableAcrossTheCountLimit() async throws {
        let fixture = try Self.datedFixture([200, 250], filler: " " + String(repeating: "Context words. ", count: 4))
        defer { fixture.remove() }
        var seen: [String] = []
        var cursor = 0
        for _ in 0..<100 {
            let page = try await fixture.run("grep", ["pattern": "budget", "cursor": .string(String(cursor))])
            let shown = Self.shownLines(page.text)
            #expect(!shown.isEmpty)
            seen += shown
            cursor += shown.count
            guard page.text.contains("More: cursor \"\(cursor)\"") else { break }
        }
        #expect(seen.count == 450)
        #expect(Set(seen).count == 450)
    }

    /// Counted matches that fit on one page still say counting stopped and offer more.
    @Test func cappedMatchesThatFitStillOfferMore() async throws {
        let fixture = try Self.datedFixture([])
        defer { fixture.remove() }
        // Short lines, so the 200 counted ones fit the budget.
        for (day, count) in [(1, 5), (2, 200)] {
            let lines = Array(repeating: "budget", count: count).joined(separator: "\n")
            try fixture.write("meetings/2026110\(day)_synthetic/notes.md", lines)
        }
        let first = try await fixture.run("grep", ["pattern": "budget"])
        #expect(first.text.hasPrefix("At least 200 matching lines in 1 files; counting stopped"))
        #expect(first.counts["shown"] == 200)
        #expect(first.text.contains("More: cursor \"200\""))
        let rest = try await fixture.run("grep", ["pattern": "budget", "cursor": "200"])
        #expect(rest.text.contains("205 matching lines in 2 files; lines 201-205 shown"))
        #expect(!rest.text.contains("More: cursor"))
    }

    /// One long file stops at the count limit; matches the secret rule drops are made up from
    /// later lines, so the count stays exact.
    @Test func oneLargeFileStopsAtTheCountLimit() async throws {
        let fixture = try Self.datedFixture([])
        defer { fixture.remove() }
        let secrets = (0..<30).map { #"{"apiKey":"sk-budget\#($0)abcdefghijklmnopqrstu"}"# }
        let rows = (0..<5_000).map { "Row \($0) mentions the budget." }
        try fixture.write("meetings/20261101_synthetic/notes.md", (secrets + rows).joined(separator: "\n"))
        let result = try await fixture.run("grep", ["pattern": "budget"])
        #expect(result.count == AgentGrepTool.countLimit)
        #expect(result.text.hasPrefix("At least 200 matching lines in 1 files"))
        #expect(!result.text.contains("sk-budget"))
        #expect(result.text.contains("  31: Row 0 mentions the budget."))
    }

    /// A long run of secret-only matches after the count limit is filled costs a few rescans,
    /// so the call finishes and still offers the lines that follow.
    @Test func secretsAfterTheCountLimitStayCheap() async throws {
        let fixture = try Self.datedFixture([])
        defer { fixture.remove() }
        let rows = (0..<200).map { "Row \($0) mentions the budget." }
        let secrets = (0..<5_000).map { #"{"apiKey":"sk-budget\#($0)abcdefghijklmnopqrstu"}"# }
        let lines = rows + secrets + ["The last row mentions the budget."]
        try fixture.write("meetings/20261101_synthetic/notes.md", lines.joined(separator: "\n"))
        let started = ContinuousClock.now
        let result = try await fixture.run("grep", ["pattern": "budget"])
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(result.count == AgentGrepTool.countLimit)
        #expect(result.text.contains("More: cursor"))
        #expect(!result.text.contains("sk-budget"))
        let rest = try await fixture.run("grep", ["pattern": "budget", "cursor": "200"])
        #expect(rest.text.contains("The last row mentions the budget."))
    }
}
