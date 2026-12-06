import Foundation

/// A bounded write-ahead rollback journal for the documents touched by one save.
/// The index is derived and is updated only after committing these files.
struct LibraryFileTransaction {
    private struct Entry: Codable {
        let path: String
        let backup: String?
        /// A folder the save is about to create. Restore removes it again when it is empty.
        var createdFolder: Bool? = nil
    }
    let root: URL
    private var entries: [Entry] = []
    private var journal: URL { LibraryPaths(root).documentTransaction }
    init(root: URL) { self.root = root }
    mutating func remember(_ url: URL) throws {
        guard url.path.hasPrefix(root.path + "/") else { throw MeetingError.message("Invalid document path.") }
        let relative = String(url.path.dropFirst(root.path.count + 1))
        guard !entries.contains(where: { $0.path == relative }) else { return }
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        // Record missing parents first, outermost first, so reversed restoration
        // removes the file before its new folders.
        var missing: [String] = []
        var parent = url.deletingLastPathComponent()
        while parent.path.hasPrefix(root.path + "/"), !FileManager.default.fileExists(atPath: parent.path) {
            missing.insert(String(parent.path.dropFirst(root.path.count + 1)), at: 0)
            parent = parent.deletingLastPathComponent()
        }
        for folder in missing where !entries.contains(where: { $0.path == folder }) {
            entries.append(Entry(path: folder, backup: nil, createdFolder: true))
        }
        let exists = FileManager.default.fileExists(atPath: url.path)
        let name = exists ? String(entries.count) : nil
        if let name { try FileManager.default.copyItem(at: url, to: journal.appendingPathComponent(name)) }
        entries.append(Entry(path: relative, backup: name))
        try JSONEncoder().encode(entries).write(to: journal.appendingPathComponent("manifest.json"), options: .atomic)
    }
    func commit() throws {
        if FileManager.default.fileExists(atPath: journal.path) { try FileManager.default.removeItem(at: journal) }
    }
    func restore() throws {
        for entry in entries.reversed() {
            guard !entry.path.split(separator: "/").contains(".."), !entry.path.hasPrefix("/") else {
                throw MeetingError.message("Invalid document journal.")
            }
            let destination = root.appendingPathComponent(entry.path)
            if entry.createdFolder == true {
                // rmdir leaves a folder that gained other files in place.
                if rmdir(destination.path) != 0, errno != ENOENT, errno != ENOTEMPTY {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            else if let backup = entry.backup {
                let saved = journal.appendingPathComponent(backup)
                try Self.copyAtomically(saved, to: destination)
            }
            else if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
        }
        try commit()
    }
    static func recover(root: URL) throws {
        var transaction = Self(root: root)
        let manifest = transaction.journal.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else { return }
        transaction.entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: manifest))
        try transaction.restore()
    }

    /// Copy through a sibling so large audio rollback stays bounded in memory.
    /// copyItem preserves permissions; rename publishes the complete file atomically.
    static func copyAtomically(_ source: URL, to destination: URL) throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".restore-\(UUID())")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.copyItem(at: source, to: temporary)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(
                destination, withItemAt: temporary, options: .usingNewMetadataOnly)
        }
        else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }
}
