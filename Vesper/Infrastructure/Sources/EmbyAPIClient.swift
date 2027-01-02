import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Exact logical service scope. No discovery result can create an authorization.
struct EmbyEndpoint: Codable, Hashable, Sendable {
    let scheme: String
    let host: String
    let port: Int
    let servicePath: String

    init(_ address: String) throws {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !raw.contains("\\"),
              raw.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value != 127 }),
              let parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let parsed = parts.url,
              let host = Self.canonicalHost(parsed.host),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? (scheme == "https" ? 443 : 80)) else { throw EmbyError.invalidAddress }
        self.scheme = scheme; self.host = host
        port = parts.port ?? (scheme == "https" ? 443 : 80)
        let path = try Self.checkedPath(parts)
        servicePath = path.hasSuffix("/emby") ? path : path + "/emby"
        // Hostnames require actual connection binding, which this slice does not provide.
        if scheme == "http", !Self.isPrivateLiteral(host) { throw EmbyError.insecureRemoteHTTP }
    }

    var url: URL {
        var parts = URLComponents()
        parts.scheme = scheme; parts.host = host.contains(":") ? "[\(host)]" : host
        parts.port = port == (scheme == "https" ? 443 : 80) ? nil : port
        parts.path = servicePath
        // All fields originate in the throwing parser; decoding is rechecked by matches.
        return parts.url ?? URL(string: "about:blank")!
    }
    func contains(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.scheme?.lowercased() == scheme, Self.canonicalHost(url.host) == host,
              (parts.port ?? (scheme == "https" ? 443 : 80)) == port,
              let path = try? Self.checkedPath(parts) else { return false }
        return path == servicePath || path.hasPrefix(servicePath + "/")
    }
    fileprivate static func checkedPath(_ parts: URLComponents) throws -> String {
        let encoded = parts.percentEncodedPath.lowercased()
        guard !encoded.contains("%2f"), !encoded.contains("%5c"), !encoded.contains("%25"),
              !parts.path.contains("\\"), !parts.path.contains("//"),
              parts.path.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw EmbyError.invalidAddress }
        return parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty ? "" :
            "/" + parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    private static func canonicalHost(_ input: String?) -> String? {
        guard let input else { return nil }
        let host = input.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty, !host.contains("%"), !host.contains("\\") else { return nil }
        var v4 = in_addr(), v6 = in6_addr()
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if inet_pton(AF_INET, host, &v4) == 1 {
            guard inet_ntop(AF_INET, &v4, &text, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: text)
        }
        if inet_pton(AF_INET6, host, &v6) == 1 {
            guard inet_ntop(AF_INET6, &v6, &text, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: text)
        }
        // Reject ambiguous numeric forms rather than interpreting them as DNS names.
        guard !host.contains(":"), !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
        return host
    }
    static func isPrivateLiteral(_ input: String) -> Bool {
        let host = input.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let b = withUnsafeBytes(of: v4) { Array($0) }
            return b[0] == 10 || b[0] == 127 || b[0] == 192 && b[1] == 168
                || b[0] == 172 && (16...31).contains(b[1]) || b[0] == 169 && b[1] == 254
        }
        guard inet_pton(AF_INET6, host, &v6) == 1 else { return false }
        let b = withUnsafeBytes(of: v6) { Array($0) }
        if b.prefix(15).allSatisfy({ $0 == 0 }) && b[15] == 1 { return true }
        return b[0] & 0xfe == 0xfc || b[0] == 0xfe && b[1] & 0xc0 == 0x80
    }
}

/// One active endpoint is granted at a time. Returning to a candidate requires consent again.
struct EmbyRouteAuthorization: Codable, Equatable, Sendable {
    var version = 1
    var id = UUID()
    let endpoint: EmbyEndpoint
    let serverID: String
    let namespace: String
    func matches(_ configuration: EmbySourceConfiguration, binding: EmbySourceBinding) -> Bool {
        version == 1 && endpoint == (try? EmbyEndpoint(configuration.serverAddress))
            && serverID == configuration.serverID && namespace == binding.namespace
    }
}

/// An explicit UI action captures the displayed endpoint and the separately allowed proxy input.
struct EmbyEndpointConsent: Sendable {
    let endpoint: EmbyEndpoint
    let proxyHeaders: [String: String]
    let expectedActivation: UUID?
    let attempt: EmbyRouteAttempt
    init(address: String, expectedActivation: UUID? = nil, proxyHeaders: [String: String] = [:],
         attempt: EmbyRouteAttempt = EmbyRouteAttempt()) throws {
        endpoint = try EmbyEndpoint(address); self.proxyHeaders = proxyHeaders; self.expectedActivation = expectedActivation
        self.attempt = attempt
    }
}

struct EmbySourceConfiguration: Codable, Equatable, Sendable {
    var title: String
    var note: String
    var serverAddress: String
    var username: String
    var serverID: String? = nil
    var userID: String? = nil
    var customHeaders: [String: String] = [:]
    // Optional fields keep configurations created by older builds decodable.
    var alternateAddresses: [String]? = nil
    var primaryRouteAddress: String? = nil
    var alternateRouteNames: [String: String]? = nil
    var serverRouteAddresses: [String]? = nil
    var routeAuthorization: EmbyRouteAuthorization? = nil

    var primaryRoute: String { primaryRouteAddress ?? serverAddress }

    var backupRoutes: [String] {
        let addresses = EmbyRouteOptions.unique((alternateAddresses ?? []) + [serverAddress])
            .filter { EmbyRouteOptions.key($0) != EmbyRouteOptions.key(primaryRoute) }
        let serverKeys = Set((serverRouteAddresses ?? []).map(EmbyRouteOptions.key))
        let manual = addresses.filter { !serverKeys.contains(EmbyRouteOptions.key($0)) }
        let available = Set(addresses.map(EmbyRouteOptions.key))
        let server = EmbyRouteOptions.unique(serverRouteAddresses ?? [])
            .filter { available.contains(EmbyRouteOptions.key($0)) }
        return manual + server
    }
    var syncPlaybackProgress: Bool? = nil
    var syncWatchedState: Bool? = nil
    var allowServerTranscoding: Bool? = nil
    var fetchAlternateAddresses: Bool? = nil
    var iconData: Data? = nil
    var strmDirectPlayback: Bool? = nil

    mutating func replaceServerRoutes(_ routes: [EmbyServerRoute]) {
        // Discovery can only add candidates. In particular a matching label cannot move active.
        mergeServerRoutes(routes)
    }

    mutating func mergeServerRoutes(_ routes: [EmbyServerRoute]) {
        let primaryKey = EmbyRouteOptions.key(primaryRoute)
        let backups = routes.filter { EmbyRouteOptions.key($0.address) != primaryKey }
        let previousServerKeys = Set((serverRouteAddresses ?? []).map(EmbyRouteOptions.key))
        let manual = backupRoutes.filter { !previousServerKeys.contains(EmbyRouteOptions.key($0)) }
        let manualKeys = Set(manual.map(EmbyRouteOptions.key))
        serverRouteAddresses = EmbyRouteOptions.unique((serverRouteAddresses ?? []) + backups.map(\.address))
            .filter { EmbyRouteOptions.key($0) != primaryKey && !manualKeys.contains(EmbyRouteOptions.key($0)) }
        alternateAddresses = EmbyRouteOptions.unique([primaryRoute] + manual + (serverRouteAddresses ?? []))
        var names = alternateRouteNames ?? [:]
        for route in backups {
            let key = EmbyRouteOptions.key(route.address)
            // Keep user-edited labels when refreshing server-provided routes.
            if names[key]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                names[key] = route.name
            }
        }
        alternateRouteNames = names
    }
}

struct EmbyServerRoute: Equatable, Sendable {
    let name: String
    let address: String
}

struct EmbyRouteDraft: Identifiable, Equatable {
    let id: UUID
    var address: String
    var name: String
    var fromServer: Bool

    init(id: UUID = UUID(), address: String = "", name: String = "", fromServer: Bool = false) {
        self.id = id
        self.address = address
        self.name = name
        self.fromServer = fromServer
    }

    var displayName: String {
        if !name.isEmpty { return name }
        return URLComponents(string: address)?.host ?? address
    }
}

enum EmbyRouteOptions {
    static func key(_ address: String) -> String {
        (try? EmbyEndpoint(address).url.absoluteString) ?? "invalid:" + address
    }
    static func unique(_ addresses: [String]) -> [String] {
        var seen = Set<String>()
        return addresses.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert(key($0)).inserted }
    }
}

enum EmbyUserAgentPolicy {
    static let enabledKey = "debug.emby.clientSimulation.enabled"
    static let nameKey = "debug.emby.clientSimulation.name"
    static let versionKey = "debug.emby.clientSimulation.version"
    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
    enum RequestKind: Equatable { case api, image, playback }

    static var defaultValue: String { "Vesper/" + appVersion }
    static var clientName: String {
        let value = UserDefaults.standard.string(forKey: nameKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return UserDefaults.standard.bool(forKey: enabledKey) && isSafe(value) ? value : "Vesper"
    }
    static var clientVersion: String {
        let value = UserDefaults.standard.string(forKey: versionKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return UserDefaults.standard.bool(forKey: enabledKey) && isSafe(value) ? value : appVersion
    }
    static func userAgent(for kind: RequestKind) -> String {
        let base = "\(clientName)/\(clientVersion)"
        #if canImport(UIKit)
        if kind == .image && !UserDefaults.standard.bool(forKey: enabledKey) {
            return "\(base) (iPhone; iOS \(UIDevice.current.systemVersion); Scale/\(String(format: "%.2f", UIScreen.main.scale)))"
        }
        #endif
        return base
    }
    static func defaultValue(for kind: RequestKind) -> String {
        #if canImport(UIKit)
        if kind == .image {
            return "\(defaultValue) (iPhone; iOS \(UIDevice.current.systemVersion); Scale/\(String(format: "%.2f", UIScreen.main.scale)))"
        }
        return defaultValue
        #else
        defaultValue
        #endif
    }
    private static func isSafe(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { $0 >= 32 && $0 != 127 }
    }
}

enum EmbyError: LocalizedError {
    case invalidAddress, invalidResponse, invalidHeader, insecureRemoteHTTP, authentication, forbidden, notFound, server(Int), missingAccount, routeConsentRequired

    var errorDescription: String? {
        switch self {
        case .routeConsentRequired: VesperLocalization.string("请在切换线路中确认此地址可使用当前账号；代理请求头需单独输入并允许。")
        case .invalidAddress: VesperLocalization.string("Emby 服务器地址无效。")
        case .invalidResponse: VesperLocalization.string("Emby 服务器返回的数据无法识别。")
        case .invalidHeader: VesperLocalization.string("自定义 UA 或请求头无效，或试图覆盖 Vesper 管理的认证请求头。")
        case .insecureRemoteHTTP: VesperLocalization.string("HTTP 仅允许私网 IP 地址；主机名请使用 HTTPS 或改用私网 IP。")
        case .authentication: VesperLocalization.string("Emby 登录失败，请检查服务器、用户名和密码。")
        case .forbidden: VesperLocalization.string("当前 Emby 用户没有访问此内容的权限。")
        case .notFound: VesperLocalization.string("Emby 媒体不存在或已被移除。")
        case .server(let status): String(format: VesperLocalization.string("Emby 请求失败（HTTP %d）。"), status)
        case .missingAccount: VesperLocalization.string("Emby 登录状态已失效，请重新登录。")
        }
    }
}

/// JSONSerialization produces immutable value graphs; never expose mutable containers.
struct EmbyJSON: @unchecked Sendable {
    let values: [String: Any]
    init(_ values: [String: Any]) { self.values = values }
    subscript(_ key: String) -> Any? { values[key] }
}

enum EmbyClientPurpose: Sendable { case bound, publicProbe, freshLogin, routeValidation }

/// Non-secret values captured from this client and its actual lease, never a later library value.
struct EmbyTransportCapture: Codable, Sendable {
    let sourceID: UUID?
    let namespace: String?
    let activationID: UUID?
    let credentialRevision: UUID?
    let attemptID: UUID?
    let parentAttemptID: UUID?
    let saveAttemptID: UUID?
    let purpose: String
    let bindingOrigin: String
    init(context: EmbyOperationContext?, attempt: EmbyRouteAttempt?, purpose: EmbyClientPurpose) {
        let binding = context?.binding ?? attempt?.capturedBinding
        sourceID = context?.sourceID ?? attempt?.sourceID
        namespace = binding?.namespace; activationID = binding?.activationID
        credentialRevision = binding?.credentialRevision
        attemptID = attempt?.id; parentAttemptID = attempt?.parentID
        saveAttemptID = attempt?.saveAttemptID
        self.purpose = String(describing: purpose)
        bindingOrigin = context != nil ? "context" : attempt?.capturedBinding != nil ? "attempt-expected" : "none"
    }
}

enum EmbyTransportTrace {
    @TaskLocal static var capture: EmbyTransportCapture?
}

struct EmbyAPIClient: Sendable {
    let operationContext: EmbyOperationContext?
    let purpose: EmbyClientPurpose
    let endpoint: EmbyEndpoint
    let attempt: EmbyRouteAttempt?
    private let routeAuthorization: EmbyRouteAuthorization?
    private let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    func requireCurrent() throws {
        try attempt?.requireCurrent()
        if let operationContext { try operationContext.requireCurrent() }
        if purpose != .bound && operationContext == nil && attempt == nil { throw SourceIdentityFailure.unbound }
        if purpose == .bound {
            guard let operationContext else { throw SourceIdentityFailure.unbound }
            guard let routeAuthorization, routeAuthorization.endpoint == endpoint,
                  routeAuthorization.namespace == operationContext.binding.namespace else { throw EmbyError.routeConsentRequired }
        }
    }
    let baseURL: URL
    let token: String?
    let deviceID: String
    var userAgent: String { EmbyUserAgentPolicy.userAgent(for: .api) }
    let userID: String?
    let customHeaders: [String: String]
    var transportCapture: EmbyTransportCapture {
        .init(context: operationContext, attempt: attempt, purpose: purpose)
    }

    init(configuration: EmbySourceConfiguration, token: String?, deviceID: String, operationContext: EmbyOperationContext? = nil, purpose: EmbyClientPurpose = .bound, attempt: EmbyRouteAttempt? = nil,
         transport: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil) throws {
        self.operationContext = operationContext; self.purpose = purpose; self.attempt = attempt
        routeAuthorization = configuration.routeAuthorization
        let reserved = ["authorization", "x-emby-token", "x-emby-authorization", "host", "content-length", "connection", "transfer-encoding"]
        guard configuration.customHeaders.allSatisfy({ name, value in
            Self.isSafeHeaderName(name) && Self.isSafeHeaderValue(value) && !reserved.contains(name.lowercased())
        }) else { throw EmbyError.invalidHeader }
        let endpoint = try EmbyEndpoint(configuration.serverAddress)
        self.endpoint = endpoint; self.baseURL = endpoint.url
        self.transport = transport ?? { request in
            let admission: @Sendable () throws -> Void = {
                try operationContext?.requireCurrent(); try attempt?.requireCurrent()
                if purpose == .bound && operationContext == nil { throw SourceIdentityFailure.unbound }
            }
            try admission()
            return try await EmbyNetworkSession.shared.data(for: request,
                delegate: EmbyRedirectGuard(endpoint: endpoint, admission: admission))
        }
        if purpose == .bound, let operationContext {
            guard configuration.routeAuthorization?.matches(configuration, binding: operationContext.binding) == true else {
                throw EmbyError.routeConsentRequired
            }
        }
        if purpose == .publicProbe || purpose == .freshLogin {
            guard token == nil, configuration.userID == nil else { throw SourceIdentityFailure.unbound }
        }
        self.token = token
        self.deviceID = deviceID
        self.userID = configuration.userID
        self.customHeaders = configuration.customHeaders.filter {
            let key = $0.key.lowercased()
            return key != "user-agent" && !reserved.contains(key)
        }
    }

    func get(_ path: String, query: [String: String] = [:]) async throws -> EmbyJSON {
        try await send(path, method: "GET", query: query)
    }

    func send(_ path: String, method: String, query: [String: String] = [:], body: EmbyJSON? = nil) async throws -> EmbyJSON {
        try requireCurrent()
        switch purpose {
        case .publicProbe:
            guard path == "System/Info/Public", method == "GET" else { throw SourceIdentityFailure.unbound }
        case .freshLogin:
            guard path == "System/Info/Public" && method == "GET" || path == "Users/AuthenticateByName" && method == "POST" else { throw SourceIdentityFailure.unbound }
        case .routeValidation:
            guard let userID, path == "Users/\(userID)", method == "GET" else { throw SourceIdentityFailure.unbound }
        case .bound:
            guard path != "Users/AuthenticateByName" else { throw SourceIdentityFailure.unbound }
        }
        var url = baseURL
        for component in path.split(separator: "/") { url.appendPathComponent(String(component)) }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw EmbyError.invalidAddress }
        components.queryItems = query.isEmpty ? nil : query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let requestURL = components.url, endpoint.contains(requestURL) else { throw EmbyError.invalidAddress }
        var request = URLRequest(url: requestURL, timeoutInterval: 30)
        request.httpMethod = method
        for (name, value) in requestHeaders(accept: "application/json", kind: .api) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body.values)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        try requireCurrent()
        let (data, response) = try await data(for: request)
        try requireCurrent()
        guard let response = response as? HTTPURLResponse else { throw EmbyError.invalidResponse }
        switch response.statusCode {
        case 200..<300: break
        case 401: throw EmbyError.authentication
        case 403: throw EmbyError.forbidden
        case 404: throw EmbyError.notFound
        default: throw EmbyError.server(response.statusCode)
        }
        if data.isEmpty { return EmbyJSON([:]) }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] { return EmbyJSON(["Items": array]) }
            throw EmbyError.invalidResponse
        }
        return EmbyJSON(object)
    }

    /// The same transport gate is used by JSON and application-owned artwork requests.
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try requireCurrent()
        guard let url = request.url, endpoint.contains(url) else { throw EmbyError.invalidAddress }
        var scoped = request
        if var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            parts.queryItems = parts.queryItems?.filter { !["api_key", "x-emby-token", "access_token", "token"].contains($0.name.lowercased()) }
            scoped.url = parts.url
        }
        let result = try await EmbyTransportTrace.$capture.withValue(transportCapture) {
            try await transport(scoped)
        }
        try requireCurrent()
        return result
    }

    /// Shared API/image identity; transport headers are managed by URLSession.
    func requestHeaders(accept: String, kind: EmbyUserAgentPolicy.RequestKind = .api) -> [String: String] {
        func quoted(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        var identity = [("Client", EmbyUserAgentPolicy.clientName), ("Device", "iPhone"),
                        ("DeviceId", deviceID), ("Version", EmbyUserAgentPolicy.clientVersion)]
        if let userID { identity.insert(("UserId", userID), at: 0) }
        var headers = customHeaders
        headers["User-Agent"] = EmbyUserAgentPolicy.userAgent(for: kind)
        headers["Accept"] = accept
        headers["Accept-Language"] = Locale.preferredLanguages.prefix(5).enumerated().map {
            $0.offset == 0 ? $0.element : "\($0.element);q=\(String(format: "%.1f", 1 - Double($0.offset) * 0.1))"
        }.joined(separator: ",")
        headers["Authorization"] = "Emby " + identity.map { "\($0.0)=\"\(quoted($0.1))\"" }.joined(separator: ", ")
        if let token { headers["X-Emby-Token"] = token }
        return headers
    }

    /// Media URLs carry the Emby token; retain any explicit proxy authentication headers.
    func playbackHeaders() -> [String: String] {
        var headers = customHeaders
        headers["User-Agent"] = EmbyUserAgentPolicy.userAgent(for: .playback)
        return headers
    }

    func imageURL(itemID: String, tag: String?, width: Int = 640, type: String = "Primary", index: Int? = nil) -> URL? {
        var url = baseURL.appendingPathComponent("Items").appendingPathComponent(itemID).appendingPathComponent("Images").appendingPathComponent(type)
        if let index { url.appendPathComponent(String(index)) }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "maxWidth", value: String(width))]
        if let tag { components?.queryItems?.append(URLQueryItem(name: "tag", value: tag)) }
        components?.queryItems?.append(URLQueryItem(name: "quality", value: "90"))
        url = components?.url ?? url
        return url
    }

    func delete(_ path: String, query: [String: String]) async throws {
        _ = try await send(path, method: "DELETE", query: query)
    }

    func mediaURL(_ path: String, query: [String: String] = [:], includeToken: Bool = true) throws -> URL {
        try requireCurrent()
        var url = baseURL
        for component in path.split(separator: "/") { url.appendPathComponent(String(component)) }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw EmbyError.invalidAddress }
        parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        if includeToken, let token { parts.queryItems?.append(URLQueryItem(name: "api_key", value: token)) }
        guard let result = parts.url, endpoint.contains(result) else { throw EmbyError.invalidAddress }
        return try addingToken(to: result, includeToken: includeToken)
    }

    func resolveMediaURL(_ path: String, includeToken: Bool = false) throws -> URL {
        try requireCurrent()
        guard let parsed = URLComponents(string: path),
              (try? EmbyEndpoint.checkedPath(parsed)) != nil, parsed.user == nil, parsed.password == nil else { throw EmbyError.invalidAddress }
        if parsed.host != nil, parsed.scheme == nil { throw EmbyError.invalidAddress }
        if parsed.scheme != nil {
            guard let url = parsed.url, sameOrigin(url) else { throw EmbyError.invalidAddress }
            return try addingToken(to: url, includeToken: includeToken)
        }
        // Server routes are rooted at /emby, even behind a reverse-proxy prefix.
        // Preserve the configured prefix rather than resolving against host root.
        var relative = parsed.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let basePath = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if relative.hasPrefix(basePath + "/") { relative.removeFirst(basePath.count + 1) }
        else if relative.hasPrefix("emby/") { relative.removeFirst(5) }
        var url = baseURL
        for component in relative.split(separator: "/") { url.appendPathComponent(String(component)) }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw EmbyError.invalidAddress }
        parts.queryItems = parsed.queryItems
        guard let result = parts.url, endpoint.contains(result) else { throw EmbyError.invalidAddress }
        return try addingToken(to: result, includeToken: includeToken)
    }

    func sameOrigin(_ url: URL) -> Bool { endpoint.contains(url) }

    static func redacted(_ message: String) -> String {
        message.replacingOccurrences(of: #"(?i)((?:api_key|x-emby-token|access_token)=)[^&\s\"<>]+"#,
                                     with: "$1[redacted]", options: .regularExpression)
    }

    private func addingToken(to url: URL, includeToken: Bool) throws -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw EmbyError.invalidAddress }
        try requireCurrent()
        var query = parts.queryItems ?? []
        query.removeAll { ["api_key", "x-emby-token", "access_token", "token"].contains($0.name.lowercased()) }
        if includeToken, let token {
            query.append(URLQueryItem(name: "api_key", value: token))
        }
        parts.queryItems = query
        guard let result = parts.url, endpoint.contains(result) else { throw EmbyError.invalidAddress }
        return result
    }

    private static func isSafeHeaderName(_ value: String) -> Bool {
        let allowed = Set("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)
        return !value.isEmpty && value.utf8.allSatisfy { allowed.contains($0) }
    }
    private static func isSafeHeaderValue(_ value: String) -> Bool {
        value.utf8.allSatisfy { $0 == 9 || ($0 >= 32 && $0 != 127) }
    }
}

/// Never forward account credentials or custom headers to a redirected origin.
final class EmbyNetworkSession: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared: URLSession = {
        let configuration = URLSessionConfiguration.default
        // Vesper manages metadata and artwork explicitly so they can be cleared by category.
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: EmbyNetworkSession(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url, let target = request.url,
              original.scheme?.lowercased() == target.scheme?.lowercased(),
              original.host?.lowercased() == target.host?.lowercased(),
              (original.port ?? (original.scheme == "https" ? 443 : 80)) == (target.port ?? (target.scheme == "https" ? 443 : 80)) else {
            completionHandler(nil); return
        }
        completionHandler(request)
    }
}


/// Per-task redirect decisions retain the original scope and retirement check.
private final class EmbyRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    let endpoint: EmbyEndpoint
    let admission: @Sendable () throws -> Void
    init(endpoint: EmbyEndpoint, admission: @escaping @Sendable () throws -> Void) {
        self.endpoint = endpoint; self.admission = admission
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        do {
            try admission()
            guard let target = request.url, endpoint.contains(target),
                  ["GET", "HEAD"].contains(task.originalRequest?.httpMethod ?? "GET"),
                  let parts = URLComponents(url: target, resolvingAgainstBaseURL: false),
                  !(parts.queryItems ?? []).contains(where: { ["api_key", "x-emby-token", "access_token", "token"].contains($0.name.lowercased()) }) else {
                completionHandler(nil); return
            }
            completionHandler(request)
        } catch { completionHandler(nil) }
    }
}
