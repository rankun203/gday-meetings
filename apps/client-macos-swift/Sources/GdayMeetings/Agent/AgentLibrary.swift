import Darwin
import Foundation

/// A file or folder the agent may see.
struct AgentEntry: Sendable, Equatable {
    /// Library-relative path with `/` separators; empty for the library folder itself.
    let path: String
    let url: URL
    let isDirectory: Bool
    let size: Int64
    var name: String { path.split(separator: "/").last.map(String.init) ?? "" }
}

/// The agent's only path adapter. Typed library files come from `LibraryPaths`; this type
/// resolves the arbitrary relative paths a model supplies and enforces what agents may see:
/// paths stay inside the library, symbolic links are never followed, app state
/// (dot-prefixed names) is hidden, and credential files are refused.
struct AgentLibrary: Sendable {
    let root: URL
    /// Paths hidden by the library's excluded tags. Every tool resolves paths here, so a hidden
    /// meeting is absent from list, find, grep, read and search alike.
    var hidden: AgentHiddenPaths? = nil
    var paths: LibraryPaths { LibraryPaths(root) }

    /// Top-level folder names, from the central path type.
    private static let layout = LibraryPaths(URL(fileURLWithPath: "/"))
    static let meetingsFolder = layout.meetings.lastPathComponent
    static let peopleFolder = layout.people.lastPathComponent
    static let tagsFolder = layout.tags.lastPathComponent
    /// The top-level library content agents may see. Everything else at the top level is app
    /// state agents don't need and that can quote any meeting, including ones excluded tags hide:
    /// the task journal, settings, search logs, history, voice examples and models.
    static let contentNames: Set<String> = [
        LibraryPaths.agentsGuideName, meetingsFolder, peopleFolder, tagsFolder,
    ]

    init(root: URL, hidden: AgentHiddenPaths? = nil) {
        // Resolve the library folder itself once; links below it are refused.
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.hidden = hidden
    }

    /// True when excluded tags hide this library-relative path.
    func isHidden(_ path: String) -> Bool {
        guard let hidden else { return false }
        return hidden.contains(path.split(separator: "/", omittingEmptySubsequences: true).map(String.init))
    }

    /// Plain relative components. Accepts `""`, `.`, `/` and the absolute library path for the root.
    func components(_ path: String) throws -> [String] {
        var text = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if text == root.path || text.hasPrefix(root.path + "/") { text = String(text.dropFirst(root.path.count)) }
        while text.hasPrefix("./") { text.removeFirst(2) }
        let parts = text.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            .filter { $0 != "." }
        guard !text.contains("\\"), !text.contains("\0") else { throw AgentToolError("The path is invalid.") }
        for part in parts {
            guard part != ".." else { throw AgentToolError("Paths must stay inside the library.") }
            guard !part.hasPrefix(".") else { throw AgentToolError("App state folders aren't available.") }
            guard !AgentSecrets.isSecretFile(part) else { throw AgentToolError("Credential files aren't available.") }
        }
        // Hidden paths read as missing, so the model can't tell they exist.
        if parts.first.map({ !Self.contentNames.contains($0) }) == true || hidden?.contains(parts) == true {
            throw AgentToolError("No such file or folder: \(path).")
        }
        return parts
    }

    /// Resolves a path, refusing a symbolic link at any component.
    func entry(_ path: String) throws -> AgentEntry {
        let parts = try components(path)
        var url = root
        var info = stat()
        for part in [nil] + parts.map(Optional.some) {
            if let part { url.appendPathComponent(part) }
            guard lstat(url.path, &info) == 0 else {
                throw AgentToolError(errno == ENOENT ? "No such file or folder: \(path)." : "Couldn’t open \(path).")
            }
            guard (info.st_mode & S_IFMT) != S_IFLNK else {
                throw AgentToolError("Symbolic links aren't available.")
            }
        }
        let isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
        return AgentEntry(
            path: parts.joined(separator: "/"), url: url, isDirectory: isDirectory,
            size: isDirectory ? 0 : Int64(info.st_size))
    }

    /// Visible children in name order: no links, app state or credential files.
    func children(_ directory: AgentEntry) throws -> [AgentEntry] {
        guard directory.isDirectory else { throw AgentToolError("\(directory.path) is a file.") }
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory.url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        var entries: [AgentEntry] = []
        for url in urls {
            let name = url.lastPathComponent
            let path = directory.path.isEmpty ? name : directory.path + "/" + name
            guard !name.hasPrefix("."), !AgentSecrets.isSecretFile(name),
                !directory.path.isEmpty || Self.contentNames.contains(name),
                hidden?.contains(path.split(separator: "/").map(String.init)) != true,
                let values = try? url.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true,
                values.isDirectory == true || values.isRegularFile == true
            else { continue }
            entries.append(
                AgentEntry(
                    path: path, url: url,
                    isDirectory: values.isDirectory == true, size: Int64(values.fileSize ?? 0)))
        }
        return entries.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// Depth-first walk in name order. `visit` returns false to stop the walk.
    func walk(
        _ start: AgentEntry, maxDepth: Int, visit: (AgentEntry, Int) throws -> Bool
    ) throws {
        func descend(_ directory: AgentEntry, _ depth: Int) throws -> Bool {
            for child in try children(directory) {
                try Task.checkCancellation()
                guard try visit(child, depth) else { return false }
                if child.isDirectory, depth < maxDepth, !(try descend(child, depth + 1)) { return false }
            }
            return true
        }
        _ = try descend(start, 1)
    }

    static let textLimit = 32 * 1024 * 1024

    /// The file's text with secrets redacted, or nil for binary files. `settings.json`
    /// is re-rendered with structural redaction; other files keep their lines.
    func text(_ entry: AgentEntry) throws -> String? {
        guard let text = try unredactedText(entry) else { return nil }
        if isStructurallyRedacted(entry), let json = AgentJSON.parse(text) {
            return AgentSecrets.redact(json).prettyText
        }
        return AgentSecrets.redactText(text)
    }

    /// The file's text before redaction, for callers that redact only what they show, such as
    /// grep over large transcripts. Every line taken from it must pass `AgentSecrets.redactText`.
    func unredactedText(_ entry: AgentEntry) throws -> String? {
        guard !entry.isDirectory else { throw AgentToolError("\(entry.path) is a folder. Use list.") }
        guard entry.size <= Self.textLimit else {
            throw AgentToolError("\(entry.path) is too large to read whole. Use a bytes selector.")
        }
        let data = try Data(contentsOf: entry.url, options: .mappedIfSafe)
        guard !data.prefix(8192).contains(0), let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    /// Files re-rendered by structural redaction, whose lines differ from the file's.
    func isStructurallyRedacted(_ entry: AgentEntry) -> Bool { entry.url.path == paths.settings.path }

    func relativePath(_ url: URL) -> String? {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(root.path + "/") else { return nil }
        return String(path.dropFirst(root.path.count + 1))
    }
}

/// What a library's excluded tags hide from agents: tagged meetings and people, and anything named
/// by their IDs. Records that can quote any meeting stay outside `AgentLibrary.contentNames`.
struct AgentHiddenPaths: Sendable, Equatable {
    var meetingFolders: Set<String> = []
    var personFiles: Set<String> = []
    /// Lowercased IDs of hidden meetings and people; a path component that contains one is hidden.
    var ids: Set<String> = []

    func contains(_ parts: [String]) -> Bool {
        guard let first = parts.first else { return false }
        if parts.count > 1 {
            if first == AgentLibrary.meetingsFolder, meetingFolders.contains(parts[1]) { return true }
            if first == AgentLibrary.peopleFolder, personFiles.contains(parts[1]) { return true }
        }
        guard !ids.isEmpty else { return false }
        return parts.contains { part in
            let lower = part.lowercased()
            return ids.contains { lower.contains($0) }
        }
    }

    /// Reads meeting and person records for their tags. Nil when no tags are excluded.
    static func scan(root: URL, excludedTags: Set<UUID>) -> AgentHiddenPaths? {
        guard !excludedTags.isEmpty else { return nil }
        let library = AgentLibrary(root: root)
        var hidden = AgentHiddenPaths()
        func tags(_ entry: AgentEntry) -> (id: String?, tags: Set<UUID>) {
            let json = (try? library.text(entry)).flatMap { $0 }.flatMap(AgentJSON.parse)
            let tags = Set((json?["tagIDs"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap(UUID.init) })
            return (json?["id"]?.stringValue, tags)
        }
        if let meetings = try? library.children(library.entry(AgentLibrary.meetingsFolder)) {
            for meeting in meetings where meeting.isDirectory {
                guard let metadata = try? library.entry(meeting.path + "/" + MeetingFile.metadata.relativePath) else {
                    continue
                }
                let record = tags(metadata)
                guard !record.tags.isDisjoint(with: excludedTags) else { continue }
                hidden.meetingFolders.insert(meeting.name)
                if let id = record.id { hidden.ids.insert(id.lowercased()) }
            }
        }
        if let people = try? library.children(library.entry(AgentLibrary.peopleFolder)) {
            for person in people where !person.isDirectory {
                let record = tags(person)
                guard !record.tags.isDisjoint(with: excludedTags) else { continue }
                hidden.personFiles.insert(person.name)
                if let id = record.id { hidden.ids.insert(id.lowercased()) }
            }
        }
        return hidden
    }
}

/// Keeps credentials out of model requests. Settings store API keys in the keychain today;
/// this guards against keys in any file, including future formats and hand-edited files.
enum AgentSecrets {
    static let redacted = "[redacted]"

    /// Key names whose values are secrets. A provider's `key` is its readable identifier, not a secret.
    static func isSecretKey(_ name: String) -> Bool {
        let key = name.lowercased().filter { $0.isLetter || $0.isNumber }
        if ["authorization", "bearer", "cookie", "credential", "credentials", "passphrase"].contains(key) {
            return true
        }
        return ["apikey", "secret", "password", "token", "privatekey", "accesskey", "signature"]
            .contains { key.hasSuffix($0) }
    }

    static func isSecretFile(_ name: String) -> Bool {
        let lower = name.lowercased()
        let stem = (lower as NSString).deletingPathExtension
        return ["credentials", "secrets", "id_rsa", "id_ed25519"].contains(stem)
            || ["pem", "p12", "pfx", "keychain", "keychain-db"].contains((lower as NSString).pathExtension)
    }

    static func redact(_ value: AgentJSON) -> AgentJSON {
        switch value {
        case .object(let object):
            return .object(
                Dictionary(
                    uniqueKeysWithValues: object.map { key, value in
                        (key, isSecretKey(key) && value != .null ? .string(redacted) : redact(value))
                    }))
        case .array(let values): return .array(values.map(redact))
        case .string(let text): return .string(redactText(text))
        default: return value
        }
    }

    private static let keyValue = try! NSRegularExpression(
        pattern: #""([A-Za-z0-9_\-]{1,64})"\s*:\s*"((?:[^"\\]|\\.)*)""#)
    private static let tokenPatterns = [
        try! NSRegularExpression(pattern: #"\b(sk|pk|rk)-[A-Za-z0-9_\-]{16,}"#),
        try! NSRegularExpression(pattern: #"(?i)\bbearer\s+[A-Za-z0-9._\-~+/]{12,}=*"#),
        try! NSRegularExpression(pattern: #"\bgh[pousr]_[A-Za-z0-9]{20,}"#),
        try! NSRegularExpression(pattern: #"\bxox[abprs]-[A-Za-z0-9-]{10,}"#),
        try! NSRegularExpression(pattern: #"\bAKIA[0-9A-Z]{16}\b"#),
    ]

    /// Line-preserving redaction for text: secret JSON string values and token-shaped strings.
    static func redactText(_ text: String) -> String {
        var result = text
        let range = NSRange(result.startIndex..., in: result)
        // Replace from the end so earlier ranges stay valid.
        for match in keyValue.matches(in: result, range: range).reversed() {
            guard let keyRange = Range(match.range(at: 1), in: result), isSecretKey(String(result[keyRange])),
                let valueRange = Range(match.range(at: 2), in: result), !result[valueRange].isEmpty
            else { continue }
            result.replaceSubrange(valueRange, with: redacted)
        }
        for pattern in tokenPatterns {
            result = pattern.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result), withTemplate: redacted)
        }
        return result
    }
}
