import Foundation
import UIKit
import os
import Security
import FirebaseAnalytics

// MARK: - EconomyService
//
// Every coin source and sink goes through this one seam.
//
// * Legacy path (compiled `PT_AUTHORITATIVE_ECONOMY_ENABLED` off, or the
//   server policy says `legacy` / is unknown for an account that never saw the
//   authoritative economy): the caller's legacy amount is added to the local
//   profile exactly as before, with no network calls.
// * Authoritative path (`EconomyRuntime.usesAuthoritativePath`: capability
//   compiled in AND the account has seen `authoritative`/`contained`, sticky
//   per uid in the Keychain): the client never mutates its balance. Grants become outbox
//   events (server computes the amount); spending/claims are server RPCs;
//   the displayed balance is the server's confirmed balance, with queued
//   events shown separately as "pending".

/// Observable economy state for the UI (confirmed + pending coins).
@MainActor
final class EconomyStatus: ObservableObject {
    @Published fileprivate(set) var pendingCoins: Int = 0
    @Published fileprivate(set) var confirmedBalance: Int? = nil
    @Published fileprivate(set) var legacyStatus: String? = nil
    /// The server answered `economy_disabled` (no active config): events stay
    /// queued, nothing is self-granted, paid coins wait server side
    /// (`pending_iap_coins`). Cleared when the server accepts an event again.
    @Published fileprivate(set) var serverEconomyDisabled: Bool = false
}

enum DailyClaimOutcome: Equatable {
    case claimed(coins: Int)
    case alreadyClaimed
    /// Saved in the outbox; the server applies it when reachable.
    case queued
    case failed(String)
}

enum WheelSpinOutcome: Equatable {
    case landed(segmentIndex: Int, coins: Int)
    case alreadyClaimed
    case queued
    case failed(String)
}

/// 1.2.1 presentation exposure (plan §9.2–9.3, C-12): the event key the
/// action used and the raw server status of the reply (`applied`,
/// `duplicate`, `capped`, `already_owned`, `recorded`, an error code, or nil
/// when no server answer exists: queued, legacy, local). Display only: it is
/// never used to grant, retry or drop anything.
struct EconomyActionReport: Equatable {
    var eventKey: UUID? = nil
    var serverStatus: String? = nil
    static let none = EconomyActionReport()
}

/// What a Cosmetic Studio purchase asks the server for. Never a price or a
/// balance: the server prices and grants.
enum CosmeticPurchaseTarget: Equatable {
    case item(String)
    case bundle(String)

    /// Every id the target stands for (catalog copy; `already_owned` grants these).
    var allItemIDs: [String] {
        switch self {
        case .item(let id): return CosmeticCatalog.item(id: id) == nil ? [] : [id]
        case .bundle(let id): return CosmeticCatalog.bundles.first { $0.id == id }?.itemIDs ?? []
        }
    }

    /// Ids to add locally after an applied purchase: what the server says it
    /// granted, limited to this target's catalog ids (never anything else).
    func grantedItemIDs(serverItemIDs: [String]?) -> [String] {
        let allowed = allItemIDs
        switch self {
        case .item: return allowed
        case .bundle:
            guard let serverItemIDs else { return allowed }
            return serverItemIDs.filter(allowed.contains)
        }
    }
}

enum CosmeticPurchaseResult: Equatable {
    /// The server charged once and granted `granted` (newly owned ids).
    /// `charged`: coins the server took, when it said so.
    case purchased(granted: [String], charged: Int?)
    /// Everything requested is already owned: nothing charged.
    case alreadyOwned
    /// `needed`: extra coins, when known locally (nil when the server refused).
    case insufficientCoins(needed: Int?)
    /// The price differs from the one the player confirmed (ownership changed
    /// in between): nothing sent, ask again.
    case priceChanged(current: Int)
    /// Not offered / refused before or by the server (policy, mode, switch, review).
    case unavailable(CommerceClosedReason)
    /// Another Studio purchase is still running.
    case inProgress
    /// The server refused for another reason, or it could not be reached.
    /// `code`: contract error code, "network" or "account_changed".
    case failed(String)

    /// Player-facing text for every non-success result (accessible alert copy).
    var failureMessage: String? {
        switch self {
        case .purchased:
            return nil
        case .alreadyOwned:
            return "You already own these items. Nothing was charged."
        case .insufficientCoins(let needed):
            if let needed { return "Not enough coins. You need \(CoinFormat.string(needed)) more." }
            return "Not enough confirmed coins. Your coins were not changed."
        case .priceChanged(let current):
            return "The price is now \(CoinFormat.coins(current)). Nothing was charged — please confirm again."
        case .unavailable(let reason):
            return reason.message
        case .inProgress:
            return "Another purchase is still being processed."
        case .failed(let code):
            switch code {
            case "network":
                return "No connection to the server. Nothing was charged. Please try again."
            case "account_changed":
                return "Your account changed during the purchase. Please check your items and try again."
            case "item_unavailable":
                return "This item isn't available right now. Nothing was charged."
            case "rate_limited":
                return "Too many purchases at once. Please wait a moment and try again. Nothing was charged."
            default:
                return "The purchase could not be confirmed. Your coins were not changed."
            }
        }
    }
}

enum EconomyFlushReason: String {
    case gameOver, foreground, signIn, launch, retry, manual
}

@MainActor
protocol EconomyService: AnyObject {
    /// true unless the coin path is `.legacy` (undetermined is fail closed).
    var isAuthoritative: Bool { get }
    var coinPath: EconomyCoinPath { get }
    var status: EconomyStatus { get }

    /// Records a coin source. Flag OFF: adds `legacyCoins` to `profile` (and to
    /// `stats.totalCoinsEarned` when `countsTowardTotalEarned`), exactly like
    /// the pre-1.2.0 code. Flag ON: enqueues an outbox event (estimate =
    /// `legacyCoins`) and leaves `profile.coins` untouched. Returns the event key.
    @discardableResult
    func recordGrant(_ grant: EconomyGrant, legacyCoins: Int, countsTowardTotalEarned: Bool,
                     profile: inout PlayerProfile) -> UUID?

    /// Same, on a coin path the caller already decided (e.g. a Season Pass
    /// claim that also grants an item on that path). The live path still
    /// wins when it is `.authoritative` (the sticky marker is never undone).
    @discardableResult
    func recordGrant(_ grant: EconomyGrant, legacyCoins: Int, countsTowardTotalEarned: Bool,
                     profile: inout PlayerProfile, decidedPath: EconomyCoinPath) -> UUID?

    /// Coins the player may spend now (flag ON: confirmed balance only).
    func spendableBalance(profile: PlayerProfile) -> Int

    /// Pre-1.2.0 coin shop purchase. Legacy: local deduction. Authoritative:
    /// `purchase_economy_item`. Never sells a Cosmetic Studio item.
    func purchaseItem(_ item: ShopItem) async -> Bool

    /// Cosmetic Studio purchase: server only (`purchase_economy_item` /
    /// `purchase_economy_bundle`), after a fresh policy check. There is no
    /// legacy (local coin) Studio purchase.
    func purchaseCosmetic(_ target: CosmeticPurchaseTarget) async -> CosmeticPurchaseResult

    /// Flag ON daily reward (`claim_daily_economy_reward`).
    func claimDailyReward(estimatedCoins: Int) async -> DailyClaimOutcome
    /// Flag ON wheel: the server picks the segment.
    func spinWheel() async -> WheelSpinOutcome
    /// Same calls, plus the presentation report (1.2.1). Same side effects.
    func claimDailyRewardReporting(estimatedCoins: Int) async -> (DailyClaimOutcome, EconomyActionReport)
    func spinWheelReporting() async -> (WheelSpinOutcome, EconomyActionReport)
    func purchaseItemReporting(_ item: ShopItem) async -> (Bool, EconomyActionReport)
    /// Flag ON starter cosmetic (one Common item from `starter_items`, once).
    func claimStarterItem(_ itemID: String) async -> Bool
    func starterItemChoices(profile: PlayerProfile) -> [ShopItem]

    /// Flag ON only: SSV payload for a rewarded ad; `nil` with flag OFF.
    func rewardedVerification(for placement: RewardClaimLimiter.Placement, claimIndex: Int,
                              referenceEventKey: UUID?) -> RewardedAdVerification?
    /// A rewarded ad finished. Flag OFF: grants `legacyCoins` locally. Flag ON:
    /// grants nothing — shows the estimate as pending and polls the server.
    func rewardedAdCompleted(_ placement: RewardClaimLimiter.Placement, legacyCoins: Int)

    /// StoreKit coin credit / refund debit (`EconomyManager.apply` entry point).
    func applyPurchasedCoins(_ delta: Int)

    func flush(reason: EconomyFlushReason) async
    func scheduleFlush(reason: EconomyFlushReason)
    func refreshConfirmedBalance() async
    /// The signed-in user changed (sign-in, account switch, sign-out).
    func accountDidChange()
    /// The client policy changed: settle grants held while the coin path was
    /// undetermined (legacy ⇒ credit locally, authoritative ⇒ server owns them).
    func settleHeldGrants()
}

// MARK: - Remote seam (faked in tests)

@MainActor
protocol EconomyRemote: AnyObject {
    func submit(_ event: EconomyEvent) async -> Result<EconomyRPCResult, EconomyRemoteFailure>
    /// `expectedUID`: the account the purchase was confirmed for. The remote
    /// refuses (`account_changed`) if the session's uid differs at send time.
    func purchaseItem(_ itemID: String, eventKey: UUID, expectedUID: String) async -> Result<EconomyRPCResult, EconomyRemoteFailure>
    func purchaseBundle(_ bundleID: String, eventKey: UUID, expectedUID: String) async -> Result<EconomyRPCResult, EconomyRemoteFailure>
    func loadState() async -> Result<EconomyStateSnapshot, EconomyRemoteFailure>
    func loadProfile() async -> PlayerProfile?
}

/// Production remote: Supabase RPCs from the contract.
@MainActor
final class SupabaseEconomyRemote: EconomyRemote {
    private var service: SupabaseService? { Backend.shared as? SupabaseService }

    func submit(_ event: EconomyEvent) async -> Result<EconomyRPCResult, EconomyRemoteFailure> {
        guard let service else { return .failure(.network) }
        do {
            let mutation: SupabaseService.EconomyMutation
            if event.source == .dailyReward {
                mutation = try await service.claimDailyEconomyReward(eventID: event.eventKey)
            } else {
                mutation = try await service.submitEconomyEvent(
                    eventKey: event.eventKey, source: event.source.rawValue, payload: event.payload)
            }
            return .success(Self.result(mutation))
        } catch {
            return .failure(service.economyFailure(error))
        }
    }

    func purchaseItem(_ itemID: String, eventKey: UUID, expectedUID: String) async -> Result<EconomyRPCResult, EconomyRemoteFailure> {
        guard let service else { return .failure(.network) }
        guard await Self.sessionMatches(service, expectedUID: expectedUID) else { return .failure(.server("account_changed")) }
        do {
            return .success(Self.result(try await service.purchaseEconomyItem(itemID, eventID: eventKey)))
        } catch {
            return .failure(service.economyFailure(error))
        }
    }

    func purchaseBundle(_ bundleID: String, eventKey: UUID, expectedUID: String) async -> Result<EconomyRPCResult, EconomyRemoteFailure> {
        guard let service else { return .failure(.network) }
        guard await Self.sessionMatches(service, expectedUID: expectedUID) else { return .failure(.server("account_changed")) }
        do {
            return .success(Self.result(try await service.purchaseEconomyBundle(bundleID, eventID: eventKey)))
        } catch {
            return .failure(service.economyFailure(error))
        }
    }

    func loadState() async -> Result<EconomyStateSnapshot, EconomyRemoteFailure> {
        guard let service else { return .failure(.network) }
        do {
            let state = try await service.loadEconomyState()
            return .success(EconomyStateSnapshot(confirmedBalance: state.confirmedBalance,
                                                 coinDebt: state.coinDebt,
                                                 configVersion: state.configVersion,
                                                 legacyStatus: state.legacyStatus))
        } catch {
            return .failure(service.economyFailure(error))
        }
    }

    func loadProfile() async -> PlayerProfile? {
        await service?.loadProfile()
    }

    /// L2: the session the RPC will be sent with (user id and access token
    /// read together from one `Session`) must belong to `expectedUID`: both
    /// the session user and the token's `sub` claim.
    private static func sessionMatches(_ service: SupabaseService, expectedUID: String) async -> Bool {
        guard let session = try? await service.client.auth.session else { return false }
        return sessionMatches(userID: session.user.id.uuidString, accessToken: session.accessToken,
                              expectedUID: expectedUID)
    }

    nonisolated static func sessionMatches(userID: String, accessToken: String, expectedUID: String) -> Bool {
        let expected = expectedUID.lowercased()
        guard !expected.isEmpty, userID.lowercased() == expected,
              let subject = tokenSubject(accessToken) else { return false }
        return subject.lowercased() == expected
    }

    /// `sub` claim of a JWT (no signature check: the server verifies the
    /// token; this only guards against sending under another account).
    nonisolated static func tokenSubject(_ jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var base64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return claims["sub"] as? String
    }

    private static func result(_ m: SupabaseService.EconomyMutation) -> EconomyRPCResult {
        EconomyRPCResult(status: m.status, granted: m.granted, balance: m.balance,
                         coinDebt: m.coinDebt, segmentIndex: m.segmentIndex, itemID: m.itemID,
                         itemIDs: m.itemIDs, charged: m.charged)
    }
}

// MARK: - LedgerEconomyService (production implementation)

@MainActor
final class LedgerEconomyService: EconomyService {
    static let shared = LedgerEconomyService()

    let status = EconomyStatus()

    private let path: () -> EconomyCoinPath
    /// Asks for a background policy refresh (path undetermined at grant time).
    private let requestPolicyRefresh: () -> Void
    /// Re-reads the server copy of Studio ownership (bundle `already_owned`).
    private let requestCosmeticSync: () -> Void
    /// Re-reads the client policy and waits for the answer.
    private let awaitPolicyRefresh: () async -> Void
    private let currentUserID: () -> String?
    private let remote: EconomyRemote
    private let outboxDirectory: URL
    private let loadProfile: () -> PlayerProfile
    /// Stores a server-derived profile locally (no cloud write-back).
    private let saveProfile: (PlayerProfile) -> Void
    /// Legacy path: local save + cloud sync, exactly like `updateProfile`.
    private let persistLegacy: (PlayerProfile) -> Void
    private let defaults: UserDefaults
    private let now: () -> Date
    /// Delay before each balance poll after a rewarded ad (SSV is asynchronous).
    private let rewardedPollDelays: [TimeInterval]
    /// Fresh client-policy decision, fetched immediately before a coin purchase.
    private let commerceGate: (CommerceKind) async -> CommerceGateDecision
    /// A purchase RPC answered a "commerce closed" code (drop the cached policy).
    private let onCommerceClosed: () -> Void

    private var outboxCache: EconomyOutbox?
    private var isFlushing = false
    private var retryTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var awaitingVerification: [UUID: Int] = [:]
    private var foregroundObserver: NSObjectProtocol?

    private static let log = Logger(subsystem: "com.perfecttap.app", category: "Economy")

    /// Analytics for dropped/unattributed events (contract: "drop + log").
    private static func analytics(_ name: String, _ params: [String: String]) {
        Analytics.logEvent(name, parameters: params)
    }

    init(authoritative: (() -> Bool)? = nil,
         coinPath: (() -> EconomyCoinPath)? = nil,
         currentUserID: (() -> String?)? = nil,
         remote: EconomyRemote? = nil,
         outboxDirectory: URL = EconomyOutbox.defaultDirectory,
         loadProfile: @escaping () -> PlayerProfile = { PlayerProfile.load() ?? PlayerProfile() },
         saveProfile: @escaping (PlayerProfile) -> Void = { $0.save() },
         persistLegacy: ((PlayerProfile) -> Void)? = nil,
         defaults: UserDefaults = .standard,
         now: @escaping () -> Date = Date.init,
         rewardedPollDelays: [TimeInterval] = [2, 6, 15],
         requestPolicyRefresh: (() -> Void)? = nil,
         requestCosmeticSync: (() -> Void)? = nil,
         awaitPolicyRefresh: (() async -> Void)? = nil,
         commerceGate: ((CommerceKind) async -> CommerceGateDecision)? = nil,
         onCommerceClosed: (() -> Void)? = nil,
         observeForeground: Bool = true) {
        if let coinPath {
            self.path = coinPath
        } else if let authoritative {
            self.path = { authoritative() ? .authoritative : .legacy }
        } else {
            self.path = { EconomyRuntime.shared.coinPath }
        }
        self.awaitPolicyRefresh = awaitPolicyRefresh ?? { await EconomyRuntime.shared.refresh() }
        self.requestCosmeticSync = requestCosmeticSync ?? {
            Task { @MainActor in await EconomyManager.shared.syncCosmeticsFromServer() }
        }
        self.requestPolicyRefresh = requestPolicyRefresh ?? {
            Task { @MainActor in await EconomyRuntime.shared.refresh() }
        }
        self.commerceGate = commerceGate ?? { await EconomyRuntime.shared.prepare($0) }
        self.onCommerceClosed = onCommerceClosed ?? { EconomyRuntime.shared.invalidate() }
        // Defaults resolved here: they touch main-actor singletons.
        self.currentUserID = currentUserID ?? { Backend.shared.currentUID }
        self.remote = remote ?? SupabaseEconomyRemote()
        self.outboxDirectory = outboxDirectory
        self.loadProfile = loadProfile
        self.saveProfile = saveProfile
        self.persistLegacy = persistLegacy ?? { EconomyManager.shared.persistProfile($0) }
        self.defaults = defaults
        self.now = now
        self.rewardedPollDelays = rewardedPollDelays
        if observeForeground {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.scheduleFlush(reason: .foreground) }
            }
        }
    }

    var coinPath: EconomyCoinPath { path() }
    var isAuthoritative: Bool { path() != .legacy }

    /// Estimates for "pending" coins use the candidate config while ON.
    private var estimateConfig: EconomyConfig { isAuthoritative ? .balancedPremiumRC1 : .legacy }

    // MARK: Outbox access (bound to the signed-in user)

    /// The outbox of the user signed in *now*; nil without a user.
    func currentOutbox() -> EconomyOutbox? {
        guard let uid = currentUserID()?.lowercased(), !uid.isEmpty else { return nil }
        if let cached = outboxCache, cached.userID == uid { return cached }
        let outbox = EconomyOutbox(userID: uid, directory: outboxDirectory)
        adoptUnattributedEvents(into: outbox)
        // An unreadable file (before first unlock, I/O error) is re-opened on
        // the next access instead of being cached empty and overwritten.
        if outbox.isReadable { outboxCache = outbox }
        return outbox
    }

    // MARK: Events earned before the device had any account

    /// Outbox id for events earned before this device ever had a backend
    /// user (first launch offline, anonymous sign-in failing). Not a valid
    /// Supabase id, so it can never collide with a real account.
    static let unattributedOutboxID = "unattributed"
    private static let identitySeenKey = "perfecttap.economy.identitySeen"

    /// Events earned before the device's FIRST account exist are adopted by
    /// that account. Once any account has been seen, events without a user
    /// (e.g. between sign-out and the next sign-in) are dropped instead: they
    /// could belong to someone else.
    private func adoptUnattributedEvents(into outbox: EconomyOutbox) {
        let firstIdentity = !defaults.bool(forKey: Self.identitySeenKey)
        defaults.set(true, forKey: Self.identitySeenKey)
        let pending = EconomyOutbox(userID: Self.unattributedOutboxID, directory: outboxDirectory)
        guard !pending.isEmpty, outbox.isReadable else { return }
        if firstIdentity {
            pending.events.forEach { outbox.enqueue($0) }
            Self.analytics("economy_events_adopted", ["count": "\(pending.events.count)"])
        } else {
            Self.analytics("economy_event_unattributed", ["count": "\(pending.events.count)"])
        }
        pending.removeAll()
    }

    private func refreshPending() {
        let queued = isAuthoritative ? (currentOutbox()?.pendingCoins ?? 0) : 0
        let awaiting = awaitingVerification.values.reduce(0, +)
        let held = heldGrants().reduce(0) { $0 + max(0, $1.delta) }
        let total = queued + awaiting + held
        if status.pendingCoins != total { status.pendingCoins = total }
    }

    // MARK: Grants

    @discardableResult
    func recordGrant(_ grant: EconomyGrant, legacyCoins: Int, countsTowardTotalEarned: Bool,
                     profile: inout PlayerProfile) -> UUID? {
        recordGrant(grant, legacyCoins: legacyCoins, countsTowardTotalEarned: countsTowardTotalEarned,
                    profile: &profile, decidedPath: coinPath)
    }

    @discardableResult
    func recordGrant(_ grant: EconomyGrant, legacyCoins: Int, countsTowardTotalEarned: Bool,
                     profile: inout PlayerProfile, decidedPath: EconomyCoinPath) -> UUID? {
        let path = coinPath == .authoritative ? .authoritative : decidedPath
        guard path != .legacy else {
            // Legacy path, byte-for-byte the pre-1.2.0 arithmetic.
            guard legacyCoins > 0 else { return nil }
            profile.coins += legacyCoins
            if countsTowardTotalEarned { profile.stats.totalCoinsEarned += legacyCoins }
            return nil
        }
        // Earned-coins statistic stays a local stat; the balance does not move.
        if countsTowardTotalEarned, legacyCoins > 0 { profile.stats.totalCoinsEarned += legacyCoins }
        let undetermined = path == .undetermined
        if undetermined { requestPolicyRefresh() }
        guard let source = grant.outboxSource else {
            // M1: no outbox source (legacy entry point). While the server's
            // answer is unknown, hold it instead of crediting or losing it.
            // The stat was counted above, so it is not counted again.
            if undetermined, legacyCoins > 0 { holdGrant(legacyCoins, countsTowardTotalEarned: false) }
            return nil
        }
        let event = EconomyEvent(eventKey: UUID(), source: source, payload: grant.payload,
                                 createdAt: now(), estimatedCoins: max(0, legacyCoins))
        guard let outbox = currentOutbox() else {
            // No backend user yet. Before the device's first account, keep
            // it for that account (adopted in currentOutbox); afterwards an
            // event without a user cannot be attributed safely.
            if !defaults.bool(forKey: Self.identitySeenKey) {
                EconomyOutbox(userID: Self.unattributedOutboxID, directory: outboxDirectory).enqueue(event)
                return event.eventKey
            }
            Self.log.error("economy event without signed-in user dropped: \(source.rawValue, privacy: .public)")
            Self.analytics("economy_event_unattributed", ["source": source.rawValue])
            return nil
        }
        outbox.enqueue(event)
        refreshPending()
        return event.eventKey
    }

    func spendableBalance(profile: PlayerProfile) -> Int {
        // N3: undetermined shows the local balance (held grants appear as
        // pending), never a stale or missing server balance.
        guard coinPath == .authoritative else { return profile.coins }
        return status.confirmedBalance ?? profile.coins
    }

    // MARK: Shop

    func purchaseItem(_ item: ShopItem) async -> Bool {
        await purchaseItemReporting(item).0
    }

    func purchaseItemReporting(_ item: ShopItem) async -> (Bool, EconomyActionReport) {
        guard !item.isFree, !item.isPremium else { return (false, .none) }
        // Cosmetic Studio items are never sold through this path (no legacy
        // Studio purchase); `purchaseCosmetic` is their only entry point.
        guard item.category != .cosmetics else { return (false, .none) }
        // N1: decide the branch on a known server answer (a 10-minute-old
        // legacy policy must not make the purchase take the server path).
        if coinPath == .undetermined { await awaitPolicyRefresh() }
        guard isAuthoritative else {
            // Capability builds re-check the server policy first; the fetch
            // may also reveal the authoritative economy (sticky marker), in
            // which case the local purchase is refused.
            guard await commerceGate(.legacyShop).isOpen, !isAuthoritative else { return (false, .none) }
            // Legacy: the local purchase is the authority (applied once, here).
            let bought = legacyBuy(item)
            return (bought, bought ? EconomyActionReport(serverStatus: "applied") : .none)
        }
        guard let uid = currentUserID() else { return (false, .none) }
        guard await commerceGate(.authoritativeShop).isOpen, currentUserID() == uid else { return (false, .none) }
        let profile = loadProfile()
        guard !EconomyManager.isOwned(item.id, in: profile) else { return (true, EconomyActionReport(serverStatus: "already_owned")) }
        guard spendableBalance(profile: profile) >= item.price else { return (false, .none) }
        let eventKey = UUID()
        switch await remote.purchaseItem(item.id, eventKey: eventKey, expectedUID: uid) {
        case .success(let result):
            guard EconomyErrorPolicy.acceptedStatuses.contains(result.status) else {
                return (false, EconomyActionReport(eventKey: eventKey, serverStatus: result.status))
            }
            applyServerResult(result, forUser: uid, grantedItems: [item.id])
            return (true, EconomyActionReport(eventKey: eventKey, serverStatus: result.status))
        case .failure(let failure):
            if case .server(let code) = failure, code == "already_owned" {
                applyServerResult(EconomyRPCResult(status: code), forUser: uid, grantedItems: [item.id])
                return (true, EconomyActionReport(eventKey: eventKey, serverStatus: code))
            }
            if case .server(let code) = failure, CommerceClosedReason(serverCode: code) != nil {
                commerceClosedByServer(code: code)
            }
            logDrop(source: "shop_purchase", failure: failure)
            if case .server(let code) = failure { return (false, EconomyActionReport(eventKey: eventKey, serverStatus: code)) }
            return (false, EconomyActionReport(eventKey: eventKey))
        }
    }

    // MARK: Cosmetic Studio (server only)

    func purchaseCosmetic(_ target: CosmeticPurchaseTarget) async -> CosmeticPurchaseResult {
        guard let uid = currentUserID()?.lowercased(), !uid.isEmpty else { return .unavailable(.noAccount) }
        // Contract §1: re-fetch the policy immediately before the purchase.
        if case .closed(let reason) = await commerceGate(.cosmetic) { return .unavailable(reason) }
        guard currentUserID()?.lowercased() == uid else { return .failed("account_changed") }
        // An open gate means the policy said `authoritative`, which set the
        // sticky marker, so this is the authoritative path. Defensive only.
        guard isAuthoritative else { return .unavailable(.policyUnavailable) }

        let balanceBefore = status.confirmedBalance
        let outcome: Result<EconomyRPCResult, EconomyRemoteFailure>
        switch target {
        case .item(let id):   outcome = await remote.purchaseItem(id, eventKey: UUID(), expectedUID: uid)
        case .bundle(let id): outcome = await remote.purchaseBundle(id, eventKey: UUID(), expectedUID: uid)
        }
        // Switched accounts while the request was in flight: the server applied
        // it to the account that sent it; nothing is written to this profile.
        guard currentUserID()?.lowercased() == uid else { return .failed("account_changed") }

        switch outcome {
        case .success(let result):
            guard EconomyErrorPolicy.acceptedStatuses.contains(result.status) else {
                logDrop(source: "cosmetic_purchase", failure: .server(result.status))
                return .failed(result.status)
            }
            if result.status == "already_owned" {
                applyOwnershipConfirmation(result, target: target, forUser: uid)
                return .alreadyOwned
            }
            let granted = target.grantedItemIDs(serverItemIDs: result.itemIDs)
            status.serverEconomyDisabled = false
            applyServerResult(result, forUser: uid, grantedItems: granted)
            let charged = result.charged ?? {
                guard let before = balanceBefore, let after = result.balance, before >= after else { return nil }
                return before - after
            }()
            return .purchased(granted: granted, charged: charged)
        case .failure(.server(let code)):
            if code == "already_owned" {
                applyOwnershipConfirmation(EconomyRPCResult(status: code), target: target, forUser: uid)
                return .alreadyOwned
            }
            logDrop(source: "cosmetic_purchase", failure: .server(code))
            if let reason = CommerceClosedReason(serverCode: code) {
                commerceClosedByServer(code: code)
                return .unavailable(reason)
            }
            if code == "insufficient_coins" || code == "insufficient_funds" {
                Task { await self.refreshConfirmedBalance() }
                return .insufficientCoins(needed: nil)
            }
            return .failed(code)
        case .failure(.network):
            logDrop(source: "cosmetic_purchase", failure: .network)
            return .failed("network")
        }
    }

    /// `already_owned`: a single item is owned (server said so for that id).
    /// L1: for a bundle it only says nothing was missing server side; nothing
    /// is granted locally, the server copy of ownership is re-read instead.
    private func applyOwnershipConfirmation(_ result: EconomyRPCResult, target: CosmeticPurchaseTarget, forUser uid: String) {
        switch target {
        case .item:
            applyServerResult(result, forUser: uid, grantedItems: target.allItemIDs)
        case .bundle:
            applyServerResult(result, forUser: uid, grantedItems: [])
            requestCosmeticSync()
        }
    }

    private func commerceClosedByServer(code: String) {
        if code == "economy_disabled" { status.serverEconomyDisabled = true }
        onCommerceClosed()
    }

    private func legacyBuy(_ item: ShopItem) -> Bool {
        guard item.category != .cosmetics, !isAuthoritative else { return false }
        var profile = loadProfile()
        guard !EconomyManager.isOwned(item.id, in: profile), profile.coins >= item.price else { return false }
        profile.coins -= item.price
        if !profile.ownedItems.contains(item.id) { profile.ownedItems.append(item.id) }
        persistLegacy(profile)
        return true
    }

    // MARK: Interactive claims (outbox first, then sent immediately)

    func claimDailyReward(estimatedCoins: Int) async -> DailyClaimOutcome {
        await claimDailyRewardReporting(estimatedCoins: estimatedCoins).0
    }

    func claimDailyRewardReporting(estimatedCoins: Int) async -> (DailyClaimOutcome, EconomyActionReport) {
        guard coinPath == .authoritative, let outbox = currentOutbox() else { return (.failed("economy_unavailable"), .none) }
        let event = EconomyEvent(eventKey: UUID(), source: .dailyReward, payload: [:],
                                 createdAt: now(), estimatedCoins: estimatedCoins)
        func report(_ status: String?) -> EconomyActionReport { EconomyActionReport(eventKey: event.eventKey, serverStatus: status) }
        outbox.enqueue(event)
        refreshPending()
        switch await deliverNow(event, outbox: outbox) {
        case .accepted(let result):
            if let serverProfile = await remote.loadProfile(), currentUserID()?.lowercased() == outbox.userID {
                // Take only what the claim changed server side; never replace
                // unsynced local progress (season XP, bests, quests…).
                var profile = loadProfile()
                profile.coins = result.balance ?? serverProfile.coins
                profile.dailyRewardStreak = serverProfile.dailyRewardStreak
                profile.dailyRewardLastClaim = serverProfile.dailyRewardLastClaim
                for item in serverProfile.ownedItems where !profile.ownedItems.contains(item) {
                    profile.ownedItems.append(item)
                }
                saveProfile(profile)
            }
            return (.claimed(coins: result.granted ?? estimatedCoins), report(result.status))
        case .alreadyHeld: return (.alreadyClaimed, report("duplicate"))
        case .queued: return (.queued, report(nil))
        case .dropped(let code): return (.failed(code), report(code))
        }
    }

    func spinWheel() async -> WheelSpinOutcome {
        await spinWheelReporting().0
    }

    func spinWheelReporting() async -> (WheelSpinOutcome, EconomyActionReport) {
        guard coinPath == .authoritative, let outbox = currentOutbox() else { return (.failed("economy_unavailable"), .none) }
        let event = EconomyEvent(eventKey: UUID(), source: .wheel, payload: [:], createdAt: now())
        func report(_ status: String?) -> EconomyActionReport { EconomyActionReport(eventKey: event.eventKey, serverStatus: status) }
        outbox.enqueue(event)
        switch await deliverNow(event, outbox: outbox) {
        case .accepted(let result):
            guard let index = result.segmentIndex else {
                return (result.status == "duplicate" ? .alreadyClaimed : .failed("invalid_response"), report(result.status))
            }
            return (.landed(segmentIndex: index, coins: result.granted ?? 0), report(result.status))
        case .alreadyHeld: return (.alreadyClaimed, report("duplicate"))
        case .queued: return (.queued, report(nil))
        case .dropped(let code): return (.failed(code), report(code))
        }
    }

    func claimStarterItem(_ itemID: String) async -> Bool {
        guard isAuthoritative, let uid = currentUserID(),
              starterItemChoices(profile: loadProfile()).contains(where: { $0.id == itemID }) else { return false }
        let event = EconomyEvent(eventKey: UUID(), source: .starterItem,
                                 payload: ["item_id": .string(itemID)], createdAt: now())
        switch await remote.submit(event) {
        case .success(let result) where EconomyErrorPolicy.acceptedStatuses.contains(result.status):
            applyServerResult(result, forUser: uid, grantedItems: [result.itemID ?? itemID])
            markStarterClaimed(uid)
            return true
        case .success:
            return false
        case .failure(let failure):
            if EconomyErrorPolicy.disposition(for: failure) == .success {
                // Already claimed on this account: never offer the choice again.
                markStarterClaimed(uid)
            }
            logDrop(source: "starter_item", failure: failure)
            return false
        }
    }

    func starterItemChoices(profile: PlayerProfile) -> [ShopItem] {
        guard isAuthoritative, let uid = currentUserID(), !starterClaimed(uid) else { return [] }
        // Existing owners keep everything and are not offered a starter.
        let ownsCoinItem = profile.ownedItems.contains { id in
            guard let item = ShopItem.item(id: id) else { return false }
            return !item.isFree && !item.isPremium
        }
        guard !ownsCoinItem else { return [] }
        return estimateConfig.starterItems.compactMap(ShopItem.item(id:)).filter { $0.rarity == .common }
    }

    private func starterKey(_ uid: String) -> String { "perfecttap.economy.starterClaimed.\(uid.lowercased())" }
    private func starterClaimed(_ uid: String) -> Bool { defaults.bool(forKey: starterKey(uid)) }
    private func markStarterClaimed(_ uid: String) { defaults.set(true, forKey: starterKey(uid)) }

    // MARK: Rewarded ads

    func rewardedVerification(for placement: RewardClaimLimiter.Placement, claimIndex: Int,
                              referenceEventKey: UUID?) -> RewardedAdVerification? {
        guard isAuthoritative, let uid = currentUserID(), !uid.isEmpty else { return nil }
        return RewardedAdVerification(userIdentifier: uid, eventKey: UUID(), source: placement.serverSource,
                                      claimIndex: max(1, claimIndex), referenceEventKey: referenceEventKey)
    }

    func rewardedAdCompleted(_ placement: RewardClaimLimiter.Placement, legacyCoins: Int) {
        if coinPath == .undetermined {
            // M1: held until the server's economy is known (legacy ⇒ credited
            // locally, authoritative ⇒ the SSV callback credits the ledger).
            if legacyCoins > 0 { holdGrant(legacyCoins, countsTowardTotalEarned: true) }
            requestPolicyRefresh()
            return
        }
        guard isAuthoritative else {
            guard legacyCoins > 0 else { return }
            let source: CoinSource = placement == .doubleCoins ? .gameplay : .rewardedAd
            var profile = loadProfile()
            recordGrant(.legacy(source), legacyCoins: legacyCoins, countsTowardTotalEarned: true, profile: &profile)
            persistLegacy(profile)
            return
        }
        // Never self-grant: the SSV callback credits the ledger. Show the
        // estimate as pending until a refreshed balance confirms it.
        let token = UUID()
        if legacyCoins > 0 { awaitingVerification[token] = legacyCoins }
        refreshPending()
        pollAfterReward(token: token)
    }

    private func pollAfterReward(token: UUID) {
        let delays = rewardedPollDelays
        Task { [weak self] in
            var baseline = self?.status.confirmedBalance
            for delay in delays {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self else { return }
                await self.refreshConfirmedBalance()
                if let balance = self.status.confirmedBalance, let before = baseline, balance > before { break }
                if baseline == nil { baseline = self.status.confirmedBalance }
            }
            self?.awaitingVerification[token] = nil
            self?.refreshPending()
        }
    }

    // MARK: StoreKit

    func applyPurchasedCoins(_ delta: Int) {
        guard delta != 0 else { return }
        if coinPath == .undetermined {
            // M1 / L3 (e.g. Transaction.updates in the background before the
            // first unlock or before any policy): never credit or debit
            // locally on a guess. Legacy ⇒ settled locally later; authoritative
            // ⇒ the server ledger owns the credit / refund.
            holdGrant(delta, countsTowardTotalEarned: delta > 0)
            requestPolicyRefresh()
            return
        }
        guard isAuthoritative else {
            var profile = loadProfile()
            if delta > 0 {
                recordGrant(.legacy(.purchase), legacyCoins: delta, countsTowardTotalEarned: true, profile: &profile)
            } else {
                profile.coins = max(0, profile.coins + delta)
            }
            persistLegacy(profile)
            return
        }
        // `record_verified_purchase` / `revoke_purchase` move the ledger
        // server side (or hold the coins as `pending_iap_coins` while no
        // config is active). Never credit locally — that would double credit.
        // Show a purchase as pending until the confirmed balance catches up.
        let token = UUID()
        if delta > 0 { awaitingVerification[token] = delta }
        refreshPending()
        pollAfterReward(token: token)
    }

    // MARK: Delivery

    private enum Delivery {
        case accepted(EconomyRPCResult)
        case alreadyHeld
        /// Kept in the outbox. `blocking`: stop the flush (offline / refused);
        /// otherwise later events are still sent.
        case queued(blocking: Bool = true)
        case dropped(String)
    }

    /// Sends one queued event now and settles it in the outbox.
    private func deliverNow(_ event: EconomyEvent, outbox: EconomyOutbox) async -> Delivery {
        guard currentUserID()?.lowercased() == outbox.userID else { return .queued() }
        let outcome = await remote.submit(event)
        // The user may have switched while the request was in flight: the
        // result belongs to the outbox's user, never to the new one.
        let stillSameUser = currentUserID()?.lowercased() == outbox.userID
        switch outcome {
        case .success(let result) where EconomyErrorPolicy.acceptedStatuses.contains(result.status):
            outbox.remove(event.eventKey)
            if stillSameUser { status.serverEconomyDisabled = false }
            if stillSameUser {
                applyServerResult(result, forUser: outbox.userID, grantedItems: result.itemID.map { [$0] } ?? [])
            }
            refreshPending()
            // Duplicates return the original granted/segmentIndex/itemID.
            return .accepted(result)
        case .success(let result):
            outbox.remove(event.eventKey)
            refreshPending()
            logDrop(source: event.source.rawValue, failure: .server(result.status))
            return .dropped(result.status)
        case .failure(let failure):
            if failure == .server("economy_disabled"), stillSameUser { status.serverEconomyDisabled = true }
            let disposition = EconomyErrorPolicy.disposition(for: failure, event: event, now: now())
            switch disposition {
            case .success:
                outbox.remove(event.eventKey)
                refreshPending()
                return .alreadyHeld
            case .retry, .retryNonBlocking:
                // A flush cancelled mid-request (account change, newer flush)
                // is not a failed attempt: keep the event due immediately.
                if failure == .network, Task.isCancelled { return .queued() }
                var retried = event
                retried.attempts += 1
                retried.nextAttemptAt = now().addingTimeInterval(
                    EconomyErrorPolicy.backoff(attempts: retried.attempts, failure: failure))
                outbox.update(retried)
                return .queued(blocking: disposition == .retry)
            case .drop:
                outbox.remove(event.eventKey)
                refreshPending()
                logDrop(source: event.source.rawValue, failure: failure)
                if case .server(let code) = failure { return .dropped(code) }
                return .dropped("unknown")
            }
        }
    }

    private func applyServerResult(_ result: EconomyRPCResult, forUser uid: String, grantedItems: [String]) {
        guard currentUserID()?.lowercased() == uid.lowercased() else { return }
        if let balance = result.balance { status.confirmedBalance = balance }
        let items = grantedItems.filter { !$0.isEmpty }
        guard result.balance != nil || !items.isEmpty else { return }
        var profile = loadProfile()
        if let balance = result.balance { profile.coins = balance }
        for item in items where !profile.ownedItems.contains(item) { profile.ownedItems.append(item) }
        saveProfile(profile)
    }

    private func logDrop(source: String, failure: EconomyRemoteFailure) {
        let code: String
        switch failure {
        case .network: code = "network"
        case .server(let value): code = value
        }
        Self.log.error("economy event rejected source=\(source, privacy: .public) code=\(code, privacy: .public)")
        Self.analytics("economy_event_rejected", ["source": source, "code": code])
    }

    // MARK: Flush

    func scheduleFlush(reason: EconomyFlushReason) {
        guard isAuthoritative else { return }
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            // Leave the frame that triggered us (game over transition) alone.
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await self?.flush(reason: reason)
        }
    }

    func flush(reason: EconomyFlushReason) async {
        guard isAuthoritative, !isFlushing, let outbox = currentOutbox() else { return }
        isFlushing = true
        defer { isFlushing = false }

        var hitNetworkFailure = false
        let snapshot = outbox.events
        for event in snapshot {
            if Task.isCancelled { break }
            // Never send one account's events under another account.
            guard currentUserID()?.lowercased() == outbox.userID else { break }
            if EconomyErrorPolicy.expires(event),
               now().timeIntervalSince(event.createdAt) > EconomyErrorPolicy.maximumEventAge {
                outbox.remove(event.eventKey)
                logDrop(source: event.source.rawValue, failure: .server("expired_client_event"))
                continue
            }
            if let next = event.nextAttemptAt, next > now(), reason != .manual { continue }
            if case .queued(let blocking) = await deliverNow(event, outbox: outbox), blocking {
                hitNetworkFailure = true
                break   // offline or temporarily refused: keep order, back off
            }
        }
        refreshPending()
        if hitNetworkFailure || !outbox.isEmpty {
            scheduleRetry(outbox: outbox)
        }
        await refreshConfirmedBalance()
    }

    private func scheduleRetry(outbox: EconomyOutbox) {
        retryTask?.cancel()
        let soonest = outbox.events.compactMap(\.nextAttemptAt).min() ?? now().addingTimeInterval(5)
        let delay = max(1, soonest.timeIntervalSince(now()))
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.flush(reason: .retry)
        }
    }

    func refreshConfirmedBalance() async {
        // Never overwrite the local balance while the path is undetermined.
        guard coinPath == .authoritative, let uid = currentUserID()?.lowercased() else { return }
        guard case .success(let state) = await remote.loadState() else { return }
        guard currentUserID()?.lowercased() == uid else { return }
        status.legacyStatus = state.legacyStatus
        // No active config: the ledger mirror is not authoritative yet (paid
        // coins sit in pending_iap_coins). Keep the legacy-safe local balance.
        guard !status.serverEconomyDisabled else { return }
        status.confirmedBalance = state.confirmedBalance
        var profile = loadProfile()
        if profile.coins != state.confirmedBalance {
            profile.coins = state.confirmedBalance
            saveProfile(profile)
        }
    }

    /// Cancels scheduled flush/retry/poll work (tests, teardown).
    func cancelPendingWork() {
        retryTask?.cancel()
        flushTask?.cancel()
        retryTask = nil
        flushTask = nil
    }

    // MARK: Held grants (M1: coin path undetermined)

    struct HeldGrant: Codable, Equatable {
        var delta: Int
        var countsTowardTotalEarned: Bool
    }

    private func heldKey(_ uid: String) -> String { "perfecttap.economy.heldGrants.\(uid.lowercased())" }

    func heldGrants() -> [HeldGrant] {
        guard let uid = currentUserID(), !uid.isEmpty, let data = defaults.data(forKey: heldKey(uid)),
              let held = try? JSONDecoder().decode([HeldGrant].self, from: data) else { return [] }
        return held
    }

    private func writeHeld(_ held: [HeldGrant], uid: String) {
        if held.isEmpty {
            defaults.removeObject(forKey: heldKey(uid))
        } else if let data = try? JSONEncoder().encode(held) {
            defaults.set(data, forKey: heldKey(uid))
        }
    }

    private func holdGrant(_ delta: Int, countsTowardTotalEarned: Bool) {
        guard let uid = currentUserID(), !uid.isEmpty else {
            // No account: cannot be attributed safely (same rule as the outbox).
            Self.analytics("economy_event_unattributed", ["source": "held_grant"])
            return
        }
        writeHeld(heldGrants() + [HeldGrant(delta: delta, countsTowardTotalEarned: countsTowardTotalEarned)], uid: uid)
        refreshPending()
    }

    func settleHeldGrants() {
        guard let uid = currentUserID()?.lowercased(), !uid.isEmpty else { return }
        switch coinPath {
        case .undetermined:
            return
        case .authoritative:
            // The server owns these (ledger credit, SSV, outbox events).
            let held = heldGrants()
            if !held.isEmpty {
                writeHeld([], uid: uid)
                Self.analytics("economy_held_grants_server_owned", ["count": "\(held.count)"])
            }
            refreshPending()
            scheduleFlush(reason: .retry)
        case .legacy:
            // A fresh `legacy` policy for an account that never saw the
            // authoritative economy: credit what was held, plus the queued
            // events' estimates (their stat was already counted), locally.
            let held = heldGrants()
            let outbox = currentOutbox()
            let events = outbox?.events ?? []
            guard !held.isEmpty || !events.isEmpty else { return }
            var profile = loadProfile()
            for grant in held {
                if grant.delta > 0 {
                    profile.coins += grant.delta
                    if grant.countsTowardTotalEarned { profile.stats.totalCoinsEarned += grant.delta }
                } else {
                    profile.coins = max(0, profile.coins + grant.delta)
                }
            }
            profile.coins += events.reduce(0) { $0 + max(0, $1.estimatedCoins) }
            writeHeld([], uid: uid)
            _ = outbox?.removeAll()
            persistLegacy(profile)
            refreshPending()
        }
    }

    func accountDidChange() {
        retryTask?.cancel()
        flushTask?.cancel()
        awaitingVerification.removeAll()
        outboxCache = nil
        status.confirmedBalance = nil
        status.legacyStatus = nil
        refreshPending()
        scheduleFlush(reason: .signIn)
    }
}

// MARK: - Economy runtime (client policy cache + sticky authoritative marker)
//
// docs/ECONOMY_RUNTIME_CONTRACT.md §1. `get_client_policy` is fetched on
// launch (identity bootstrap), on foreground, on every account change and
// immediately before every coin purchase. The cache is per Supabase uid and
// allows a purchase for 10 minutes at most. Any failure clears it (purchases
// closed). Gameplay never waits for it and it is never fetched per frame.

/// Per-uid "this account has seen the authoritative economy" marker. Kept in
/// the Keychain so it survives reinstalls and UserDefaults resets: once set,
/// no legacy economic operation runs for that uid again.
@MainActor
protocol AuthoritativeMarkerStoring: AnyObject {
    func hasSeenAuthoritative(uid: String) -> Bool
    func markSeenAuthoritative(uid: String)
}

@MainActor
final class KeychainAuthoritativeMarkerStore: AuthoritativeMarkerStoring {
    static let shared = KeychainAuthoritativeMarkerStore()
    private let service: String
    /// Secondary copy: a Keychain read can fail (before first unlock, missing
    /// entitlement in unsigned test builds); either copy counts as "seen".
    private let defaults: UserDefaults
    /// Positive answers only: a marker is never removed, so caching "seen" is safe.
    private var seen = Set<String>()

    init(service: String = "com.perfecttap.economy.authoritative-seen", defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
    }

    private func defaultsKey(_ account: String) -> String { "\(service).\(account)" }

    func hasSeenAuthoritative(uid: String) -> Bool {
        let account = uid.lowercased()
        guard !account.isEmpty else { return false }
        if seen.contains(account) { return true }
        if defaults.bool(forKey: defaultsKey(account)) {
            seen.insert(account)
            return true
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        guard SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess else { return false }
        seen.insert(account)
        return true
    }

    func markSeenAuthoritative(uid: String) {
        let account = uid.lowercased()
        guard !account.isEmpty, !hasSeenAuthoritative(uid: account) else { return }
        seen.insert(account)   // honoured for this process even if the Keychain write fails
        defaults.set(true, forKey: defaultsKey(account))
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data("1".utf8),
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status != errSecSuccess && status != errSecDuplicateItem {
            Logger(subsystem: "com.perfecttap.app", category: "Economy")
                .error("authoritative marker keychain write failed: \(status, privacy: .public)")
        }
    }
}

/// `public.get_client_policy()` (faked in tests).
@MainActor
protocol ClientPolicyProviding: AnyObject {
    /// nil on any failure: RPC error, network, decode (⇒ purchases closed).
    func fetchClientPolicy() async -> ClientPolicy?
}

@MainActor
final class SupabaseClientPolicyProvider: ClientPolicyProviding {
    func fetchClientPolicy() async -> ClientPolicy? {
        guard let service = Backend.shared as? SupabaseService, service.currentUID != nil,
              let data = try? await service.client.rpc("get_client_policy").execute().data
        else { return nil }
        return ClientPolicy.decode(data)
    }
}

@MainActor
final class EconomyRuntime: ObservableObject {
    static let shared = EconomyRuntime()

    /// Last policy, for the uid it was fetched for. nil after any failure.
    @Published private(set) var snapshot: ClientPolicySnapshot?
    @Published private(set) var updateRequirement: AppUpdateRequirement = .none

    private let authoritativeCompiled: () -> Bool
    private let studioCompiled: () -> Bool
    private let currentUserID: () -> String?
    private let provider: ClientPolicyProviding
    private let markers: AuthoritativeMarkerStoring
    private let now: () -> Date
    private let bundleBuild: () -> Int?
    private var foregroundObserver: NSObjectProtocol?
    /// Background refresh shared by concurrent launch / foreground triggers.
    private var sharedRefresh: (uid: String, task: Task<ClientPolicySnapshot?, Never>)?
    /// Called after a fetched policy changed the coin path or closed commerce
    /// (the economy service re-reads pending coins, the shop re-renders).
    var onPolicyChange: () -> Void = {}

    init(authoritativeCompiled: @escaping () -> Bool = { FeatureFlags.authoritativeEconomyEnabled },
         studioCompiled: @escaping () -> Bool = { FeatureFlags.cosmeticStudioEnabled },
         currentUserID: (() -> String?)? = nil,
         provider: ClientPolicyProviding? = nil,
         markers: AuthoritativeMarkerStoring? = nil,
         now: @escaping () -> Date = Date.init,
         bundleBuild: @escaping () -> Int? = { AppUpdateRequirement.currentBundleBuild },
         observeForeground: Bool = true) {
        self.authoritativeCompiled = authoritativeCompiled
        self.studioCompiled = studioCompiled
        self.currentUserID = currentUserID ?? { Backend.shared.currentUID }
        self.provider = provider ?? SupabaseClientPolicyProvider()
        self.markers = markers ?? KeychainAuthoritativeMarkerStore.shared
        self.now = now
        self.bundleBuild = bundleBuild
        if observeForeground {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in await self?.refresh() }
            }
        }
    }

    private var uid: String? {
        guard let raw = currentUserID()?.lowercased(), !raw.isEmpty else { return nil }
        return raw
    }

    // MARK: Path selection

    func hasSeenAuthoritative(uid: String?) -> Bool {
        guard authoritativeCompiled(), let uid, !uid.isEmpty else { return false }
        return markers.hasSeenAuthoritative(uid: uid)
    }

    /// Coin path of the signed-in account (fail closed, see `CommercePolicy.coinPath`).
    var coinPath: EconomyCoinPath {
        let uid = self.uid
        return CommercePolicy.coinPath(authoritativeCompiled: authoritativeCompiled(),
                                       hasSeenAuthoritative: hasSeenAuthoritative(uid: uid),
                                       snapshot: snapshot, uid: uid, now: now())
    }

    /// True ⇒ no local coin mutation at all (`LedgerEconomyService.isAuthoritative`).
    var usesAuthoritativePath: Bool { coinPath != .legacy }

    /// H1: which merge rules an identity merge into the signed-in account
    /// uses. Capability builds decide fail closed: the legacy rules (max
    /// coins, unions) only when neither account has the sticky marker AND a
    /// policy fetched now for the new uid says exactly `legacy`.
    func authoritativeMergeRules(previousUID: String?) async -> Bool {
        guard authoritativeCompiled() else { return false }
        guard let uid else { return true }
        if hasSeenAuthoritative(uid: previousUID) || hasSeenAuthoritative(uid: uid) { return true }
        guard let fetched = await fetch(for: uid), self.uid == uid else { return true }
        return fetched.policy.economyMode != .legacy
    }

    /// The cached policy only if it belongs to the signed-in uid and is fresh.
    var currentPolicy: ClientPolicy? {
        guard let snapshot, snapshot.belongs(to: uid), snapshot.isFresh(now: now()) else { return nil }
        return snapshot.policy
    }

    // MARK: Gates

    /// Synchronous answer from the cache (UI: whether Buy buttons are shown).
    /// A purchase itself always goes through `prepare`, which re-fetches.
    func cachedDecision(for kind: CommerceKind) -> CommerceGateDecision {
        decide(kind, snapshot: snapshot)
    }

    /// Re-fetches the policy now (never a cached or in-flight answer) and
    /// decides. Call immediately before every coin purchase.
    func prepare(_ kind: CommerceKind) async -> CommerceGateDecision {
        if kind == .legacyShop, !authoritativeCompiled() { return .open }   // pre-1.2.0 path, no network
        if kind == .legacyShop, hasSeenAuthoritative(uid: uid) { return .closed(.legacyEconomyRetired) }
        if kind == .cosmetic, !studioCompiled() { return .closed(.studioDisabled) }
        if kind != .legacyShop, !authoritativeCompiled() { return .closed(.capabilityMissing) }
        guard let uid else { return .closed(.noAccount) }
        let fetched = await fetch(for: uid)
        // The account may have changed while the request was in flight.
        guard self.uid == uid, let fetched, fetched.belongs(to: uid) else { return .closed(.policyUnavailable) }
        return decide(kind, snapshot: fetched)
    }

    private func decide(_ kind: CommerceKind, snapshot: ClientPolicySnapshot?) -> CommerceGateDecision {
        let uid = self.uid
        switch kind {
        case .cosmetic:
            return CommercePolicy.cosmeticPurchase(studioCompiled: studioCompiled(),
                                                   authoritativeCompiled: authoritativeCompiled(),
                                                   uid: uid, snapshot: snapshot, now: now())
        case .authoritativeShop:
            return CommercePolicy.authoritativeShopPurchase(authoritativeCompiled: authoritativeCompiled(),
                                                            uid: uid, snapshot: snapshot, now: now())
        case .legacyShop:
            return CommercePolicy.legacyShopPurchase(authoritativeCompiled: authoritativeCompiled(), uid: uid,
                                                     hasSeenAuthoritative: hasSeenAuthoritative(uid: uid),
                                                     snapshot: snapshot, now: now())
        }
    }

    // MARK: Refresh

    /// Launch / foreground refresh. Concurrent callers share one request.
    @discardableResult
    func refresh() async -> ClientPolicySnapshot? {
        guard let uid else {
            apply(nil)
            return nil
        }
        if let shared = sharedRefresh, shared.uid == uid { return await shared.task.value }
        let task = Task { @MainActor [weak self] () -> ClientPolicySnapshot? in
            await self?.fetch(for: uid)
        }
        sharedRefresh = (uid, task)
        let result = await task.value
        if sharedRefresh?.uid == uid { sharedRefresh = nil }
        return result
    }

    /// The signed-in account changed: forget the previous account's policy
    /// and fetch the new one.
    func accountDidChange() {
        sharedRefresh?.task.cancel()
        sharedRefresh = nil
        apply(nil)
        Task { await refresh() }
    }

    /// A server RPC answered a "commerce closed" code: drop the cached policy
    /// (purchases closed) and re-read it in the background.
    func invalidate() {
        apply(nil)
        Task { await refresh() }
    }

    private func fetch(for uid: String) async -> ClientPolicySnapshot? {
        let policy = await provider.fetchClientPolicy()
        guard self.uid == uid else { return nil }   // never store another account's answer
        guard let policy else {
            apply(nil)
            return nil
        }
        let fetched = ClientPolicySnapshot(uid: uid, policy: policy, fetchedAt: now())
        if authoritativeCompiled(), policy.economyMode.isPostCutover {
            markers.markSeenAuthoritative(uid: uid)
        }
        updateRequirement = AppUpdateRequirement.evaluate(policy: policy, bundleBuild: bundleBuild())
        apply(fetched)
        return fetched
    }

    private func apply(_ next: ClientPolicySnapshot?) {
        guard next != snapshot else { return }
        snapshot = next
        onPolicyChange()
    }
}
