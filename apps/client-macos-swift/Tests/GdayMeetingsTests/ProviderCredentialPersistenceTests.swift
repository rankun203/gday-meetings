import Foundation
import Testing

@testable import GdayMeetings

struct ProviderCredentialPersistenceTests {
    @Test func failedConfigSaveRestoresCredentialDestinationPair() throws {
        var connection = ServiceConnection(kind: .runpod)
        connection.endpoint = "https://old.example/v2/worker"
        let old = ProviderCredentialPersistence.account(for: connection)
        connection.endpoint = "https://new.example/v2/worker"
        let new = ProviderCredentialPersistence.account(for: connection)
        #expect(old != new)
        var secrets = [old: "old-key"]
        #expect(throws: (any Error).self) {
            try ProviderCredentialPersistence.save(
                previous: secrets, next: [new: "new-key"],
                write: { secrets[$0] = $1 }, remove: { secrets.removeValue(forKey: $0) },
                persistSettings: { throw ServiceError("Disk full") })
        }
        #expect(secrets == [old: "old-key"])
    }

    @Test func rollbackFailureCannotPairNewSecretWithOldEndpoint() throws {
        var connection = ServiceConnection(kind: .runpod)
        connection.endpoint = "https://old.example"
        let old = ProviderCredentialPersistence.account(for: connection)
        connection.endpoint = "https://new.example"
        let new = ProviderCredentialPersistence.account(for: connection)
        var secrets = [old: "old-key"]
        var diskFailed = false
        #expect(throws: (any Error).self) {
            try ProviderCredentialPersistence.save(
                previous: secrets, next: [new: "new-key"],
                write: { account, key in
                    if diskFailed { throw ServiceError("Keychain unavailable") }
                    secrets[account] = key
                },
                remove: { account in
                    if diskFailed { throw ServiceError("Keychain unavailable") }
                    secrets.removeValue(forKey: account)
                },
                persistSettings: {
                    diskFailed = true
                    throw ServiceError("Disk full")
                })
        }
        #expect(secrets[old] != "new-key")
        #expect(secrets[new] == "new-key")
    }

    @Test func successfulSaveUpdatesCredentialsAndPrivateConfig() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("settings.json")
        try Data("old".utf8).write(to: url)
        var secrets = ["old": "old-key"]
        try ProviderCredentialPersistence.save(
            previous: secrets, next: ["new": "new-key"],
            write: { secrets[$0] = $1 }, remove: { secrets.removeValue(forKey: $0) },
            persistSettings: { try ProviderCredentialPersistence.writeSettings(Data("new".utf8), to: url) })
        #expect(secrets == ["new": "new-key"])
        #expect(try String(contentsOf: url, encoding: .utf8) == "new")
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test func connectionsAndCustomEndpointsOwnKeys() {
        var settings = AppSettings()
        var connection = ServiceConnection(kind: .openAICompatible)
        connection.endpoint = "https://llm.example.invalid/v1"
        connection.apiKey = "connection-key"
        settings.connections = [connection]
        let index = settings.providers.firstIndex { $0.kind == .smartSearch }!
        #expect(ProviderCredentialPersistence.account(for: settings.providers[index]) == nil)
        settings.providers[index].endpoint = "https://other.example.invalid/v1"
        settings.providers[index].apiKey = "custom-key"
        let keys = ProviderCredentialPersistence.keys(in: settings)
        #expect(keys.count == 2)
        #expect(keys[ProviderCredentialPersistence.account(for: connection)] == "connection-key")
        var loaded = settings
        loaded.connections[0].apiKey = ""
        loaded.providers[index].apiKey = ""
        ProviderCredentialPersistence.apply(keys, to: &loaded)
        #expect(loaded == settings)
    }

    @Test func credentialMovesAreIdempotent() throws {
        var items = ["provider-old": "secret"]
        let moves = [CredentialMove(from: "provider-old", to: "provider-new")]
        for _ in 0..<2 {
            try ProviderCredentialPersistence.move(
                moves, read: { items[$0] }, write: { items[$0] = $1 }, remove: { items.removeValue(forKey: $0) })
        }
        #expect(items == ["provider-new": "secret"])
    }

    /// The copy succeeded but removing the source failed, then the person saved a new key.
    /// The retry on the next launch keeps the new key.
    @Test func retriedMoveKeepsAKeySavedSince() throws {
        var items = ["provider-old": "old-secret"]
        let moves = [CredentialMove(from: "provider-old", to: "provider-new")]
        #expect(throws: (any Error).self) {
            try ProviderCredentialPersistence.move(
                moves, read: { items[$0] }, write: { items[$0] = $1 },
                remove: { _ in throw ServiceError("Synthetic Keychain failure") })
        }
        items["provider-new"] = "new-secret"
        try ProviderCredentialPersistence.move(
            moves, read: { items[$0] }, write: { items[$0] = $1 }, remove: { items.removeValue(forKey: $0) })
        #expect(items == ["provider-new": "new-secret"])
    }
}
