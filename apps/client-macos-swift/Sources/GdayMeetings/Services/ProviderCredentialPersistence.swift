import CryptoKit
import Darwin
import Foundation

/// Bind a secret to its destination as well as its owner. A failed disk write
/// must never pair a new destination's API key with the previously saved URL.
/// Connections and providers with a custom endpoint own API keys; their IDs never collide.
enum ProviderCredentialPersistence {
    static func account(id: UUID, kind: String, endpoint: String) -> String {
        let destination = kind + "\n" + endpoint
        let digest = SHA256.hash(data: Data(destination.utf8)).map { String(format: "%02x", $0) }.joined()
        return "provider-\(id.uuidString)-\(digest)"
    }
    static func account(for connection: ServiceConnection) -> String {
        account(id: connection.id, kind: connection.kind.rawValue, endpoint: connection.endpoint)
    }
    /// Nil when the provider uses its connection's key.
    static func account(for provider: ServiceProvider) -> String? {
        provider.usesCustomEndpoint
            ? account(id: provider.id, kind: provider.kind.rawValue, endpoint: provider.endpoint) : nil
    }

    /// Every stored API key in settings, by Keychain account.
    static func keys(in settings: AppSettings) -> [String: String] {
        var keys: [String: String] = [:]
        for connection in settings.connections { keys[account(for: connection)] = connection.apiKey }
        for provider in settings.providers {
            if let account = account(for: provider) { keys[account] = provider.apiKey }
        }
        return keys
    }

    /// Fills each API key from `keys`, by Keychain account.
    static func apply(_ keys: [String: String], to settings: inout AppSettings) {
        for index in settings.connections.indices {
            settings.connections[index].apiKey = keys[account(for: settings.connections[index])] ?? ""
        }
        for index in settings.providers.indices {
            guard let account = account(for: settings.providers[index]) else {
                settings.providers[index].apiKey = ""
                continue
            }
            settings.providers[index].apiKey = keys[account] ?? ""
        }
    }

    /// Moves Keychain items the settings migration renamed. Each move is idempotent: an item already
    /// moved is skipped, so an interrupted launch finishes the remaining moves on the next one.
    /// A destination that already holds a key wins: it is either this move's earlier copy or a key
    /// saved in Settings since, so the source is only removed.
    static func move(
        _ moves: [CredentialMove], read: (String) throws -> String?, write: (String, String) throws -> Void,
        remove: (String) throws -> Void
    ) throws {
        for move in moves {
            guard let value = try read(move.from) else { continue }
            if try read(move.to) == nil { try write(move.to, value) }
            try remove(move.from)
        }
    }

    static func writeSettings(_ data: Data, to destination: URL) throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(
            ".settings-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        guard Darwin.rename(temporary.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    static func save(
        previous: [String: String], next: [String: String],
        write: (String, String) throws -> Void,
        remove: (String) throws -> Void,
        persistSettings: () throws -> Void
    ) throws {
        let changed = Set(previous.keys).union(next.keys).filter { previous[$0] != next[$0] }.sorted()
        var attempted: [String] = []
        do {
            for account in changed {
                // Include the failing operation: Keychain adapters may update the
                // canonical item before a later cleanup operation reports failure.
                attempted.append(account)
                if let value = next[account] {
                    try write(account, value)
                }
                else {
                    try remove(account)
                }
            }
            try persistSettings()
        }
        catch {
            let original = error
            var restoreFailed = false
            for account in attempted.reversed() {
                do {
                    if let value = previous[account] {
                        try write(account, value)
                    }
                    else {
                        try remove(account)
                    }
                }
                catch { restoreFailed = true }
            }
            if restoreFailed {
                throw ServiceError(
                    "Couldn't save provider settings or restore all saved API keys. Reenter the affected keys before using those providers."
                )
            }
            throw original
        }
    }
}
