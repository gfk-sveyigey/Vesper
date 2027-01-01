import Foundation

extension SourceIdentityChecks {
    @MainActor static func runRouteAuthorizationChecks() async throws {
        let groups: [(String, @MainActor () async throws -> Void)] = [
            ("route exact endpoint and strict IP classification", routeEndpointChecks),
            ("route malicious discovery and same label remain candidates", routeDiscoveryChecks),
            ("route explicit consent and two phase account validation", routeConsentChecks),
            ("route server/user mismatch retains active and secrets", routeMismatchChecks),
            ("route late public validation cannot send account credentials", routeLatePublicChecks),
            ("route late user validation and ABA cannot commit", routeABAChecks),
            ("route storage faults and cold exact reconstruction", routeStorageChecks),
            ("route legacy raw bytes and single endpoint recovery", routeLegacyChecks),
            ("route fresh login consent failure and guest compatibility", routeLoginChecks),
        ]
        for (name, run) in groups {
            FileHandle.standardOutput.write(Data(("RUN " + name + "\n").utf8))
            do { try await run() }
            catch {
                FileHandle.standardError.write(Data(("FAIL " + name + ": " + String(describing: error) + "\n").utf8))
                throw error
            }
            FileHandle.standardOutput.write(Data(("PASS " + name + "\n").utf8))
        }
        FileHandle.standardOutput.write(Data("ROUTE_AUTHORIZATION_BEHAVIORS passed=9 failed=0 skipped=0\n".utf8))
    }

    @MainActor static func routeEndpointChecks() async throws {
        let a = try EmbyEndpoint("https://EXAMPLE.com:443/proxy/emby/")
        try check(a == (try EmbyEndpoint("https://example.com/proxy")), "Canonical host, default port and service suffix")
        for address in ["http://10.1.2.3/p", "http://127.0.0.1", "http://192.168.1.2", "http://172.16.0.1", "http://[::1]", "http://[fd12::1]"] {
            _ = try EmbyEndpoint(address)
        }
        for address in ["http://fc-evil.example", "http://fd.attacker.invalid", "http://public.local", "http://10.1.bad.2.3", "http://127.1", "http://8.8.8.8", "http://[2001:4860::8888]", "https://user:pw@example.com", "https://example.com/p?token=x", "https://example.com/p#x", "https://example.com/p/%2e%2e/other", "https://example.com/p/%252e", "https://example.com/p%2fother"] {
            try fails { _ = try EmbyEndpoint(address) }
        }
        try check(a.contains(URL(string: "https://example.com/proxy/emby/Items/1")!), "Valid proxy prefix scope")
        for address in ["https://example.com/other/emby/x", "https://example.com/proxy/emby-other/x", "https://example.com:444/proxy/emby/x", "https://other.invalid/proxy/emby/x", "https://example.com/proxy/emby/%2e%2e/x"] {
            try check(!a.contains(URL(string: address)!), "Target cannot leave exact endpoint/prefix")
        }
    }

    @MainActor static func routeDiscoveryChecks() async throws {
        let f = IdentityIntegrationFixture(); defer { f.close() }
        let a = try await f.save()
        let primary = a.emby!.serverAddress
        try f.library.updateEmbyRoutes(a.id, routes: [.init(address: primary), .init(address: "https://s1-backup.fixture.invalid", name: "LAN")])
        let backup = "https://s1-backup.fixture.invalid"
        try await f.library.switchEmbyRoute(a.id, address: backup, consent: .init(address: backup, expectedActivation: f.library.sources[0].embyBinding?.activationID))
        let active = f.library.sources[0], grant = active.emby!.routeAuthorization
        f.http.routes = [["name": "LAN", "url": "https://evil.fixture.invalid"], ["name": "Fake S1", "url": "https://s1-lookalike.fixture.invalid"]]
        let before = f.http.requests.count
        try await f.library.refreshEmbyRoutes(a.id)
        let current = f.library.sources[0]
        try check(current.emby?.serverAddress == active.emby?.serverAddress && current.emby?.routeAuthorization == grant,
                  "Server same-label replacement cannot change selected endpoint or grant")
        try check(current.emby!.backupRoutes.contains("https://evil.fixture.invalid"), "Advertisement remains available as a candidate")
        try check(f.http.requests.dropFirst(before).allSatisfy { $0.url?.host == "s1-backup.fixture.invalid" }, "Discovery never probes candidates")
        var forged = current; forged.emby?.serverAddress = "https://evil.fixture.invalid"
        try fails { _ = try f.accounts.client(for: forged) }
        try check(!f.http.requests.contains { $0.url?.host == "evil.fixture.invalid" }, "Unauthorized candidate receives zero requests, including secrets")
        // A delayed discovery response cannot overwrite a newer selected route.
        let gate = Gate(); f.http.domainsGate = gate
        let delayed = Task { try await f.library.refreshEmbyRoutes(a.id) }
        await gate.waitForEntry()
        try await f.library.switchEmbyRoute(a.id, address: primary, consent: .init(address: primary, expectedActivation: f.library.sources[0].embyBinding?.activationID))
        let committed = try SourceSnapshotStorage(storage: f.storage).load()
        gate.open()
        if case .success = await delayed.result { throw CheckFailure.assertion("Retired discovery was accepted") }
        try check(try SourceSnapshotStorage(storage: f.storage).load() == committed, "Late discovery preserves latest commit")
    }

    @MainActor static func routeConsentChecks() async throws {
        let f = IdentityIntegrationFixture(); defer { f.close() }
        let a = try await f.save(), target = "https://s1-backup.fixture.invalid/prefix"
        let before = f.http.requests.count
        do { try await f.library.switchEmbyRoute(a.id, address: target); throw CheckFailure.assertion("Consent absent") }
        catch EmbyError.routeConsentRequired { }
        try check(f.http.requests.count == before, "Same public identity without consent cannot trigger a request")
        let oldClient = try f.accounts.client(for: a)
        let oldConsent = try EmbyEndpointConsent(address: target, expectedActivation: a.embyBinding?.activationID)
        try await f.library.switchEmbyRoute(a.id, address: target, consent: .init(address: target, expectedActivation: f.library.sources[0].embyBinding?.activationID, proxyHeaders: ["X-New-Proxy": "new-proxy-only"]))
        let b = f.library.sources[0], requests = f.http.requests.dropFirst(before).filter { $0.url?.host == "s1-backup.fixture.invalid" }
        try check(requests.count >= 2 && requests.first?.url?.path == "/prefix/emby/System/Info/Public", "Public info is first at displayed endpoint")
        let publicRequest = requests.first!
        try check(publicRequest.value(forHTTPHeaderField: "X-Emby-Token") == nil
            && publicRequest.value(forHTTPHeaderField: "Authorization")?.contains("UserId=") != true
            && publicRequest.value(forHTTPHeaderField: "X-Fixture") == nil
            && publicRequest.value(forHTTPHeaderField: "X-New-Proxy") == "new-proxy-only", "Probe has only separately consented proxy input")
        let user = requests.first { $0.url?.path == "/prefix/emby/Users/U1" }!
        try check(user.value(forHTTPHeaderField: "X-Emby-Token") == oldClient.token && user.value(forHTTPHeaderField: "X-Fixture") == nil,
                  "Only captured account token reaches user validation, never old endpoint proxy headers")
        try check(!a.isAccessCurrent && b.embyBinding?.activationID != a.embyBinding?.activationID
            && b.embyBinding?.credentialRevision != a.embyBinding?.credentialRevision && b.recordNamespace == a.recordNamespace,
                  "Successful saved switch rotates both revisions and keeps data identity")
        let staleActionCount = f.http.requests.count
        do { try await f.library.switchEmbyRoute(b.id, address: target, consent: oldConsent); throw CheckFailure.assertion("Old UI account consent was upgraded") }
        catch SourceIdentityFailure.stale { }
        try check(f.http.requests.count == staleActionCount, "Consent captured for a retired account activation cannot be reused")
        let client = try f.accounts.client(for: b)
        try fails { _ = try client.resolveMediaURL("https://s1-backup.fixture.invalid/other/stream", includeToken: true) }
        let media = try client.resolveMediaURL("/emby/Videos/1/stream?api_key=untrusted&access_token=untrusted", includeToken: true)
        let query = URLComponents(url: media, resolvingAgainstBaseURL: false)!.queryItems!
        try check(query.filter { $0.name == "api_key" }.map(\.value) == [oldClient.token] && !query.contains { $0.value == "untrusted" }, "Returned authentication query is rebuilt from this grant")
        let count = f.http.requests.count
        do { _ = try await oldClient.get("IdentityProbe"); throw CheckFailure.assertion("Retired client sent") } catch SourceIdentityFailure.stale { }
        try check(f.http.requests.count == count, "Retirement rejects new app admission")
    }

    @MainActor static func routeMismatchChecks() async throws {
        let f = IdentityIntegrationFixture(); defer { f.close() }
        let a = try await f.save(), original = try SourceSnapshotStorage(storage: f.storage).load()
        for target in ["https://s2.fixture.invalid", "https://s1-denied.fixture.invalid"] {
            f.http.rejectedUserHosts.insert("s1-denied.fixture.invalid")
            do { try await f.library.switchEmbyRoute(a.id, address: target, consent: .init(address: target, expectedActivation: f.library.sources[0].embyBinding?.activationID)); throw CheckFailure.assertion("Mismatched identity accepted") }
            catch EmbyError.invalidResponse { } catch EmbyError.authentication { }
            try check(f.library.sources[0].embyBinding == a.embyBinding && a.isAccessCurrent
                && (try SourceSnapshotStorage(storage: f.storage).load()) == original, "Failed validation keeps old active and snapshot")
        }
        let wrongServer = f.http.requests.filter { $0.url?.host == "s2.fixture.invalid" }
        try check(wrongServer.count == 1 && wrongServer[0].value(forHTTPHeaderField: "X-Emby-Token") == nil
            && wrongServer[0].value(forHTTPHeaderField: "X-Fixture") == nil, "Mismatched server gets no captured secrets")
    }

    @MainActor static func routeLatePublicChecks() async throws {
        for aba in [false, true] {
            let f = IdentityIntegrationFixture(); defer { f.close() }
            let a = try await f.save(), gate = Gate(), target = "https://s1-late.fixture.invalid"
            f.http.publicGate = gate
            let late = Task { try await f.library.switchEmbyRoute(a.id, address: target, consent: .init(address: target, expectedActivation: f.library.sources[0].embyBinding?.activationID)) }
            await gate.waitForEntry()
            _ = try await f.save("S1", "U2")
            if aba { _ = try await f.save(password: "current-A") }
            let committed = try SourceSnapshotStorage(storage: f.storage).load()
            gate.open()
            if case .success = await late.result { throw CheckFailure.assertion("Stale public validation committed") }
            let sent = f.http.requests.filter { $0.url?.host == "s1-late.fixture.invalid" }
            try check(sent.count == 1 && sent[0].value(forHTTPHeaderField: "X-Emby-Token") == nil
                && (try SourceSnapshotStorage(storage: f.storage).load()) == committed, "Ignored cancellation and ABA cannot admit token after stale public response")
        }
    }

    @MainActor static func routeABAChecks() async throws {
        let f = IdentityIntegrationFixture(); defer { f.close() }
        let a = try await f.save(), gate = Gate(), target = "https://s1-late.fixture.invalid"
        f.http.userGate = gate
        let late = Task { try await f.library.switchEmbyRoute(a.id, address: target, consent: .init(address: target, expectedActivation: f.library.sources[0].embyBinding?.activationID)) }
        await gate.waitForEntry()
        try await f.library.switchEmbyRoute(a.id, address: "https://s1-b.fixture.invalid", consent: .init(address: "https://s1-b.fixture.invalid", expectedActivation: f.library.sources[0].embyBinding?.activationID))
        try await f.library.switchEmbyRoute(a.id, address: a.emby!.serverAddress, consent: .init(address: a.emby!.serverAddress, expectedActivation: f.library.sources[0].embyBinding?.activationID))
        let current = f.library.sources[0], committed = try SourceSnapshotStorage(storage: f.storage).load()
        gate.open()
        if case .success = await late.result { throw CheckFailure.assertion("Stale user validation committed") }
        try check(f.library.sources[0].embyBinding == current.embyBinding && !a.isAccessCurrent
            && (try SourceSnapshotStorage(storage: f.storage).load()) == committed, "A1 to B to A2 never revives A1 validation")
    }

    @MainActor static func routeStorageChecks() async throws {
        for fault in ["slot", "before", "after", "uncertain"] {
            let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
            let a = try await f.save(), raw = values.values[SourceSnapshotStorage.key], target = "https://s1-backup.fixture.invalid"
            var unreadable = false
            if fault == "slot" { f.vault.failAdd = true }
            if fault == "before" { values.beforeWrite = { key, _ in if key == SourceSnapshotStorage.key { throw CheckFailure.injected } } }
            if fault == "after" || fault == "uncertain" {
                values.afterWrite = { key, _ in if key == SourceSnapshotStorage.key { unreadable = fault == "uncertain"; throw CheckFailure.injected } }
                values.beforeRead = { key in if key == SourceSnapshotStorage.key && unreadable { throw CheckFailure.injected } }
            }
            let outcome = await Task { try await f.library.switchEmbyRoute(a.id, address: target, consent: .init(address: target, expectedActivation: f.library.sources[0].embyBinding?.activationID)) }.result
            if fault == "after" { try outcome.get(); try check(!a.isAccessCurrent, "Complete readback succeeds despite postwrite error") }
            else {
                if case .success = outcome { throw CheckFailure.assertion("Fault was accepted: " + fault) }
                if fault == "uncertain" { try check(f.library.storageFailed && !a.isAccessCurrent, "Unknown result retires network capability") }
                else { try check(a.isAccessCurrent && values.values[SourceSnapshotStorage.key] == raw, "Precommit failure keeps exact old active") }
            }
            unreadable = false; values.beforeRead = nil; values.beforeWrite = nil; values.afterWrite = nil; f.vault.failAdd = false
            f.restart()
            let restored = f.library.sources[0], client = try f.accounts.client(for: restored)
            let expected = ["after", "uncertain"].contains(fault) ? "s1-backup.fixture.invalid" : "s1.fixture.invalid"
            try check(client.baseURL.host == expected && restored.isAccessCurrent, "Cold reconstruction selects only the complete committed exact endpoint/slot")
        }
    }

    @MainActor static func routeLegacyChecks() async throws {
        let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
        let a = try await f.save()
        var old = try SourceSnapshotStorage(storage: values).load()!
        old.routeMigrationDigest = nil; old.sources[0].emby?.routeAuthorization = nil
        old.sources[0].emby?.alternateAddresses = ["https://s1-candidate.fixture.invalid"]
        let raw = try JSONEncoder().encode(old), slot = f.vault.records
        values.values[SourceSnapshotStorage.key] = raw
        let count = f.http.requests.count
        f.restart()
        let legacy = f.library.sources[0]
        try fails { _ = try f.accounts.client(for: legacy) }
        await Task.yield()
        try check(f.http.requests.count == count && f.vault.records == slot && values.values[SourceSnapshotStorage.key] == raw,
                  "Legacy cold reconstruction preserves slots/raw bytes and cannot request candidates")
        values.beforeWrite = { key, _ in if key == SourceSnapshotStorage.routeOriginalKey { throw CheckFailure.injected } }
        do { try await f.library.switchEmbyRoute(a.id, address: a.emby!.serverAddress, consent: .init(address: a.emby!.serverAddress, expectedActivation: f.library.sources[0].embyBinding?.activationID)); throw CheckFailure.assertion("Backup failure allowed commit") }
        catch SourceIdentityFailure.storage { }
        try check(values.values[SourceSnapshotStorage.key] == raw && legacy.isAccessCurrent, "Backup fault preserves original configuration")
        values.beforeWrite = nil
        try await f.library.switchEmbyRoute(a.id, address: a.emby!.serverAddress, consent: .init(address: a.emby!.serverAddress, expectedActivation: f.library.sources[0].embyBinding?.activationID))
        let backup = try JSONSerialization.jsonObject(with: values.values[SourceSnapshotStorage.routeOriginalKey]!) as! [String: Any]
        try check(Data(base64Encoded: backup["bytes"] as! String) == raw, "Route migration retains original byte sequence")
        var candidate = f.library.sources[0]; candidate.emby?.serverAddress = "https://s1-candidate.fixture.invalid"
        try fails { _ = try f.accounts.client(for: candidate) }
        f.restart()
        _ = try f.accounts.client(for: f.library.sources[0])
        try check(f.library.sources[0].recordNamespace == a.recordNamespace, "Single explicit legacy endpoint restores stable personal identity")
    }

    @MainActor static func routeLoginChecks() async throws {
        let f = IdentityIntegrationFixture(); defer { f.close() }
        let config = f.configuration()
        do { try await f.library.saveEmby(nil, configuration: config, password: "explicit-password"); throw CheckFailure.assertion("Login consent absent") }
        catch EmbyError.routeConsentRequired { }
        try check(f.http.requests.isEmpty, "Fresh login requires exact displayed endpoint permission")
        f.http.missingAuthentication = true
        do { _ = try await f.save(password: "explicit-password"); throw CheckFailure.assertion("Bad login accepted") }
        catch EmbyError.authentication { }
        try check(f.library.sources.isEmpty, "Failed password never creates a guest")
        f.http.missingAuthentication = false
        let guest = try await f.save("S1", "", password: ""), nonce = guest.embyBinding?.guestID
        try await f.library.switchEmbyRoute(guest.id, address: "http://127.0.0.1:4321/proxy", consent: .init(address: "http://127.0.0.1:4321/proxy", expectedActivation: f.library.sources[0].embyBinding?.activationID))
        let current = f.library.sources[0], client = try f.accounts.client(for: current)
        try check(current.embyBinding?.guestID == nonce && !current.hasPersonalIdentity && client.token == nil
            && client.baseURL.path == "/proxy/emby", "Explicit guest switching retains nonce and supports private literal HTTP/proxy prefix")
    }
}
