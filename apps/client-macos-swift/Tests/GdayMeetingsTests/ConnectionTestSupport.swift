import Foundation

@testable import GdayMeetings

extension AppSettings {
    /// Fixtures describe a provider with its endpoint and key. Worker providers store them on a new
    /// connection the provider uses, as the Add menu does; LLM providers keep them as a custom endpoint.
    /// A provider with the same ID is replaced, so a test can update a fixture and add it again.
    @discardableResult
    mutating func addConnected(_ provider: ServiceProvider, upload: ServiceConnection? = nil) -> ServiceProvider {
        var stored = provider
        if let upload {
            connections.removeAll { $0.id == upload.id }
            connections.append(upload)
        }
        if let kind = provider.kind.connectionKind, !provider.kind.allowsOverrides {
            let previous = self.provider(provider.id)?.connectionID
            connections.removeAll { $0.id == previous }
            var connection = ServiceConnection(kind: kind)
            connection.endpoint = provider.endpoint
            connection.apiKey = provider.apiKey
            connection.uploadConnectionID = upload?.id ?? provider.uploadProviderID
            connections.append(connection)
            stored.connectionID = connection.id
            stored.endpoint = ""
            stored.apiKey = ""
            stored.uploadProviderID = nil
        }
        if let index = providers.firstIndex(where: { $0.id == provider.id }) {
            providers[index] = stored
        }
        else {
            providers.append(stored)
        }
        return stored
    }
}

extension ServiceConnection {
    /// An enabled Filedrop connection for upload fixtures.
    static func filedrop(endpoint: String, apiKey: String = "fixture-key", name: String = "Filedrop") -> Self {
        var connection = ServiceConnection(kind: .filedrop)
        connection.name = name
        connection.endpoint = endpoint
        connection.apiKey = apiKey
        return connection
    }
}

extension AppSettings {
    /// Decodes saved settings that list only the given keys besides the required provider records,
    /// so tests can check the defaults of keys a settings file leaves out.
    static func decoding(_ json: String) throws -> AppSettings {
        var object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
        let thisMac = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ThisMacProvider.record()))
        object["connections"] = object["connections"] ?? []
        object["providers"] = object["providers"] ?? [thisMac]
        return try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: object))
    }
}
