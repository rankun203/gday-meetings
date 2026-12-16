import Foundation

/// File stamps only avoid re-reading unchanged canonical sources. Search task
/// admission still compares the content projection, never these stamps.
actor SemanticFingerprintCache {
    private struct Entry {
        let path: String
        let stamps: [LibraryFileStamp?]
        let fingerprint: String
    }
    private var entries: [UUID: Entry] = [:]
    private(set) var canonicalReads = 0

    /// Ordered scans thrash a fixed-size LRU. Use a complete catalog snapshot so
    /// interrupted passes and active editors cannot evict still-present meetings.
    func prepareForScan(in index: LibraryIndex) throws {
        guard !entries.isEmpty else { return }
        let active = try index.meetingIDs()
        for id in entries.keys where !active.contains(id) { entries.removeValue(forKey: id) }
    }

    func removeAll() { entries.removeAll() }

    func fingerprint(folder: URL) throws -> String {
        try MeetingFolderLocation.validate(
            folder, directory: folder.deletingLastPathComponent().deletingLastPathComponent())
        guard let id = MeetingFolderLocation.identity(folder.lastPathComponent) else {
            throw SearchProviderError.invalidResponse
        }
        let stamps = try stamps(folder)
        let path = folder.standardizedFileURL.path
        if let cached = entries[id], cached.path == path, cached.stamps == stamps {
            return cached.fingerprint
        }
        canonicalReads += 1
        let fingerprint = try SemanticSource.fingerprint(folder: folder)
        // Never cache a mixed snapshot if another writer changed a source while it
        // was read. The next quiet scan will retry the complete committed content.
        guard try self.stamps(folder) == stamps else { throw SearchProviderError.sourceChanged }
        entries[id] = .init(path: path, stamps: stamps, fingerprint: fingerprint)
        return fingerprint
    }

    private func stamps(_ folder: URL) throws -> [LibraryFileStamp?] {
        try SemanticSource.sourceFiles.map { file in
            let url = MeetingPaths(folder).url(file)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            guard let stamp = try LibraryFileStamp(url) else {
                throw SearchProviderError.invalidResponse
            }
            return stamp
        }
    }
}
