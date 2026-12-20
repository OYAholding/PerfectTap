import Combine
import Security
import UserNotifications
import XCTest
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

// MARK: - Fakes (no network, no system prompts)

final class InMemoryPushStorage: PushSecureStorage {
    var items: [String: Data] = [:]
    func read(_ key: String) -> Data? { items[key] }
    func write(_ data: Data?, for key: String) { items[key] = data }
}

@MainActor
final class FakePushSystem: PushSystem {
    var status: UNAuthorizationStatus = .notDetermined
    var grant = true
    private(set) var authorizationRequests = 0
    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0
    private(set) var removedAll = 0
    private(set) var removed: [String] = []
    /// Runs while iOS is "still answering" (state seen mid-check).
    var whileChecking: (@MainActor () -> Void)?
    var whilePrompting: (@MainActor () -> Void)?

    func authorizationStatus() async -> UNAuthorizationStatus { whileChecking?(); return status }
    func requestAuthorization() async -> Bool {
        authorizationRequests += 1
        whilePrompting?()
        status = grant ? .authorized : .denied
        return grant
    }
    func registerForRemoteNotifications() { registerCalls += 1 }
    func unregisterForRemoteNotifications() { unregisterCalls += 1 }
    func removeDeliveredNotifications(withIdentifiers ids: [String]) { removed += ids }
    func removeAllDeliveredPushNotifications() { removedAll += 1 }
}

final class FakePushBackend: PushBackend {
    var currentUID: String?
    var calls: [String] = []
    var registerResults: [PushRegistration] = []
    var registerInstallations: [PushInstallation?] = []
    var confirmResult: PushChallengeResult = .rejected
    var confirmArgs: (PushChallenge, PushInstallation, String)?
    var failUnregister: PushBackendError?
    var unregistered: [String] = []
    var onRegister: (@MainActor () async -> Void)?
    var onUnregister: (@MainActor () -> Void)?
    var namesSaved = true
    var failSetPreferences: PushBackendError?
    var failInit: PushBackendError?
    var failGetPreferences: PushBackendError?
    var hasSavedPreferences = false
    var preferences = PushPreferences.off
    /// The server keeps the names flag per binding; used when true.
    var tracksNames = false
    var namesOn: Set<String> = []

    init(uid: String?) { currentUID = uid }

    func registerPushDevice(token: String, environment: APNsEnvironment,
                            installation: PushInstallation?) async throws -> PushRegistration {
        calls.append("register:\(token.prefix(4)):\(environment.rawValue)")
        registerInstallations.append(installation)
        if let onRegister { await onRegister() }
        guard !registerResults.isEmpty else { throw PushBackendError.network }
        return registerResults.removeFirst()
    }
    func confirmPushChallenge(_ challenge: PushChallenge, installation: PushInstallation,
                              token: String) async throws -> PushChallengeResult {
        calls.append("confirm")
        confirmArgs = (challenge, installation, token)
        return confirmResult
    }
    func unregisterPushDevice(bindingID: String) async throws -> Bool {
        calls.append("unregister:\(bindingID)")
        if let onUnregister { await onUnregister() }
        if let failUnregister { throw failUnregister }
        unregistered.append(bindingID)
        return true
    }
    func getPushPreferences(bindingID: String?) async throws -> PushPreferences {
        calls.append("getPrefs:\(bindingID ?? "nil")")
        if let failGetPreferences { throw failGetPreferences }
        if tracksNames { preferences.lockScreenNames = bindingID.map(namesOn.contains) ?? false }
        return preferences
    }
    /// Same contract as the SQL: a row is created once, never changed.
    func initPushPreferences() async throws -> PushPreferences {
        calls.append("initPrefs")
        if let failInit { throw failInit }
        if !hasSavedPreferences {
            hasSavedPreferences = true
            preferences = PushPreferences(friendRequests: true, duelInvites: true, inviteAccepted: true, rematch: true)
        }
        return preferences
    }
    func setPushPreferences(_ p: PushPreferences) async throws -> PushPreferences {
        calls.append("setPrefs")
        if let failSetPreferences { throw failSetPreferences }
        hasSavedPreferences = true
        preferences = p
        return p
    }
    func setPushLockScreenNames(bindingID: String, enabled: Bool) async throws -> Bool {
        calls.append("names:\(bindingID):\(enabled)")
        if namesSaved { if enabled { namesOn.insert(bindingID) } else { namesOn.remove(bindingID) } }
        return namesSaved
    }
}

// MARK: - PushRegistrar

@MainActor
final class PushRegistrarTests: XCTestCase {
    let uidA = "aaaaaaaa-0000-0000-0000-000000000001"
    let uidB = "bbbbbbbb-0000-0000-0000-000000000002"
    let binding1 = "11111111-1111-1111-1111-111111111111"
    let binding2 = "22222222-2222-2222-2222-222222222222"
    let inst = PushInstallation(id: "99999999-9999-9999-9999-999999999999", secret: String(repeating: "ab", count: 32))
    let tokenBytes = Data((0..<32).map { UInt8($0) })
    var tokenHex: String { PushFormat.hex(tokenBytes) }

    var enabled = true
    var backend: FakePushBackend!
    var system: FakePushSystem!
    var storage: InMemoryPushStorage!
    var store: PushCredentialStore!
    var session: AccountSession!
    var defaults: UserDefaults!
    var suite: String!
    var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        enabled = true
        backend = FakePushBackend(uid: uidA)
        system = FakePushSystem()
        storage = InMemoryPushStorage()
        store = PushCredentialStore(storage: storage)
        session = AccountSession(accountID: uidA)
        suite = "PushRegistrarTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func makeRegistrar() -> PushRegistrar {
        PushRegistrar(isEnabled: { [unowned self] in self.enabled },
                      backend: { [unowned self] in self.backend },
                      store: store, system: system, session: session, defaults: defaults,
                      environment: .development, now: { [unowned self] in self.clock })
    }

    func reg(_ id: String, _ state: PushRegistration.State, new: PushInstallation? = nil) -> PushRegistration {
        PushRegistration(bindingID: id, state: state, newInstallation: new)
    }

    func optedInRegistrar() async -> PushRegistrar {
        system.status = .authorized
        let r = makeRegistrar()
        let ok = await r.optIn()
        XCTAssertTrue(ok)
        return r
    }

    // MARK: Flag off

    func testFlagOffDoesNothing() async {
        enabled = false
        let r = makeRegistrar()
        let ok = await r.optIn()
        XCTAssertFalse(ok)
        await r.didRegister(deviceToken: tokenBytes)
        let silent = await r.handleSilentPush(["challenge_id": binding1, "nonce": String(repeating: "0f", count: 16)])
        XCTAssertEqual(silent, .noData)
        await r.prepareForSignOut()
        await r.start()
        XCTAssertEqual(system.authorizationRequests, 0)
        XCTAssertEqual(system.registerCalls, 0)
        XCTAssertEqual(system.unregisterCalls, 0)
        XCTAssertEqual(backend.calls, [])
        XCTAssertFalse(r.isOptedIn)
    }

    // MARK: Opt-in

    func testPermissionPromptOnlyOnOptInAndOnlyWhenUndetermined() async {
        let r = makeRegistrar()
        await r.start()
        XCTAssertEqual(system.authorizationRequests, 0, "never prompts at launch")
        XCTAssertEqual(system.registerCalls, 0)

        let ok = await r.optIn()
        XCTAssertTrue(ok)
        XCTAssertEqual(system.authorizationRequests, 1)
        XCTAssertEqual(system.registerCalls, 1)
        XCTAssertTrue(defaults.bool(forKey: PushRegistrar.optInKey))
    }

    func testDeniedPermissionLeavesPushOff() async {
        system.grant = false
        let r = makeRegistrar()
        let ok = await r.optIn()
        XCTAssertFalse(ok)
        XCTAssertFalse(r.isOptedIn)
        XCTAssertEqual(system.registerCalls, 0)
        system.status = .denied
        let again = await r.optIn()
        XCTAssertFalse(again)
        XCTAssertEqual(system.authorizationRequests, 1, "no second prompt once denied")
    }

    func testNotOptedInIgnoresToken() async {
        let r = makeRegistrar()
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertEqual(backend.calls, [])
    }

    // MARK: Registration

    func testFirstRegistrationStoresInstallationAndPendingBinding() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .pending, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)

        XCTAssertEqual(backend.calls, ["register:0001:development", "initPrefs"])
        XCTAssertNil(backend.registerInstallations[0] ?? nil, "first call carries no installation")
        XCTAssertEqual(store.installation, inst)
        XCTAssertEqual(store.binding?.bindingID, binding1)
        XCTAssertEqual(store.binding?.accountID, uidA)
        XCTAssertEqual(store.binding?.token, tokenHex)
        XCTAssertEqual(store.binding?.state, "pending")
        XCTAssertFalse(r.isBindingActive, "pending until the silent challenge is answered")
        XCTAssertEqual(r.bindingID(for: uidA), binding1)
        XCTAssertNil(r.bindingID(for: uidB))

        backend.registerResults = [reg(binding1, .active)]
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertEqual(backend.registerInstallations[1], inst, "later calls present id + secret")
        XCTAssertEqual(store.installation, inst, "secret is not returned again and is kept")
        XCTAssertTrue(r.isBindingActive)
    }

    func testTokenIsLowercaseHex() {
        XCTAssertEqual(PushFormat.hex(Data([0xAB, 0x01, 0xff])), "ab01ff")
    }

    func testFailedRegistrationChangesNothing() async {
        let r = await optedInRegistrar()
        store.binding = PushBindingRecord(bindingID: binding1, accountID: uidA, token: tokenHex, state: "active", updatedAt: clock)
        backend.registerResults = []
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertEqual(store.binding?.bindingID, binding1)
    }

    func testAccountSwitchDuringRegistrationDoesNotStoreTheBinding() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        backend.onRegister = { [unowned self] in
            self.session.accountDidChange(to: self.uidB)   // switched while the call was in flight
            self.backend.currentUID = self.uidB
        }
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertNil(store.binding, "a reply for the previous account is not adopted")
        XCTAssertEqual(store.installation, inst, "device-level credentials are kept")
        XCTAssertNil(r.bindingID(for: uidA))
        XCTAssertNil(r.bindingID(for: uidB))
        // F-D2-8: the active server binding of the previous account is not
        // orphaned; its unregister is deferred to that account.
        XCTAssertEqual(store.pendingUnregisters(now: clock).map(\.bindingID), [binding1])
        XCTAssertEqual(store.pendingUnregisters(now: clock).first?.accountID, uidA)
    }

    func testAccountSwitchDuringRegistrationThenPreviousAccountReturnsUnregistersTheBinding() async {
        let r = await optedInRegistrar()
        await r.start()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        backend.onRegister = { [unowned self] in
            self.session.accountDidChange(to: self.uidB)
            self.backend.currentUID = self.uidB
        }
        await r.didRegister(deviceToken: tokenBytes)
        backend.onRegister = nil
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(backend.unregistered.isEmpty, "not sendable from B's session")

        backend.currentUID = uidA
        session.accountDidChange(to: uidA)
        await waitUntil("orphan binding unregistered") { self.backend.unregistered == [self.binding1] }
        XCTAssertEqual(store.pendingUnregisters(now: clock), [])
    }

    func testAccountSwitchDuringPendingRegistrationQueuesNothing() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .pending, new: inst)]
        backend.onRegister = { [unowned self] in
            self.session.accountDidChange(to: self.uidB)
            self.backend.currentUID = self.uidB
        }
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertNil(store.binding)
        XCTAssertEqual(store.pendingUnregisters(now: clock), [], "a pending binding never receives alerts and expires (R3/R8)")
    }

    func testRegistrationRefusedWhenBackendAndSessionDisagree() async {
        let r = await optedInRegistrar()
        backend.currentUID = uidB           // backend already moved, session not yet
        backend.registerResults = [reg(binding1, .active)]
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertFalse(backend.calls.contains { $0.hasPrefix("register") })
        XCTAssertNil(store.binding)
    }

    // MARK: Silent challenge

    func testSilentChallengeConfirmsWithInstallationAndActivates() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .pending, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        backend.confirmResult = .active(bindingID: binding1)
        let nonce = String(repeating: "5a", count: 16)
        let outcome = await r.handleSilentPush(["aps": ["content-available": 1],
                                                "challenge_id": binding2.uppercased(), "nonce": nonce])
        XCTAssertEqual(outcome, .newData)
        XCTAssertEqual(backend.confirmArgs?.0, PushChallenge(challengeID: binding2, nonce: nonce))
        XCTAssertEqual(backend.confirmArgs?.1, inst)
        XCTAssertEqual(backend.confirmArgs?.2, tokenHex)
        XCTAssertEqual(store.binding?.state, "active")
        XCTAssertTrue(r.isBindingActive)
    }

    func testRejectedOrExpiredChallengeKeepsPending() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .pending, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        for result in [PushChallengeResult.rejected, .expired] {
            backend.confirmResult = result
            let o = await r.handleSilentPush(["challenge_id": binding2, "nonce": String(repeating: "5a", count: 16)])
            XCTAssertEqual(o, .noData)
            XCTAssertEqual(store.binding?.state, "pending")
        }
    }

    func testMalformedSilentPushIsIgnored() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .pending, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        let bad: [[AnyHashable: Any]] = [
            ["challenge_id": binding2, "nonce": "short"],
            ["challenge_id": "not-a-uuid", "nonce": String(repeating: "5a", count: 16)],
            ["challenge_id": binding2, "nonce": String(repeating: "zz", count: 16)],
            ["challenge_id": binding2, "nonce": String(repeating: "5a", count: 16), "kind": "invite"],
            [:],
        ]
        for info in bad {
            let o = await r.handleSilentPush(info)
            XCTAssertEqual(o, .noData)
        }
        XCTAssertFalse(backend.calls.contains("confirm"))
    }

    func testSilentPushWithoutInstallationDoesNothing() async {
        let r = await optedInRegistrar()
        let o = await r.handleSilentPush(["challenge_id": binding2, "nonce": String(repeating: "5a", count: 16)])
        XCTAssertEqual(o, .noData)
        XCTAssertFalse(backend.calls.contains("confirm"))
    }

    // MARK: Sign-out (addendum §1.1, R19)

    func testOnlineSignOutUnregistersByBindingAndClearsLocally() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        await r.prepareForSignOut()
        XCTAssertEqual(backend.unregistered, [binding1])
        XCTAssertNil(store.binding)
        XCTAssertEqual(store.installation, inst, "installation stays (device-level, R7)")
        XCTAssertEqual(store.pendingUnregisters(now: clock), [])
        XCTAssertEqual(system.unregisterCalls, 1)
        XCTAssertEqual(system.removedAll, 1)
        XCTAssertFalse(r.isOptedIn, "the next account starts with push off")
    }

    func testOfflineSignOutDefersUnregisterAndFlushesForSameAccountOnly() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        backend.failUnregister = .network
        await r.prepareForSignOut()
        XCTAssertEqual(store.pendingUnregisters(now: clock).map(\.bindingID), [binding1])
        XCTAssertEqual(store.pendingUnregisters(now: clock).first?.accountID, uidA)
        XCTAssertEqual(system.unregisterCalls, 1, "local APNs unregister happens anyway")

        // Another account on this device: the deferred call is NOT sent for it.
        backend.failUnregister = nil
        backend.calls = []
        session.accountDidChange(to: uidB)
        backend.currentUID = uidB
        await r.flushPendingUnregisters()
        XCTAssertEqual(backend.calls, [])
        XCTAssertEqual(store.pendingUnregisters(now: clock).count, 1)

        // The same account again: flushed BEFORE the new registration.
        session.accountDidChange(to: uidA)
        backend.currentUID = uidA
        system.status = .authorized
        _ = await r.optIn()
        backend.registerResults = [reg(binding2, .active)]
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertEqual(backend.calls, ["unregister:\(binding1)", "register:0001:development", "initPrefs"])
        XCTAssertEqual(store.pendingUnregisters(now: clock), [])
    }

    /// Polls the main actor until `condition` holds (account-switch handlers
    /// run in a Task). Fails after ~2 s.
    func waitUntil(_ message: String, _ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out: \(message)")
    }

    /// Offline sign-out of an active binding, then the device is "back online".
    func offlineSignOutOfActiveBinding(_ r: PushRegistrar) async {
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        backend.failUnregister = .network
        await r.prepareForSignOut()
        XCTAssertFalse(r.isOptedIn)
        XCTAssertEqual(store.pendingUnregisters(now: clock).map(\.bindingID), [binding1])
        backend.failUnregister = nil
        backend.calls = []
    }

    // F-D2-1: the deferred unregister must not wait for a new push opt-in.
    func testDeferredUnregisterRunsWhenSameAccountSignsInAgainWithoutOptingIn() async {
        let r = await optedInRegistrar()
        await r.start()                                   // follows account switches
        await offlineSignOutOfActiveBinding(r)
        let registersBefore = system.registerCalls

        backend.currentUID = nil                          // signed out
        session.accountDidChange(to: nil)
        try? await Task.sleep(nanoseconds: 50_000_000)    // let the switch handler run
        XCTAssertEqual(backend.calls, [], "nobody signed in: nothing can be sent")
        backend.currentUID = uidA                         // same account signs in again, push still off
        session.accountDidChange(to: uidA)
        await waitUntil("deferred unregister sent") { self.backend.unregistered == [self.binding1] }

        XCTAssertEqual(backend.calls, ["unregister:\(binding1)"], "no registration while not opted in")
        XCTAssertEqual(store.pendingUnregisters(now: clock), [])
        XCTAssertFalse(r.isOptedIn, "the flush does not turn push back on")
        XCTAssertEqual(system.registerCalls, registersBefore, "no APNs registration without opt-in")
        XCTAssertEqual(system.authorizationRequests, 0, "never prompts")
    }

    func testDeferredUnregisterRunsAtNextLaunchWithoutOptIn() async {
        let r = await optedInRegistrar()
        await offlineSignOutOfActiveBinding(r)
        // The user stays signed in to the same account; the app relaunches online.
        let relaunched = makeRegistrar()
        XCTAssertFalse(relaunched.isOptedIn)
        await relaunched.start()
        XCTAssertEqual(backend.unregistered, [binding1])
        XCTAssertEqual(store.pendingUnregisters(now: clock), [])
        XCTAssertFalse(backend.calls.contains { $0.hasPrefix("register") })
    }

    func testDeferredUnregisterIsNotSentForADifferentAccountWithoutOptIn() async {
        let r = await optedInRegistrar()
        await r.start()
        await offlineSignOutOfActiveBinding(r)
        backend.currentUID = uidB
        session.accountDidChange(to: uidB)                // another account, push off
        await r.resume()                                  // and the switch handler's own resume
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(backend.calls, [], "B's session cannot (and must not) unregister A's binding")
        XCTAssertEqual(store.pendingUnregisters(now: clock).map(\.bindingID), [binding1])
        XCTAssertEqual(store.pendingUnregisters(now: clock).first?.accountID, uidA)

        // A signs in again later, still without opting in: now it is sent.
        backend.currentUID = uidA
        session.accountDidChange(to: uidA)
        await waitUntil("sent for the owner account") { self.backend.unregistered == [self.binding1] }
        XCTAssertEqual(store.pendingUnregisters(now: clock), [])
    }

    func testDeferredUnregisterStaysQueuedWhileStillOffline() async {
        let r = await optedInRegistrar()
        await offlineSignOutOfActiveBinding(r)
        backend.failUnregister = .network
        await r.resume()
        XCTAssertEqual(store.pendingUnregisters(now: clock).map(\.bindingID), [binding1], "retried at the next launch or switch")
    }

    func testPendingBindingIsNotDeferredOnOfflineSignOut() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .pending, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        backend.failUnregister = .network
        await r.prepareForSignOut()
        XCTAssertEqual(store.pendingUnregisters(now: clock), [], "server unregister is a no-op for pending (R19)")
        XCTAssertNil(store.binding)
    }

    func testDeferredUnregistersExpireAndAreCapped() {
        for i in 0..<12 {
            store.addPendingUnregister(PendingPushUnregister(
                bindingID: "b\(i)", accountID: uidA, createdAt: clock), now: clock)
        }
        XCTAssertEqual(store.pendingUnregisters(now: clock).count, PushCredentialStore.pendingUnregisterCap)
        let later = clock.addingTimeInterval(PushCredentialStore.pendingUnregisterLifetime + 1)
        XCTAssertEqual(store.pendingUnregisters(now: later), [], "a binding unseen for 30 days no longer receives (R8)")
    }

    func testAccountDeletionClearsBindingAndThatAccountsDeferredCalls() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        store.addPendingUnregister(PendingPushUnregister(bindingID: "old-a", accountID: uidA, createdAt: clock), now: clock)
        store.addPendingUnregister(PendingPushUnregister(bindingID: "old-b", accountID: uidB, createdAt: clock), now: clock)
        r.accountDeleted(accountID: uidA)
        XCTAssertNil(store.binding)
        XCTAssertEqual(store.pendingUnregisters(now: clock).map(\.bindingID), ["old-b"])
        XCTAssertEqual(system.unregisterCalls, 1)
        XCTAssertFalse(r.isOptedIn)
    }

    // F-D2-2: only a confirmed deletion forgets the binding.
    func testDeletionNeedingReauthReleasesTheBindingLikeASignOut() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        store.addPendingUnregister(PendingPushUnregister(bindingID: "old-a", accountID: uidA, createdAt: clock), now: clock)
        await r.accountDeletionFinished(.requiresReauth, accountID: uidA)
        XCTAssertTrue(backend.unregistered.contains(binding1), "the account still exists: server unregister")
        XCTAssertEqual(store.pendingUnregisters(now: clock).map(\.bindingID), ["old-a"],
                       "deferred calls of the still-existing account are kept")
        XCTAssertNil(store.binding)
        XCTAssertFalse(r.isOptedIn)
    }

    func testDeletionNeedingReauthWhileOfflineDefersTheUnregister() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        backend.failUnregister = .network
        await r.accountDeletionFinished(.requiresReauth, accountID: uidA)
        XCTAssertEqual(store.pendingUnregisters(now: clock).map(\.bindingID), [binding1],
                       "not forgotten: the binding still exists on the server")
        XCTAssertEqual(store.pendingUnregisters(now: clock).first?.accountID, uidA)
    }

    func testConfirmedDeletionForgetsBindingAndDeferredCallsWithoutServerCall() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        store.addPendingUnregister(PendingPushUnregister(bindingID: "old-a", accountID: uidA, createdAt: clock), now: clock)
        backend.calls = []
        await r.accountDeletionFinished(.success, accountID: uidA)
        XCTAssertEqual(backend.calls, [], "bindings cascaded with the account")
        XCTAssertNil(store.binding)
        XCTAssertEqual(store.pendingUnregisters(now: clock), [])
        XCTAssertEqual(system.unregisterCalls, 1)
    }

    // MARK: Launch

    func testLaunchReRegistersOnlyWhenOptedInAndAuthorized() async {
        let r = await optedInRegistrar()
        let before = system.registerCalls
        await r.resume()
        XCTAssertEqual(system.registerCalls, before + 1)
        system.status = .denied
        await r.resume()
        XCTAssertEqual(system.registerCalls, before + 1, "permission revoked in iOS Settings: no registration")
    }

    // MARK: Local acceptance gaps (docs/push/PUSH_LOCAL_ACCEPTANCE_1.2.1.he.md)

    /// Shared device: when another account becomes current, alerts already
    /// delivered for the previous account are removed, the previous binding is
    /// never routed for the new account, and the new account never unregisters
    /// the previous account's binding (that is the previous owner's call, R19).
    func testAccountSwitchClearsThePreviousAccountsAlertsAndNeverUsesItsBinding() async {
        let r = await optedInRegistrar()
        await r.start()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertEqual(r.bindingID(for: uidA), binding1)
        let removedBefore = system.removedAll

        backend.currentUID = uidB
        session.accountDidChange(to: uidB)
        for _ in 0..<20 { await Task.yield() }

        XCTAssertGreaterThan(system.removedAll, removedBefore, "A's delivered alerts are cleared")
        XCTAssertNil(r.bindingID(for: uidB), "B has no binding until it registers its own")
        XCTAssertFalse(backend.calls.contains { $0.hasPrefix("unregister:") })
    }

    /// Permission denied from the Settings toggle: the toggle stays off, an
    /// explanation is shown, nothing is registered or fetched, no crash.
    func testSettingsToggleWithDeniedPermissionStaysOffAndExplains() async {
        system.grant = false
        let r = makeRegistrar()
        let model = PushSettingsModel(registrar: r)
        await model.setEnabled(true)
        XCTAssertFalse(model.isOptedIn)
        XCTAssertFalse(model.canSetNames)
        XCTAssertNotNil(model.message)
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(system.registerCalls, 0)
        await model.load()
        XCTAssertEqual(model.preferences, .off)
        XCTAssertEqual(backend.calls, [], "nothing registered or fetched while off")

        // Already denied in iOS Settings: no second prompt, still off.
        await model.setEnabled(true)
        XCTAssertFalse(model.isOptedIn)
        XCTAssertEqual(system.authorizationRequests, 1)
        XCTAssertEqual(system.registerCalls, 0)
    }

    /// Notifications turned off for the app in iOS Settings after opting in:
    /// on Settings appear / scene active the toggle shows off with the
    /// "iOS Settings" message; the opt-in and the server binding are kept
    /// (no automatic unregister), and turning iOS back on shows it on again.
    func testSettingsReflectsPermissionRevokedInIOSWithoutUnregistering() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        let model = PushSettingsModel(registrar: r)
        await model.load()
        XCTAssertTrue(model.isOptedIn)
        XCTAssertNil(model.message)

        system.status = .denied
        await model.refresh()
        XCTAssertFalse(model.isOptedIn, "the toggle reflects iOS Settings")
        XCTAssertFalse(model.canSetNames)
        XCTAssertEqual(model.message, PushSettingsModel.blockedInIOSMessage)
        XCTAssertEqual(r.isSystemAuthorized, false)
        XCTAssertTrue(r.isOptedIn, "the opt-in is kept")
        XCTAssertEqual(store.binding?.bindingID, binding1, "binding kept locally")
        XCTAssertTrue(backend.unregistered.isEmpty, "no automatic server unregister")
        let callsWhileBlocked = backend.calls.count
        await model.load()
        XCTAssertEqual(backend.calls.count, callsWhileBlocked, "no preference fetch while blocked")
        XCTAssertEqual(system.authorizationRequests, 0, "never prompts on refresh")

        system.status = .authorized
        await model.load()
        XCTAssertTrue(model.isOptedIn, "back on once iOS allows it again")
        XCTAssertNil(model.message)
        XCTAssertEqual(backend.calls.last, "getPrefs:\(binding1)")
    }

    func testRefreshAuthorizationIsInertWhenFlagOff() async {
        enabled = false
        system.status = .denied
        let r = makeRegistrar()
        let ok = await r.refreshAuthorization()
        XCTAssertFalse(ok)
        XCTAssertNil(r.isSystemAuthorized)
    }

    /// Turning push off in Settings releases this device's binding on the
    /// server and leaves the toggle off.
    func testSettingsToggleOffReleasesTheBinding() async {
        system.status = .authorized
        let r = makeRegistrar()
        let model = PushSettingsModel(registrar: r)
        await model.setEnabled(true)
        XCTAssertTrue(model.isOptedIn)
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        await model.setEnabled(false)
        XCTAssertFalse(model.isOptedIn)
        XCTAssertEqual(backend.unregistered, [binding1])
        XCTAssertNil(store.binding)
    }

    // MARK: Categories at the first opt-in (owner decision 2026-12-20)

    private let allOn = PushPreferences(friendRequests: true, duelInvites: true, inviteAccepted: true, rematch: true)

    func testFirstOptInTurnsTheFourCategoriesOnButNotNames() async {
        let model = PushSettingsModel(registrar: makeRegistrar())
        XCTAssertEqual(backend.calls, [], "nothing before the player turns it on")
        await model.setEnabled(true)
        XCTAssertTrue(model.arePreferencesKnown)
        XCTAssertEqual(model.preferences, allOn)
        XCTAssertFalse(model.preferences.lockScreenNames)
        XCTAssertNil(defaults.string(forKey: PushRegistrar.pendingDefaultsKey))
    }

    func testDeniedPermissionTurnsNothingOn() async {
        system.grant = false
        let model = PushSettingsModel(registrar: makeRegistrar())
        await model.setEnabled(true)
        XCTAssertFalse(backend.calls.contains("initPrefs"))
        XCTAssertNil(defaults.string(forKey: PushRegistrar.pendingDefaultsKey))
    }

    func testMainSwitchOffAndOnAndRelaunchKeepTheChoices() async {
        let model = PushSettingsModel(registrar: makeRegistrar())
        await model.setEnabled(true)
        var chosen = model.preferences
        chosen.rematch = false
        chosen.duelInvites = false
        await model.save(chosen)
        await model.setEnabled(false)
        await model.setEnabled(true)
        XCTAssertEqual(model.preferences, chosen)

        let relaunched = PushSettingsModel(registrar: makeRegistrar())
        await relaunched.load()
        XCTAssertEqual(relaunched.preferences, chosen)

        await relaunched.save(.off)   // "all four off" is a choice too
        await relaunched.setEnabled(false)
        await relaunched.setEnabled(true)
        XCTAssertEqual(relaunched.preferences, .off)
    }

    /// First opt-in without a connection: sent later, exactly once.
    func testFirstOptInOfflineIsCompletedLater() async {
        backend.failInit = .network
        backend.failGetPreferences = .network
        let r = makeRegistrar()
        let model = PushSettingsModel(registrar: r)
        await model.setEnabled(true)
        XCTAssertFalse(model.arePreferencesKnown)
        XCTAssertEqual(model.message, PushSettingsModel.notLoadedMessage)
        XCTAssertEqual(defaults.string(forKey: PushRegistrar.pendingDefaultsKey), uidA)

        backend.failInit = nil
        backend.failGetPreferences = nil
        await r.resume()
        XCTAssertEqual(backend.preferences, allOn)
        XCTAssertNil(defaults.string(forKey: PushRegistrar.pendingDefaultsKey))
        let sent = backend.calls.filter { $0 == "initPrefs" }.count
        await model.load()
        XCTAssertNil(model.message)
        XCTAssertEqual(backend.calls.filter { $0 == "initPrefs" }.count, sent, "sent once")
    }

    func testPendingDefaultsNeverReachAnotherAccount() async {
        backend.failInit = .network
        let r = makeRegistrar()
        _ = await r.optIn()
        backend.failInit = nil
        backend.currentUID = uidB
        session.accountDidChange(to: uidB)
        await r.resume()
        XCTAssertFalse(backend.calls.contains("initPrefs"))
    }

    /// A guest signs in to an existing account without signing out first.
    func testSigningInToAnotherAccountStartsWithPushOff() async throws {
        let r = await optedInRegistrar()
        await r.start()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        _ = try await r.setLockScreenNames(true)
        backend.calls = []
        backend.currentUID = uidB
        session.accountDidChange(to: uidB)
        await r.didRegister(deviceToken: tokenBytes)   // a token callback before the switch was handled
        await waitUntil("push turned off for B") { !r.isOptedIn }
        XCTAssertEqual(backend.calls, [], "B registers nothing and gets no categories")
        XCTAssertEqual(store.pendingUnregisters(now: clock).map(\.bindingID), [binding1])
        XCTAssertFalse(makeRegistrar().isOptedIn, "still off after a relaunch")
    }

    /// Linking keeps the account id; a session gap or relaunch is no switch.
    func testSameAccountKeepsPushOnAcrossRelaunchAndSessionGap() async {
        let r = await optedInRegistrar()
        await r.start()
        session.accountDidChange(to: nil)
        for _ in 0..<20 { await Task.yield() }
        session.accountDidChange(to: uidA)
        await r.resume()
        XCTAssertTrue(r.isOptedIn)
        let relaunched = makeRegistrar()
        await relaunched.start()
        XCTAssertTrue(relaunched.isOptedIn)
    }

    /// First launch offline: the app runs on a temporary device id until the
    /// first sign-in works. That is not another player.
    func testOptInBeforeTheFirstAccountIsKeptByIt() async {
        backend.currentUID = nil
        session.accountDidChange(to: "device-temporary-id")
        let r = makeRegistrar()
        await r.start()
        let ok = await r.optIn()
        XCTAssertTrue(ok)
        backend.currentUID = uidA
        session.accountDidChange(to: uidA)
        await waitUntil("defaults reach the first account") { self.backend.calls.contains("initPrefs") }
        XCTAssertTrue(r.isOptedIn)
        XCTAssertEqual(backend.preferences, allOn)
    }

    /// A failed re-read must not leave an old position on screen.
    func testFailedReloadHidesOldPositions() async {
        let model = PushSettingsModel(registrar: await optedInRegistrar())
        await model.load()
        XCTAssertTrue(model.arePreferencesKnown)
        backend.failGetPreferences = .network
        await model.load()
        XCTAssertFalse(model.arePreferencesKnown)
        XCTAssertEqual(model.message, PushSettingsModel.notLoadedMessage)
    }

    /// Names are restored after the screen loaded: the switch must follow.
    func testOpenSettingsShowsRestoredNames() async throws {
        let r = await optedInRegistrar()
        backend.tracksNames = true
        let model = PushSettingsModel(registrar: r)
        backend.registerResults = [reg(binding1, .active, new: inst), reg(binding2, .active)]
        await r.didRegister(deviceToken: tokenBytes)
        await waitUntil("loaded after the registration") { model.arePreferencesKnown }
        var on = model.preferences
        on.lockScreenNames = true
        await model.save(on)
        await model.setEnabled(false)
        await model.setEnabled(true)
        XCTAssertTrue(model.arePreferencesKnown)
        XCTAssertFalse(model.preferences.lockScreenNames, "no binding yet")
        await r.didRegister(deviceToken: tokenBytes)
        await waitUntil("the switch shows what the server does") { model.preferences.lockScreenNames }
        XCTAssertTrue(backend.namesOn.contains(binding2))
    }

    /// The defaults call fails but the read works: "all off" must not be shown
    /// as the player's choice, nor be editable.
    func testPendingDefaultsAreNotShownAsAllOff() async {
        backend.failInit = .network
        let model = PushSettingsModel(registrar: makeRegistrar())
        await model.setEnabled(true)
        XCTAssertFalse(model.arePreferencesKnown)
        await model.save(PushPreferences(friendRequests: true))
        XCTAssertFalse(backend.calls.contains("setPrefs"))
        backend.failInit = nil
        await model.load()
        XCTAssertTrue(model.arePreferencesKnown)
        XCTAssertEqual(model.preferences, allOn)
    }

    func testTurningOffDuringRegistrationReleasesTheBinding() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        backend.onRegister = { await r.optOut() }
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertNil(store.binding)
        XCTAssertFalse(r.isBindingActive)
        XCTAssertEqual(backend.unregistered, [binding1])
    }

    func testTurningOffBeforeTheDefaultsWereSentCancelsThem() async {
        backend.failInit = .network
        let r = makeRegistrar()
        _ = await r.optIn()
        await r.optOut()
        XCTAssertNil(defaults.string(forKey: PushRegistrar.pendingDefaultsKey))
    }

    /// Editing before the saved values are known would overwrite them.
    func testCategoriesCannotBeSavedBeforeTheyAreLoaded() async {
        backend.hasSavedPreferences = true
        backend.preferences = allOn
        backend.failGetPreferences = .network
        let model = PushSettingsModel(registrar: makeRegistrar())
        await model.setEnabled(true)
        await model.save(PushPreferences(friendRequests: true))
        XCTAssertFalse(backend.calls.contains("setPrefs"))
        XCTAssertEqual(backend.preferences, allOn)
    }

    func testLockScreenNamesChoiceSurvivesTheMainSwitchButNotSignOut() async throws {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst), reg(binding2, .active)]
        await r.didRegister(deviceToken: tokenBytes)
        _ = try await r.setLockScreenNames(true)
        await r.optOut()
        _ = await r.optIn()
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertTrue(backend.calls.contains("names:\(binding2):true"), "restored on the new binding")

        await r.prepareForSignOut()
        backend.calls = []
        backend.registerResults = [reg(binding1, .active)]
        _ = await r.optIn()
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertFalse(backend.calls.contains { $0.hasPrefix("names:") }, "hidden again after sign-out")
    }

    func testLockScreenNamesTurnedOffStayOff() async throws {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst), reg(binding2, .active)]
        await r.didRegister(deviceToken: tokenBytes)
        _ = try await r.setLockScreenNames(true)
        _ = try await r.setLockScreenNames(false)
        await r.optOut()
        _ = await r.optIn()
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertFalse(backend.calls.contains("names:\(binding2):true"))
    }

    /// Marketing alerts do not exist; adding a kind must be a deliberate change.
    func testOnlyTheFourGameKindsExist() {
        XCTAssertEqual(Set(PushKind.allCases.map(\.rawValue)), ["invite", "rematch", "invite_accepted", "friend_request"])
    }

    // MARK: Settings switch state (no ON before iOS answered)

    func testToggleStateIsNeverOnBeforeThePermissionIsKnown() {
        let f = PushToggleState.resolve
        // Idle.
        XCTAssertEqual(f(true, nil, nil), .checking)
        XCTAssertEqual(f(true, true, nil), .on)
        XCTAssertEqual(f(true, false, nil), .off)
        for known in [nil, true, false] as [Bool?] {
            XCTAssertEqual(f(false, known, nil), .off, "never opted in: off whatever iOS says")
            for optedIn in [true, false] {
                XCTAssertEqual(f(optedIn, known, true), .checking, "turning on waits for the iOS answer")
                XCTAssertEqual(f(optedIn, known, false), .off, "turning off shows at once")
            }
        }
    }

    func testSettingsOpenedBeforeTheCheckFinishesShowsNoPosition() async {
        for (status, expected) in [(UNAuthorizationStatus.authorized, PushToggleState.on), (.denied, .off)] {
            defaults.set(true, forKey: PushRegistrar.optInKey)   // opted in on an earlier launch
            system.status = status
            let model = PushSettingsModel(registrar: makeRegistrar())
            XCTAssertEqual(model.toggle, .checking)
            var during: [PushToggleState] = []
            system.whileChecking = { during.append(model.toggle) }
            await model.load()
            system.whileChecking = nil
            XCTAssertEqual(during, [.checking])
            XCTAssertEqual(model.toggle, expected)
        }
    }

    func testLaunchSettlesTheStateBeforeSettingsOpens() async {
        defaults.set(true, forKey: PushRegistrar.optInKey)
        system.status = .authorized
        let r = makeRegistrar()
        await r.resume()
        let model = PushSettingsModel(registrar: r)
        XCTAssertEqual(model.toggle, .on, "known from launch: no intermediate state")
        var during: [PushToggleState] = []
        system.whileChecking = { during.append(model.toggle) }
        await model.refresh()
        XCTAssertEqual(during, [.on], "a re-check keeps the known state")
        XCTAssertEqual(model.toggle, .on)
    }

    func testToggleWhileTheChangeIsRunning() async {
        let r = makeRegistrar()
        let model = PushSettingsModel(registrar: r)
        var prompting: [PushToggleState] = []
        system.whilePrompting = { prompting.append(model.toggle) }
        await model.setEnabled(true)
        XCTAssertEqual(prompting, [.checking], "not ON while the iOS prompt is open")
        XCTAssertEqual(model.toggle, .on)
        XCTAssertFalse(model.isBusy)

        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        var releasing: [PushToggleState] = []
        backend.onUnregister = { releasing.append(model.toggle) }
        await model.setEnabled(false)
        XCTAssertEqual(releasing, [.off], "off at once, not after the server answered")
        XCTAssertEqual(model.toggle, .off)
        XCTAssertFalse(model.isBusy)
    }

    /// The binding arrives after opt-in: Settings must re-render by itself.
    func testSettingsRefreshesWhenTheBindingArrives() async {
        let r = makeRegistrar()
        let model = PushSettingsModel(registrar: r)
        await model.setEnabled(true)
        var changes = 0
        let sub = model.objectWillChange.sink { changes += 1 }
        backend.registerResults = [reg(binding1, .pending, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        XCTAssertGreaterThan(changes, 0)
        sub.cancel()
    }

    /// The names switch must show what the server holds: names that are still
    /// on for the Lock Screen must never be displayed as off, or the reverse.
    func testSaveShowsOnlyWhatTheServerConfirmed() async {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        let model = PushSettingsModel(registrar: r)
        await model.load()
        backend.failSetPreferences = .network

        var names = model.preferences
        names.lockScreenNames = true
        await model.save(names)
        XCTAssertTrue(model.preferences.lockScreenNames, "saved by its own call")
        XCTAssertNil(model.message)
        XCTAssertFalse(backend.calls.contains("setPrefs"), "categories did not change")

        var both = model.preferences
        both.lockScreenNames = false
        both.rematch = false
        await model.save(both)
        XCTAssertFalse(model.preferences.lockScreenNames, "names call succeeded")
        XCTAssertTrue(model.preferences.rematch, "category call failed: still on, as on the server")
        XCTAssertNotNil(model.message)

        backend.namesSaved = false   // the binding is gone on the server
        names = model.preferences
        names.lockScreenNames = true
        await model.save(names)
        XCTAssertFalse(model.preferences.lockScreenNames)
        XCTAssertNotNil(model.message)
    }

    // MARK: Preferences

    func testPreferencesUseThisDevicesBindingAndNamesDefaultOff() async throws {
        let r = await optedInRegistrar()
        backend.registerResults = [reg(binding1, .active, new: inst)]
        await r.didRegister(deviceToken: tokenBytes)
        let p = try await r.loadPreferences()
        XCTAssertFalse(p.lockScreenNames)
        XCTAssertEqual(backend.calls.last, "getPrefs:\(binding1)")
        _ = try await r.setLockScreenNames(true)
        XCTAssertEqual(backend.calls.last, "names:\(binding1):true")
    }

    // MARK: Decoders (strict)

    func testDecoders() {
        XCTAssertNil(PushPreferences.decode(["friend_requests": true]))
        XCTAssertEqual(PushPreferences.decode(["friend_requests": true, "duel_invites": false,
                                               "invite_accepted": false, "rematch": true, "lock_screen_names": true]),
                       PushPreferences(friendRequests: true, rematch: true, lockScreenNames: true))
        let r = PushRegistration.decode(["binding_id": binding1, "state": "pending",
                                         "installation_id": inst.id, "installation_secret": "short"])
        XCTAssertEqual(r?.state, .pending)
        XCTAssertNil(r?.newInstallation, "a malformed secret is never stored")
        XCTAssertNil(PushRegistration.decode(["binding_id": binding1, "state": "contested"]))
        XCTAssertEqual(PushChallengeResult.decode(["status": "active"]), .rejected)
        XCTAssertEqual(PushChallengeResult.decode(["status": "proven"]), .proven)
        XCTAssertEqual(PushChallengeResult.decode(nil), .rejected)
    }

    func testErrorMappingCarriesNoValues() {
        XCTAssertEqual(SupabaseService.pushFailure(for: PushBackendError.rateLimited), .rateLimited)
        XCTAssertEqual(SupabaseService.pushFailure(for: URLError(.notConnectedToInternet)), .network)
    }

    // MARK: Keychain

    func testKeychainItemsAreThisDeviceOnlyAfterFirstUnlock() throws {
        let service = "com.perfecttap.push.tests.\(UUID().uuidString)"
        let keychain = KeychainPushStorage(service: service)
        keychain.write(Data("x".utf8), for: "probe")
        defer { keychain.write(nil, for: "probe") }
        guard keychain.read("probe") != nil else {
            throw XCTSkip("Keychain unavailable in this test host")
        }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service, kSecAttrAccount as String: "probe",
                                kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(q as CFDictionary, &out), errSecSuccess)
        let attrs = out as? [String: Any]
        XCTAssertEqual(attrs?[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertNotEqual(attrs?[kSecAttrSynchronizable as String] as? Bool, true)

        let store = PushCredentialStore(storage: keychain)
        store.installation = inst
        XCTAssertEqual(PushCredentialStore(storage: keychain).installation, inst)
        store.installation = nil
        XCTAssertNil(store.installation)
    }
}
