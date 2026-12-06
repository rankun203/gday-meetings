import CryptoKit
import Foundation

/// Provider metadata (language and model lists) per provider or connection, so views can
/// show it without contacting the provider. Each entry records the non-secret
/// configuration it describes; a different endpoint makes the entry unusable.
@MainActor final class ProviderMetadataCache<Value: Codable & Equatable> {
    struct Entry: Codable, Equatable {
        let providerID: UUID
        let fingerprint: String
        let value: Value
        let fetchedAt: Date
    }
    private let library: LibraryPaths
    private let file: (String) -> LibraryFile
    /// Provider keys name the cache folders; entries are still validated by provider ID.
    private let providerKeys: () -> [UUID: String]
    /// A read-only library (for example one saved by a newer app version) must not gain files.
    private let canWrite: () -> Bool
    private(set) var entries: [UUID: Entry] = [:]

    init(
        directory: URL, file: @escaping (String) -> LibraryFile, providerKeys: @escaping () -> [UUID: String],
        canWrite: @escaping () -> Bool = { true }
    ) {
        library = LibraryPaths(directory)
        self.file = file
        self.providerKeys = providerKeys
        self.canWrite = canWrite
    }

    /// A cache that never reads or writes files.
    convenience init(directory: URL) {
        self.init(
            directory: directory, file: { .providerLanguages(providerKey: $0) }, providerKeys: { [:] },
            canWrite: { false })
    }

    /// Hashes configuration fields so the file names no endpoint or credential.
    nonisolated static func fingerprint(_ fields: [String]) -> String {
        SHA256.hash(data: Data(fields.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func entry(providerID: UUID, fingerprint: String) -> Entry? {
        if entries[providerID] == nil, let url = fileURL(providerID),
            let data = try? Data(contentsOf: url),
            let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.providerID == providerID
        {
            entries[providerID] = entry
        }
        return entries[providerID].flatMap { $0.fingerprint == fingerprint ? $0 : nil }
    }

    private func fileURL(_ id: UUID) -> URL? {
        providerKeys()[id].map { library.url(file($0)) }
    }

    /// Saves the entry and drops entries for providers that no longer exist.
    func store(_ entry: Entry, keeping providerIDs: Set<UUID>) {
        entries[entry.providerID] = entry
        entries = entries.filter { providerIDs.contains($0.key) }
        guard canWrite(), let url = fileURL(entry.providerID) else { return }
        guard providerIDs.contains(entry.providerID) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        // The in-memory entry stays usable if the write fails; it is loaded again next time.
        let files = FileManager.default
        let keys = providerKeys()
        let kept = Set(providerIDs.compactMap { keys[$0] })
        do {
            let relative = file(keys[entry.providerID]!).relativePath
            try PrivateTranscriptFile.write(
                JSONEncoder().encode(entry), path: relative, at: library.root, recordEvent: false)
            for key in try files.contentsOfDirectory(atPath: library.providers.path) where !kept.contains(key) {
                guard ProviderKey.isValid(key) else { continue }
                // Other provider data belongs to its own store; remove only this cache.
                try? files.removeItem(at: library.url(file(key)))
            }
        }
        catch {}
    }
}
