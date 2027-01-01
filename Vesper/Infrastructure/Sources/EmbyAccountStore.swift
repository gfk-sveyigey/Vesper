import Foundation
import Security

struct EmbyAccount: Codable {
    var token: String?
    var userID: String?
    var deviceID: String
    var customHeaders: [String: String]
}

@MainActor
final class EmbyAccountStore: EmbyCredentialVault {
    static let shared = EmbyAccountStore()
    let authority = EmbyIdentityAuthority()
    private let vault: any EmbyCredentialVault
    private let defaults: UserDefaults
    private let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(vault: any EmbyCredentialVault = EmbyKeychainVault(), defaults: UserDefaults = .standard,
         transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await EmbyNetworkSession.shared.data(for: $0) }) {
        self.vault = vault; self.defaults = defaults; self.transport = transport
    }

    func authenticationClient(configuration: EmbySourceConfiguration, token: String?, deviceID: String) throws -> EmbyAPIClient {
        try EmbyAPIClient(configuration: configuration, token: token, deviceID: deviceID,
                          purpose: .authentication, transport: transport)
    }

    func prepareAuthentication(source: MediaSource, username: String, password: String) async throws -> (EmbyAuthentication, EmbyAccount) {
        guard var config = source.emby else { throw EmbyError.invalidAddress }
        // Authentication must not inherit the previously configured account header.
        config.userID = nil
        let client = try authenticationClient(configuration: config, token: nil, deviceID: deviceID())
        let info = try await client.get("System/Info/Public")
        let serverID = try EmbyAuthenticationValidation.server(info)
        let name = (info["ServerName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if username.isEmpty && password.isEmpty {
            return (.init(serverID: serverID, userID: nil, serverName: name),
                    .init(token: nil, userID: nil, deviceID: deviceID(), customHeaders: config.customHeaders))
        }
        let result = try await client.send("Users/AuthenticateByName", method: "POST", body: EmbyJSON(["Username": username, "Pw": password]))
        let (identity, token) = try EmbyAuthenticationValidation.user(result, serverID: serverID)
        let userID = identity.userID
        return (.init(serverID: serverID, userID: userID, serverName: name),
                .init(token: token, userID: userID, deviceID: deviceID(), customHeaders: config.customHeaders))
    }

    func client(for source: MediaSource) throws -> EmbyAPIClient {
        let record = try BoundEmbyCredentials.capture(source: source, authority: authority, vault: self)
        guard let context = source.operationContext, var config = source.emby else { throw EmbyError.missingAccount }
        config.customHeaders = record.customHeaders
        config.userID = record.binding.identity?.userID
        return try EmbyAPIClient(configuration: config, token: record.token, deviceID: record.deviceID,
                                 operationContext: context, transport: transport)
    }

    @discardableResult
    func verifyConnection(for source: MediaSource, onLatency: (Duration) -> Void = { _ in }) async throws -> String? {
        let client = try client(for: source)
        let start = ContinuousClock.now
        let info = try await client.get("System/Info/Public")
        try source.requireCurrent()
        guard info["Id"] as? String == source.emby?.serverID else { throw EmbyError.invalidResponse }
        onLatency(start.duration(to: .now))
        if let id = source.embyBinding?.identity?.userID {
            let user = try await client.get("Users/\(id)")
            try source.requireCurrent()
            guard user["Id"] as? String == id else { throw EmbyError.authentication }
        }
        return info["ServerName"] as? String
    }

    func customHeaders(for source: MediaSource) -> [String: String] { (try? client(for: source).customHeaders) ?? [:] }
    func logout(source: MediaSource) {
        // Retained immutable slots support recovery; no late logout can delete a new slot.
        authority.invalidate(source.id)
    }
    func remove(sourceID: UUID) { authority.invalidate(sourceID) }

    func restore(_ sources: [MediaSource]) -> [MediaSource] {
        sources.map { source in
            source.kind == .emby ? BoundEmbyCredentials.restore(source: source, authority: authority, vault: self) : source
        }
    }

    func read(slot: String) throws -> EmbyCredentialRecord? { try vault.read(slot: slot) }
    func add(_ credential: EmbyCredentialRecord) throws { try vault.add(credential) }

    private func deviceID() -> String {
        let key = "emby.device.id"
        if let value = defaults.string(forKey: key) { return value }
        let value = UUID().uuidString; defaults.set(value, forKey: key); return value
    }
}

@MainActor
final class EmbyKeychainVault: EmbyCredentialVault {
    private func query(_ slot: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.aholic.vesper.emby",
         kSecAttrAccount as String: slot]
    }
    func read(slot: String) throws -> EmbyCredentialRecord? {
        var request = query(slot); request[kSecReturnData as String] = true; request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = value as? Data else { throw SourceIdentityFailure.storage }
        return try JSONDecoder().decode(EmbyCredentialRecord.self, from: bytes)
    }
    func add(_ credential: EmbyCredentialRecord) throws {
        var request = query(credential.slot)
        request[kSecValueData as String] = try JSONEncoder().encode(credential)
        request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(request as CFDictionary, nil)
        if status == errSecDuplicateItem, try read(slot: credential.slot) == credential { return }
        guard status == errSecSuccess else { throw SourceIdentityFailure.storage }
    }
}
