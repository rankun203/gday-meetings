import Foundation
import Testing

@testable import GdayMeetings

/// A small synthetic library: two meetings, one person, one tag, settings and app state.
struct AgentLibraryFixture {
    let root: URL
    let library: AgentLibrary
    let meetingID = UUID(uuidString: "6F1C9E2A-3B4D-4E5F-8A9B-0C1D2E3F4A5B")!
    let otherID = UUID(uuidString: "1A2B3C4D-5E6F-4A8B-9C0D-1E2F3A4B5C6D")!
    let personID = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")!
    let speakerID = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    let meeting: String
    let other: String

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-library-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        library = AgentLibrary(root: root)
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        meeting = "meetings/" + MeetingFolderLocation.name(id: meetingID, date: date)
        other = "meetings/" + MeetingFolderLocation.name(id: otherID, date: date.addingTimeInterval(86_400))
        try write("AGENTS.md", "---\ntitle: Agents\n---\n\nSynthetic guide body.\n")
        try write(
            "settings.json",
            #"{"providers":[{"key":"openai","name":"Sample AI","apiKey":"sk-abcdefghijklmnopqrstuvwx","endpoint":"https://ai.example.com/v1"}],"token":"plain-secret"}"#
        )
        try write("credentials.json", #"{"password":"hidden"}"#)
        try write(".index/index.db", "binary")
        try write("people/\(personID.uuidString).json", #"{"id":"\#(personID.uuidString)","name":"Alex Sample"}"#)
        try write("tags/\(UUID().uuidString).json", #"{"name":"Planning","isExcluded":false}"#)
        try write(
            meeting + "/metadata.json",
            #"{"id":"\#(meetingID.uuidString)","title":"Synthetic planning sync","createdAt":800000000,"duration":185,"audioFiles":["audio.opus"],"personIDs":["\#(personID.uuidString)"]}"#
        )
        try write(
            meeting + "/content.json",
            #"{"speakers":[{"id":"\#(speakerID.uuidString)","label":"Speaker 1","personID":"\#(personID.uuidString)"}],"todos":[{"id":"t1","title":"Send the sample","isCompleted":false}]}"#
        )
        let rows = [
            (0.0, 30.0, "Welcome to the synthetic sync.", true),
            (30.0, 65.0, "The budget review moves to Friday.", false),
            (65.0, 120.0, "Alex will send the sample notes.", true),
            (120.0, 185.0, "Closing remarks.", false),
        ]
        try write(
            meeting + "/transcript.jsonl",
            rows.map { start, end, text, assigned in
                let speaker = assigned ? #","speakerID":"\#(speakerID.uuidString)""# : ""
                return
                    #"{"id":"\#(UUID().uuidString)","start":\#(start),"end":\#(end),"text":"\#(text)","speaker":"Speaker \#(assigned ? 1 : 2)"\#(speaker)}"#
            }.joined(separator: "\n") + "\n")
        try write(
            meeting + "/summary.md",
            "# Summary\n\nShort recap.\n\n## Decisions\n\n- Budget review on Friday.\n\n### Detail\n\nNested.\n\n## Action items\n\n- [ ] Send notes\n"
        )
        try write(meeting + "/notes.md", "Line one\nLine two\nLine three\n")
        try Data([0x4F, 0x67, 0x67, 0x53, 0, 1, 2, 3]).write(to: root.appendingPathComponent(meeting + "/audio.opus"))
        try write(meeting + "/.cache/notes-image-previews.json", "{}")
        try write(other + "/metadata.json", #"{"title":"Synthetic retro","createdAt":800086400}"#)
        try write(other + "/notes.md", "Budget review follow-up.\n")
    }

    func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func tool(_ name: String) -> any AgentTool {
        AgentLibraryTools.standard(library: library).first { $0.name == name }!
    }

    func run(_ name: String, _ arguments: AgentJSON) async throws -> AgentToolResult {
        try await tool(name).execute(arguments)
    }
}

struct AgentLibraryToolTests {
    @Test func listShowsContentWithKindsAndDescriptionsAndHidesAppStateAndCredentials() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let root = try await fixture.run("list", [:])
        #expect(root.text.contains("AGENTS.md  markdown"))
        #expect(root.text.contains("meetings/"))
        // App files outside library content, such as settings and the task journal, are hidden.
        #expect(!root.text.contains("settings.json"))
        #expect(!root.text.contains(".index"))
        #expect(!root.text.contains("credentials"))
        let meetings = try await fixture.run("list", ["path": "meetings", "depth": 2])
        #expect(meetings.text.contains("Synthetic planning sync · 2026-05-09 · 03:05 · people: Alex Sample"))
        #expect(meetings.text.contains("transcript.jsonl  transcript"))
        #expect(meetings.text.contains("audio.opus  audio"))
        #expect(!meetings.text.contains(".cache"))
        #expect(meetings.paths.contains(fixture.meeting + "/metadata.json"))
        let people = try await fixture.run("list", ["path": "people"])
        #expect(people.text.contains("Alex Sample"))
    }

    @Test func listPagesWithACursor() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let folder = AgentJSON.string(fixture.meeting)
        let first = try await fixture.run("list", ["path": folder, "limit": 4])
        #expect(first.count == 4)
        #expect(first.counts["total"] == 6)
        #expect(first.text.contains("More: cursor \"4\""))
        let second = try await fixture.run("list", ["path": folder, "limit": 4, "cursor": "4"])
        #expect(second.count == 2)
        #expect(second.text.contains("entries 5-6 of 6"))
        #expect(!second.text.contains("More:"))
    }

    @Test func pathsStayInsideTheLibraryWithoutLinksOrAppState() throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let library = fixture.library
        for path in [
            "../outside", "meetings/../../outside", ".index/index.db", fixture.meeting + "/.cache", "credentials.json",
            "a\\b",
        ] {
            #expect(throws: AgentToolError.self, "\(path)") { try library.entry(path) }
        }
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(
            "agent-outside-\(UUID().uuidString)")
        try Data("outside".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appendingPathComponent("people/link.json"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appendingPathComponent("linked"), withDestinationURL: outside.deletingLastPathComponent())
        #expect(throws: AgentToolError.self) { try library.entry("people/link.json") }
        #expect(throws: AgentToolError.self) { try library.entry("linked/anything") }
        let people = try library.children(try library.entry("people"))
        #expect(!people.map(\.name).contains("link.json"))
        #expect(try library.entry(library.root.path + "/AGENTS.md").path == "AGENTS.md")
        #expect(try library.entry("./meetings/").path == "meetings")
        #expect(try library.entry("/").path == "")
    }

    @Test func secretsAreRedactedInReadsAndGrep() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let settings = try await fixture.run("read", ["path": "settings.json"])
        #expect(settings.isError)
        #expect(!settings.text.contains("plain-secret"))
        let config = fixture.meeting + "/config.json"
        try fixture.write(
            config, #"{"providers":[{"key":"openai","apiKey":"sk-abcdefghijklmnopqrstuvwx"}],"token":"plain-secret"}"#)
        let read = try await fixture.run("read", ["path": .string(config)])
        #expect(!read.text.contains("sk-abcdefghijklmnopqrstuvwx"))
        #expect(!read.text.contains("plain-secret"))
        #expect(read.text.contains("[redacted]"))
        // A provider key is an identifier, not a secret.
        #expect(read.text.contains("\"openai\""))
        let path = try await fixture.run(
            "read", ["path": .string(config), "selector": ["json": "providers[0].apiKey"]])
        #expect(path.text.contains("[redacted]"))
        let grep = try await fixture.run("grep", ["pattern": "sk-abc"])
        #expect(grep.count == 0)
        let credentials = try await fixture.run("read", ["path": "credentials.json"])
        #expect(credentials.isError)
        #expect(AgentSecrets.redactText("Authorization: Bearer abcdefghijklmnop1234") == "Authorization: [redacted]")
        #expect(
            AgentSecrets.redactText(#"{"accessToken": "abc", "maxTokens": 5}"#)
                == #"{"accessToken": "[redacted]", "maxTokens": 5}"#)
    }

    @Test func textReadsSupportLineAndByteRanges() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let notes = fixture.meeting + "/notes.md"
        let whole = try await fixture.run("read", ["path": .string(notes)])
        #expect(whole.text.contains("lines 1-3 of 3"))
        let lines = try await fixture.run(
            "read", ["path": .string(notes), "selector": ["lines": ["start": 2, "end": 2]]])
        #expect(lines.text.contains("Line two"))
        #expect(!lines.text.contains("Line one"))
        #expect(lines.count == 1)
        #expect(lines.paths == [notes])
        let bytes = try await fixture.run("read", ["path": .string(notes), "selector": ["bytes": [5, 8]]])
        #expect(bytes.text.hasSuffix("one"))
        let audio = try await fixture.run(
            "read", ["path": .string(fixture.meeting + "/audio.opus"), "selector": ["bytes": [0, 8]]])
        #expect(audio.isError)
    }

    @Test func jsonAndMarkdownSelectors() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let content = fixture.meeting + "/content.json"
        for path in ["todos[0].title", "$.todos[0].title", "/todos/0/title"] {
            let value = try await fixture.run("read", ["path": .string(content), "selector": ["json": .string(path)]])
            #expect(value.text.contains("\"Send the sample\""), "\(path)")
        }
        let missing = try await fixture.run("read", ["path": .string(content), "selector": ["json": "nope"]])
        #expect(missing.isError)
        #expect(missing.text.contains("Keys: speakers, todos"))
        let summary = fixture.meeting + "/summary.md"
        let decisions = try await fixture.run("read", ["path": .string(summary), "selector": ["heading": "Decisions"]])
        #expect(decisions.text.contains("Budget review on Friday"))
        #expect(decisions.text.contains("Nested."))
        #expect(!decisions.text.contains("Send notes"))
        let unknown = try await fixture.run("read", ["path": .string(summary), "selector": ["heading": "Risks"]])
        #expect(unknown.text.contains("## Action items"))
        let wrong = try await fixture.run(
            "read", ["path": .string(summary), "selector": ["time": ["start": 0, "end": 1]]])
        #expect(wrong.isError)
    }

    @Test func transcriptTimeRangesReturnOverlappingRowsWithSpeakerNames() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let path = fixture.meeting + "/transcript.jsonl"
        let range = try await fixture.run(
            "read", ["path": .string(path), "selector": ["time": ["start": 40, "end": 70]]])
        #expect(range.count == 2)
        #expect(range.text.contains("[00:30-01:05] Speaker 2: The budget review moves to Friday."))
        #expect(range.text.contains("[01:05-02:00] Alex Sample: Alex will send the sample notes."))
        #expect(!range.text.contains("Welcome"))
        #expect(range.paths.contains(fixture.meeting + "/content.json"))
        #expect(range.paths.contains("people/\(fixture.personID.uuidString).json"))
        let whole = try await fixture.run("read", ["path": .string(path)])
        #expect(whole.count == 4)
        let open = try await fixture.run("read", ["path": .string(path), "selector": ["time": ["start": 125]]])
        #expect(open.count == 1)
        #expect(open.text.contains("Closing remarks."))
        let lines = try await fixture.run("read", ["path": .string(path), "selector": ["lines": [1, 1]]])
        #expect(lines.text.contains("Welcome"))
    }

    /// A transcript whose rows vary in length, so piece edges fall at different places.
    static func longTranscript(_ fixture: AgentLibraryFixture, rows: Int = 400) throws -> String {
        let lines = (0..<rows).map {
            #"{"start":\#($0 * 10),"end":\#($0 * 10 + 10),"text":"Row \#($0) \#(String(repeating: "x", count: 20 + ($0 * 37) % 160)) end","speaker":"S"}"#
        }
        let path = fixture.meeting + "/transcript.jsonl"
        try fixture.write(path, lines.joined(separator: "\n"))
        return path
    }

    /// Row numbers in a transcript piece, checking every row is whole.
    static func rowNumbers(_ text: String) -> [Int] {
        text.split(separator: "\n").dropFirst().map { line in
            #expect(line.hasSuffix(" end"))
            let number = line.split(separator: " ").first { Int($0) != nil }
            return Int(number ?? "-1") ?? -1
        }
    }

    /// The selector after `Earlier:` or `Later:` in a read header.
    static func continuation(_ text: String, _ direction: String) -> AgentJSON? {
        let header = String(text.prefix { $0 != "\n" })
        guard let range = header.range(of: direction + ": ") else { return nil }
        let rest = header[range.upperBound...]
        guard let end = rest.range(of: "}}") else { return nil }
        return AgentJSON.parse(String(rest[..<end.upperBound]))
    }

    @Test func transcriptReadsArePiecesOfWholeRowsThatSeekWithoutGaps() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let path = try Self.longTranscript(fixture)
        let first = try await fixture.run("read", ["path": .string(path)])
        let body = first.text.drop { $0 != "\n" }
        #expect(body.count <= AgentPiece.defaultSize)
        #expect(first.text.hasPrefix("\(path) rows 1-"))
        #expect(first.text.contains(" of 400, 00:00-"))
        #expect(first.text.contains("of 1:06:40; 0 rows before"))
        #expect(!first.text.contains("Earlier:"))

        // Following Later reaches the end with every row exactly once.
        var seen = Self.rowNumbers(first.text)
        var next = Self.continuation(first.text, "Later")
        var reads = 1
        while let selector = next, reads < 200 {
            let piece = try await fixture.run("read", ["path": .string(path), "selector": selector])
            seen += Self.rowNumbers(piece.text)
            next = Self.continuation(piece.text, "Later")
            reads += 1
        }
        #expect(seen == Array(0..<400))
        #expect(reads > 5)

        // Earlier from the middle walks back to the start the same way.
        let middle = try await fixture.run(
            "read", ["path": .string(path), "selector": ["around": ["time": 2000, "before": 800, "after": 800]]])
        var back = Self.rowNumbers(middle.text)
        #expect(back.contains(200))
        var previous = Self.continuation(middle.text, "Earlier")
        while let selector = previous {
            let piece = try await fixture.run("read", ["path": .string(path), "selector": selector])
            back = Self.rowNumbers(piece.text) + back
            previous = Self.continuation(piece.text, "Earlier")
        }
        #expect(back.first == 0)
        #expect(back == Array(0..<(back.last! + 1)))
    }

    @Test func oversizedTranscriptRowsAreReadInParts() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let words = (0..<70_000).map { "w\($0 % 10)" }.joined(separator: " ")
        // A phrase that crosses the first part boundary, at character 3,000.
        let huge = (String(words.prefix(2_993)) + "Boundary phrase" + words.dropFirst(2_993)).prefix(200_000)
        let rows = [
            #"{"start":0,"end":5,"text":"Opening row end","speaker":"S"}"#,
            #"{"start":5,"end":900,"text":"\#(huge)","speaker":"S"}"#,
            #"{"start":900,"end":905,"text":"Closing row end","speaker":"S"}"#,
        ]
        let path = fixture.meeting + "/transcript.jsonl"
        try fixture.write(path, rows.joined(separator: "\n"))
        var text = ""
        var reads = 0
        var selector: AgentJSON? = ["around": ["line": 1, "after": 1_000_000]]
        var closing = false
        while let current = selector, reads < 100 {
            let piece = try await fixture.run("read", ["path": .string(path), "selector": current])
            #expect(piece.text.count <= AgentPiece.maximumSize + 400)
            for line in piece.text.split(separator: "\n").dropFirst() {
                if let range = line.range(of: ") "), line.contains("(characters ") {
                    text += line[range.upperBound...]
                }
                if line.hasSuffix("Closing row end") { closing = true }
            }
            selector = Self.continuation(piece.text, "Later")
            reads += 1
        }
        #expect(text == String(huge))
        #expect(closing)
        // A phrase across a part boundary is found in the whole row; the piece starts at its first part.
        let boundary = try await fixture.run(
            "read", ["path": .string(path), "selector": ["around": ["text": "boundary PHRASE", "after": 100]]])
        #expect(!boundary.isError)
        #expect(boundary.text.contains("(characters 0-3000 of 200000)"))
        #expect(boundary.text.contains("Boundar\n"))
        // Earlier from a part continues backward inside the row.
        let middle = try await fixture.run(
            "read", ["path": .string(path), "selector": ["around": ["line": 2, "offset": 99_000, "before": 3_000]]])
        #expect(middle.text.contains("(characters 96000-99000 of 200000)"))
        #expect(middle.text.count <= AgentPiece.maximumSize + 400)
    }

    @Test func aRowReadInPartsKeepsEveryPartUnderItsLabel() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let words = (0..<3_000).map { "w\($0 % 10)" }.joined(separator: " ")
        let rows = [
            #"{"start":0,"end":5,"text":"Opening row end","speaker":"S"}"#,
            #"{"start":5,"end":900,"text":"First part marker \#(words) last part marker","speaker":"S"}"#,
        ]
        let path = fixture.meeting + "/transcript.jsonl"
        try fixture.write(path, rows.joined(separator: "\n"))
        let evidence = AgentEvidence(commitsRequired: true)
        try await AgentRunContext.$evidence.withValue(evidence) {
            // The later part first: parts are kept in row order, whatever order they're read in.
            for offset in [9_000, 0] {
                let piece = try await fixture.run(
                    "read",
                    [
                        "path": .string(path),
                        "selector": ["around": ["line": 2, "offset": .number(Double(offset)), "after": 3_000]],
                    ])
                #expect(!piece.isError)
            }
        }
        let row = try #require(evidence.all.first { $0.start == 5 })
        let text = try #require(evidence.text(row.label))
        let first = try #require(text.range(of: "First part marker"))
        let last = try #require(text.range(of: "last part marker"))
        #expect(first.lowerBound < last.lowerBound)
    }

    @Test func aLongerRereadOfASectionIsWhatKeepingItRestores() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let lines = (0..<100).map { "Line \($0) " + String(repeating: "synthetic ", count: 7) }
        let path = fixture.meeting + "/summary.md"
        try fixture.write(path, "## Long section\n" + lines.joined(separator: "\n"))
        let evidence = AgentEvidence(commitsRequired: true)
        try await AgentRunContext.$evidence.withValue(evidence) {
            for after in [1_500, 6_000] {
                let piece = try await fixture.run(
                    "read",
                    ["path": .string(path), "selector": ["around": ["line": 1, "after": .number(Double(after))]]])
                #expect(!piece.isError)
            }
            let section = try #require(evidence.all.first { $0.section == "Long section" })
            let kept = try await AgentCommitTool().execute([
                "passages": [["label": .string(section.label), "reason": "Synthetic"]]
            ])
            // The longer read replaced the shorter one: its text comes back once.
            #expect(kept.text.contains("Line 60 "))
            #expect(kept.text.components(separatedBy: "## Long section").count == 2)
        }
    }

    @Test func aCompleteLineIsKeptOverACappedReadOfIt() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let path = fixture.meeting + "/summary.md"
        try fixture.write(
            path, "## Long line\n" + String(repeating: "synthetic ", count: 600) + "line end marker")
        let one: AgentJSON = ["path": .string(path), "selector": ["around": ["line": 2, "after": 100]]]
        // Twelve items cap each at 3,000 characters, which cuts the 6,000-character line.
        let batch: AgentJSON = ["items": .array([one] + Array(repeating: ["path": .string(path)], count: 11))]
        for reads in [[batch, one], [one, batch]] {
            let evidence = AgentEvidence(commitsRequired: true)
            try await AgentRunContext.$evidence.withValue(evidence) {
                for arguments in reads { #expect(!(try await fixture.run("read", arguments)).isError) }
                let section = try #require(evidence.all.first { $0.section == "Long line" })
                let kept = try await AgentCommitTool().execute([
                    "passages": [["label": .string(section.label), "reason": "Synthetic"]]
                ])
                #expect(kept.text.contains("line end marker"))
                #expect(!kept.text.contains("[Line continues"))
            }
        }
    }

    @Test func readSizesAreBoundedAndAnchorsResolve() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let path = try Self.longTranscript(fixture)
        let large = try await fixture.run(
            "read", ["path": .string(path), "selector": ["around": ["line": 1, "after": 1_000_000]]])
        #expect(large.text.count <= AgentPiece.maximumSize + 400)
        let ranged = try await fixture.run("read", ["path": .string(path), "selector": ["lines": [1, 400]]])
        #expect(ranged.text.count <= AgentPiece.maximumSize + 400)
        #expect(Self.continuation(ranged.text, "Later") != nil)
        let found = try await fixture.run(
            "read", ["path": .string(path), "selector": ["around": ["text": "Row 123 ", "after": 300]]])
        #expect(Self.rowNumbers(found.text).first == 123)
        let invalid = try await fixture.run(
            "read", ["path": .string(path), "selector": ["around": ["line": 5, "time": 9]]])
        #expect(invalid.isError)

        // A label from this run resolves to its file and position; the path may be left out.
        let evidence = AgentEvidence()
        try await AgentRunContext.$evidence.withValue(evidence) {
            _ = try await fixture.run(
                "read", ["path": .string(path), "selector": ["time": ["start": 3000, "end": 3010]]])
            let label = try #require(evidence.all.first?.label)
            let around = try await fixture.run("read", ["selector": ["around": ["label": .string(label)]]])
            #expect(around.text.contains("Row 300 "))
            #expect(Self.continuation(around.text, "Earlier") != nil)
        }
    }

    /// Search passages hold rendered notes text; a read from one starts at its source line even
    /// when Markdown syntax, timing comments or a line break separate the quoted words.
    @Test func passageQuotesResolveToTheirSourceLine() async throws {
        let filler = (1...200).map { "- Filler item \($0) <!-- gday:t=0:\(String(format: "%02d", $0 % 60)) -->" }
        let markdown =
            filler.joined(separator: "\n")
            + "\n<!-- gday:t=4:00 -->\n## The **launch** plan\n- [ ] Ask [the vendor](https://example.com) for\n  a revised quote\n"
        let headingLine = filler.count + 2
        #expect(NotesReadingDocument.sourceLine(ofSearchableQuote: "the launch plan", in: markdown) == headingLine)
        #expect(
            NotesReadingDocument.sourceLine(ofSearchableQuote: "Ask the vendor for a revised", in: markdown)
                == headingLine + 1)
        #expect(NotesReadingDocument.sourceLine(ofSearchableQuote: "Filler item 7 ", in: markdown) == 7)
        #expect(NotesReadingDocument.sourceLine(ofSearchableQuote: "not in these notes", in: markdown) == nil)

        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let path = fixture.meeting + "/notes.md"
        try fixture.write(path, markdown)
        let evidence = AgentEvidence()
        try await AgentRunContext.$evidence.withValue(evidence) {
            let label = evidence.label(key: "synthetic") {
                AgentEvidenceEntry(
                    label: $0, meetingID: nil, path: path, kind: .notes, excerpt: "Ask the vendor for a revised")
            }
            let around = try await fixture.run("read", ["selector": ["around": ["label": .string(label)]]])
            #expect(around.text.contains("revised quote"))
            #expect(!around.text.contains("Filler item 1 "))
        }
    }

    @Test func markdownPiecesEndAtParagraphsAndSeekByLine() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let paragraphs = (0..<60).map { index in
            "## Section \(index)\n\n"
                + (0..<4).map { "Sentence \(index).\($0) " + String(repeating: "word ", count: 12) }
                .joined(separator: "\n")
        }
        let text = paragraphs.joined(separator: "\n\n")
        let path = fixture.meeting + "/summary.md"
        try fixture.write(path, text)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let first = try await fixture.run("read", ["path": .string(path)])
        #expect(first.text.count <= AgentPiece.defaultSize + 300)
        #expect(first.text.contains(" of \(lines.count); 0 before, "))
        // The piece ends where a paragraph ends.
        let shown = first.text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().dropLast()
        #expect(lines[shown.count - 1].isEmpty || lines[shown.count].hasPrefix("#"))

        var collected = Array(shown)
        var next = Self.continuation(first.text, "Later")
        while let selector = next {
            let piece = try await fixture.run("read", ["path": .string(path), "selector": selector])
            collected += piece.text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().dropLast()
            next = Self.continuation(piece.text, "Later")
        }
        #expect(collected == lines)
    }

    @Test func largeMeetingReadBeforeAndAfter() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let path = try Self.longTranscript(fixture, rows: 2_000)
        let entry = try fixture.library.entry(path)
        // The earlier default: the whole transcript up to 60,000 characters.
        let before = try AgentTranscriptReader().read(
            entry, selector: .lines(1, Int.max),
            context: AgentReadContext(library: fixture.library, formats: .standard, limit: 60_000))
        let after = try await fixture.run("read", ["path": .string(path)])
        print(
            "read of a 2,000-row synthetic transcript: before \(before.text.count) characters, after \(after.text.count)"
        )
        #expect(after.text.count * 10 < before.text.count)
    }

    @Test func audioTimeRangesReturnTranscriptAndAnAudioReference() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let path = fixture.meeting + "/audio.opus"
        let range = try await fixture.run(
            "read", ["path": .string(path), "selector": ["time": ["start": 0, "end": 31]]])
        #expect(range.text.contains("Audio isn't sent"))
        #expect(range.text.contains("Alex Sample: Welcome to the synthetic sync."))
        #expect(range.text.contains("The budget review moves to Friday."))
        #expect(range.payload == [["audio": ["path": .string(path), "start": 0, "end": 31]]])
        #expect(!range.text.contains("OggS"))
        let info = try await fixture.run("read", ["path": .string(path)])
        #expect(info.text.contains("meeting duration 03:05"))
        #expect(info.text.contains("8 bytes"))
    }

    @Test func readAcceptsSeveralItemsAndReportsEachFailure() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let result = try await fixture.run(
            "read",
            [
                "items": [
                    ["path": .string(fixture.meeting + "/notes.md")],
                    ["path": .string(fixture.other + "/notes.md")],
                    ["path": "meetings/missing/notes.md"],
                ]
            ])
        #expect(!result.isError)
        #expect(result.counts["files"] == 2)
        #expect(result.text.contains("Line one"))
        #expect(result.text.contains("Budget review follow-up."))
        #expect(result.text.contains("Error: No such file"))
        #expect(
            fixture.tool("read").summarize([
                "path": .string(fixture.meeting + "/transcript.jsonl"),
                "selector": ["time": ["start": 60, "end": 120]],
            ]).hasSuffix("transcript.jsonl 01:00-02:00"))
    }

    @Test func findMatchesNamesAndKinds() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let metadata = try await fixture.run("find", ["name": "metadata.json"])
        #expect(metadata.count == 2)
        let transcripts = try await fixture.run("find", ["kind": "transcript"])
        #expect(transcripts.count == 1)
        #expect(transcripts.text.contains(fixture.meeting + "/transcript.jsonl"))
        let markdown = try await fixture.run("find", ["path": "meetings", "name": "*.MD"])
        #expect(markdown.count == 3)
        let folders = try await fixture.run("find", ["path": "meetings", "kind": "folder"])
        #expect(folders.count == 2)
        let paged = try await fixture.run("find", ["name": "*.md", "limit": 1])
        #expect(paged.text.contains("More: cursor \"1\""))
        let none = try await fixture.run("find", ["name": "*.db"])
        #expect(none.count == 0)
    }

    @Test func grepRendersTranscriptRowsAndHonorsLimits() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let result = try await fixture.run("grep", ["pattern": "BUDGET review"])
        #expect(result.count == 3)
        #expect(result.text.contains("2: [00:30] Speaker 2: The budget review moves to Friday."))
        #expect(result.text.contains(fixture.other + "/notes.md"))
        #expect(result.counts["files"] == 3)
        // Paging covers the matches after a cursor; the overview leads only the first page.
        let paged = try await fixture.run("grep", ["pattern": "budget", "cursor": "2"])
        #expect(paged.count == 3)
        #expect(paged.counts["shown"] == 1)
        #expect(paged.text.contains("lines 3-3 shown"))
        let scoped = try await fixture.run("grep", ["pattern": "budget", "path": "meetings", "name": "*.md"])
        #expect(scoped.counts["files"] == 2)
        let regex = try await fixture.run("grep", ["pattern": "Fri(day)?\\.", "regex": true, "caseSensitive": true])
        #expect(regex.count == 2)
        let alternatives = try await fixture.run("grep", ["pattern": "Harbor | Closing remarks", "name": "*.jsonl"])
        #expect(alternatives.count == 1)
        #expect(alternatives.text.contains("Closing remarks."))
        let invalid = try? await fixture.run("grep", ["pattern": "(", "regex": true])
        #expect(invalid == nil)
    }

    @Test func contextLoadsTheLibraryGuideWithoutFrontMatter() throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let context = AgentContext.load(library: fixture.library)
        #expect(context.guide == "Synthetic guide body.")
        #expect(context.paths == ["AGENTS.md"])
        let task = AgentTask(name: "Smart search", context: context, instructions: "Find meetings.", input: "q")
        let system = AgentPrompt.system(task: task)
        #expect(system.contains("This is the library's AGENTS.md"))
        #expect(system.hasSuffix("# Task: Smart search\n\nFind meetings."))
        let empty = AgentContext.load(library: AgentLibrary(root: fixture.root.appendingPathComponent("missing")))
        #expect(empty.guide.isEmpty)
        #expect(
            !AgentPrompt.system(task: AgentTask(name: "T", context: empty, instructions: "i", input: "q")).contains(
                "Library guide"))
    }

    @Test func meetingDataRecorderAppendsToEachMeetingOnce() throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let flow = DataFlow(
            location: .remote, targetID: UUID(), targetName: "Synthetic AI", domain: "ai.example.com",
            requestBytes: 900,
            responseBytes: 80, startedAt: Date(), endedAt: Date(), bodies: ["AGENTS.md"], purpose: "Smart search")
        AgentMeetingDataRecorder(library: fixture.library).record(
            flow,
            newPaths: [
                "AGENTS.md", fixture.meeting + "/transcript.jsonl", fixture.meeting + "/content.json", "people/x.json",
            ])
        let events = try DataEventJournal.read(directory: fixture.root.appendingPathComponent(fixture.meeting))
        #expect(events.count == 1)
        #expect(events[0].action == .sent)
        #expect(events[0].dataFlow.filePaths == ["content.json", "transcript.jsonl"])
        #expect(events[0].dataFlow.requestBytes == 900)
        #expect(try DataEventJournal.read(directory: fixture.root.appendingPathComponent(fixture.other)).isEmpty)
    }
}

struct AgentSearchToolTests {
    struct Backend: AgentSearchBackend {
        let state = AgentProbeState()
        func search(_ query: String, limit: Int, filters: AgentSearchFilters) async throws -> [AgentSearchPassage] {
            await state.enter()
            try await Task.sleep(for: .milliseconds(100))
            await state.leave()
            if query == "fail" { throw AgentToolError("Search isn't ready.") }
            return (0..<min(limit, 2)).map {
                AgentSearchPassage(
                    meetingID: UUID(), title: "Synthetic \(query)", path: "meetings/m\($0)/transcript.jsonl",
                    start: Double($0 * 60), end: Double($0 * 60 + 30), score: 0.5, text: "Passage about \(query)")
            }
        }
    }

    @Test func searchRunsQueriesConcurrentlyAndReturnsPassagesPerQuery() async throws {
        let backend = Backend()
        let tool = AgentSearchTool(backend: backend)
        let arguments: AgentJSON = ["query": "budget", "queries": ["budget", "sample notes", "fail"]]
        #expect(tool.summarize(arguments) == "search “budget”, “sample notes”, “fail”")
        let result = try await tool.execute(arguments)
        #expect(await backend.state.peak == 3)
        #expect(result.count == 4)
        #expect(result.counts == ["searches": 3, "failed": 1])
        #expect(!result.isError)
        #expect(result.text.contains("1. meetings/m0/transcript.jsonl [00:00-00:30] Synthetic budget (0.500)"))
        #expect(result.text.contains("Error: Search isn't ready."))
        #expect(result.paths == ["meetings/m0/transcript.jsonl", "meetings/m1/transcript.jsonl"])
        let decoded = AgentSearchTool.passages(from: result)
        #expect(decoded.map(\.query) == ["budget", "sample notes", "fail"])
        #expect(decoded[1].passages.count == 2)
        #expect(decoded[1].passages[1].start == 60)
    }

    @Test func searchFiltersParseIDsFoldersAndDates() throws {
        let id = UUID()
        let folder = "meetings/" + MeetingFolderLocation.name(id: id, date: Date())
        let filters = try AgentSearchTool.filters([
            "meetings": [.string(folder)], "people": [.string(id.uuidString)], "after": "2026-01-02",
        ])
        #expect(filters.meetings == [id])
        #expect(filters.people == [id])
        #expect(filters.after != nil)
        #expect(throws: AgentToolError.self) { try AgentSearchTool.filters(["before": "soon"]) }
    }

    struct Provider: SearchProvider {
        let meetingID: UUID
        var descriptor: SearchProviderDescriptor { .init(id: UUID(), name: "Synthetic search", modes: [.semantic]) }
        func search(_ request: ProviderSearchRequest) -> AsyncThrowingStream<
            ProviderResult<ProviderSearchSnapshot>, Error
        > {
            let passage = LibrarySearchResult(
                id: 1, meetingID: meetingID, title: "Synthetic planning sync",
                createdAt: Date(timeIntervalSinceReferenceDate: 800_000_000),
                kind: .transcript, segmentID: nil, start: 30, excerpt: "budget review", end: 65)
            let snapshot = ProviderSearchSnapshot(
                requestID: request.id, providerID: descriptor.id, sequence: 0,
                results: [
                    ProviderSearchResult(
                        id: "1", meetingID: meetingID, title: passage.title, excerpt: passage.excerpt,
                        sourceRevision: nil, passage: passage),
                    ProviderSearchResult(
                        id: "2", meetingID: UUID(), title: "Deleted", excerpt: "gone", sourceRevision: nil, passage: nil
                    ),
                ],
                total: 2, nextCursor: nil, isFinal: true)
            return AsyncThrowingStream { continuation in
                #expect(request.mode == .semantic)
                continuation.yield(
                    .init(
                        value: snapshot,
                        dataFlow: .init(
                            location: .local, targetID: UUID(), targetName: "Test", startedAt: Date(), bodies: [],
                            purpose: "Test")))
                continuation.finish()
            }
        }
    }

    @Test func providerBackendMapsResultsToLibraryPaths() async throws {
        let fixture = try AgentLibraryFixture()
        defer { fixture.remove() }
        let backend = AgentProviderSearchBackend(
            provider: Provider(meetingID: fixture.meetingID), library: fixture.library)
        let passages = try await backend.search("budget", limit: 10, filters: AgentSearchFilters())
        #expect(passages.count == 1)
        #expect(passages[0].path == fixture.meeting + "/transcript.jsonl")
        #expect(passages[0].start == 30)
        #expect(passages[0].end == 65)
        let filtered = try await backend.search("budget", limit: 10, filters: AgentSearchFilters(after: Date()))
        #expect(filtered.isEmpty)
    }
}
