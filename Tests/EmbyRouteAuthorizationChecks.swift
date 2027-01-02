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
        f.traceRequestsOnClose = true
        let a = try await IdentityRequestTrace.$phase.withValue("discovery/setup-primary") { try await f.save() }
        await f.http.waitForResponse(phase: "discovery/setup-primary", path: "/emby/Users/U1/Views")
        await f.http.waitForResponse(phase: "discovery/setup-primary", path: "/emby/Users/U1/Items/Resume")
        let primary = a.emby!.serverAddress
        try f.library.updateEmbyRoutes(a.id, routes: [.init(address: primary), .init(address: "https://s1-backup.fixture.invalid", name: "LAN")])
        let admitted = Gate(), received = Gate(), backgroundPhase = "discovery/authorized-primary-reload"
        f.http.delayedDelivery = (backgroundPhase, admitted, received)
        IdentityRequestTrace.$phase.withValue(backgroundPhase) { f.library.reload() }
        await admitted.waitForEntry()
        await f.http.waitForResponse(phase: backgroundPhase, path: "/emby/Users/U1/Items/Resume")
        let background = f.transportLog.events.first { $0.phase == backgroundPhase && $0.request.url?.path.hasSuffix("/Views") == true }!
        let capturedClient = try f.accounts.client(for: a)
        try check(background.request.url?.host == "s1.fixture.invalid" && background.request.httpMethod == "GET"
            && background.request.value(forHTTPHeaderField: "X-Emby-Token") == capturedClient.token,
                  "Controlled background request captures the authorized primary before switching")
        let backup = "https://s1-backup.fixture.invalid"
        try await IdentityRequestTrace.$phase.withValue("discovery/explicit-backup-authorization") {
            try await f.library.switchEmbyRoute(a.id, address: backup, consent: .init(address: backup, expectedActivation: f.library.sources[0].embyBinding?.activationID))
        }
        let active = f.library.sources[0], grant = active.emby!.routeAuthorization
        f.http.routes = [["name": "LAN", "url": "https://evil.fixture.invalid"], ["name": "Fake S1", "url": "https://s1-lookalike.fixture.invalid"]]
        let before = f.http.requests.count
        let transportBoundary = f.transportLog.events.count
        admitted.open(); await received.hold()
        try check(f.http.requests.dropFirst(before).contains { $0.url?.host == "s1.fixture.invalid" },
                  "Already admitted primary I/O deterministically arrives in the old unscoped discovery window")
        let receivedBoundary = f.http.receivedEvents.count, discoveryPhase = "discovery/refresh-backup"
        try await IdentityRequestTrace.$phase.withValue(discoveryPhase) { try await f.library.refreshEmbyRoutes(a.id) }
        let current = f.library.sources[0]
        try check(current.emby?.serverAddress == active.emby?.serverAddress && current.emby?.routeAuthorization == grant,
                  "Server same-label replacement cannot change selected endpoint or grant")
        try check(current.emby!.backupRoutes.contains("https://evil.fixture.invalid"), "Advertisement remains available as a candidate")
        let discoveryRequests = f.transportLog.events.filter { $0.phase == discoveryPhase }.map(\.request)
        try check(discoveryRequests.map { $0.url!.path } == ["/emby/System/Info/Public", "/emby/Users/U1", "/emby/System/Ext/ServerDomains"]
            && discoveryRequests.allSatisfy { $0.httpMethod == "GET" }, "Production discovery performs only its three expected GET stages")
        try check(discoveryRequests.allSatisfy { $0.url?.host == "s1-backup.fixture.invalid" }, "Discovery never probes candidates")
        try check(f.http.receivedEvents.dropFirst(receivedBoundary).filter { $0.phase == discoveryPhase }
            .allSatisfy { $0.request.url?.host == "s1-backup.fixture.invalid" }, "Discovery sinks remain on the authorized active endpoint")
        try check(f.transportLog.events.dropFirst(transportBoundary).allSatisfy { $0.request.url?.host == "s1-backup.fixture.invalid" },
                  "Retired primary admits no new transport calls while its old I/O finishes")
        var forged = current; forged.emby?.serverAddress = "https://evil.fixture.invalid"
        try fails { _ = try f.accounts.client(for: forged) }
        try check(!f.http.requests.contains { $0.url?.host == "evil.fixture.invalid" }, "Unauthorized candidate receives zero requests, including secrets")
        try check(!f.transportLog.events.contains { ["evil.fixture.invalid", "s1-lookalike.fixture.invalid"].contains($0.request.url?.host ?? "") },
                  "Unfiltered transport ledger contains zero attempts to either unauthorized advertised candidate")
        let evidence: [String: Any] = [
            "heldRequestID": background.id.uuidString, "heldMethod": background.request.httpMethod ?? "GET",
            "heldURL": background.request.url!.absoluteString, "transportBoundary": transportBoundary,
            "heldSequence": background.sequence, "oldUnscopedWindowIncludesPrimary": true,
            "discoveryPhase": discoveryPhase, "discoveryRequests": discoveryRequests.count,
            "candidateTransportAttempts": 0
        ]
        var evidenceBytes = Data("DISCOVERY_INTERLEAVING ".utf8)
        evidenceBytes.append(try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys])); evidenceBytes.append(10)
        FileHandle.standardOutput.write(evidenceBytes)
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
        let a = try await f.settledSave(), target = "https://s1-backup.fixture.invalid/prefix"
        let noConsent = f.admissionBoundary("consent-absent"), before = f.http.requests.count
        do { try await f.library.switchEmbyRoute(a.id, address: target); throw CheckFailure.assertion("Consent absent") }
        catch EmbyError.routeConsentRequired { }
        try check(f.http.requests.count == before, "Same public identity without consent cannot trigger a request")
        try f.assertNoNewAdmission(noConsent, "Absent consent is rejected before transport")
        let oldClient = try f.accounts.client(for: a)
        let admitted = Gate(), delivered = Gate(), heldPhase = "consent/primary-admitted-before-switch"
        f.http.delayedDelivery = (heldPhase, admitted, delivered)
        IdentityRequestTrace.$phase.withValue(heldPhase) { f.library.reload() }
        await admitted.waitForEntry()
        await f.http.waitForResponse(phase: heldPhase, path: "/emby/Users/U1/Items/Resume")
        let held = f.transportLog.events.first { $0.phase == heldPhase && $0.request.url?.path.hasSuffix("/Views") == true }!
        try check(held.capture?.sourceID == a.id && held.capture?.namespace == a.recordNamespace
            && held.capture?.activationID == a.embyBinding?.activationID && held.capture?.credentialRevision == a.embyBinding?.credentialRevision,
                  "Held request contains the actual old client's immutable production capture")
        let oldConsent = try EmbyEndpointConsent(address: target, expectedActivation: a.embyBinding?.activationID)
        let switchPhase = "consent/explicit-backup"
        let consent = try EmbyEndpointConsent(address: target, expectedActivation: a.embyBinding?.activationID, proxyHeaders: ["X-New-Proxy": "new-proxy-only"])
        try await IdentityRequestTrace.$phase.withValue(switchPhase) {
            try await f.library.switchEmbyRoute(a.id, address: target, consent: consent)
        }
        await f.http.waitForResponse(phase: switchPhase, path: "/prefix/emby/Users/U1/Views")
        await f.http.waitForResponse(phase: switchPhase, path: "/prefix/emby/Users/U1/Items/Resume")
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
        let validation = f.transportLog.events.filter { $0.phase == switchPhase && ["publicProbe", "routeValidation"].contains($0.capture?.purpose ?? "") }
        try check(validation.count == 2 && validation[0].capture?.sourceID == a.id
            && validation[0].capture?.activationID == a.embyBinding?.activationID
            && validation[0].capture?.attemptID != nil && validation[0].capture?.saveAttemptID != nil
            && validation[0].capture?.attemptID == validation[1].capture?.attemptID
            && validation[0].capture?.saveAttemptID == validation[1].capture?.saveAttemptID
            && validation.allSatisfy { $0.capture?.parentAttemptID == consent.attempt.id },
                  "PublicInfo and Users carry the actual same child lease/save ticket and explicit parent attempt")
        try check(!a.isAccessCurrent && b.embyBinding?.activationID != a.embyBinding?.activationID
            && b.embyBinding?.credentialRevision != a.embyBinding?.credentialRevision && b.recordNamespace == a.recordNamespace,
                  "Successful saved switch rotates both revisions and keeps data identity")
        let staleBoundary = f.admissionBoundary("stale-consent", client: oldClient), staleActionCount = f.http.requests.count
        do { try await f.library.switchEmbyRoute(b.id, address: target, consent: oldConsent); throw CheckFailure.assertion("Old UI account consent was upgraded") }
        catch SourceIdentityFailure.stale { }
        try check(f.http.requests.count == staleActionCount, "Consent captured for a retired account activation cannot be reused")
        try f.assertNoNewAdmission(staleBoundary, "Retired consent cannot enter transport")
        let client = try f.accounts.client(for: b)
        try fails { _ = try client.resolveMediaURL("https://s1-backup.fixture.invalid/other/stream", includeToken: true) }
        let media = try client.resolveMediaURL("/emby/Videos/1/stream?api_key=untrusted&access_token=untrusted", includeToken: true)
        let query = URLComponents(url: media, resolvingAgainstBaseURL: false)!.queryItems!
        try check(query.filter { $0.name == "api_key" }.map(\.value) == [oldClient.token] && !query.contains { $0.value == "untrusted" }, "Returned authentication query is rebuilt from this grant")
        let boundary = f.admissionBoundary("retired-client-before-late-receive", client: oldClient)
        let count = f.http.requests.count
        admitted.open(); await delivered.hold()
        try check(f.http.requests.count > count && f.http.receivedEvents.dropFirst(boundary.receivedCount).contains { $0.id == held.id },
                  "A known request admitted by the old client can arrive after retirement and fail the old receive-count oracle")
        try f.assertNoNewAdmission(boundary, "Late old receive does not imply a new transport admission")
        let rejectedBoundary = f.admissionBoundary("retired-client-explicit-new-get", client: oldClient)
        do { _ = try await oldClient.get("IdentityProbe"); throw CheckFailure.assertion("Retired client sent") }
        catch SourceIdentityFailure.stale { f.transportLog.mark("client_check_rejected", capture: oldClient.transportCapture) }
        try f.assertNoNewAdmission(rejectedBoundary, "Retirement rejects new app admission")
        let row: [String: Any] = ["fixtureID": f.id.uuidString, "heldRequestID": held.id.uuidString,
            "heldTransportOrder": held.order, "retiredBoundaryCount": boundary.transportCount,
            "receiveCountBeforeRelease": count, "receiveCountAfterRelease": f.http.requests.count,
            "rejectedNewGetTransportCount": f.transportLog.events.count - rejectedBoundary.transportCount]
        var bytes = Data("CONSENT_ADMISSION_INTERLEAVING ".utf8)
        bytes.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])); bytes.append(10)
        FileHandle.standardOutput.write(bytes)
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
            f.traceRequestsOnClose = true
            let a = try await f.save(), raw = values.values[SourceSnapshotStorage.key], target = "https://s1-backup.fixture.invalid"
            let oldClient = try f.accounts.client(for: a)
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
            let admissionBoundary = f.transportLog.events.count
            unreadable = false; values.beforeRead = nil; values.beforeWrite = nil; values.afterWrite = nil; f.vault.failAdd = false
            f.restart()
            let restored = f.library.sources[0]
            if fault == "uncertain" {
                try check(!restored.isAccessCurrent && restored.recordNamespace == a.recordNamespace, "Uncertain authorization stays quarantined after a readable cold reconstruction")
                try await f.assertQuarantined(restored, oldClient: oldClient, boundary: admissionBoundary, label: "route-authorization/cold-unknown")
                _ = try await f.save(password: "new-explicit-recovery")
                f.restart()
                try check(f.library.sources[0].isAccessCurrent, "Explicit login can supersede the durable uncertainty marker")
                continue
            }
            let client = try f.accounts.client(for: restored)
            let expected = ["after", "uncertain"].contains(fault) ? "s1-backup.fixture.invalid" : "s1.fixture.invalid"
            try check(client.baseURL.host == expected && restored.isAccessCurrent, "Cold reconstruction selects only the complete committed exact endpoint/slot")
        }
    }

    @MainActor static func routeLegacyChecks() async throws {
        let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
        let a = try await f.settledSave()
        var old = try SourceSnapshotStorage(storage: values).load()!
        old.routeMigrationDigest = nil; old.sources[0].emby?.routeAuthorization = nil
        old.sources[0].emby?.alternateAddresses = ["https://s1-candidate.fixture.invalid"]
        let raw = try JSONEncoder().encode(old), slot = f.vault.records
        values.values[SourceSnapshotStorage.key] = raw
        let boundary = f.admissionBoundary("legacy-cold-no-grant"), count = f.http.requests.count
        f.restart()
        let legacy = f.library.sources[0]
        try fails { _ = try f.accounts.client(for: legacy) }
        await Task.yield()
        try check(f.http.requests.count == count && f.vault.records == slot && values.values[SourceSnapshotStorage.key] == raw,
                  "Legacy cold reconstruction preserves slots/raw bytes and cannot request candidates")
        try f.assertNoNewAdmission(boundary, "Legacy cold source cannot enter transport")
        try check(!legacy.isAccessCurrent, "A legacy grant without reliable terminal evidence cannot restore an activation")
        do { try await f.library.switchEmbyRoute(a.id, address: a.emby!.serverAddress, consent: .init(address: a.emby!.serverAddress, expectedActivation: legacy.embyBinding?.activationID)); throw CheckFailure.assertion("Legacy token-only recovery accepted") }
        catch SourceIdentityFailure.unbound { }
        values.beforeWrite = { key, _ in if key == SourceSnapshotStorage.routeOriginalKey { throw CheckFailure.injected } }
        do { _ = try await f.save(password: "explicit-legacy-recovery"); throw CheckFailure.assertion("Backup failure allowed commit") }
        catch SourceIdentityFailure.storage { }
        try check(values.values[SourceSnapshotStorage.key] == raw && !legacy.isAccessCurrent, "Backup fault preserves the isolated original configuration")
        values.beforeWrite = nil
        _ = try await f.save(password: "explicit-legacy-recovery")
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
        try check(f.transportLog.events.isEmpty, "Absent fresh-login consent produces zero transport attempts")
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

extension SourceIdentityChecks {
    @MainActor static func runReviewRemediationChecks() async throws {
        func emit(_ text: String, to handle: FileHandle = .standardOutput) {
            var bytes = Data(text.utf8); bytes.append(10)
            handle.write(bytes)
        }
        let groups: [(String, @MainActor () async throws -> Void)] = [
            ("remove durable barrier survives failed snapshot and preserves records", removalColdBarrierChecks),
            ("remove first intent failure and corrupt marker semantics", removalIntentFaultChecks),
            ("remove normal commit recreation and source isolation", removalRecreationChecks),
            ("remove retires pending public user and password attempts", removalPendingChecks),
            ("candidate edit confirmed old and uncertain storage matrix", routeEditCommitChecks),
            ("candidate refresh confirmed old and uncertain storage matrix", routeRefreshCommitChecks),
            ("authorization operation cancellation fences all held phases", authorizationCancellationChecks),
            ("old authorization sheet cannot cancel newer attempt", authorizationOldSheetChecks),
        ]
        for (name, run) in groups {
            emit("RUN " + name)
            do { try await run() }
            catch { emit("FAIL " + name + ": " + String(describing: error), to: .standardError); throw error }
            emit("PASS " + name)
        }
        emit("REVIEW_REMEDIATION_BEHAVIORS passed=8 failed=0 skipped=0")
    }

    @MainActor static func removalColdBarrierChecks() async throws {
        let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
        let a = try await f.settledSave(), client = try f.accounts.client(for: a), id = item(a).id
        let otherConfig = f.configuration("S2", "U2")
        try await f.library.saveEmby(nil, configuration: otherConfig, password: "other-explicit",
                                    consent: .init(address: otherConfig.primaryRoute))
        let other = f.library.sources.first { $0.id != a.id }!
        f.records.saveProgress(for: id, position: 42, duration: 100, context: a.operationContext)
        f.records.setLocalPlayed(true, for: id, context: a.operationContext)
        f.records.record(entry(a), played: true, persistLocalMarker: false)
        let slots = f.vault.records, raw = values.values[SourceSnapshotStorage.key]
        let originalProtection = AppLock.shared.protectsSources
        AppLock.shared.protectsSources = true
        defer { AppLock.shared.protectsSources = originalProtection }
        f.library.setProtected(true, for: a)
        let protectedIDs = f.library.protectedSourceIDs
        values.beforeWrite = { key, _ in if key == SourceSnapshotStorage.key { throw CheckFailure.injected } }
        try check(!f.library.remove(a.id), "Snapshot failure must not report completed deletion")
        try check(!a.isAccessCurrent && f.library.storageFailed && f.library.removalFailureMessage != nil,
                  "Failed removal retires current source and exposes a retry action")
        try check(other.isAccessCurrent, "A failed deletion does not retire another source")
        try check(values.values[SourceSnapshotStorage.key] == raw && f.library.protectedSourceIDs == protectedIDs,
                  "Failed deletion preserves source bytes and privacy flags")
        let marker = try SourceRevocationStorage(storage: values).current(a.id)
        try check(marker != nil && f.vault.records == slots, "Independent marker commits without deleting exact slots")
        let boundary = f.admissionBoundary("remove-cold", client: client), before = f.http.requests.count
        values.beforeWrite = nil
        f.restart()
        let restored = f.library.sources[0]
        try check(!restored.isAccessCurrent && restored.recordNamespace == a.recordNamespace, "Cold snapshot cannot reactivate the revoked grant")
        try check(f.library.sources.first { $0.id == other.id }?.isAccessCurrent == true, "Per-source durable marker does not block another source after restart")
        try fails { _ = try f.accounts.client(for: restored) }
        do { _ = try await client.get("IdentityProbe"); throw CheckFailure.assertion("Retired client admitted") }
        catch SourceIdentityFailure.stale { }
        var secretRequest = URLRequest(url: URL(string: a.emby!.serverAddress + "/emby/IdentityProbe?api_key=synthetic-old-query")!)
        secretRequest.httpMethod = "POST"
        secretRequest.httpBody = Data("synthetic-old-password".utf8)
        secretRequest.allHTTPHeaderFields = client.requestHeaders(accept: "application/json")
        do {
            _ = try await client.data(for: secretRequest)
            throw CheckFailure.assertion("Retired query request admitted")
        } catch SourceIdentityFailure.stale { }
        do { try await f.library.saveEmby(a.id, configuration: f.configuration(), password: nil); throw CheckFailure.assertion("Unattended reuse admitted") }
        catch EmbyError.authentication { }
        await Task.yield()
        try check(!f.http.requests.dropFirst(before).contains { $0.url?.host == "s1.fixture.invalid" },
                  "Cold revoked source admits zero new token/password/proxy/query requests")
        try f.assertNoNewAdmission(boundary, "Cold revoked source rejects all new transport calls")
        try check(f.vault.records == slots && f.records.storedProgress(for: id) == 42 && f.records.localPlayed(for: id) == true
            && f.records.entry(for: id) != nil, "Personal records and all exact credential slots survive failed removal and restart")
        let renewed = try await f.save(password: "new-explicit-input")
        try check(renewed.isAccessCurrent && renewed.embyBinding?.revocationID == marker
            && renewed.recordNamespace == a.recordNamespace && renewed.embyBinding?.credentialRevision != a.embyBinding?.credentialRevision,
                  "Only a new explicit login binds the marker, preserving namespace")
        f.restart()
        try check(f.library.sources[0].isAccessCurrent && f.records.storedProgress(for: id) == 42,
                  "Reliably saved explicit recovery restores on cold start")
    }

    @MainActor static func removalIntentFaultChecks() async throws {
        for fault in ["before", "after", "unreadable", "third"] {
            let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
            let a = try await f.save(), raw = values.values[SourceSnapshotStorage.key], slots = f.vault.records
            let key = SourceRevocationStorage.key(a.id)
            var unreadable = false
            values.beforeWrite = { writtenKey, _ in if writtenKey == key && fault == "before" { throw CheckFailure.injected } }
            values.afterWrite = { writtenKey, _ in
                guard writtenKey == key else { return }
                if fault == "third" { values.values[key] = Data("corrupt-marker".utf8) }
                if fault == "unreadable" { unreadable = true }
                if fault == "after" || fault == "unreadable" { throw CheckFailure.injected }
            }
            values.beforeRead = { readKey in if readKey == key && unreadable { throw CheckFailure.injected } }
            let removed = f.library.remove(a.id)
            try check(!a.isAccessCurrent && f.vault.records == slots, "All intent outcomes retire the runtime capability and retain slots")
            if fault == "after" {
                try check(removed && f.library.sources.isEmpty, "Exact marker readback accepts write-then-throw")
            } else {
                try check(!removed && f.library.removalFailureMessage != nil && values.values[SourceSnapshotStorage.key] == raw,
                          "Unconfirmed first intent preserves source and reports current-session-only failure")
            }
            if fault == "unreadable" {
                f.restart()
                try check(!f.library.sources[0].isAccessCurrent && f.library.storageFailed, "Unreadable marker fails closed at restore")
            }
            unreadable = false; values.beforeWrite = nil; values.afterWrite = nil; values.beforeRead = nil
            f.restart()
            if fault == "before" {
                try check(f.library.sources[0].isAccessCurrent, "No durable intent means restart guarantee is explicitly unavailable")
            } else if fault == "after" {
                try check(f.library.sources.isEmpty, "Successful normal deletion remains deleted")
            } else {
                try check(!f.library.sources[0].isAccessCurrent, "Written or corrupt marker blocks cold restoration")
                try check(f.library.remove(a.id), "Retry can replace a corrupt marker and finish removal")
            }
        }
    }

    @MainActor static func removalRecreationChecks() async throws {
        let f = IdentityIntegrationFixture(); defer { f.close() }
        let a = try await f.save(), config = f.configuration("S2", "U2")
        try await f.library.saveEmby(nil, configuration: config, password: "other-explicit",
                                    consent: .init(address: config.primaryRoute, proxyHeaders: config.customHeaders))
        let other = f.library.sources.first { $0.id != a.id }!, slots = f.vault.records
        let id = item(a).id
        f.records.saveProgress(for: id, position: 19, duration: 100, context: a.operationContext)
        try check(f.library.remove(a.id) && other.isAccessCurrent, "Normal removal succeeds without retiring another source")
        f.restart()
        try check(f.library.sources.count == 1 && f.library.sources[0].id == other.id && f.library.sources[0].isAccessCurrent,
                  "Unrelated exact grant survives cold reconstruction")
        try check(f.vault.records == slots && f.records.storedProgress(for: id) == 19, "Normal removal retains records and immutable slots")
        let freshConfig = f.configuration()
        try await f.library.saveEmby(nil, configuration: freshConfig, password: "recreated",
                                    consent: .init(address: freshConfig.primaryRoute))
        let recreated = f.library.sources.first { $0.id != other.id }!
        try check(recreated.id != a.id && recreated.isAccessCurrent, "Legitimate new source is independent of the old source marker")
        f.restart()
        try check(f.library.sources.allSatisfy(\.isAccessCurrent), "Both legitimate sources restore normally")
    }

    @MainActor static func removalPendingChecks() async throws {
        for phase in ["route-public", "route-user", "login-public", "login-password"] {
            let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
            let a = try await f.settledSave(), gate = Gate(), target = "https://s1-pending.fixture.invalid"
            if phase.hasSuffix("public") { f.http.publicGate = gate }
            if phase == "route-user" { f.http.userGate = gate }
            if phase == "login-password" { f.http.authGate = gate }
            let late = Task {
                if phase.hasPrefix("route") {
                    try await f.library.switchEmbyRoute(a.id, address: target,
                        consent: .init(address: target, expectedActivation: a.embyBinding?.activationID))
                } else { _ = try await f.save(password: "held-explicit-password") }
            }
            await gate.waitForEntry()
            values.beforeWrite = { key, _ in if key == SourceSnapshotStorage.key { throw CheckFailure.injected } }
            try check(!f.library.remove(a.id), "Inject snapshot failure after the durable intent")
            let boundary = f.admissionBoundary("remove-pending/" + phase)
            let before = f.http.requests.count, raw = values.values[SourceSnapshotStorage.key]
            gate.open()
            if case .success = await late.result { throw CheckFailure.assertion("Removed source revived from " + phase) }
            try check(!a.isAccessCurrent && f.http.requests.count == before && values.values[SourceSnapshotStorage.key] == raw,
                      "Late held response cannot admit another credential request or republish source")
            try f.assertNoNewAdmission(boundary, "Removed pending response cannot enter another transport")
        }
    }

    @MainActor static func routeEditCommitChecks() async throws {
        try await routeMetadataCommitChecks(refresh: false)
        try await sourceCommitInterruptionChecks(operation: "edit")
        try await metadataPendingChecks(refresh: false)
    }
    @MainActor static func routeRefreshCommitChecks() async throws {
        try await routeMetadataCommitChecks(refresh: true)
        try await sourceCommitInterruptionChecks(operation: "refresh")
        try await metadataPendingChecks(refresh: true)
    }
    @MainActor static func routeMetadataCommitChecks(refresh: Bool) async throws {
        for fault in ["before", "after", "unreadable", "unreadable-old", "third", "third-old", "quarantine-unwritable",
                      "intent-before", "intent-after", "intent-unreadable", "intent-third", "resolve-before", "resolve-after", "all-barriers-unwritable"] {
            let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
            f.traceRequestsOnClose = true
            let a = try await f.save(), older = values.values[SourceSnapshotStorage.key], client = try f.accounts.client(for: a)
            try f.library.updateEmbyRoutes(a.id, routes: [.init(address: a.emby!.serverAddress, name: "confirmed current metadata")])
            let old = values.values[SourceSnapshotStorage.key], slots = f.vault.records
            let candidate = "https://s1-new-candidate.fixture.invalid", intentKey = SourceCommitIntentStorage.key(a.id)
            f.http.routes = [["name": "new", "url": candidate]]
            var unreadable = false, intentUnreadable = false
            values.beforeWrite = { key, bytes in
                if key == SourceSnapshotStorage.key && fault == "before" { throw CheckFailure.injected }
                if key == SourceRevocationStorage.key(a.id) && ["quarantine-unwritable", "all-barriers-unwritable"].contains(fault) { throw CheckFailure.injected }
                if key == intentKey {
                    let intent = try JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: bytes)
                    if fault == "all-barriers-unwritable" { intentUnreadable = true; throw CheckFailure.injected }
                    if fault == "intent-before" && intent.phase == .prepared { throw CheckFailure.injected }
                    if fault == "resolve-before" && intent.phase != .prepared { throw CheckFailure.injected }
                }
            }
            values.afterWrite = { key, bytes in
                if key == intentKey {
                    let intent = try JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: bytes)
                    if intent.phase == .prepared {
                        if fault == "intent-unreadable" { intentUnreadable = true }
                        if fault == "intent-third" { values.values[key] = Data("corrupt-prepared-intent".utf8) }
                        if fault == "intent-after" { throw CheckFailure.injected }
                    } else if fault == "resolve-after" { throw CheckFailure.injected }
                }
                guard key == SourceSnapshotStorage.key else { return }
                if fault == "third" { values.values[key] = Data("unrelated-third-value".utf8) }
                if fault == "third-old" { values.values[key] = older }
                if fault == "unreadable-old" { values.values[key] = old }
                if ["unreadable", "unreadable-old", "quarantine-unwritable"].contains(fault) { unreadable = true }
                if fault == "after" || unreadable { throw CheckFailure.injected }
            }
            values.beforeRead = { key in
                if key == SourceSnapshotStorage.key && unreadable || key == intentKey && intentUnreadable { throw CheckFailure.injected }
            }
            let outcome = await Task {
                if refresh { try await f.library.refreshEmbyRoutes(a.id) }
                else { try f.library.updateEmbyRoutes(a.id, routes: [.init(address: a.emby!.serverAddress), .init(address: candidate)]) }
            }.result
            let succeeds = ["after", "intent-after", "resolve-after"].contains(fault)
            let confirmsOld = ["before", "intent-before"].contains(fault)
            if succeeds {
                try outcome.get()
                try check(a.isAccessCurrent && f.library.sources[0].emby!.backupRoutes.contains(candidate),
                          "Full candidate and terminal readback accept legitimate route metadata refresh")
            } else {
                if case .success = outcome { throw CheckFailure.assertion("Metadata fault accepted: " + fault) }
                if confirmsOld {
                    try check(a.isAccessCurrent && values.values[SourceSnapshotStorage.key] == old, "Confirmed old safely aborts without retiring the active grant")
                } else {
                    try check(f.library.storageFailed && !a.isAccessCurrent, "Uncertain route metadata retires old operation context")
                    if fault == "all-barriers-unwritable" {
                        try check(f.library.removalFailureMessage == VesperLocalization.string("撤销未能保存。此来源仅在本次运行中停用；退出前请重试移除，重启可能恢复旧授权。"),
                                  "No confirmed durable barrier must disclose its current-session-only guarantee")
                    } else if fault == "quarantine-unwritable" {
                        try check(try SourceSnapshotStorage(storage: values).hasPreparedIntent(a.id), "Prepared evidence survives a failed follow-up quarantine marker write")
                    }
                    let boundary = f.transportLog.events.count
                    try await f.assertQuarantined(f.library.sources[0], oldClient: client, boundary: boundary, label: "metadata/runtime/" + fault)
                    do { try f.library.updateEmbyRoutes(a.id, routes: [.init(address: a.emby!.serverAddress)]); throw CheckFailure.assertion("Uncertain storage accepted another edit") }
                    catch SourceIdentityFailure.corrupt { }
                    do { try await f.library.refreshEmbyRoutes(a.id); throw CheckFailure.assertion("Uncertain storage accepted another refresh") }
                    catch SourceIdentityFailure.corrupt { }
                    if unreadable || intentUnreadable {
                        f.restart()
                        try check(f.library.storageFailed && f.library.sources.allSatisfy { !$0.isAccessCurrent }, "Persistent read failure cannot activate a cold source")
                        await Task.yield()
                        try check(f.transportLog.events.count == boundary, "Unreadable cold storage admits no new transport calls")
                    }
                }
            }
            values.beforeRead = nil; values.beforeWrite = nil; values.afterWrite = nil
            let boundary = f.transportLog.events.count
            f.restart()
            if fault == "third" { try check(f.library.sources.isEmpty && f.library.storageFailed, "Unrelated bytes cannot restore any capability") }
            else if !succeeds && !confirmsOld && fault != "all-barriers-unwritable" {
                let restored = f.library.sources[0]
                try check(restored.recordNamespace == a.recordNamespace, "Quarantine preserves the data namespace")
                try await f.assertQuarantined(restored, oldClient: client, boundary: boundary, label: "metadata/cold/" + fault)
                _ = try await f.save(password: "new-explicit-recovery")
                f.restart()
                try check(f.library.sources[0].isAccessCurrent && f.library.sources[0].embyBinding?.credentialRevision != a.embyBinding?.credentialRevision,
                          "Only reliably saved explicit authentication recovers the new exact binding")
            } else {
                let restored = f.library.sources[0]
                try check(restored.isAccessCurrent && restored.emby?.serverAddress == a.emby?.serverAddress,
                          "Cold full-value confirmation restores only the original active endpoint")
                try check(restored.emby!.backupRoutes.contains(candidate) == succeeds, "Cold candidate metadata follows the confirmed snapshot")
            }
            try check(slots.allSatisfy { f.vault.records[$0.key] == $0.value }, "All preexisting immutable slots remain intact")
            try check(!f.transportLog.events.contains { $0.request.url?.host == "s1-new-candidate.fixture.invalid" }, "Unfiltered transport ledger contains no candidate probes")
        }
    }

    @MainActor static func sourceCommitInterruptionChecks(operation: String) async throws {
        for unknown in [false, true] {
            let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
            f.traceRequestsOnClose = true
            let a = try await f.save(), old = values.values[SourceSnapshotStorage.key], oldClient = try f.accounts.client(for: a)
            if operation == "save" {
                f.records.saveProgress(for: item(a).id, position: 42, duration: 100, context: a.operationContext)
                f.records.setLocalPlayed(true, for: item(a).id, context: a.operationContext)
                f.records.record(entry(a), played: true, persistLocalMarker: false)
            }
            var cuts: [(String, [String: Data], [String: EmbyCredentialRecord])] = []
            var unreadable = false
            let key = SourceCommitIntentStorage.key(a.id)
            values.afterWrite = { written, bytes in
                if written == key {
                    let intent = try JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: bytes)
                    cuts.append((intent.phase == .prepared ? "prepared-before-snapshot" : "confirmed-terminal", values.values, f.vault.records))
                }
                if written == SourceSnapshotStorage.key {
                    cuts.append(("snapshot-before-readback", values.values, f.vault.records))
                    if unknown { unreadable = true; throw CheckFailure.injected }
                }
            }
            values.beforeRead = { read in if read == SourceSnapshotStorage.key && unreadable { throw CheckFailure.injected } }
            values.beforeWrite = { written, _ in
                if unknown && written == SourceRevocationStorage.key(a.id) {
                    cuts.append(("unknown-before-quarantine-marker", values.values, f.vault.records))
                    throw CheckFailure.injected
                }
            }
            let outcome = await Task {
                if operation == "save" { _ = try await f.save(password: "interrupted-explicit-input") }
                else if operation == "persist" { f.library.select(a.id) }
                else if operation == "refresh" { try await f.library.refreshEmbyRoutes(a.id) }
                else { try f.library.updateEmbyRoutes(a.id, routes: [.init(address: a.emby!.serverAddress, name: "edited")]) }
            }.result
            if unknown {
                if operation == "persist" { try check(f.library.storageFailed && !a.isAccessCurrent, "Shared persist also retires an uncertain source") }
                else if case .success = outcome { throw CheckFailure.assertion("Interrupted unknown commit reported success") }
                try check(cuts.map { $0.0 } == ["prepared-before-snapshot", "snapshot-before-readback", "unknown-before-quarantine-marker"], "All normal writable unknown-window boundaries were captured")
            } else {
                try outcome.get()
                try check(cuts.map { $0.0 } == ["prepared-before-snapshot", "snapshot-before-readback", "confirmed-terminal"], "Prepared precedes snapshot and exact terminal follows it")
            }
            for (phase, stored, slots) in cuts {
                let copy = MemoryValues(); copy.values = stored
                let cold = IdentityIntegrationFixture(storage: copy); defer { cold.close() }
                cold.traceRequestsOnClose = true; cold.vault.records = slots; cold.restart()
                let terminal = phase == "confirmed-terminal"
                try check(cold.library.sources[0].isAccessCurrent == terminal, "Cold admission is blocked at every unfinished normal write boundary: " + operation + "/" + phase)
                if !terminal {
                    try fails { _ = try cold.accounts.client(for: cold.library.sources[0]) }
                    cold.library.reload(); cold.library.testRouteLatencies()
                    await Task.yield()
                    try check(cold.transportLog.events.isEmpty, "Cold prepared cut admits zero requests of any method or secret kind")
                }
                try check(copy.values[SourceSnapshotStorage.key] == stored[SourceSnapshotStorage.key] && cold.vault.records == slots,
                          "Cold inspection preserves the exact interrupted bytes and all slots")
                if phase == "prepared-before-snapshot" { try check(stored[SourceSnapshotStorage.key] == old, "Prepared is durable before any snapshot mutation") }
                if operation == "save" && !terminal {
                    try await isolatedRecoveryFailureChecks(operation: operation, phase: phase, stored: stored, slots: slots, oldClient: oldClient)
                }
                let row: [String: Any] = ["operation": operation, "unknown": unknown, "phase": phase, "active": terminal, "transportCount": cold.transportLog.events.count]
                var bytes = Data("IDENTITY_COMMIT_CUT ".utf8)
                bytes.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])); bytes.append(10)
                FileHandle.standardOutput.write(bytes)
            }
        }
    }

    @MainActor static func metadataPendingChecks(refresh: Bool) async throws {
        for phase in ["route-public", "route-user", "login-public", "login-password"] {
            let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
            f.traceRequestsOnClose = true
            let a = try await f.save(), client = try f.accounts.client(for: a)
            let oldGate = Gate(), gate = Gate(), oldDone = Gate(), done = Gate()
            let oldPage = EmbyAuthorizationOperation(), newPage = EmbyAuthorizationOperation()
            let target = "https://s1-pending.fixture.invalid"
            var oldAccepted = false, accepted = false
            f.http.publicGate = oldGate
            oldPage.start { attempt in
                do { try await f.library.switchEmbyRoute(a.id, address: target,
                    consent: .init(address: target, expectedActivation: a.embyBinding?.activationID, attempt: attempt)); oldAccepted = true } catch { }
                oldDone.open()
            }
            await oldGate.waitForEntry()
            if phase.hasSuffix("public") { f.http.publicGate = gate }
            if phase == "route-user" { f.http.userGate = gate }
            if phase == "login-password" { f.http.authGate = gate }
            newPage.start { attempt in
                do {
                    if phase.hasPrefix("route") {
                        try await f.library.switchEmbyRoute(a.id, address: target,
                            consent: .init(address: target, expectedActivation: a.embyBinding?.activationID, attempt: attempt))
                    } else {
                        let config = f.configuration()
                        try await f.library.saveEmby(a.id, configuration: config, password: "held-metadata-password",
                            consent: .init(address: config.primaryRoute, expectedActivation: a.embyBinding?.activationID, attempt: attempt))
                    }
                    accepted = true
                } catch { }
                done.open()
            }
            await gate.waitForEntry()
            var unreadable = false
            values.afterWrite = { key, _ in if key == SourceSnapshotStorage.key { unreadable = true; throw CheckFailure.injected } }
            values.beforeRead = { key in if unreadable && key == SourceSnapshotStorage.key { throw CheckFailure.injected } }
            do {
                if refresh { try await f.library.refreshEmbyRoutes(a.id) }
                else { try f.library.updateEmbyRoutes(a.id, routes: [.init(address: a.emby!.serverAddress, name: "uncertain")]) }
                throw CheckFailure.assertion("Metadata uncertainty was accepted with pending " + phase)
            } catch SourceIdentityFailure.uncertain { }
            let raw = values.values[SourceSnapshotStorage.key], slots = f.vault.records, boundary = f.transportLog.events.count
            values.beforeRead = nil; values.afterWrite = nil
            f.restart()
            try await f.assertQuarantined(f.library.sources[0], oldClient: client, boundary: boundary, label: "metadata/pending/" + phase)
            let recovery = EmbyAuthorizationOperation(), recoveryGate = Gate(), recoveryDone = Gate()
            var recovered = false
            f.http.publicGate = recoveryGate
            recovery.start { attempt in
                do {
                    let config = f.configuration()
                    try await f.library.saveEmby(a.id, configuration: config, password: "fresh-explicit-after-metadata",
                        consent: .init(address: config.primaryRoute, expectedActivation: a.embyBinding?.activationID, attempt: attempt))
                    recovered = true
                } catch { }
                recoveryDone.open()
            }
            await recoveryGate.waitForEntry()
            let recoveryBoundary = f.transportLog.events.count
            oldPage.cancel(); oldGate.open(); gate.open()
            await oldDone.hold(); await done.hold()
            try recovery.attempt.requireCurrent()
            try check(!accepted && !oldAccepted && f.transportLog.events.count == recoveryBoundary
                && values.values[SourceSnapshotStorage.key] == raw && f.vault.records == slots,
                      "Metadata retires pending old/new pages; late PublicInfo/Users/password cannot send or commit, or cancel a newer recovery")
            recoveryGate.open(); await recoveryDone.hold()
            try check(recovered && f.library.sources[0].isAccessCurrent, "New explicit operation survives retired page cleanup")
            f.restart()
            try check(f.library.sources[0].isAccessCurrent && f.library.sources[0].recordNamespace == a.recordNamespace,
                      "Reliable explicit metadata recovery alone restores the new matched grant")
        }
    }

    @MainActor static func authorizationCancellationChecks() async throws {
        for phase in ["route-public", "route-user", "login-public", "login-password"] {
            let f = IdentityIntegrationFixture(); defer { f.close() }
            let a = try await f.settledSave(), gate = Gate(), finished = Gate(), operation = EmbyAuthorizationOperation()
            let target = "https://s1-sheet.fixture.invalid", raw = try SourceSnapshotStorage(storage: f.storage).load()
            if phase.hasSuffix("public") { f.http.publicGate = gate }
            if phase == "route-user" { f.http.userGate = gate }
            if phase == "login-password" { f.http.authGate = gate }
            var accepted = false
            operation.start { attempt in
                do {
                    if phase.hasPrefix("route") {
                        try await f.library.switchEmbyRoute(a.id, address: target,
                            consent: .init(address: target, expectedActivation: a.embyBinding?.activationID, attempt: attempt))
                    } else {
                        let config = f.configuration()
                        try await f.library.saveEmby(a.id, configuration: config, password: "explicit-sheet-password",
                            consent: .init(address: config.primaryRoute, expectedActivation: a.embyBinding?.activationID, attempt: attempt))
                    }
                    accepted = true
                } catch { }
                finished.open()
            }
            await gate.waitForEntry()
            operation.cancel() // The same synchronous operation used by toolbar close and onDisappear.
            let boundary = f.admissionBoundary("cancel-pending/" + phase), before = f.http.requests.count
            gate.open()
            await finished.hold()
            try check(!accepted && f.http.requests.count == before && a.isAccessCurrent
                && (try SourceSnapshotStorage(storage: f.storage).load()) == raw,
                      "Closing the exact operation fences late PublicInfo/Users/password response without retiring the active grant")
            try f.assertNoNewAdmission(boundary, "Cancelled pending response cannot enter another transport")
        }
        // Test the production fence independently of Task cancellation cooperation.
        let f = IdentityIntegrationFixture(); defer { f.close() }
        let a = try await f.settledSave(), gate = Gate(), lease = EmbyRouteAttempt(), target = "https://s1-sheet.fixture.invalid"
        f.http.publicGate = gate
        let task = Task { try await f.library.switchEmbyRoute(a.id, address: target,
            consent: .init(address: target, expectedActivation: a.embyBinding?.activationID, attempt: lease)) }
        await gate.waitForEntry()
        lease.invalidate() // Intentionally do not cancel task.
        let boundary = f.admissionBoundary("lease-only-invalidation"), before = f.http.requests.count
        gate.open()
        if case .success = await task.result { throw CheckFailure.assertion("Cancellation-only protection") }
        try check(f.http.requests.count == before && a.isAccessCurrent, "Attempt invalidation alone rejects late request admission")
        try f.assertNoNewAdmission(boundary, "Lease invalidation alone cannot enter transport")
    }

    @MainActor static func authorizationOldSheetChecks() async throws {
        let f = IdentityIntegrationFixture(); defer { f.close() }
        let a = try await f.save(), gate = Gate(), done = Gate(), old = EmbyAuthorizationOperation()
        let oldTarget = "https://s1-old-sheet.fixture.invalid", newTarget = "https://s1-new-sheet.fixture.invalid"
        f.http.publicGate = gate
        old.start { attempt in
            do { try await f.library.switchEmbyRoute(a.id, address: oldTarget,
                consent: .init(address: oldTarget, expectedActivation: a.embyBinding?.activationID, attempt: attempt)) }
            catch { }
            done.open()
        }
        await gate.waitForEntry()
        let newer = EmbyAuthorizationOperation(), newerDone = Gate(), newerGate = Gate()
        f.http.userGate = newerGate
        var newFailure: Error?
        newer.start { attempt in
            do { try await f.library.switchEmbyRoute(a.id, address: newTarget,
                consent: .init(address: newTarget, expectedActivation: a.embyBinding?.activationID, attempt: attempt)) }
            catch { newFailure = error }
            newerDone.open()
        }
        await newerGate.waitForEntry()
        old.cancel(); gate.open(); await done.hold()
        try newer.attempt.requireCurrent()
        newerGate.open(); await newerDone.hold()
        if let newFailure { throw newFailure }
        try check(f.library.sources[0].isAccessCurrent && f.library.sources[0].emby?.serverAddress == newTarget,
                  "Old sheet cleanup cannot invalidate the newer pending attempt or overwrite its activation")
    }
}
