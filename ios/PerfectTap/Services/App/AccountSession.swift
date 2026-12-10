import Combine
import Foundation

// MARK: - AccountSession (PerfectTap 1.2.1, plan §8.5 / §9.1)
//
// The signed-in account plus a session epoch. Every presentation request carries
// the (accountID, epoch) it was created for. On an account switch or logout the
// epoch increments, switch observers run (PresentationCenter clears its queue and
// dismisses what is showing) and every account-scoped registration is cancelled.
//
// PRESENTATION ONLY. A stale stamp drops a toast/card/celebration; it never
// cancels, blocks or alters a financial redemption (StoreKit, ledger, economy
// RPCs keep their own server-authoritative exactly-once logic).
//
// Derived from `AuthViewModel.currentUID` (bound in PerfectTapApp); AuthViewModel
// itself is not changed.

/// Handle for an account-scoped registration. Discarding it keeps the
/// registration (unlike AnyCancellable).
@MainActor
final class AccountScopedRegistration {
    private var remove: (() -> Void)?
    fileprivate init(_ remove: @escaping () -> Void) { self.remove = remove }
    func unregister() { remove?(); remove = nil }
}

/// Owner + epoch a request/callback was created under.
struct AccountStamp: Hashable, Sendable {
    let accountID: String?
    let epoch: UInt64
}

@MainActor
final class AccountSession: ObservableObject {

    static let shared = AccountSession()

    @Published private(set) var currentAccountID: String?
    @Published private(set) var sessionEpoch: UInt64 = 0

    var stamp: AccountStamp { AccountStamp(accountID: currentAccountID, epoch: sessionEpoch) }

    private var switchObservers: [UUID: @MainActor (AccountStamp) -> Void] = [:]
    private var scoped: [UUID: () -> Void] = [:]
    private var binding: AnyCancellable?

    init(accountID: String? = nil) {
        currentAccountID = Self.normalize(accountID)
    }

    // MARK: Identity

    /// Account ids are compared case-insensitively (uid strings and
    /// `appAccountToken` UUIDs differ only in letter case).
    nonisolated static func normalize(_ id: String?) -> String? {
        guard let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed.lowercased()
    }

    /// True when `stamp` belongs to the signed-in account AND the current epoch.
    func isCurrent(_ stamp: AccountStamp) -> Bool {
        stamp.epoch == sessionEpoch && Self.normalize(stamp.accountID) == currentAccountID
    }

    /// True when `accountID` is the signed-in account (any epoch). For events
    /// from a listener that belongs to the current account (plan §9.1).
    func isCurrentAccount(_ accountID: String?) -> Bool {
        currentAccountID != nil && Self.normalize(accountID) == currentAccountID
    }

    /// Feed the signed-in uid (nil = signed out). A different value bumps the epoch.
    func accountDidChange(to uid: String?) {
        let normalized = Self.normalize(uid)
        guard normalized != currentAccountID else { return }
        currentAccountID = normalized
        sessionEpoch &+= 1
        let cancels = scoped
        scoped.removeAll()
        for cancel in cancels.values { cancel() }
        let newStamp = stamp
        for observer in switchObservers.values { observer(newStamp) }
    }

    /// Follows a uid publisher (PerfectTapApp: `AuthViewModel.shared.$currentUID`).
    /// On the main thread (where AuthViewModel publishes) the epoch bump is
    /// synchronous with the emission, so no old stamp counts as current for a
    /// runloop turn after a uid change (F-W2-5). Observers run during the
    /// publisher's willSet; none of them reads the publishing property.
    /// Emissions from another thread still hop to the main actor.
    func bind(to uidPublisher: AnyPublisher<String?, Never>) {
        binding = uidPublisher.sink { [weak self] uid in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.accountDidChange(to: uid) }
            } else {
                Task { @MainActor in self?.accountDidChange(to: uid) }
            }
        }
    }

    // MARK: Registrations

    /// Runs after every epoch change, with the new stamp.
    func observeSwitches(_ handler: @escaping @MainActor (AccountStamp) -> Void) -> AnyCancellable {
        let id = UUID()
        switchObservers[id] = handler
        return AnyCancellable { [weak self] in
            Task { @MainActor in self?.switchObservers[id] = nil }
        }
    }

    /// Registers something to cancel on the next account switch/logout
    /// (listeners, polling tasks). The returned handle may be discarded; keep it
    /// only to unregister early (unregistering does NOT run `cancel`).
    @discardableResult
    func registerAccountScoped(cancel: @escaping () -> Void) -> AccountScopedRegistration {
        let id = UUID()
        scoped[id] = cancel
        return AccountScopedRegistration { [weak self] in self?.scoped[id] = nil }
    }

    /// Convenience: cancels `cancellable` on the next account switch/logout.
    func registerAccountScoped(_ cancellable: AnyCancellable) {
        registerAccountScoped { cancellable.cancel() }
    }

    /// Convenience: cancels `task` on the next account switch/logout.
    func registerAccountScoped<S, F>(_ task: Task<S, F>) {
        registerAccountScoped { task.cancel() }
    }

    var accountScopedCount: Int { scoped.count }
}
