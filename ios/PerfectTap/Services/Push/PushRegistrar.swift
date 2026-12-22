import Combine
import Foundation
import UIKit
import UserNotifications

// MARK: - 1.2.1 push: registration, proof-of-possession, sign-out
//
// docs/push/PUSH_1.2.1.md. Behind FeatureFlags.pushEnabled (YES in Release /
// Release-IAP, NO in Debug unless -PTPushEnabled). With the flag off nothing here runs: no permission
// prompt, no APNs registration, no server call.
//
// Server model (D0 report §10): a new (installation, token) pair is PENDING
// until the device echoes the nonce of a silent challenge push it received
// (handleSilentPush → confirm_push_challenge). Only active bindings receive
// alerts. Sign-out unregisters by binding_id (online) or defers it
// (pendingUnregister, R19); the device also stops APNs delivery locally and
// clears delivered notifications. None of the three is guaranteed (addendum §1.1).

/// System notification APIs (faked in tests).
@MainActor
protocol PushSystem: AnyObject {
    func authorizationStatus() async -> UNAuthorizationStatus
    func requestAuthorization() async -> Bool
    func registerForRemoteNotifications()
    func unregisterForRemoteNotifications()
    func removeDeliveredNotifications(withIdentifiers ids: [String])
    func removeAllDeliveredPushNotifications()
}

@MainActor
final class LivePushSystem: PushSystem {
    private var center: UNUserNotificationCenter { .current() }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await center.notificationSettings().authorizationStatus
    }

    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func registerForRemoteNotifications() { UIApplication.shared.registerForRemoteNotifications() }
    func unregisterForRemoteNotifications() { UIApplication.shared.unregisterForRemoteNotifications() }

    func removeDeliveredNotifications(withIdentifiers ids: [String]) {
        guard !ids.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    /// Only our four categories (identifier = `<kind>:<source_id>`).
    func removeAllDeliveredPushNotifications() {
        let center = self.center
        center.getDeliveredNotifications { delivered in
            let ids = delivered.map(\.request.identifier).filter { id in
                PushKind.allCases.contains { id.hasPrefix($0.rawValue + ":") }
            }
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }
}

@MainActor
final class PushRegistrar: ObservableObject {

    static let shared = PushRegistrar()

    enum SilentPushOutcome: Equatable { case newData, noData, failed }

    /// The user turned push on in Settings on this device (and iOS allowed it).
    @Published private(set) var isOptedIn: Bool
    /// The device's binding for the current account is active (proof done).
    @Published private(set) var isBindingActive = false
    /// Last known iOS notification authorization (refreshAuthorization()).
    /// nil until checked; false when the user turned notifications off for the
    /// app in iOS Settings. The opt-in and the server binding are kept as they
    /// are (no automatic unregister): turning it back on in iOS resumes push.
    @Published private(set) var isSystemAuthorized: Bool?

    /// Grows when a registration finished, with everything it applies (names,
    /// first-opt-in defaults): what the server holds may differ from what an
    /// open Settings screen loaded before it.
    @Published private(set) var registrationRevision = 0

    private let isEnabled: () -> Bool
    private let backendProvider: () -> PushBackend?
    private let store: PushCredentialStore
    private let system: PushSystem
    private let session: AccountSession
    private let defaults: UserDefaults
    private let environment: APNsEnvironment
    private let now: () -> Date
    private var switchSubscription: AnyCancellable?
    private var lastToken: String?

    static let optInKey = "perfecttap_push_opt_in"
    /// Account that turned push on ("" = before any account existed).
    static let optInAccountKey = "perfecttap_push_opt_in_account"
    /// Account whose first-opt-in defaults still have to reach the server ("" =
    /// turned on before any account existed: the first one seen).
    static let pendingDefaultsKey = "perfecttap_push_pending_defaults"
    /// Account → binding for which "Show names on Lock Screen" is on ("" = not
    /// applied yet). The server keeps the flag per binding, and each opt-in makes
    /// a new binding, so this device remembers the player's choice.
    static let lockScreenNamesKey = "perfecttap_push_lock_names"
    static let unregisterTimeout: TimeInterval = 5

    init(isEnabled: @escaping () -> Bool = { FeatureFlags.pushEnabled },
         backend: @escaping () -> PushBackend? = { Backend.shared as? PushBackend },
         store: PushCredentialStore = PushCredentialStore(),
         system: PushSystem? = nil,
         session: AccountSession? = nil,
         defaults: UserDefaults = .standard,
         environment: APNsEnvironment = .current,
         now: @escaping () -> Date = Date.init) {
        self.isEnabled = isEnabled
        self.backendProvider = backend
        self.store = store
        self.system = system ?? LivePushSystem()
        self.session = session ?? .shared
        self.defaults = defaults
        self.environment = environment
        self.now = now
        self.isOptedIn = defaults.bool(forKey: Self.optInKey)
        self.isBindingActive = store.binding.map { $0.state == "active" && $0.accountID == self.session.currentAccountID } ?? false
    }

    private var backend: PushBackend? { isEnabled() ? backendProvider() : nil }

    private var currentAccount: String? {
        guard let backend, let uid = AccountSession.normalize(backend.currentUID),
              uid == session.currentAccountID else { return nil }
        return uid
    }

    /// binding_id this device holds for `accountID` (NotificationRouter, R16).
    func bindingID(for accountID: String?) -> String? {
        guard let accountID, let b = store.binding, b.accountID == accountID else { return nil }
        return b.bindingID
    }

    // MARK: Launch / account switch

    /// App launch (flag on): re-register when opted in and still authorized,
    /// so the binding stays eligible (30-day last_seen, R8). Follows switches.
    func start() async {
        guard isEnabled() else { return }
        if switchSubscription == nil {
            switchSubscription = session.observeSwitches { [weak self] _ in
                guard let self else { return }
                Task { await self.accountChanged() }
            }
        }
        await resume()
    }

    func resume() async {
        guard isEnabled() else { return }
        // Deferred unregisters (R19) run whatever the opt-in state: an offline
        // sign-out turned push off, so gating them on isOptedIn would leave the
        // server binding active until the user re-enabled push (F-D2-1). The
        // flush sends only for the signed-in owner account.
        await flushPendingUnregisters()
        await turnOffForAnotherAccount()
        guard isOptedIn else { return }
        // Also records the result, so Settings normally opens with a known state.
        guard await refreshAuthorization() else { return }
        await applyPendingDefaults()
        system.registerForRemoteNotifications()   // → didRegister(deviceToken:)
    }

    private func accountChanged() async {
        isBindingActive = false
        if let b = store.binding, b.accountID != session.currentAccountID {
            // Not this account's binding: never route its alerts (router
            // compares binding ids per account). The server reassigns it on the
            // next registration of this installation (R7) or it lapses (R8).
            system.removeAllDeliveredPushNotifications()
        }
        await resume()
    }

    /// Push belongs to the account that turned it on. Signing in to a DIFFERENT
    /// account (a guest signing in to an existing one does not sign out first)
    /// starts with push off, like after a sign-out; linking keeps the same id.
    /// Otherwise the switch would stay on while that account has no category on.
    private func turnOffForAnotherAccount() async {
        guard isOptedIn, let account = currentAccount else { return }
        let owner = defaults.string(forKey: Self.optInAccountKey) ?? ""
        if owner.isEmpty { return defaults.set(account, forKey: Self.optInAccountKey) }
        guard owner != account else { return }
        setOptedIn(false)
        forgetLocalChoices(accountID: owner)
        await releaseBinding()   // the old account's session is gone: deferred (R19)
    }

    /// Re-reads the iOS authorization (Settings appear, scene becomes active).
    @discardableResult
    func refreshAuthorization() async -> Bool {
        guard isEnabled() else { return false }
        let authorized = await system.authorizationStatus() == .authorized
        if isSystemAuthorized != authorized { isSystemAuthorized = authorized }
        return authorized
    }

    // MARK: Opt-in / out (Settings)

    /// Asks iOS for permission ONLY here, after the user turned push on.
    @discardableResult
    func optIn() async -> Bool {
        guard isEnabled() else { return false }
        let status = await system.authorizationStatus()
        let granted = status == .authorized ? true : (status == .notDetermined ? await system.requestAuthorization() : false)
        isSystemAuthorized = granted
        guard granted else { return false }
        setOptedIn(true)
        // Only a server account owns the choice: before the first sign-in succeeds
        // (first launch offline) the app runs on a temporary device id.
        defaults.set(currentAccount ?? "", forKey: Self.optInAccountKey)
        defaults.set(currentAccount ?? "", forKey: Self.pendingDefaultsKey)
        system.registerForRemoteNotifications()
        return true   // Settings loads the categories next, which sends the defaults
    }

    /// Main switch off. The saved categories and the names choice are kept.
    func optOut() async {
        defaults.removeObject(forKey: Self.pendingDefaultsKey)
        await releaseBinding()
        setOptedIn(false)
    }

    /// Sends the first-opt-in defaults once; kept for later while offline (launch,
    /// registration and Settings retry). The server ignores the call for an
    /// account that already saved its preferences.
    private func applyPendingDefaults() async {
        guard isOptedIn, let backend, let account = currentAccount,
              let pending = defaults.string(forKey: Self.pendingDefaultsKey),
              pending.isEmpty || pending == account else { return }
        guard (try? await backend.initPushPreferences()) != nil else { return }
        // Cleared only if nothing newer (off/on, another account) replaced it.
        if defaults.string(forKey: Self.pendingDefaultsKey) == pending {
            defaults.removeObject(forKey: Self.pendingDefaultsKey)
        }
    }

    private func setOptedIn(_ value: Bool) {
        isOptedIn = value
        defaults.set(value, forKey: Self.optInKey)
    }

    // MARK: APNs callbacks

    func didRegister(deviceToken: Data) async {
        guard isEnabled(), isOptedIn, let backend else { return }
        let token = PushFormat.hex(deviceToken)
        lastToken = token
        await flushPendingUnregisters()   // before any new registration (§11.3)
        await turnOffForAnotherAccount()
        guard isOptedIn, let account = currentAccount else { return }
        let stamp = session.stamp
        do {
            let reg = try await backend.registerPushDevice(token: token, environment: environment,
                                                           installation: store.installation)
            if let inst = reg.newInstallation { store.installation = inst }
            guard session.isCurrent(stamp) else {
                // Account switched mid-call: the reply is not adopted locally,
                // but an active server binding for the previous account would
                // otherwise stay untracked (F-D2-8). Defer its unregister; it is
                // sent when that account is signed in again (flush), or lapses (R8).
                // A pending binding never receives alerts and expires (R3/R8).
                if reg.state == .active {
                    store.addPendingUnregister(PendingPushUnregister(bindingID: reg.bindingID, accountID: account,
                                                                     createdAt: now()), now: now())
                }
                return
            }
            guard isOptedIn else {
                // Turned off (or signed out) while the call was in flight: do not
                // leave a server binding the player no longer wants.
                let released = await unregisterWithTimeout(reg.bindingID, owner: account)
                if !released, reg.state == .active {
                    store.addPendingUnregister(PendingPushUnregister(bindingID: reg.bindingID, accountID: account,
                                                                     createdAt: now()), now: now())
                }
                return
            }
            store.binding = PushBindingRecord(bindingID: reg.bindingID, accountID: account, token: token,
                                              state: reg.state.rawValue, updatedAt: now())
            isBindingActive = reg.state == .active
            await restoreLockScreenNames(account: account, bindingID: reg.bindingID)
            await applyPendingDefaults()
            registrationRevision += 1
        } catch {
            // Fail closed: no binding change. Retried at the next launch.
        }
    }

    func didFailToRegister() {
        // Nothing to do: no token, no binding. The Settings row shows "Off".
    }

    // MARK: Silent challenge (R4/R5)

    /// `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`.
    /// Echoes the nonce with this installation's credentials; never logs it.
    func handleSilentPush(_ userInfo: [AnyHashable: Any]) async -> SilentPushOutcome {
        guard isEnabled(), isOptedIn, let challenge = PushChallenge.parse(userInfo) else { return .noData }
        guard let backend, let installation = store.installation,
              let token = store.binding?.token ?? lastToken else { return .noData }
        do {
            let result = try await backend.confirmPushChallenge(challenge, installation: installation, token: token)
            switch result {
            case .active(let bindingID):
                if var b = store.binding, b.bindingID == bindingID {
                    b.state = "active"
                    b.updatedAt = now()
                    store.binding = b
                    isBindingActive = b.accountID == session.currentAccountID
                }
                return .newData
            case .proven:
                return .newData
            case .expired, .rejected:
                return .noData
            }
        } catch {
            return .failed
        }
    }

    // MARK: Sign-out / deletion

    /// Call BEFORE the backend signs out (needs the old session). Best-effort:
    /// server unregister (or deferred), local APNs unregister, delivered
    /// notifications removed. The installation credentials stay (device-level).
    func prepareForSignOut() async {
        guard isEnabled() else { return }
        forgetLocalChoices(accountID: store.binding?.accountID ?? session.currentAccountID)
        await releaseBinding()
        setOptedIn(false)   // a new account starts with push off
    }

    /// Routes the outcome of a delete-account attempt (F-D2-2). Only a
    /// confirmed server deletion means the bindings cascaded; otherwise the
    /// account (and its active binding) still exists, so release it like a
    /// sign-out (server unregister, or deferred). Call while the session that
    /// attempted the deletion is still current.
    func accountDeletionFinished(_ result: BackendDeleteResult, accountID: String?) async {
        guard isEnabled() else { return }
        switch result {
        case .success:
            accountDeleted(accountID: accountID)
        case .requiresReauth, .noUser:
            await prepareForSignOut()
        }
    }

    /// The server account is gone (its bindings cascade-deleted). Call ONLY
    /// after the server confirmed the deletion.
    func accountDeleted(accountID: String?) {
        guard isEnabled() else { return }
        if let accountID { store.removePendingUnregisters(where: { $0.accountID == accountID }, now: now()) }
        forgetLocalChoices(accountID: accountID)
        store.binding = nil
        isBindingActive = false
        system.unregisterForRemoteNotifications()
        system.removeAllDeliveredPushNotifications()
        setOptedIn(false)
    }

    private func releaseBinding() async {
        if let b = store.binding {
            let online = await unregisterWithTimeout(b.bindingID, owner: b.accountID)
            if !online && b.state == "active" {
                store.addPendingUnregister(PendingPushUnregister(bindingID: b.bindingID, accountID: b.accountID,
                                                                 createdAt: now()), now: now())
            }
        }
        store.binding = nil
        isBindingActive = false
        system.unregisterForRemoteNotifications()
        system.removeAllDeliveredPushNotifications()
    }

    /// true = the server answered (revoked or no-op); false = must be deferred.
    private func unregisterWithTimeout(_ bindingID: String, owner: String) async -> Bool {
        guard let backend, currentAccount == owner else { return false }
        return await withTaskGroup(of: Bool?.self) { group in
            group.addTask { @MainActor in
                do { _ = try await backend.unregisterPushDevice(bindingID: bindingID); return true }
                catch PushBackendError.functionMissing { return true }
                catch { return false }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(Self.unregisterTimeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? false
        }
    }

    /// Deferred unregisters can only succeed for their own account (R19);
    /// others wait until that account is signed in again, or lapse.
    func flushPendingUnregisters() async {
        guard let account = currentAccount else { return }
        for item in store.pendingUnregisters(now: now()) where item.accountID == account {
            if await unregisterWithTimeout(item.bindingID, owner: account) {
                store.removePendingUnregisters(where: { $0.bindingID == item.bindingID }, now: now())
            }
        }
    }

    // MARK: Preferences (Settings)

    func loadPreferences() async throws -> PushPreferences {
        guard let backend else { throw PushBackendError.notSignedIn }
        await applyPendingDefaults()
        // First opt-in not saved yet: the server still answers "all off", which is
        // not what the player chose, and editing it would fix the others at off.
        if let pending = defaults.string(forKey: Self.pendingDefaultsKey), pending.isEmpty || pending == currentAccount {
            throw PushBackendError.network
        }
        return try await backend.getPushPreferences(bindingID: bindingID(for: currentAccount))
    }

    func savePreferences(_ preferences: PushPreferences) async throws -> PushPreferences {
        guard let backend else { throw PushBackendError.notSignedIn }
        var saved = try await backend.setPushPreferences(preferences)
        saved.lockScreenNames = preferences.lockScreenNames
        return saved
    }

    /// Per-device (binding) setting; needs a binding for the current account.
    func setLockScreenNames(_ enabled: Bool) async throws -> Bool {
        guard let backend, let account = currentAccount, let id = bindingID(for: account)
        else { throw PushBackendError.notSignedIn }
        guard try await backend.setPushLockScreenNames(bindingID: id, enabled: enabled) else { return false }
        setNamesBinding(enabled ? id : nil, account: account)
        return true
    }

    /// Main switch off → on creates a new binding with names off; the player's
    /// choice for this account on this device is applied to it again.
    private func restoreLockScreenNames(account: String, bindingID: String) async {
        guard let applied = namesBindings[account], applied != bindingID, let backend else { return }
        guard (try? await backend.setPushLockScreenNames(bindingID: bindingID, enabled: true)) == true else { return }
        // Not if the player changed it, or left the account, meanwhile.
        if namesBindings[account] == applied { setNamesBinding(bindingID, account: account) }
    }

    private var namesBindings: [String: String] {
        defaults.dictionary(forKey: Self.lockScreenNamesKey) as? [String: String] ?? [:]
    }

    private func setNamesBinding(_ bindingID: String?, account: String) {
        var all = namesBindings
        all[account] = bindingID
        defaults.set(all, forKey: Self.lockScreenNamesKey)
    }

    /// Sign-out / deletion: the next player on this device starts with names
    /// hidden. The categories stay on the server with the account.
    private func forgetLocalChoices(accountID: String?) {
        defaults.removeObject(forKey: Self.pendingDefaultsKey)
        if let accountID { setNamesBinding(nil, account: accountID) }
    }
}
