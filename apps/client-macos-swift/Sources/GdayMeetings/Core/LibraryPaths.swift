import Darwin
import Foundation

/// The one place that names library files. The layout and its rules are in
/// docs/design/2026-12-06-library-storage-contract.md; other code asks these
/// types for URLs instead of joining file names.
struct LibraryPaths: Sendable {
    let root: URL
    init(_ root: URL) { self.root = root }

    // Content
    static let agentsGuideName = "AGENTS.md"
    var agentsGuide: URL { root.appendingPathComponent(Self.agentsGuideName) }
    var settings: URL { root.appendingPathComponent("settings.json") }
    var tasks: URL { root.appendingPathComponent("tasks.jsonl") }
    var contextChats: URL { root.appendingPathComponent("context-chats.json") }
    var meetings: URL { root.appendingPathComponent("meetings", isDirectory: true) }
    var people: URL { root.appendingPathComponent("people", isDirectory: true) }
    var tags: URL { root.appendingPathComponent("tags", isDirectory: true) }
    /// `people/` or `tags/`, spelled without a trailing slash so it compares equal to standardized paths.
    func directory(_ kind: DirectoryKind) -> URL { root.appendingPathComponent(kind.rawValue) }
    func record(_ kind: DirectoryKind, id: UUID) -> URL {
        directory(kind).appendingPathComponent("\(id.uuidString).json")
    }
    var voiceLibrary: URL { root.appendingPathComponent("voice-library", isDirectory: true) }
    var models: URL { root.appendingPathComponent("models", isDirectory: true) }
    func meeting(_ folder: URL) -> MeetingPaths { MeetingPaths(folder) }
    func person(_ id: UUID) -> URL { record(.people, id: id) }
    func tag(_ id: UUID) -> URL { record(.tags, id: id) }

    // Provider data
    var providers: URL { root.appendingPathComponent("providers", isDirectory: true) }
    func provider(_ key: String) -> URL { providers.appendingPathComponent(key, isDirectory: true) }
    func url(_ file: LibraryFile) -> URL { root.appendingPathComponent(file.relativePath) }

    // History
    var history: URL { root.appendingPathComponent("history", isDirectory: true) }
    var taskPerformance: URL { url(.taskPerformance) }

    // App state
    /// The disposable index of the default library. Custom folders keep it in a local cache instead.
    var index: IndexPaths { IndexPaths(root.appendingPathComponent(".index", isDirectory: true)) }
    var archive: URL { root.appendingPathComponent(".archive", isDirectory: true) }
    var documentTransaction: URL { root.appendingPathComponent(".document-transaction", isDirectory: true) }
    /// Awake seconds counted for task timeouts. Kept beside `tasks.jsonl`, whose budgets refer to it.
    var taskAwakeTime: URL { root.appendingPathComponent(".task-awake-time.json") }

    /// Top-level names the file monitor ignores: history, provider data and app state.
    /// Every dot-prefixed name is app state, so it needs no entry here.
    static let unmonitoredTopLevel: Set<String> = ["history", "providers", "models"]
}

/// Library-wide files whose path depends on a value, such as a provider key.
enum LibraryFile: Hashable, Sendable {
    case providerModels(providerKey: String)
    case providerLanguages(providerKey: String)
    case searchLog(providerKey: String)
    case taskPerformance

    var relativePath: String {
        switch self {
        case .providerModels(let key): "providers/\(key)/models.json"
        case .providerLanguages(let key): "providers/\(key)/languages.json"
        case .searchLog(let key): "providers/\(key)/search-log.jsonl"
        case .taskPerformance: "history/task-performance.json"
        }
    }

    /// The documented layout, with placeholders, in the order AGENTS.md lists it.
    static let layout: [String] = [
        "providers/<provider-key>/models.json",
        "providers/<provider-key>/languages.json",
        "providers/<provider-key>/search-log.jsonl",
        "history/task-performance.json",
    ]
}

/// The disposable index folder: `.index/` in the default library, or a local cache folder.
struct IndexPaths: Sendable {
    let directory: URL
    init(_ directory: URL) { self.directory = directory }
    var database: URL { directory.appendingPathComponent("index.db") }
    var guide: URL { directory.appendingPathComponent("index.db.md") }
    var events: URL { directory.appendingPathComponent("events.json") }
    var searchGraphs: URL { directory.appendingPathComponent("search-graphs", isDirectory: true) }
    var searchRebuild: URL { directory.appendingPathComponent("search-index-rebuild.json") }
}

struct MeetingPaths: Sendable {
    let folder: URL
    init(_ folder: URL) { self.folder = folder }

    func url(_ file: MeetingFile) -> URL { folder.appendingPathComponent(file.relativePath) }
    var metadata: URL { url(.metadata) }
    var content: URL { url(.content) }
    var transcript: URL { url(.transcript) }
    var transcriptCheckpoint: URL { url(.transcriptCheckpoint) }
    var summary: URL { url(.summary) }
    var notes: URL { url(.notes) }
    /// A copy of notes that changed on disk during an edit. The first has no number; later copies count from 2.
    func notesConflictCopy(_ number: Int = 1) -> URL {
        folder.appendingPathComponent(
            number < 2 ? "notes (changed on disk).md" : "notes (changed on disk \(number)).md")
    }
    var assets: URL { folder.appendingPathComponent("assets", isDirectory: true) }
    var history: URL { folder.appendingPathComponent("history", isDirectory: true) }
    var providers: URL { folder.appendingPathComponent("providers", isDirectory: true) }
    var cache: URL { folder.appendingPathComponent(".cache", isDirectory: true) }
    /// Meeting folder names the file monitor ignores, besides dot-prefixed app state.
    static let unmonitored: Set<String> = ["history", "providers"]

    /// Every provider folder's `<kind>` subfolder, for owners that list their own records.
    func providerRecordFolders(kind: String) -> [URL] {
        let keys = (try? FileManager.default.contentsOfDirectory(atPath: providers.path)) ?? []
        return keys.filter(ProviderKey.isValid).sorted().map {
            providers.appendingPathComponent($0, isDirectory: true).appendingPathComponent(kind, isDirectory: true)
        }
    }
}

/// Files inside one meeting folder. Paths are relative and built only from
/// validated provider keys, UUIDs and hexadecimal fingerprints.
enum MeetingFile: Hashable, Sendable {
    case metadata, content, transcript, transcriptCheckpoint, summary, notes
    case summaryHistory, transcriptRevisions, dataEvents
    /// A summary generation sent to a provider. Edited and preserved summaries have no provider.
    case summaryGeneration(providerKey: String?, id: UUID)
    case transcription(providerKey: String, sourceID: UUID)
    case speakerLabels(providerKey: String, resultID: UUID)
    case diarizationProjection(providerKey: String, resultID: UUID)
    case voiceAnalysis(providerKey: String, fingerprint: String)
    case searchEmbeddings(providerKey: String, modelSpace: String)
    case notesImagePreviews
    case serverArchive
    case recordingFinalizationRecovery

    static let speakerLabelsKind = "speaker-labels"

    var relativePath: String {
        switch self {
        case .metadata: "metadata.json"
        case .content: "content.json"
        case .transcript: "transcript.jsonl"
        case .transcriptCheckpoint: "transcript-checkpoint.json"
        case .summary: "summary.md"
        case .notes: "notes.md"
        case .summaryHistory: "history/summary-history.json"
        case .transcriptRevisions: "history/transcript-revisions.json"
        case .dataEvents: "history/data-events.jsonl"
        case .summaryGeneration(nil, let id): "history/summaries/\(id.uuidString).json"
        case .summaryGeneration(let key?, let id): "providers/\(key)/summaries/\(id.uuidString).json"
        case .transcription(let key, let id): "providers/\(key)/transcriptions/\(id.uuidString).json"
        case .speakerLabels(let key, let id): "providers/\(key)/\(Self.speakerLabelsKind)/\(id.uuidString).json"
        case .diarizationProjection(let key, let id): "providers/\(key)/diarization-projections/\(id.uuidString).json"
        case .voiceAnalysis(let key, let fingerprint): "providers/\(key)/voice-analysis/\(fingerprint).json"
        // The folder is the SHA-256 of the space identifier, which contains colons.
        case .searchEmbeddings(let key, let space):
            "providers/\(key)/search/\(SemanticSource.hash(Data(space.utf8)))/embeddings.packed"
        case .notesImagePreviews: ".cache/notes-image-previews.json"
        case .serverArchive: "server-archive.json"
        case .recordingFinalizationRecovery: ".recording-finalization-recovery.json"
        }
    }

    /// The documented meeting layout, with placeholders, in the order AGENTS.md lists it.
    static let layout: [String] = [
        "metadata.json", "content.json", "transcript.jsonl", "transcript-checkpoint.json", "summary.md", "notes.md",
        "history/summary-history.json", "history/transcript-revisions.json", "history/data-events.jsonl",
        "history/summaries/<generation-id>.json",
        "providers/<provider-key>/summaries/<generation-id>.json",
        "providers/<provider-key>/transcriptions/<source-id>.json",
        "providers/<provider-key>/speaker-labels/<result-id>.json",
        "providers/<provider-key>/diarization-projections/<result-id>.json",
        "providers/<provider-key>/voice-analysis/<fingerprint>.json",
        "providers/<provider-key>/search/<model-space>/embeddings.packed",
        ".cache/notes-image-previews.json",
    ]
}

/// Writes and validates private library files: 0700 folders, 0600 files, no
/// symbolic links in any component below the base folder, and atomic
/// replacement through a temporary file in the target folder.
enum PrivateTranscriptFile {
    /// Accepts a relative path of plain components; rejects absolute paths, `.`/`..`, and backslashes.
    static func components(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"),
            parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw MeetingError.message("The private file path is invalid.") }
        return parts
    }

    /// Rejects a symbolic link at the base folder or at any existing component of the path.
    static func validatePath(_ path: String, at directory: URL) throws {
        var url = directory
        for part in [nil] + (try components(path)).map(Optional.some) {
            if let part { url.appendPathComponent(part) }
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard (info.st_mode & S_IFMT) != S_IFLNK else {
                throw MeetingError.message("Private library files can’t use symbolic links.")
            }
        }
    }

    /// A single file name directly in the folder, such as an audio file.
    static func validateName(_ name: String, at directory: URL) throws {
        guard try components(name).count == 1 else { throw MeetingError.message("The file name is invalid.") }
        try validatePath(name, at: directory)
    }

    static func validate(_ file: MeetingFile, at folder: URL) throws {
        try validatePath(file.relativePath, at: folder)
    }

    /// Creates missing parent folders with 0700 and returns the target URL.
    @discardableResult static func prepareParents(_ path: String, at directory: URL) throws -> URL {
        try validatePath(path, at: directory)
        let parts = try components(path)
        var url = directory
        for part in parts.dropLast() {
            url.appendPathComponent(part, isDirectory: true)
            if mkdir(url.path, 0o700) != 0 {
                guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                var info = stat()
                guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                    throw MeetingError.message("Private library files can’t use symbolic links.")
                }
            }
        }
        return directory.appendingPathComponent(path)
    }

    static func write(_ data: Data, file: MeetingFile, at folder: URL, recordEvent: Bool = true) throws {
        try write(data, path: file.relativePath, at: folder, recordEvent: recordEvent)
    }

    static func write(_ data: Data, path: String, at directory: URL, recordEvent: Bool = true) throws {
        // Only folders this call creates get 0700; an existing base folder keeps its permissions.
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = try prepareParents(path, at: directory)
        // The previous bytes only decide whether the data history needs an event.
        let previous = recordEvent ? try? Data(contentsOf: target) : nil
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".transcript-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard
            FileManager.default.createFile(
                atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw MeetingError.message("Couldn’t save \(target.lastPathComponent).") }
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: temporary, options: .usingNewMetadataOnly)
        }
        else {
            try FileManager.default.moveItem(at: temporary, to: target)
        }
        if recordEvent { DataEventJournal.recordSavedFile(target, previous: previous, directory: directory) }
    }

    /// Existing bytes of a private file, or nil when it is absent.
    static func read(_ file: MeetingFile, at folder: URL) throws -> Data? {
        try validate(file, at: folder)
        let url = MeetingPaths(folder).url(file)
        return FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
    }
}
