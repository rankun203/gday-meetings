import Foundation
import Testing

@testable import GdayMeetings

/// The v2 storage contract: one resolver, provider-keyed records, private history and
/// provider folders, and a monitor that reacts to content only.
@Suite struct LibraryStorageLayoutTests {
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Resolver

    @Test func resolverNamesEveryMeetingAndLibraryPath() {
        let id = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let cases: [(MeetingFile, String)] = [
            (.summaryHistory, "history/summary-history.json"),
            (.transcriptRevisions, "history/transcript-revisions.json"),
            (.dataEvents, "history/data-events.jsonl"),
            (.summaryGeneration(providerKey: nil, id: id), "history/summaries/\(id.uuidString).json"),
            (.summaryGeneration(providerKey: "openai", id: id), "providers/openai/summaries/\(id.uuidString).json"),
            (.transcription(providerKey: "this-mac", sourceID: id), "providers/this-mac/transcriptions/\(id).json"),
            (
                .speakerLabels(providerKey: "speaker-diarization", resultID: id),
                "providers/speaker-diarization/speaker-labels/\(id).json"
            ),
            (
                .diarizationProjection(providerKey: "speaker-diarization", resultID: id),
                "providers/speaker-diarization/diarization-projections/\(id).json"
            ),
            (
                .voiceAnalysis(providerKey: "speaker-diarization", fingerprint: "abc"),
                "providers/speaker-diarization/voice-analysis/abc.json"
            ),
            (.notesImagePreviews, ".cache/notes-image-previews.json"),
            (.recordingFinalizationRecovery, ".recording-finalization-recovery.json"),
        ]
        for (file, path) in cases { #expect(file.relativePath == path) }
        let embeddings = MeetingFile.searchEmbeddings(providerKey: "quick-search", modelSpace: "model:v1").relativePath
        #expect(
            embeddings
                == "providers/quick-search/search/\(SemanticSource.hash(Data("model:v1".utf8)))/embeddings.packed")

        let root = URL(fileURLWithPath: "/library")
        let paths = LibraryPaths(root)
        #expect(paths.index.database.path == "/library/.index/index.db")
        #expect(paths.index.events.path == "/library/.index/events.json")
        #expect(paths.taskPerformance.path == "/library/history/task-performance.json")
        #expect(paths.models.path == "/library/models")
        #expect(paths.url(.providerLanguages(providerKey: "runpod")).path == "/library/providers/runpod/languages.json")
        #expect(
            paths.url(.searchLog(providerKey: "quick-search")).path
                == "/library/providers/quick-search/search-log.jsonl")
    }

    // MARK: Validation and permissions

    @Test func privatePathsRejectTraversalAndLinks() throws {
        for path in ["", "/absolute", "a/../b", "./a", "a//b", "a\\b"] {
            #expect(throws: (any Error).self) { try PrivateTranscriptFile.components(path) }
        }
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let outside = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("providers"), withDestinationURL: outside)
        #expect(throws: (any Error).self) {
            try PrivateTranscriptFile.write(
                Data("{}".utf8), file: .transcription(providerKey: "this-mac", sourceID: UUID()), at: folder,
                recordEvent: false)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func privateWritesCreateOwnerOnlyFoldersAndFiles() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = MeetingFile.speakerLabels(providerKey: "speaker-diarization", resultID: UUID())
        try PrivateTranscriptFile.write(Data("{}".utf8), file: file, at: folder, recordEvent: false)
        func mode(_ url: URL) throws -> Int {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int ?? 0
        }
        #expect(try mode(folder.appendingPathComponent("providers")) == 0o700)
        #expect(try mode(folder.appendingPathComponent("providers/speaker-diarization/speaker-labels")) == 0o700)
        #expect(try mode(MeetingPaths(folder).url(file)) == 0o600)
        #expect(try PrivateTranscriptFile.read(file, at: folder) == Data("{}".utf8))
    }

    // MARK: Monitor

    @Test func monitorIgnoresHistoryProviderDataAndAppState() {
        for path in [
            "history/task-performance.json", "providers/openai/models.json", "models/objects/weights",
            ".index/index.db", ".archive/meetings/a/legacy.json", ".document-transaction/manifest.json",
            "meetings/a/history/summary-history.json", "meetings/a/providers/openai/summaries/x.json",
            "meetings/a/.cache/notes-image-previews.json",
        ] {
            #expect(!LibraryFileMonitor.isRelevant(relativePath: path), "\(path)")
        }
        for path in ["meetings/a/content.json", "meetings/a/notes.md", "people/p.json", "settings.json"] {
            #expect(LibraryFileMonitor.isRelevant(relativePath: path), "\(path)")
        }
    }

    // MARK: Transactions

    @Test func rollbackRemovesFoldersTheSaveCreated() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("meetings/sample")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = MeetingFile.summaryGeneration(providerKey: "openai", id: UUID())
        var transaction = LibraryFileTransaction(root: root)
        try transaction.remember(MeetingPaths(folder).url(file))
        try PrivateTranscriptFile.write(Data("{}".utf8), file: file, at: folder, recordEvent: false)
        try transaction.restore()
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("providers").path))
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(!FileManager.default.fileExists(atPath: LibraryPaths(root).documentTransaction.path))
    }

    // MARK: Provider keys

    @Test func providerKeysAreReadableUniqueAndStable() throws {
        // Single-instance kinds use their kind key.
        #expect(ServiceProvider(kind: .quickSearch).key == "quick-search")
        #expect(ServiceProvider(kind: .smartSearch).key == "smart-search")
        #expect(ServiceProvider(kind: .gdayWebsite).key == "gday-meetings-website")
        // A library has one Summarization provider, which switches connection and model.
        let first = ServiceProvider(kind: .summarization)
        #expect(first.key == "summarization")
        // RunPod, which a library can hold more than once, adds 6 hex digits of the ID.
        let runpod = ServiceProvider(kind: .runpod)
        let hex = runpod.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        #expect(runpod.key == "runpod-transcription-\(hex.prefix(6))")
        // A taken key extends the suffix; a taken single-instance key falls back to the instance form.
        let id = UUID(uuidString: "ABCDEF12-3456-7890-ABCD-EF1234567890")!
        #expect(
            ProviderKey.make(kind: .runpod, id: id, taken: ["runpod-transcription-abcdef"])
                == "runpod-transcription-abcdef12")
        #expect(ProviderKey.make(kind: .appleSpeech, id: id, taken: [ProviderKey.thisMac]) == "this-mac-abcdef")
        // The key never follows a rename.
        var renamed = first
        renamed.name = "Renamed"
        let decoded = try JSONDecoder().decode(ServiceProvider.self, from: JSONEncoder().encode(renamed))
        #expect(decoded.key == first.key)
        for key in ["openai", "runpod-transcription-3f9a2c", "a1"] { #expect(ProviderKey.isValid(key)) }
        for key in ["", "OpenAI", "open_ai", "-a", "a-", "a--b", String(repeating: "a", count: 65), "../x"] {
            #expect(!ProviderKey.isValid(key))
        }
    }

    @Test func settingsRequireValidDistinctKeys() throws {
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(ServiceProvider(kind: .runpod))) as? [String: Any])
        let thisMac = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ThisMacProvider.record()))
        func settings(_ providers: [[String: Any]]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["connections": [], "providers": [thisMac] + providers])
        }
        object.removeValue(forKey: "key")
        #expect(throws: (any Error).self) { try JSONDecoder().decode(AppSettings.self, from: settings([object])) }
        object["key"] = "runpod"
        var copy = object
        copy["id"] = UUID().uuidString
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(AppSettings.self, from: settings([object, copy]))
        }
        object["key"] = ProviderKey.thisMac
        #expect(throws: (any Error).self) { try JSONDecoder().decode(AppSettings.self, from: settings([object])) }
        object["key"] = ProviderKey.textSearch
        #expect(throws: (any Error).self) { try JSONDecoder().decode(AppSettings.self, from: settings([object])) }
        object["key"] = "runpod"
        let decoded = try JSONDecoder().decode(AppSettings.self, from: settings([object]))
        #expect(decoded.providers.contains { $0.key == "runpod" })
        // Settings need exactly one This Mac provider.
        let missing = try JSONSerialization.data(withJSONObject: ["connections": [], "providers": [object]])
        #expect(throws: (any Error).self) { try JSONDecoder().decode(AppSettings.self, from: missing) }
    }

    // MARK: References

    @MainActor @Test func summaryReferencesResolveThroughProviderKeys() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(dataDirectory: root)
        let id = await store.createMeeting(title: "Synthetic")
        let provider = ServiceProvider(kind: .summarization)
        let request = try await store.prepareSummaryGeneration(
            meetingID: id, taskID: UUID(), provider: provider, messages: [.init(role: "user", content: "Input")],
            bodies: [], filePaths: [], extractTodos: false)
        try await store.commitSummaryGeneration(request, result: "Generated", meetingID: id)
        let folder = store.directory(for: id)
        let path = "providers/\(provider.key)/summaries/\(request.id.uuidString).json"
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(path).path))
        let entry = try #require(try SummaryHistory.read(at: folder).entries.first { $0.id == request.id })
        #expect(entry.providerKey == provider.key)
        #expect(try SummaryGeneration.read(id: request.id, at: folder).result == "Generated")

        // Restoring over an edited summary preserves the edit without a provider.
        var meeting = try #require(store.meeting(id: id))
        meeting.summary = "Edited by hand"
        #expect(await store.updateMeeting(meeting))
        #expect(await store.restoreSummaryGeneration(id: request.id, meetingID: id))
        let edited = try #require(try SummaryHistory.read(at: folder).entries.first { $0.providerKey == nil })
        #expect(MeetingPaths(folder).url(edited.file).path.hasSuffix("history/summaries/\(edited.id.uuidString).json"))
        #expect(try SummaryGeneration.read(edited, at: folder).result == "Edited by hand")
    }

    // MARK: Documentation

    /// Full paths in the ```text trees of a Markdown document, built from two-space indentation.
    private func treePaths(_ text: String) -> [String] {
        var paths: [String] = []
        var inTree = false
        var stack: [(indent: Int, path: String)] = []
        for line in text.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                inTree = line.trimmingCharacters(in: .whitespaces) == "```text"
                stack = []
                continue
            }
            guard inTree, let token = line.split(separator: " ").first.map(String.init) else { continue }
            let indent = line.prefix { $0 == " " }.count
            while let last = stack.last, last.indent >= indent { stack.removeLast() }
            let parent = stack.last?.path ?? ""
            let path = parent.isEmpty || parent.hasSuffix("/") ? parent + token : parent + "/" + token
            paths.append(path)
            if token.hasSuffix("/") { stack.append((indent, path)) }
        }
        return paths
    }

    /// Splits tree paths into library-level and meeting-level paths, without their root folders.
    private func layout(_ text: String) -> (library: Set<String>, meeting: Set<String>) {
        var library: Set<String> = []
        var meeting: Set<String> = []
        for path in treePaths(text) {
            var parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if parts.first == "com.gdaymeetings.macos" { parts.removeFirst() }
            if parts.first == "meetings", parts.count > 2 {
                meeting.insert(parts.dropFirst(2).joined(separator: "/"))
            }
            else {
                library.insert(parts.joined(separator: "/"))
            }
        }
        return (library, meeting)
    }

    private func check(_ text: String, name: String) {
        let (library, meeting) = layout(text)
        for path in MeetingFile.layout { #expect(meeting.contains(path), "\(name) lists \(path)") }
        for path in LibraryFile.layout { #expect(library.contains(path), "\(name) lists \(path)") }
        // Every listed history and provider path comes from the resolver.
        for path in meeting
        where path.hasPrefix("history/") || path.hasPrefix("providers/") || path.hasPrefix(".cache/") {
            guard !path.hasSuffix("/") else { continue }
            #expect(MeetingFile.layout.contains(path), "\(name) lists unknown \(path)")
        }
        for path in library where path.hasPrefix("history/") || path.hasPrefix("providers/") {
            guard !path.hasSuffix("/") else { continue }
            #expect(LibraryFile.layout.contains(path), "\(name) lists unknown \(path)")
        }
    }

    @Test func deletedProviderKeysAreNotReused() throws {
        var settings = AppSettings()
        let first = settings.newProvider(kind: .runpod)
        settings.providers.append(first)
        settings.providers.removeAll { $0.id == first.id }
        #expect(settings.retiredProviderKeys == [first.key])
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded.retiredProviderKeys == [first.key])
        // A new provider whose ID starts with the same digits gets a longer key.
        let again = ProviderKey.make(kind: .runpod, id: first.id, taken: settings.retiredProviderKeys)
        #expect(again != first.key && again.hasPrefix(first.key))
        // Restoring the provider, as Undo does, takes its key back.
        settings.providers.append(first)
        #expect(settings.retiredProviderKeys.isEmpty)
    }

    /// Library file names are joined only in LibraryPaths.swift, so readers and writers can't drift apart.
    @Test func libraryFileNamesAreJoinedOnlyByTheResolver() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/GdayMeetings")
        // Export staging folders and the Rust library import use names from formats outside the library.
        let exempt: Set<String> = [
            "LibraryPaths.swift", "LegacyImport.swift", "MeetingExport.swift", "MeetingArchiveExport.swift",
        ]
        let names: Set<String> = [
            "AGENTS.md", "settings.json", "tasks.jsonl", "meetings", "people", "tags",
            "voice-library", "providers", "history", ".index", ".archive", ".document-transaction",
            ".task-awake-time.json", "index.db", "index.db.md", "search-graphs", "metadata.json", "content.json",
            "transcript.jsonl", "transcript-checkpoint.json", "summary.md", "notes.md", "server-archive.json",
            ".cache", "notes (changed on disk).md", ".recording-finalization-recovery.json",
        ]
        let join = try NSRegularExpression(
            pattern: #"(appendingPathComponent|appendPathComponent|appending\((?:path|component):)\(?\s*"([^"/]+)"#)
        var found: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift", !exempt.contains(url.lastPathComponent) else { continue }
            // The whole file is matched at once, so a join split across lines is still found.
            let text = try String(contentsOf: url, encoding: .utf8)
            for match in join.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 2), in: text) else { continue }
                let name = String(text[range])
                if names.contains(name) || name.hasPrefix("notes (changed on disk") {
                    let line = text[..<range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                    found.append("\(url.lastPathComponent):\(line)")
                }
            }
        }
        #expect(found.isEmpty, "Ask LibraryPaths or MeetingPaths for these URLs: \(found)")
        #expect(!names.isEmpty && sources.path.hasSuffix("Sources/GdayMeetings"))
    }

    @Test func guideAndDesignDocumentsListTheResolverLayout() throws {
        check(AgentGuides.storageLayout, name: "AGENTS.md")
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for document in ["2026-12-06-library-storage-contract.md", "2026-09-27-large-library-storage.md"] {
            let url = repository.appendingPathComponent("docs/design/\(document)")
            check(try String(contentsOf: url, encoding: .utf8), name: document)
        }
    }
}
