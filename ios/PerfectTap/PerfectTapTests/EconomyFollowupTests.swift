import XCTest
import Security
#if canImport(PerfectTap)
@testable import PerfectTap
#endif

/// Follow-ups after the StoreKit merge: revoked verification, post-merge
/// entitlement reconciliation, economy_disabled safety, no IAP double credit.
@MainActor
final class EconomyFollowupTests: XCTestCase {

    // MARK: verify-purchase status mapping

    func testRevokedVerificationIsNeverGranted() {
        XCTAssertEqual(SupabaseService.purchaseVerification(status: "revoked", reason: nil), .rejected("revoked"))
        XCTAssertEqual(SupabaseService.purchaseVerification(status: "already_revoked", reason: "refund"),
                       .rejected("revoked"))
        XCTAssertEqual(SupabaseService.purchaseVerification(status: "granted", reason: nil), .verified)
        XCTAssertEqual(SupabaseService.purchaseVerification(status: "already_granted", reason: nil), .verified)
        XCTAssertEqual(SupabaseService.purchaseVerification(status: "verified_local_restore", reason: nil), .verified)
        XCTAssertEqual(SupabaseService.purchaseVerification(status: "weird", reason: "why"), .unavailable,
                       "N4: an unknown 2xx status never finishes an unfulfilled payment")
        XCTAssertEqual(SupabaseService.purchaseVerification(status: "weird", reason: nil), .unavailable)
    }

    // MARK: profile merge keeps Apple-owned entitlements

    func testMergedProfileIsReconciledWithStoreKitAfterSave() async {
        let auth = AuthViewModel.shared
        let originalProfile = PlayerProfile.load()
        let originalUID = auth.currentUID
        let originalHook = auth.reconcileOwnedEntitlements
        defer {
            auth.reconcileOwnedEntitlements = originalHook
            auth.currentUID = originalUID
            if let originalProfile { originalProfile.save() } else { PlayerProfile.clearSaved() }
        }

        var cloudMerged = PlayerProfile()
        cloudMerged.uid = "33333333-3333-3333-3333-333333333333"
        cloudMerged.noAds = false   // cloud copy lost Remove Forced Ads
        var reconcileCalls = 0
        var noAdsSeenByReconciler: Bool?
        auth.reconcileOwnedEntitlements = {
            reconcileCalls += 1
            noAdsSeenByReconciler = PlayerProfile.load()?.noAds
            // StoreKit says the Apple ID owns Remove Forced Ads: re-apply it.
            EconomyManager.shared.grantNoAds()
        }

        await auth.adoptMergedProfile(cloudMerged, uid: cloudMerged.uid)

        XCTAssertEqual(reconcileCalls, 1)
        XCTAssertEqual(noAdsSeenByReconciler, false, "reconcile runs after the merged copy is saved")
        XCTAssertEqual(PlayerProfile.load()?.noAds, true, "merge never wipes an owned entitlement")
        XCTAssertEqual(auth.currentUID, cloudMerged.uid)
    }

    // MARK: flag ON: IAP coins never double credited

    func testCreditCoinsWithFlagOnRefreshesInsteadOfAddingLocally() {
        let h = EconomyHarness(authoritative: true)
        defer { h.cleanUp() }
        let original = EconomyManager.shared.service
        EconomyManager.shared.service = h.service
        defer { EconomyManager.shared.service = original }
        h.profile.coins = 100

        EconomyManager.shared.apply(.creditCoins(500))
        XCTAssertEqual(h.profile.coins, 100, "server ledger credits IAP coins; no local add")
        XCTAssertEqual(h.legacyPersists, 0)
        XCTAssertEqual(h.service.status.pendingCoins, 500, "shown as pending until confirmed")

        EconomyManager.shared.apply(.debitCoins(50))
        XCTAssertEqual(h.profile.coins, 100, "refund debit is server side too")
    }

    func testCreditCoinsWithFlagOffIsUnchanged() {
        let h = EconomyHarness(authoritative: false)
        defer { h.cleanUp() }
        let original = EconomyManager.shared.service
        EconomyManager.shared.service = h.service
        defer { EconomyManager.shared.service = original }
        h.profile.coins = 100

        EconomyManager.shared.apply(.creditCoins(500))
        XCTAssertEqual(h.profile.coins, 600)
        XCTAssertEqual(h.profile.stats.totalCoinsEarned, 500)
        EconomyManager.shared.apply(.debitCoins(1_000))
        XCTAssertEqual(h.profile.coins, 0)
        XCTAssertEqual(h.remote.totalCalls, 0)
    }

    // MARK: flag ON: economy_disabled keeps events, never self-grants

    func testEconomyDisabledKeepsEventsAndNeverSelfGrants() async {
        let h = EconomyHarness(authoritative: true)
        defer { h.cleanUp() }
        h.profile.coins = 40
        var profile = h.profile
        let key = h.service.recordGrant(.gameplay(GameplayFacts(
            mode: .classic, score: 800, maxCombo: 6, perfects: 10, taps: 30, durationMs: 30_000,
            playedAt: h.clock, sessionID: UUID().uuidString.lowercased())),
            legacyCoins: 15, countsTowardTotalEarned: false, profile: &profile)!
        XCTAssertEqual(profile.coins, 40)

        h.remote.submitResponses = [.failure(.server("economy_disabled"))]
        h.remote.state.confirmedBalance = 0   // stale ledger mirror while no config is active
        await h.service.flush(reason: .manual)
        XCTAssertNil(h.service.status.confirmedBalance, "stale ledger mirror is not adopted")
        var queued = EconomyOutbox(userID: h.userID!, directory: h.directory).events
        XCTAssertEqual(queued.map(\.eventKey), [key], "event kept, not lost")
        XCTAssertEqual(queued.first?.attempts, 1)
        XCTAssertNotNil(queued.first?.nextAttemptAt, "backoff, no retry storm")
        XCTAssertTrue(h.service.status.serverEconomyDisabled)
        XCTAssertEqual(h.service.status.pendingCoins, 15)
        XCTAssertEqual(h.profile.coins, 40, "no self-grant while the server economy is off")

        // Interactive claims are queued too, never granted locally.
        let daily = await h.service.claimDailyReward(estimatedCoins: 10)
        XCTAssertEqual(daily, .queued)
        let spin = await h.service.spinWheel()
        XCTAssertEqual(spin, .queued)
        h.service.applyPurchasedCoins(1_000)
        XCTAssertEqual(h.profile.coins, 40, "paid coins wait server side (pending_iap_coins)")
        queued = EconomyOutbox(userID: h.userID!, directory: h.directory).events
        XCTAssertEqual(queued.map(\.source), [.gameplay, .dailyReward, .wheel])

        // Config activated: the same keys are delivered and the flag clears.
        h.remote.submitResponses = [.success(.init(status: "applied", granted: 15, balance: 55))]
        h.remote.state.confirmedBalance = 55
        await h.service.flush(reason: .manual)
        XCTAssertFalse(h.service.status.serverEconomyDisabled)
        XCTAssertTrue(h.remote.submitted.map(\.eventKey).contains(key))
        XCTAssertEqual(h.profile.coins, 55)
    }
}

// MARK: - 1.2.0 client fail-closed runtime (ECONOMY_RUNTIME_CONTRACT §1, §3, §4)

private let policyUserA = "11111111-1111-1111-1111-111111111111"
private let policyUserB = "22222222-2222-2222-2222-222222222222"

private func policyJSON(_ overrides: [String: Any] = [:], removing: [String] = []) -> Data {
    var root: [String: Any] = [
        "schemaVersion": 1, "economyMode": "authoritative", "cosmeticPurchasesEnabled": true,
        "fulfillmentHold": false, "minSupportedBuild": NSNull(), "minSupportedVersionLabel": NSNull(),
        "accountStatus": "accepted", "serverTime": "2026-11-29T21:00:00Z",
    ]
    for (k, v) in overrides { root[k] = v }
    for k in removing { root.removeValue(forKey: k) }
    return try! JSONSerialization.data(withJSONObject: root)
}

private func makePolicy(mode: EconomyRuntimeMode = .authoritative, cosmetic: Bool = true,
                        status: EconomyAccountStatus = .accepted, minBuild: Int? = nil,
                        label: String? = nil) -> ClientPolicy {
    ClientPolicy(economyMode: mode, cosmeticPurchasesEnabled: cosmetic, fulfillmentHold: false,
                 minSupportedBuild: minBuild, minSupportedVersionLabel: label, accountStatus: status,
                 serverTime: "2026-11-29T21:00:00Z")
}

@MainActor
final class FakePolicyProvider: ClientPolicyProviding {
    /// Answers consumed in order; the last repeats. nil = any failure.
    var answers: [ClientPolicy?] = [makePolicy()]
    var calls = 0
    var onFetch: (() -> Void)?
    var gate: RequestGate?
    func fetchClientPolicy() async -> ClientPolicy? {
        calls += 1
        onFetch?()
        await gate?.pass()
        return answers.count > 1 ? answers.removeFirst() : answers[0]
    }
}

@MainActor
final class InMemoryMarkers: AuthoritativeMarkerStoring {
    var seen = Set<String>()
    func hasSeenAuthoritative(uid: String) -> Bool { seen.contains(uid.lowercased()) }
    func markSeenAuthoritative(uid: String) { seen.insert(uid.lowercased()) }
}

@MainActor
final class ClientPolicyDecodeTests: XCTestCase {

    func testDecodesTheExactContractShape() {
        let policy = ClientPolicy.decode(policyJSON(["minSupportedBuild": 7, "minSupportedVersionLabel": "1.2.0"]))
        XCTAssertEqual(policy, makePolicy(minBuild: 7, label: "1.2.0"))
        XCTAssertEqual(ClientPolicy.decode(policyJSON()), makePolicy())
    }

    func testEveryMissingKeyClosesPurchases() {
        for key in ClientPolicy.requiredKeys {
            XCTAssertNil(ClientPolicy.decode(policyJSON(removing: [key])), "missing \(key)")
        }
    }

    func testUnknownSchemaVersionOrEnumValuesClosePurchases() {
        XCTAssertNil(ClientPolicy.decode(policyJSON(["schemaVersion": 2])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["schemaVersion": 0])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["schemaVersion": "1"])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["schemaVersion": true])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["economyMode": "open"])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["economyMode": "Authoritative"])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["accountStatus": "pending"])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["accountStatus": NSNull()])))
    }

    func testWrongJSONTypesClosePurchases() {
        XCTAssertNil(ClientPolicy.decode(policyJSON(["cosmeticPurchasesEnabled": 1])), "a number is not a bool")
        XCTAssertNil(ClientPolicy.decode(policyJSON(["cosmeticPurchasesEnabled": "true"])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["fulfillmentHold": 0])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["minSupportedBuild": true])), "a bool is not a build")
        XCTAssertNil(ClientPolicy.decode(policyJSON(["minSupportedBuild": "7"])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["minSupportedBuild": 7.5])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["minSupportedBuild": -1])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["minSupportedVersionLabel": 12])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["serverTime": 0])))
        XCTAssertNil(ClientPolicy.decode(policyJSON(["serverTime": ""])))
    }

    func testUndecodableBodiesClosePurchases() {
        XCTAssertNil(ClientPolicy.decode(Data()))
        XCTAssertNil(ClientPolicy.decode(Data("not json".utf8)))
        XCTAssertNil(ClientPolicy.decode(Data("[]".utf8)))
        XCTAssertNil(ClientPolicy.decode(Data("null".utf8)))
        XCTAssertNil(ClientPolicy.decode(Data(#"{"policy":{}}"#.utf8)))
    }

    func testExtraKeysAreIgnored() {
        XCTAssertEqual(ClientPolicy.decode(policyJSON(["futureKey": "x"])), makePolicy())
    }

    func testUpdateRequirementComparesWithBundleBuild() {
        XCTAssertEqual(AppUpdateRequirement.evaluate(policy: makePolicy(minBuild: 8, label: "1.2.1"), bundleBuild: 7),
                       .updateRequired(versionLabel: "1.2.1"))
        XCTAssertEqual(AppUpdateRequirement.evaluate(policy: makePolicy(minBuild: 7), bundleBuild: 7), .none)
        XCTAssertEqual(AppUpdateRequirement.evaluate(policy: makePolicy(minBuild: 6), bundleBuild: 7), .none)
        XCTAssertEqual(AppUpdateRequirement.evaluate(policy: makePolicy(minBuild: nil), bundleBuild: 7), .none)
        XCTAssertEqual(AppUpdateRequirement.evaluate(policy: makePolicy(minBuild: 8, label: "  "), bundleBuild: 7),
                       .updateRequired(versionLabel: nil))
        XCTAssertEqual(AppUpdateRequirement.evaluate(policy: makePolicy(minBuild: 8), bundleBuild: nil), .none,
                       "an unreadable build never shows the notice (UX only)")
        XCTAssertEqual(AppUpdateRequirement.evaluate(policy: nil, bundleBuild: 7), .none)
        XCTAssertTrue(AppUpdateRequirement.updateRequired(versionLabel: "1.2.1").message.contains("1.2.1"))
        XCTAssertEqual(AppUpdateRequirement.appStoreURL.absoluteString, "https://apps.apple.com/app/id6760975737")
    }
}

/// One test per row of the fail-closed table (contract §1).
@MainActor
final class CommercePolicyFailClosedTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_000_000)

    private func snapshot(_ policy: ClientPolicy = makePolicy(), uid: String = policyUserA,
                          age: TimeInterval = 0) -> ClientPolicySnapshot {
        ClientPolicySnapshot(uid: uid, policy: policy, fetchedAt: now.addingTimeInterval(-age))
    }

    private func cosmetic(studio: Bool = true, capability: Bool = true, uid: String? = policyUserA,
                          _ snap: ClientPolicySnapshot?) -> CommerceGateDecision {
        CommercePolicy.cosmeticPurchase(studioCompiled: studio, authoritativeCompiled: capability,
                                        uid: uid, snapshot: snap, now: now)
    }

    func testAllConditionsHoldOpensPurchases() {
        XCTAssertEqual(cosmetic(snapshot()), .open)
    }

    func testCompiledStudioFlagOffCloses() {
        XCTAssertEqual(cosmetic(studio: false, snapshot()), .closed(.studioDisabled))
    }

    func testCompiledAuthoritativeCapabilityOffCloses() {
        XCTAssertEqual(cosmetic(capability: false, snapshot()), .closed(.capabilityMissing))
    }

    func testNoAccountCloses() {
        XCTAssertEqual(cosmetic(uid: nil, snapshot()), .closed(.noAccount))
        XCTAssertEqual(cosmetic(uid: "", snapshot()), .closed(.noAccount))
    }

    func testNoPolicyCloses() {
        XCTAssertEqual(cosmetic(nil), .closed(.policyUnavailable))
    }

    func testStalePolicyCloses() {
        XCTAssertEqual(cosmetic(snapshot(age: 9 * 60 + 59)), .open)
        XCTAssertEqual(cosmetic(snapshot(age: 10 * 60)), .closed(.policyUnavailable), "10 minutes is stale")
        XCTAssertEqual(cosmetic(snapshot(age: 3_600)), .closed(.policyUnavailable))
        XCTAssertEqual(cosmetic(snapshot(age: -120)), .closed(.policyUnavailable), "clock moved back")
    }

    func testPolicyOfAnotherAccountCloses() {
        XCTAssertEqual(cosmetic(snapshot(uid: policyUserB)), .closed(.policyUnavailable))
        XCTAssertEqual(cosmetic(uid: policyUserA.uppercased(), snapshot()), .open, "uids compare case-insensitively")
    }

    func testEveryNonAuthoritativeModeCloses() {
        XCTAssertEqual(cosmetic(snapshot(makePolicy(mode: .legacy))), .closed(.economyNotActive))
        XCTAssertEqual(cosmetic(snapshot(makePolicy(mode: .activating))), .closed(.economyTransition))
        XCTAssertEqual(cosmetic(snapshot(makePolicy(mode: .contained))), .closed(.economyContained))
    }

    func testCosmeticSwitchOffCloses() {
        XCTAssertEqual(cosmetic(snapshot(makePolicy(cosmetic: false))), .closed(.cosmeticPurchasesDisabled))
    }

    func testEveryNonAcceptedAccountCloses() {
        for status in [EconomyAccountStatus.review, .rejected, .unreconciled] {
            XCTAssertEqual(cosmetic(snapshot(makePolicy(status: status))), .closed(.accountUnderReview), "\(status)")
        }
    }

    func testAuthoritativeShopPurchaseIgnoresOnlyTheCosmeticSwitch() {
        let off = snapshot(makePolicy(cosmetic: false))
        XCTAssertEqual(CommercePolicy.authoritativeShopPurchase(authoritativeCompiled: true, uid: policyUserA,
                                                                snapshot: off, now: now), .open)
        XCTAssertEqual(CommercePolicy.authoritativeShopPurchase(authoritativeCompiled: true, uid: policyUserA,
                                                                snapshot: snapshot(age: 700), now: now),
                       .closed(.policyUnavailable))
    }

    func testLegacyShopRules() {
        func legacy(capability: Bool = true, seen: Bool = false, _ snap: ClientPolicySnapshot?) -> CommerceGateDecision {
            CommercePolicy.legacyShopPurchase(authoritativeCompiled: capability, uid: policyUserA,
                                              hasSeenAuthoritative: seen, snapshot: snap, now: now)
        }
        XCTAssertEqual(legacy(capability: false, nil), .open, "pre-1.2.0 binaries unchanged, no network")
        XCTAssertEqual(legacy(snapshot(makePolicy(mode: .legacy))), .open)
        XCTAssertEqual(legacy(seen: true, snapshot(makePolicy(mode: .legacy))), .closed(.legacyEconomyRetired))
        XCTAssertEqual(legacy(snapshot(makePolicy(mode: .authoritative))), .closed(.legacyEconomyRetired))
        XCTAssertEqual(legacy(snapshot(makePolicy(mode: .activating))), .closed(.economyTransition))
        XCTAssertEqual(legacy(snapshot(makePolicy(mode: .contained))), .closed(.economyContained))
        XCTAssertEqual(legacy(nil), .closed(.policyUnavailable))
        XCTAssertEqual(legacy(snapshot(makePolicy(mode: .legacy), age: 700)), .closed(.policyUnavailable))
    }

    func testCoinPathSelectionIsFailClosed() {
        func path(capability: Bool = true, seen: Bool = false, _ snap: ClientPolicySnapshot?) -> EconomyCoinPath {
            CommercePolicy.coinPath(authoritativeCompiled: capability, hasSeenAuthoritative: seen,
                                    snapshot: snap, uid: policyUserA, now: now)
        }
        XCTAssertEqual(path(capability: false, seen: true, snapshot()), .legacy, "pre-1.2.0 binaries unchanged")
        XCTAssertEqual(path(capability: false, nil), .legacy)
        XCTAssertEqual(path(seen: true, nil), .authoritative, "sticky marker: authoritative path even offline")
        XCTAssertEqual(path(seen: true, snapshot(makePolicy(mode: .legacy))), .authoritative, "survives a rollback")
        XCTAssertEqual(path(snapshot(makePolicy(mode: .authoritative))), .authoritative)
        XCTAssertEqual(path(snapshot(makePolicy(mode: .contained))), .authoritative)
        XCTAssertEqual(path(snapshot(makePolicy(mode: .contained), age: 3_600)), .authoritative)
        XCTAssertEqual(path(snapshot(makePolicy(mode: .legacy))), .legacy, "only a FRESH legacy answer")
        XCTAssertEqual(path(snapshot(makePolicy(mode: .legacy), age: 10 * 60)), .undetermined, "stale legacy")
        XCTAssertEqual(path(snapshot(makePolicy(mode: .activating))), .undetermined)
        XCTAssertEqual(path(nil), .undetermined, "offline launch / no policy yet / marker unreadable")
        XCTAssertEqual(path(snapshot(makePolicy(mode: .legacy), uid: policyUserB)), .undetermined, "another uid")
    }

    func testServerCodesMapToClosedReasons() {
        XCTAssertEqual(CommerceClosedReason(serverCode: "economy_disabled"), .economyNotActive)
        XCTAssertEqual(CommerceClosedReason(serverCode: "economy_transition"), .economyTransition)
        XCTAssertEqual(CommerceClosedReason(serverCode: "economy_contained"), .economyContained)
        XCTAssertEqual(CommerceClosedReason(serverCode: "cosmetic_purchases_disabled"), .cosmeticPurchasesDisabled)
        XCTAssertEqual(CommerceClosedReason(serverCode: "account_under_review"), .accountUnderReview)
        XCTAssertEqual(CommerceClosedReason(serverCode: "legacy_review_required"), .accountUnderReview)
        XCTAssertNil(CommerceClosedReason(serverCode: "item_unavailable"))
        XCTAssertNil(CommerceClosedReason(serverCode: "insufficient_coins"))
    }

    func testOutboxKeepsEventsOnNewRuntimeCodes() {
        XCTAssertEqual(EconomyErrorPolicy.disposition(for: .server("economy_transition")), .retry)
        XCTAssertEqual(EconomyErrorPolicy.disposition(for: .server("economy_contained")), .retry)
        XCTAssertEqual(EconomyErrorPolicy.disposition(for: .server("economy_disabled")), .retry)
        XCTAssertEqual(EconomyErrorPolicy.disposition(for: .server("account_under_review")), .retryNonBlocking)
    }
}

@MainActor
final class EconomyRuntimeTests: XCTestCase {
    var uid: String? = policyUserA
    var clock = Date(timeIntervalSince1970: 1_795_000_000)
    var build: Int? = 7
    let provider = FakePolicyProvider()
    let markers = InMemoryMarkers()
    var capability = true

    private func makeRuntime() -> EconomyRuntime {
        EconomyRuntime(authoritativeCompiled: { [unowned self] in self.capability }, studioCompiled: { true },
                       currentUserID: { [unowned self] in self.uid }, provider: provider, markers: markers,
                       now: { [unowned self] in self.clock }, bundleBuild: { [unowned self] in self.build },
                       observeForeground: false)
    }

    func testRefreshCachesThePolicyPerUidAndSetsTheStickyMarker() async {
        let runtime = makeRuntime()
        await runtime.refresh()
        XCTAssertEqual(runtime.snapshot?.uid, policyUserA)
        XCTAssertEqual(runtime.cachedDecision(for: .cosmetic), .open)
        XCTAssertTrue(markers.hasSeenAuthoritative(uid: policyUserA))
        XCTAssertFalse(markers.hasSeenAuthoritative(uid: policyUserB), "per uid")
        XCTAssertTrue(runtime.usesAuthoritativePath)
    }

    func testLegacyAndActivatingNeverSetTheMarker() async {
        provider.answers = [makePolicy(mode: .legacy), makePolicy(mode: .activating)]
        let runtime = makeRuntime()
        await runtime.refresh()
        XCTAssertEqual(runtime.coinPath, .legacy)
        await runtime.refresh()
        XCTAssertTrue(markers.seen.isEmpty)
        XCTAssertEqual(runtime.coinPath, .undetermined, "activating: nothing local, nothing marked")
    }

    // MARK: H1 merge rules

    func testMergeRulesAreAuthoritativeUnlessAFreshFetchSaysLegacy() async {
        let runtime = makeRuntime()
        provider.answers = [nil]
        var authoritative = await runtime.authoritativeMergeRules(previousUID: policyUserB)
        XCTAssertTrue(authoritative, "unmarked new uid + failed fetch ⇒ authoritative rules")
        provider.answers = [makePolicy(mode: .legacy)]
        authoritative = await runtime.authoritativeMergeRules(previousUID: policyUserB)
        XCTAssertFalse(authoritative, "both unmarked + fresh legacy ⇒ legacy rules")
        provider.answers = [makePolicy(mode: .activating)]
        authoritative = await runtime.authoritativeMergeRules(previousUID: policyUserB)
        XCTAssertTrue(authoritative)
        provider.answers = [makePolicy(mode: .legacy)]
        markers.markSeenAuthoritative(uid: policyUserB)
        authoritative = await runtime.authoritativeMergeRules(previousUID: policyUserB)
        XCTAssertTrue(authoritative, "the previous account's marker is enough")
        capability = false
        authoritative = await runtime.authoritativeMergeRules(previousUID: policyUserB)
        XCTAssertFalse(authoritative, "pre-1.2.0 binaries keep the legacy merge")
    }

    func testSignInMergeWithUnmarkedUidAndNoPolicyUsesAuthoritativeRules() async {
        let runtime = makeRuntime()
        provider.answers = [nil]
        let auth = AuthViewModel.shared
        let saved = auth.mergeRulesDecider
        defer { auth.mergeRulesDecider = saved }
        auth.mergeRulesDecider = { await runtime.authoritativeMergeRules(previousUID: $0) }

        var local = PlayerProfile()
        local.coins = 9_000
        local.ownedItems = ["theme_fire"]
        local.achievements = ["a_local"]
        local.completedChallenges = ["c_local"]
        var cloud = PlayerProfile()
        cloud.coins = 120
        cloud.ownedItems = ["theme_neon"]
        cloud.achievements = ["a_cloud"]
        let merged = await auth.mergeForSignIn(local: local, cloud: cloud, uid: policyUserA, previousUID: policyUserB)
        XCTAssertEqual(merged.coins, 120, "never max(local, cloud)")
        XCTAssertEqual(merged.ownedItems, ["theme_neon"], "no union of coin-shop items")
        XCTAssertEqual(merged.achievements, ["a_cloud"])
        XCTAssertEqual(merged.completedChallenges, [])
        XCTAssertEqual(provider.calls, 1, "the policy was fetched before merging")
    }

    func testCapabilityOffNeverSetsTheMarker() async {
        capability = false
        let runtime = makeRuntime()
        await runtime.refresh()
        XCTAssertTrue(markers.seen.isEmpty)
        XCTAssertFalse(runtime.usesAuthoritativePath)
        XCTAssertEqual(runtime.cachedDecision(for: .cosmetic), .closed(.capabilityMissing))
        let legacy = await runtime.prepare(.legacyShop)
        XCTAssertEqual(legacy, .open)
    }

    func testAnyFetchFailureClosesPurchases() async {
        provider.answers = [makePolicy(), nil]
        let runtime = makeRuntime()
        await runtime.refresh()
        XCTAssertEqual(runtime.cachedDecision(for: .cosmetic), .open)
        await runtime.refresh()   // network / RPC / decode failure
        XCTAssertNil(runtime.snapshot)
        XCTAssertEqual(runtime.cachedDecision(for: .cosmetic), .closed(.policyUnavailable))
    }

    func testStaleCacheClosesPurchasesUntilRefetched() async {
        let runtime = makeRuntime()
        await runtime.refresh()
        clock = clock.addingTimeInterval(11 * 60)
        XCTAssertEqual(runtime.cachedDecision(for: .cosmetic), .closed(.policyUnavailable))
        XCTAssertNil(runtime.currentPolicy)
        let decision = await runtime.prepare(.cosmetic)
        XCTAssertEqual(decision, .open, "the purchase re-fetch makes it fresh again")
    }

    func testPrepareAlwaysRefetchesImmediatelyBeforeThePurchase() async {
        let runtime = makeRuntime()
        await runtime.refresh()
        XCTAssertEqual(provider.calls, 1)
        provider.answers = [makePolicy(cosmetic: false)]
        let decision = await runtime.prepare(.cosmetic)
        XCTAssertEqual(provider.calls, 2, "a fresh cache is not enough")
        XCTAssertEqual(decision, .closed(.cosmeticPurchasesDisabled))
    }

    func testRefetchFailureBeforeThePurchaseCloses() async {
        let runtime = makeRuntime()
        await runtime.refresh()
        provider.answers = [nil]
        let decision = await runtime.prepare(.cosmetic)
        XCTAssertEqual(decision, .closed(.policyUnavailable))
    }

    func testAccountSwitchClearsTheCacheAndRefetchesForTheNewUid() async {
        let runtime = makeRuntime()
        await runtime.refresh()
        uid = policyUserB
        XCTAssertEqual(runtime.cachedDecision(for: .cosmetic), .closed(.policyUnavailable),
                       "account A's policy never opens purchases for account B")
        provider.answers = [makePolicy(mode: .legacy)]
        runtime.accountDidChange()
        XCTAssertNil(runtime.snapshot)
        await runtime.refresh()
        XCTAssertEqual(runtime.snapshot?.uid, policyUserB)
        XCTAssertFalse(runtime.usesAuthoritativePath, "B never saw the authoritative economy")
        uid = policyUserA
        XCTAssertTrue(runtime.usesAuthoritativePath, "A's marker is kept")
    }

    func testAccountSwitchDuringTheFetchDiscardsTheAnswer() async {
        let runtime = makeRuntime()
        provider.onFetch = { [unowned self] in self.uid = policyUserB }
        let decision = await runtime.prepare(.cosmetic)
        XCTAssertEqual(decision, .closed(.policyUnavailable))
        XCTAssertNil(runtime.snapshot, "never stored for the wrong account")
        XCTAssertFalse(markers.hasSeenAuthoritative(uid: policyUserB))
    }

    func testStickyMarkerRetiresTheLegacyPathWithoutNetwork() async {
        markers.markSeenAuthoritative(uid: policyUserA)
        provider.answers = [makePolicy(mode: .legacy)]
        let runtime = makeRuntime()
        XCTAssertTrue(runtime.usesAuthoritativePath, "before any fetch (offline launch)")
        let legacy = await runtime.prepare(.legacyShop)
        XCTAssertEqual(legacy, .closed(.legacyEconomyRetired))
        XCTAssertEqual(provider.calls, 0)
        await runtime.refresh()
        XCTAssertTrue(runtime.usesAuthoritativePath, "economy rolled back to legacy: still never legacy")
        let cosmetic = await runtime.prepare(.cosmetic)
        XCTAssertEqual(cosmetic, .closed(.economyNotActive))
    }

    func testUpdateRequirementFollowsThePolicy() async {
        provider.answers = [makePolicy(minBuild: 9, label: "1.2.1")]
        let runtime = makeRuntime()
        await runtime.refresh()
        XCTAssertEqual(runtime.updateRequirement, .updateRequired(versionLabel: "1.2.1"))
    }

    func testConcurrentRefreshesShareOneRequest() async {
        let runtime = makeRuntime()
        let gate = RequestGate()
        provider.gate = gate
        let calls = await startOverlapping(whenHeld: { gate.onArrival = $0 }) { await runtime.refresh() }
        XCTAssertEqual(provider.calls, 1, "the second caller joined the request in flight")
        gate.open()
        let first = await calls.first.value
        let second = await calls.second.value
        XCTAssertEqual(provider.calls, 1)
        XCTAssertEqual(first?.uid, policyUserA)
        XCTAssertEqual(second, first, "both callers get the shared answer")

        // Sharing ends with the request: a later refresh asks the server again.
        await runtime.refresh()
        XCTAssertEqual(provider.calls, 2)
    }
}

/// LedgerEconomyService driven by a real EconomyRuntime (fake policy + marker).
@MainActor
final class StickyAuthoritativeServiceTests: XCTestCase {
    var uid: String? = policyUserA
    let provider = FakePolicyProvider()
    let markers = InMemoryMarkers()
    let remote = FakeEconomyRemote()
    var profile = PlayerProfile()
    var legacyPersists = 0
    var policyRefreshRequests = 0
    var clock = Date(timeIntervalSince1970: 1_795_000_000)
    var directory: URL!
    var runtime: EconomyRuntime!
    var service: LedgerEconomyService!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sticky-\(UUID().uuidString)")
        profile.coins = 1_000
        remote.state.confirmedBalance = 1_000
        runtime = EconomyRuntime(authoritativeCompiled: { true }, studioCompiled: { true },
                                 currentUserID: { [unowned self] in self.uid }, provider: provider, markers: markers,
                                 now: { [unowned self] in self.clock }, observeForeground: false)
        let runtime = self.runtime!
        service = LedgerEconomyService(
            coinPath: { runtime.coinPath },
            currentUserID: { [unowned self] in self.uid },
            remote: remote, outboxDirectory: directory,
            loadProfile: { [unowned self] in self.profile },
            saveProfile: { [unowned self] in self.profile = $0 },
            persistLegacy: { [unowned self] in self.profile = $0; self.legacyPersists += 1 },
            defaults: UserDefaults(suiteName: "sticky-\(UUID().uuidString)")!,
            rewardedPollDelays: [],
            requestPolicyRefresh: { [unowned self] in self.policyRefreshRequests += 1 },
            awaitPolicyRefresh: { await runtime.refresh() },
            commerceGate: { await runtime.prepare($0) },
            onCommerceClosed: { runtime.invalidate() },
            observeForeground: false)
    }

    override func tearDown() async throws {
        service.cancelPendingWork()
        try? FileManager.default.removeItem(at: directory)
    }

    private func assertNoLegacyOperation(file: StaticString = #filePath, line: UInt = #line) async {
        XCTAssertTrue(service.isAuthoritative, file: file, line: line)
        var p = profile
        service.recordGrant(.legacy(.gameplay), legacyCoins: 50, countsTowardTotalEarned: true, profile: &p)
        profile = p
        XCTAssertEqual(profile.coins, 1_000, "no local grant", file: file, line: line)
        XCTAssertEqual(service.currentOutbox()?.events.count ?? 0, 0,
                       "legacy-sourced grant has no outbox source (unchanged contract)", file: file, line: line)
        service.applyPurchasedCoins(500)
        service.applyPurchasedCoins(-500)
        XCTAssertEqual(profile.coins, 1_000, "no local IAP credit or refund debit", file: file, line: line)
        let theme = ShopItem.allItems.first { !$0.isFree && !$0.isPremium && $0.category == .themes }!
        let bought = await service.purchaseItem(theme)
        XCTAssertFalse(bought, file: file, line: line)
        XCTAssertFalse(profile.ownedItems.contains(theme.id), file: file, line: line)
        let cosmetic = await service.purchaseCosmetic(.item("quack_attack.tapButton"))
        XCTAssertTrue(cosmetic.isUnavailable, "\(cosmetic)", file: file, line: line)
        XCTAssertEqual(legacyPersists, 0, "nothing ran on the legacy path", file: file, line: line)
        XCTAssertTrue(remote.purchases.isEmpty && remote.bundlePurchases.isEmpty, file: file, line: line)
    }

    func testMarkerPlusEconomyDisabledNeverRunsALegacyOperation() async {
        markers.markSeenAuthoritative(uid: policyUserA)
        provider.answers = [makePolicy(mode: .legacy)]   // server rolled back / economy_disabled
        await runtime.refresh()
        await assertNoLegacyOperation()
    }

    func testMarkerPlusNetworkFailureNeverRunsALegacyOperation() async {
        markers.markSeenAuthoritative(uid: policyUserA)
        provider.answers = [nil]
        await runtime.refresh()
        await assertNoLegacyOperation()
    }

    func testFirstAuthoritativePolicySwitchesTheAccountForGood() async {
        XCTAssertEqual(service.coinPath, .undetermined, "no policy yet: fail closed, not legacy")
        await runtime.refresh()                         // authoritative
        provider.answers = [nil]
        await runtime.refresh()                         // then offline
        await assertNoLegacyOperation()
    }

    func testEarningsStayInTheOutboxWhileTheEconomyIsDisabled() async {
        markers.markSeenAuthoritative(uid: policyUserA)
        remote.submitResponses = [.failure(.server("economy_disabled"))]
        var p = profile
        let facts = GameplayFacts(mode: .classic, score: 900, maxCombo: 5, perfects: 10, taps: 30, durationMs: 30_000,
                                  playedAt: Date(), sessionID: "s1")
        service.recordGrant(.gameplay(facts), legacyCoins: 40, countsTowardTotalEarned: true, profile: &p)
        profile = p
        XCTAssertEqual(profile.coins, 1_000)
        await service.flush(reason: .manual)
        XCTAssertEqual(service.currentOutbox()?.events.count, 1, "kept for later, never self-granted")
        XCTAssertTrue(service.status.serverEconomyDisabled)
    }

    func testLegacyServerWithoutMarkerKeepsThePre120LegacyShop() async {
        provider.answers = [makePolicy(mode: .legacy)]
        await runtime.refresh()
        XCTAssertFalse(service.isAuthoritative)
        let theme = ShopItem.allItems.first { !$0.isFree && !$0.isPremium && $0.category == .themes && $0.price <= 1_000 }!
        let bought = await service.purchaseItem(theme)
        XCTAssertTrue(bought, "legacy economy, legacy shop item: unchanged")
        XCTAssertEqual(legacyPersists, 1)
        XCTAssertEqual(provider.calls, 2, "re-fetched immediately before the coin purchase")
    }

    // MARK: M1 — no local credit while the path is undetermined

    private func earnWhileUndetermined() {
        var p = profile
        let facts = GameplayFacts(mode: .classic, score: 900, maxCombo: 5, perfects: 10, taps: 30, durationMs: 30_000,
                                  playedAt: Date(), sessionID: "s1")
        service.recordGrant(.gameplay(facts), legacyCoins: 40, countsTowardTotalEarned: true, profile: &p)
        service.recordGrant(.legacy(.achievement), legacyCoins: 30, countsTowardTotalEarned: true, profile: &p)
        profile = p
        service.rewardedAdCompleted(.doubleCoins, legacyCoins: 20)
        service.applyPurchasedCoins(500)
        service.applyPurchasedCoins(-100)
    }

    func testOfflineLaunchCreditsNothingLocallyAndHoldsEverything() async {
        provider.answers = [nil]
        await runtime.refresh()
        XCTAssertEqual(service.coinPath, .undetermined)
        earnWhileUndetermined()
        XCTAssertEqual(profile.coins, 1_000, "nothing credited or debited on a guess")
        XCTAssertEqual(legacyPersists, 0)
        XCTAssertEqual(service.currentOutbox()?.events.count, 1, "gameplay queued in the outbox")
        XCTAssertEqual(service.heldGrants().map(\.delta), [30, 20, 500, -100])
        XCTAssertGreaterThan(policyRefreshRequests, 0, "asks for the policy")
        await service.refreshConfirmedBalance()
        XCTAssertEqual(profile.coins, 1_000, "the server balance never overwrites an undetermined account")
    }

    func testFreshLegacyPolicySettlesHeldGrantsLocally() async {
        provider.answers = [nil, makePolicy(mode: .legacy)]
        await runtime.refresh()
        earnWhileUndetermined()
        await runtime.refresh()
        XCTAssertEqual(service.coinPath, .legacy)
        service.settleHeldGrants()
        XCTAssertEqual(profile.coins, 1_000 + 40 + 30 + 20 + 500 - 100)
        XCTAssertEqual(profile.stats.totalCoinsEarned, 40 + 30 + 20 + 500, "each grant counted once")
        XCTAssertTrue(service.heldGrants().isEmpty)
        XCTAssertEqual(service.currentOutbox()?.events.count ?? 0, 0)
        XCTAssertEqual(legacyPersists, 1)
        service.settleHeldGrants()
        XCTAssertEqual(profile.coins, 1_490, "settled exactly once")
    }

    func testAuthoritativePolicyLeavesHeldGrantsToTheServer() async {
        provider.answers = [nil, makePolicy(mode: .authoritative)]
        await runtime.refresh()
        earnWhileUndetermined()
        await runtime.refresh()
        service.settleHeldGrants()
        XCTAssertEqual(profile.coins, 1_000)
        XCTAssertTrue(service.heldGrants().isEmpty)
        XCTAssertEqual(service.currentOutbox()?.events.count, 1, "the outbox event goes to the server")
        XCTAssertEqual(legacyPersists, 0)
        XCTAssertTrue(markers.hasSeenAuthoritative(uid: policyUserA))
    }

    /// N1: a legacy-shop purchase with a 10-minute-old legacy policy re-reads
    /// the policy first and takes the legacy branch.
    func testStaleLegacyPolicyRefetchesBeforeChoosingThePurchaseBranch() async {
        provider.answers = [makePolicy(mode: .legacy)]
        await runtime.refresh()
        clock = clock.addingTimeInterval(11 * 60)
        XCTAssertEqual(service.coinPath, .undetermined)
        let theme = ShopItem.allItems.first { !$0.isFree && !$0.isPremium && $0.category == .themes && $0.price <= 1_000 }!
        let bought = await service.purchaseItem(theme)
        XCTAssertTrue(bought)
        XCTAssertEqual(legacyPersists, 1)
        XCTAssertTrue(remote.purchases.isEmpty, "never sent to the server path")
    }

    /// N3: undetermined shows the local balance and held grants as pending.
    func testUndeterminedBalanceIsLocalWithHeldGrantsPending() async {
        provider.answers = [nil]
        await runtime.refresh()
        service.applyPurchasedCoins(500)
        XCTAssertEqual(service.spendableBalance(profile: profile), 1_000)
        XCTAssertEqual(service.status.pendingCoins, 500)
    }

    func testStaleLegacyPolicyHoldsAgain() async {
        var clock = Date()
        let runtime = EconomyRuntime(authoritativeCompiled: { true }, studioCompiled: { true },
                                     currentUserID: { policyUserA }, provider: provider, markers: markers,
                                     now: { clock }, observeForeground: false)
        provider.answers = [makePolicy(mode: .legacy)]
        await runtime.refresh()
        XCTAssertEqual(runtime.coinPath, .legacy)
        clock = clock.addingTimeInterval(11 * 60)
        XCTAssertEqual(runtime.coinPath, .undetermined)
    }

    func testLegacyShopIsRefusedWhenThePrePurchaseFetchFails() async {
        provider.answers = [makePolicy(mode: .legacy), nil]
        await runtime.refresh()
        let theme = ShopItem.allItems.first { !$0.isFree && !$0.isPremium && $0.category == .themes && $0.price <= 1_000 }!
        let bought = await service.purchaseItem(theme)
        XCTAssertFalse(bought)
        XCTAssertEqual(profile.coins, 1_000)
    }

    func testLegacyShopRefusedWhenThePrePurchaseFetchRevealsAuthoritative() async {
        provider.answers = [makePolicy(mode: .legacy), makePolicy(mode: .authoritative)]
        await runtime.refresh()
        let theme = ShopItem.allItems.first { !$0.isFree && !$0.isPremium && $0.category == .themes && $0.price <= 1_000 }!
        let bought = await service.purchaseItem(theme)
        XCTAssertFalse(bought, "the fetch set the marker: no local purchase")
        XCTAssertEqual(legacyPersists, 0)
        XCTAssertTrue(markers.hasSeenAuthoritative(uid: policyUserA))
    }
}

/// Contract §3 codes → result → accessible copy; account switch mid-purchase.
@MainActor
final class CosmeticServerPurchaseErrorTests: XCTestCase {
    private let duck = "quack_attack.tapButton"

    func testEveryServerCodeMapsToAClearState() async {
        let cases: [(String, CosmeticPurchaseResult)] = [
            ("economy_disabled", .unavailable(.economyNotActive)),
            ("economy_transition", .unavailable(.economyTransition)),
            ("economy_contained", .unavailable(.economyContained)),
            ("cosmetic_purchases_disabled", .unavailable(.cosmeticPurchasesDisabled)),
            ("account_under_review", .unavailable(.accountUnderReview)),
            ("legacy_review_required", .unavailable(.accountUnderReview)),
            ("item_unavailable", .failed("item_unavailable")),
            ("insufficient_coins", .insufficientCoins(needed: nil)),
            ("insufficient_funds", .insufficientCoins(needed: nil)),
            ("rate_limited", .failed("rate_limited")),
            ("invalid_payload", .failed("invalid_payload")),
            ("already_owned", .alreadyOwned),
        ]
        for (code, expected) in cases {
            let h = EconomyHarness(authoritative: true)
            h.profile.coins = 900
            h.remote.purchaseResponse = .failure(.server(code))
            let result = await h.service.purchaseCosmetic(.item(duck))
            XCTAssertEqual(result, expected, code)
            let message = result.failureMessage ?? ""
            XCTAssertFalse(message.isEmpty, code)
            XCTAssertFalse(message.lowercased().contains("coming soon"), code)
            XCTAssertEqual(h.profile.coins, 900, "\(code): the balance never moves on a refusal")
            XCTAssertEqual(h.profile.ownedItems.contains(duck), code == "already_owned", code)
            let closes = CommerceClosedReason(serverCode: code) != nil
            XCTAssertEqual(h.commerceClosedCalls, closes ? 1 : 0, "\(code): cached policy dropped")
            XCTAssertEqual(h.service.status.serverEconomyDisabled, code == "economy_disabled", code)
            h.cleanUp()
        }
    }

    func testNetworkFailureChargesNothing() async {
        let h = EconomyHarness(authoritative: true)
        defer { h.cleanUp() }
        h.remote.bundleResponse = .failure(.network)
        let result = await h.service.purchaseCosmetic(.bundle("bundle.quack_attack"))
        XCTAssertEqual(result, .failed("network"))
        XCTAssertTrue(result.failureMessage!.contains("Nothing was charged"))
        XCTAssertTrue(h.profile.ownedItems.isEmpty)
    }

    func testUnexpectedStatusIsNotTreatedAsSuccess() async {
        let h = EconomyHarness(authoritative: true)
        defer { h.cleanUp() }
        h.remote.purchaseResponse = .success(.init(status: "weird", balance: 0, itemID: duck))
        let result = await h.service.purchaseCosmetic(.item(duck))
        XCTAssertEqual(result, .failed("weird"))
        XCTAssertTrue(h.profile.ownedItems.isEmpty)
    }

    func testClosedGateSendsNothing() async {
        let h = EconomyHarness(authoritative: true)
        defer { h.cleanUp() }
        h.commerceGate = .closed(.policyUnavailable)
        let result = await h.service.purchaseCosmetic(.item(duck))
        XCTAssertEqual(result, .unavailable(.policyUnavailable))
        XCTAssertEqual(h.remote.totalCalls, 0)
        XCTAssertEqual(h.gateChecks, [.cosmetic])
    }

    func testNoAccountSendsNothing() async {
        let h = EconomyHarness(authoritative: true, userID: nil)
        defer { h.cleanUp() }
        let result = await h.service.purchaseCosmetic(.item(duck))
        XCTAssertEqual(result, .unavailable(.noAccount))
        XCTAssertTrue(h.gateChecks.isEmpty)
    }

    func testAccountSwitchMidPurchaseAppliesNothingLocally() async {
        let h = EconomyHarness(authoritative: true)
        defer { h.cleanUp() }
        h.profile.coins = 900
        h.remote.purchaseResponse = .success(.init(status: "applied", balance: 600, itemID: duck))
        h.remote.onPurchase = { h.userID = policyUserB }
        let result = await h.service.purchaseCosmetic(.item(duck))
        XCTAssertEqual(result, .failed("account_changed"))
        XCTAssertEqual(h.profile.coins, 900, "account A's result is never written to account B")
        XCTAssertFalse(h.profile.ownedItems.contains(duck))
        XCTAssertNil(h.service.status.confirmedBalance)
    }

    func testAccountSwitchDuringThePolicyCheckSendsNothing() async {
        let h = EconomyHarness(authoritative: true)
        defer { h.cleanUp() }
        let service = LedgerEconomyService(
            authoritative: { true }, currentUserID: { h.userID }, remote: h.remote,
            outboxDirectory: h.directory, loadProfile: { h.profile }, saveProfile: { h.profile = $0 },
            persistLegacy: { h.profile = $0 }, defaults: h.defaults, rewardedPollDelays: [],
            commerceGate: { _ in h.userID = policyUserB; return .open },
            onCommerceClosed: {}, observeForeground: false)
        let result = await service.purchaseCosmetic(.item(duck))
        XCTAssertEqual(result, .failed("account_changed"))
        XCTAssertEqual(h.remote.totalCalls, 0)
    }

    /// L1: `already_owned` on a bundle grants nothing locally and re-reads
    /// the server's ownership instead.
    func testBundleAlreadyOwnedGrantsNothingAndResyncs() async {
        for response: Result<EconomyRPCResult, EconomyRemoteFailure> in
                [.success(.init(status: "already_owned")), .failure(.server("already_owned"))] {
            let h = EconomyHarness(authoritative: true)
            h.remote.bundleResponse = response
            let result = await h.service.purchaseCosmetic(.bundle("bundle.quack_attack"))
            XCTAssertEqual(result, .alreadyOwned)
            XCTAssertTrue(h.profile.ownedItems.isEmpty, "no bundle id or item granted on a guess")
            XCTAssertEqual(h.cosmeticSyncRequests, 1)
            h.cleanUp()
        }
    }

    /// L2: the confirmed uid travels to the RPC layer; a different session
    /// uid at send time aborts the request.
    func testRPCLayerRefusesAnotherSessionUid() async {
        let h = EconomyHarness(authoritative: true)
        defer { h.cleanUp() }
        h.remote.sessionUID = { policyUserB }
        let item = await h.service.purchaseCosmetic(.item(duck))
        XCTAssertEqual(item, .failed("account_changed"))
        let bundle = await h.service.purchaseCosmetic(.bundle("bundle.quack_attack"))
        XCTAssertEqual(bundle, .failed("account_changed"))
        XCTAssertEqual(h.remote.expectedUIDs, [policyUserA, policyUserA])
        XCTAssertTrue(h.remote.purchases.isEmpty && h.remote.bundlePurchases.isEmpty)
        XCTAssertTrue(h.profile.ownedItems.isEmpty)
    }

    func testBundleTargetsNeverGrantForeignIds() {
        let target = CosmeticPurchaseTarget.bundle("bundle.quack_attack")
        XCTAssertEqual(target.allItemIDs.count, 9)
        XCTAssertEqual(target.grantedItemIDs(serverItemIDs: ["quack_attack.haptics", "theme_fire"]),
                       ["quack_attack.haptics"])
        XCTAssertEqual(CosmeticPurchaseTarget.bundle("bundle.forged").allItemIDs, [])
        XCTAssertEqual(CosmeticPurchaseTarget.item("theme_fire").allItemIDs, [], "only Studio catalog ids")
    }
}

/// C2: verify-purchase 503 fulfillment_held ⇒ no credit, no finish().
@MainActor
final class FulfillmentHoldTests: XCTestCase {

    private struct FixedVerifier: PurchaseVerifying {
        let answer: PurchaseVerification
        func verify(jws: String) async -> PurchaseVerification { answer }
    }

    private struct NoSales: SalesStatusProviding {
        func fetchSalesStatus() async -> ServerSalesStatus? { nil }
    }

    private var savedProfile: PlayerProfile?
    private var savedUID: String?

    override func setUp() async throws {
        savedProfile = PlayerProfile.load()
        var p = PlayerProfile()
        p.coins = 100
        p.save()
        savedUID = OfflineBackend.shared.uid
        OfflineBackend.shared.uid = policyUserA
    }

    override func tearDown() async throws {
        OfflineBackend.shared.uid = savedUID
        if let savedProfile { savedProfile.save() } else { PlayerProfile.clearSaved() }
    }

    /// 1.2.0 incident (2026-12-07): the server answered invalid_signature to a
    /// genuine payment and the app finished it without credit. No server error
    /// code may ever finish a transaction unfulfilled; only revocation does.
    func testNoServerErrorCodeFinishesAPaidTransaction() async {
        let codes = ["invalid_signature", "wrong_bundle", "invalid_transaction", "missing_account_token",
                     "account_mismatch", "unknown_product", "disabled_product", "owned_by_other_account",
                     "verification_not_configured", "rate_limited", "internal_error", "environment_unassigned",
                     "invalid_payload", "some_future_code", ""]
        for code in codes {
            for http in [400, 403, 409, 429, 500, 503] {
                let result = SupabaseService.purchaseVerification(
                    httpStatus: http, body: Data(#"{"error":"\#(code)"}"#.utf8))
                if case .rejected = result { XCTFail("\(code) (HTTP \(http)) would finish the transaction") }
            }
        }
        // End to end through the pipeline: coins stay uncredited and unfinished.
        let defaults = UserDefaults(suiteName: "dispute-\(UUID().uuidString)")!
        let disputed = SupabaseService.purchaseVerification(
            httpStatus: 400, body: Data(#"{"error":"invalid_signature"}"#.utf8))
        let pm = PurchaseManager(defaults: defaults, verifier: FixedVerifier(answer: disputed),
                                 salesStatusProvider: NoSales())
        pm.automaticRetryEnabled = false
        let coins = PurchaseEvent(transactionID: 9_001, productID: CoinPackID.small.rawValue, isRevoked: false,
                                  appAccountToken: UUID(uuidString: policyUserA))
        let outcome = await pm.deliver(coins, jws: "jws")
        XCTAssertEqual(outcome, .deferred, "kept unfinished for retry")
        XCTAssertEqual(EconomyManager.shared.currentProfile().coins, 100, "nothing credited")
        XCTAssertFalse(pm.ledgerSnapshot.hasProcessed(9_001))
    }

    func testHeldReplyMapsToRetryNotRejection() {
        let hold = Data(#"{"status":"fulfillment_held","retryable":true}"#.utf8)
        XCTAssertEqual(SupabaseService.purchaseVerification(httpStatus: 503, body: hold), .unavailable)
        XCTAssertEqual(SupabaseService.purchaseVerification(httpStatus: 503, body: Data()), .unavailable)
        XCTAssertEqual(SupabaseService.purchaseVerification(status: "fulfillment_held", reason: nil), .unavailable,
                       "even on a 2xx, a hold must never finish the transaction")
        XCTAssertEqual(SupabaseService.purchaseVerification(status: "received_pending_fulfillment", reason: nil),
                       .unavailable)
        XCTAssertEqual(SupabaseService.purchaseVerification(
            httpStatus: 400, body: Data(#"{"error":"invalid_signature"}"#.utf8)), .unavailable,
            "a server signature error on a StoreKit-verified transaction is retried, never finished")
        XCTAssertEqual(SupabaseService.purchaseVerification(
            httpStatus: 409, body: Data(#"{"error":"account_mismatch"}"#.utf8)), .unavailable)
    }

    func testHeldConsumableIsNeitherCreditedNorFinished() async {
        let defaults = UserDefaults(suiteName: "hold-\(UUID().uuidString)")!
        let pm = PurchaseManager(defaults: defaults, verifier: FixedVerifier(answer: .unavailable),
                                 salesStatusProvider: NoSales())
        pm.automaticRetryEnabled = false
        pm.verificationBackoffEnabled = false   // retried at once below; backoff tested separately
        let event = PurchaseEvent(transactionID: 77, productID: CoinPackID.small.rawValue, isRevoked: false,
                                  appAccountToken: UUID(uuidString: policyUserA))
        let outcome = await pm.deliver(event, jws: "jws")
        XCTAssertEqual(outcome, .deferred, ".deferred = keep unfinished (finish() only on delivered/rejected)")
        XCTAssertEqual(EconomyManager.shared.currentProfile().coins, 100)
        XCTAssertFalse(pm.ledgerSnapshot.hasProcessed(77), "retried later, credited exactly once then")

        pm.verifier = FixedVerifier(answer: .verified)
        let lifted = await pm.deliver(event, jws: "jws")
        XCTAssertEqual(lifted, .delivered([.creditCoins(500)]))
        let again = await pm.deliver(event, jws: "jws")
        XCTAssertEqual(again, .delivered([]), "exactly once")
    }

    /// M2 (Lead decision): under a hold a non-consumable is unlocked from
    /// Apple's signed history but stays unfinished (`.provisional`), while a
    /// consumable is neither credited nor finished (`.deferred`).
    func testHeldNonConsumableUnlocksButIsNotFinished() async {
        let defaults = UserDefaults(suiteName: "hold-\(UUID().uuidString)")!
        let held = SupabaseService.purchaseVerification(
            httpStatus: 503, body: Data(#"{"status":"fulfillment_held","retryable":true}"#.utf8))
        let pm = PurchaseManager(defaults: defaults, verifier: FixedVerifier(answer: held),
                                 salesStatusProvider: NoSales())
        pm.automaticRetryEnabled = false
        let removeAds = PurchaseEvent(transactionID: 81, productID: SpecialProductID.removeAds.rawValue, isRevoked: false)
        let outcome = await pm.deliver(removeAds, jws: "jws")
        XCTAssertEqual(outcome, .provisional([.grantNoAds]), "provisional = unlocked, kept unfinished")
        XCTAssertTrue(EconomyManager.shared.hasNoAds)
        XCTAssertTrue(pm.ledgerSnapshot.needsServerAcknowledgement(81))
        let coins = PurchaseEvent(transactionID: 82, productID: CoinPackID.small.rawValue, isRevoked: false,
                                  appAccountToken: UUID(uuidString: policyUserA))
        let coinOutcome = await pm.deliver(coins, jws: "jws")
        XCTAssertEqual(coinOutcome, .deferred)
        XCTAssertEqual(EconomyManager.shared.currentProfile().coins, 100)
    }

    func testInvalidEnvironmentIsNeverCreditedFinishedOrUnlocked() async {
        XCTAssertEqual(SupabaseService.purchaseVerification(
            httpStatus: 400, body: Data(#"{"error":"invalid_environment"}"#.utf8)), .invalidEnvironment)
        XCTAssertFalse(SupabaseService.serverDisputes.contains("invalid_environment"))
        let defaults = UserDefaults(suiteName: "env-\(UUID().uuidString)")!
        let pm = PurchaseManager(defaults: defaults, verifier: FixedVerifier(answer: .invalidEnvironment),
                                 salesStatusProvider: NoSales())
        pm.automaticRetryEnabled = false
        let removeAds = PurchaseEvent(transactionID: 91, productID: SpecialProductID.removeAds.rawValue, isRevoked: false)
        let outcome = await pm.deliver(removeAds, jws: "jws")
        XCTAssertEqual(outcome, .deferred, "kept unfinished, no provisional unlock")
        XCTAssertFalse(EconomyManager.shared.hasNoAds)
        XCTAssertFalse(pm.ledgerSnapshot.hasProcessed(91))
        let coins = PurchaseEvent(transactionID: 92, productID: CoinPackID.small.rawValue, isRevoked: false,
                                  appAccountToken: UUID(uuidString: policyUserA))
        let coinOutcome = await pm.deliver(coins, jws: "jws")
        XCTAssertEqual(coinOutcome, .deferred)
        XCTAssertEqual(EconomyManager.shared.currentProfile().coins, 100)
    }

    func testUnknownSuccessStatusesNeverFinish() {
        for status in ["weird", "pending", "rejected_later", ""] {
            XCTAssertEqual(SupabaseService.purchaseVerification(status: status, reason: nil), .unavailable, status)
        }
    }

    private final class CountingVerifier: PurchaseVerifying {
        var answer: PurchaseVerification
        var calls = 0
        init(_ answer: PurchaseVerification) { self.answer = answer }
        func verify(jws: String) async -> PurchaseVerification { calls += 1; return answer }
    }

    /// Held / unknown / invalid_environment transactions back off per
    /// transaction (30 s × 2^(n-1), cap 1 h) instead of hitting verify-purchase
    /// on every foreground or account change. Explicit actions bypass it.
    func testUnsettledTransactionsBackOffPerTransaction() async {
        XCTAssertEqual(PurchaseManager.verificationDelay(failures: 1), 30)
        XCTAssertEqual(PurchaseManager.verificationDelay(failures: 2), 60)
        XCTAssertEqual(PurchaseManager.verificationDelay(failures: 30), 3_600)
        for answer in [PurchaseVerification.unavailable, .invalidEnvironment] {
            let verifier = CountingVerifier(answer)
            let pm = PurchaseManager(defaults: UserDefaults(suiteName: "backoff-\(UUID().uuidString)")!,
                                     verifier: verifier, salesStatusProvider: NoSales())
            pm.automaticRetryEnabled = false
            var clock = Date(timeIntervalSince1970: 1_795_000_000)
            pm.now = { clock }
            let coins = PurchaseEvent(transactionID: 95, productID: CoinPackID.small.rawValue, isRevoked: false,
                                      appAccountToken: UUID(uuidString: policyUserA))
            _ = await pm.deliver(coins, jws: "jws")
            _ = await pm.deliver(coins, jws: "jws")                 // foreground right after
            XCTAssertEqual(verifier.calls, 1, "\(answer): not re-sent while backing off")
            let other = PurchaseEvent(transactionID: 96, productID: CoinPackID.small.rawValue, isRevoked: false,
                                      appAccountToken: UUID(uuidString: policyUserA))
            _ = await pm.deliver(other, jws: "jws")
            XCTAssertEqual(verifier.calls, 2, "per transaction")
            let bypass = await pm.deliver(coins, jws: "jws", bypassBackoff: true)
            XCTAssertEqual(verifier.calls, 3, "purchase flow / restore always send")
            XCTAssertEqual(bypass, .deferred)
            clock = clock.addingTimeInterval(59)
            _ = await pm.deliver(coins, jws: "jws")
            XCTAssertEqual(verifier.calls, 3, "second failure doubled the wait to 60 s")
            clock = clock.addingTimeInterval(2)
            verifier.answer = .verified
            let delivered = await pm.deliver(coins, jws: "jws")
            XCTAssertEqual(verifier.calls, 4)
            XCTAssertEqual(delivered, .delivered([.creditCoins(500)]))
        }
    }

    func testRefundsAreNeverBlockedByAHold() async {
        let defaults = UserDefaults(suiteName: "hold-\(UUID().uuidString)")!
        let pm = PurchaseManager(defaults: defaults, verifier: FixedVerifier(answer: .verified),
                                 salesStatusProvider: NoSales())
        pm.automaticRetryEnabled = false
        let buy = PurchaseEvent(transactionID: 78, productID: SpecialProductID.removeAds.rawValue, isRevoked: false)
        _ = await pm.deliver(buy, jws: "jws")
        pm.verifier = FixedVerifier(answer: .unavailable)   // hold on
        let refund = PurchaseEvent(transactionID: 78, productID: SpecialProductID.removeAds.rawValue, isRevoked: true)
        let outcome = await pm.deliver(refund, jws: "jws")
        XCTAssertEqual(outcome, .delivered([.revokeNoAds]))
    }
}

/// LOADOUT_SYNC_CONTRACT wiring: pending slots, merge, revocation, accounts.
@MainActor
final class CosmeticLoadoutSyncWiringTests: XCTestCase {
    private var defaults: UserDefaults!
    private var profile = PlayerProfile()
    private var persisted: [PlayerProfile] = []
    private let duck = "quack_attack.tapButton"
    private let duckSound = "quack_attack.tapSound"
    private let boomButton = "boom_mode.tapButton"

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "loadout-sync-\(UUID().uuidString)")
        profile = PlayerProfile()
        profile.uid = policyUserA
        profile.ownedItems = [duck, duckSound, boomButton]
        persisted = []
    }

    private func makeStore() -> CosmeticLoadoutStore {
        CosmeticLoadoutStore(defaults: defaults, loadProfile: { [unowned self] in self.profile },
                             isEnabled: { true }, persistProfile: { [unowned self] in self.persisted.append($0) })
    }

    private func item(_ id: String) -> CosmeticItem { CosmeticCatalog.item(id: id)! }

    func testLocalEquipIsPendingAndCarriedByTheProfile() {
        let store = makeStore()
        XCTAssertTrue(store.equip(item(duck)))
        XCTAssertEqual(store.pendingSlots, [.tapButton])
        XCTAssertEqual(persisted.last?.equippedCosmetics, ["tapButton": duck], "local save + cloud sync of the field")
    }

    func testSuccessfulSaveAcknowledgesOnlyWhatItCarried() {
        let store = makeStore()
        store.equip(item(duck))
        let sent = persisted.last?.equippedCosmetics
        store.equip(item(duckSound))                      // changed after that save started
        store.acknowledgeSavedLoadout(sent, forUID: policyUserA)
        XCTAssertEqual(store.pendingSlots, [.tapSound])
        store.acknowledgeSavedLoadout(persisted.last?.equippedCosmetics, forUID: policyUserA)
        XCTAssertTrue(store.pendingSlots.isEmpty)
    }

    func testServerWinsExceptUnacknowledgedLocalEdits() {
        let store = makeStore()
        store.equip(item(duckSound))                      // pending, offline
        store.acknowledgeSavedLoadout(nil, forUID: policyUserA)
        store.applyServerLoadout(["tapButton": boomButton, "tapSound": "boom_mode.tapSound"], profile: profile)
        XCTAssertEqual(store.loadout.itemID(for: .tapButton), boomButton, "server wins")
        XCTAssertEqual(store.loadout.itemID(for: .tapSound), duckSound, "pending local edit wins")
        XCTAssertEqual(store.pendingSlots, [.tapSound])
    }

    func testServerWithoutTheKeyKeepsTheLocalLoadoutAndUploadsIt() {
        defaults.set(try! JSONEncoder().encode(CosmeticLoadout(selections: [.tapButton: duck])),
                     forKey: CosmeticLoadoutStore.storageKey(forUID: policyUserA))
        let store = makeStore()
        store.applyServerLoadout(nil, profile: profile)
        XCTAssertEqual(store.loadout.itemID(for: .tapButton), duck)
        XCTAssertEqual(store.pendingSlots, [.tapButton])
    }

    func testRevokedOrStrippedItemsFallBackToClassic() {
        let store = makeStore()
        store.equip(item(duck))
        store.equip(item(duckSound))
        // The server stripped the button (no ledger backing) and the sound was revoked.
        let serverOwned = [boomButton]
        profile.ownedItems = EconomyManager.reconcileStudioOwnership(local: profile.ownedItems, server: serverOwned)
        XCTAssertEqual(profile.ownedItems, [boomButton])
        store.applyServerLoadout(["tapButton": duck], profile: profile)
        XCTAssertEqual(store.loadout.itemID(for: .tapButton), CosmeticCatalog.defaultItemID(for: .tapButton))
        XCTAssertEqual(store.loadout.itemID(for: .tapSound), CosmeticCatalog.defaultItemID(for: .tapSound))
        XCTAssertTrue(store.pendingSlots.isEmpty, "a dropped selection no longer needs uploading")
        XCTAssertEqual(store.resolved.item(for: .tapButton).id, CosmeticCatalog.defaultItemID(for: .tapButton))
    }

    func testUnknownOrForeignServerIdsResolveToClassic() {
        let store = makeStore()
        store.applyServerLoadout(["tapButton": "future_pack.tapButton", "lifeIcon": duck, "newSlot": duck],
                                 profile: profile)
        XCTAssertTrue(store.loadout.selections.isEmpty)
        XCTAssertEqual(store.resolved, ResolvedCosmetics.resolve(.default, isOwned: { _ in true }))
    }

    func testOtherAccountsLoadoutIsNeverApplied() {
        let store = makeStore()
        store.equip(item(duck))
        var other = profile
        other.uid = policyUserB
        store.applyServerLoadout(["tapButton": boomButton], profile: other)
        XCTAssertEqual(store.loadout.itemID(for: .tapButton), duck)
        store.acknowledgeSavedLoadout(["tapButton": duck], forUID: policyUserB)
        XCTAssertEqual(store.pendingSlots, [.tapButton], "B's save never acknowledges A's edit")
    }

    func testAccountSwitchLoadsThatAccountsLoadoutAndPendingSet() {
        let store = makeStore()
        store.equip(item(duck))
        profile.uid = policyUserB
        profile.ownedItems = []
        store.refresh()
        XCTAssertTrue(store.loadout.selections.isEmpty)
        XCTAssertTrue(store.pendingSlots.isEmpty)
        profile.uid = policyUserA
        profile.ownedItems = [duck]
        store.refresh()
        XCTAssertEqual(store.loadout.itemID(for: .tapButton), duck)
        XCTAssertEqual(store.pendingSlots, [.tapButton])
    }

    func testCodecRoundTripAndAbsentKeySemantics() {
        XCTAssertNil(BackendCodec.decodeProfile([:])?.equippedCosmetics, "missing key = no server value")
        XCTAssertNil(BackendCodec.decodeProfile(["equipped_cosmetics": NSNull()])?.equippedCosmetics)
        XCTAssertEqual(BackendCodec.decodeProfile(["equipped_cosmetics": [String: Any]()])?.equippedCosmetics, [:])
        XCTAssertNil(BackendCodec.decodeProfile(["equipped_cosmetics": "x"])?.equippedCosmetics,
                     "a non-object keeps the stored loadout (contract §6)")
        XCTAssertNil(BackendCodec.decodeProfile(["equipped_cosmetics": [duck]])?.equippedCosmetics)
        let decoded = BackendCodec.decodeProfile(["equipped_cosmetics": [
            "tapButton": duck, "tapSound": 3, "unknown": duck, "lifeIcon": boomButton,
            "haptics": "default.haptics",
        ]])
        XCTAssertEqual(decoded?.equippedCosmetics, ["tapButton": duck])
        var p = PlayerProfile()
        XCTAssertNil(BackendCodec.encodeProfile(p)["equipped_cosmetics"], "absent = keep the stored server value")
        p.equippedCosmetics = ["tapButton": duck, "lifeIcon": duck]
        XCTAssertEqual(BackendCodec.encodeProfile(p)["equipped_cosmetics"] as? [String: String], ["tapButton": duck])
    }

    func testOldLocalProfilesStillDecode() throws {
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PlayerProfile())) as! [String: Any]
        old.removeValue(forKey: "equippedCosmetics")
        let data = try JSONSerialization.data(withJSONObject: old)
        let decoded = try JSONDecoder().decode(PlayerProfile.self, from: data)
        XCTAssertNil(decoded.equippedCosmetics)
    }

    func testStudioIdsAreServerOwnedInEveryMergeMode() {
        let local = ["theme_fire", duck, "bundle.quack_attack", "default.tapButton"]
        let cloud = ["theme_neon", boomButton]
        XCTAssertEqual(AuthViewModel.mergedOwnedItems(local: local, cloud: cloud, authoritative: false),
                       ["theme_fire", "default.tapButton", "theme_neon", boomButton])
        XCTAssertFalse(AuthViewModel.mergedOwnedItems(local: local, cloud: cloud, authoritative: true).contains(duck))
        XCTAssertEqual(EconomyManager.reconcileStudioOwnership(local: local, server: cloud),
                       ["theme_fire", "default.tapButton", boomButton])
        XCTAssertTrue(EconomyManager.isProtectedStudioID("bundle.boom_mode"))
        XCTAssertFalse(EconomyManager.isProtectedStudioID(CosmeticCatalog.defaultItemID(for: .haptics)))
        XCTAssertFalse(EconomyManager.isProtectedStudioID("theme_fire"))
    }
}

/// QA-24 / QA-25 geometry.
final class CosmeticEffectPlacementTests: XCTestCase {

    func testLifeLostBurstStaysInsideTheSafeAreaOnIPad() {
        let size = CGSize(width: 1032, height: 1376)          // iPad Pro 13" portrait
        let lives = CGPoint(x: 990, y: 30)                    // top-right HUD under the clock
        let p = CosmeticEffectBounds.clampedOrigin(lives, in: size, safeTop: 24, safeLeading: 0,
                                                   safeBottom: 20, safeTrailing: 0)
        let r = CosmeticEffectBounds.radius(for: size)
        XCTAssertEqual(r, CosmeticEffectBounds.maxRadius)
        XCTAssertLessThanOrEqual(p.x + r, size.width, "not cut by the right edge")
        XCTAssertGreaterThanOrEqual(p.y - r, 24, "never over the status bar / clock")
        XCTAssertEqual(p.x, size.width - r, accuracy: 0.001, "moved only as far as needed")
    }

    func testOriginAlreadyInsideIsUnchangedAndTinyLayersCentre() {
        let size = CGSize(width: 402, height: 874)
        let inside = CGPoint(x: 200, y: 400)
        XCTAssertEqual(CosmeticEffectBounds.clampedOrigin(inside, in: size, safeTop: 62, safeLeading: 0,
                                                          safeBottom: 34, safeTrailing: 0), inside)
        let tiny = CGSize(width: 400, height: 60)
        let p = CosmeticEffectBounds.clampedOrigin(CGPoint(x: 10, y: 5), in: tiny, safeTop: 0, safeLeading: 0,
                                                   safeBottom: 0, safeTrailing: 0)
        XCTAssertEqual(p.y, 30, accuracy: 0.001)
    }

    @MainActor
    func testPreviewAccuracyBurstsStayInTheButtonBand() {
        for event in [CosmeticEvent.tap, .good, .great, .perfect, .miss] {
            XCTAssertFalse(CosmeticPreviewStudioView.playsOnStage(event), "\(event) plays over the button band")
        }
        XCTAssertTrue(CosmeticPreviewStudioView.playsOnStage(.lifeLost))
        XCTAssertTrue(CosmeticPreviewStudioView.playsOnStage(.gameOver))
        XCTAssertLessThan(CosmeticPreviewStudioView.accuracyEffectHeadroom, 14,
                          "ends below the zone bar (stage spacing 14 pt)")
    }
}

@MainActor
final class AuthoritativeMarkerStoreTests: XCTestCase {
    func testMarkerIsStickyPerUidAcrossInstances() {
        let service = "com.perfecttap.tests.marker.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: service)!
        let store = KeychainAuthoritativeMarkerStore(service: service, defaults: defaults)
        XCTAssertFalse(store.hasSeenAuthoritative(uid: policyUserA))
        store.markSeenAuthoritative(uid: policyUserA.uppercased())
        XCTAssertTrue(store.hasSeenAuthoritative(uid: policyUserA))
        XCTAssertFalse(store.hasSeenAuthoritative(uid: policyUserB))
        XCTAssertFalse(store.hasSeenAuthoritative(uid: ""))
        let relaunched = KeychainAuthoritativeMarkerStore(service: service, defaults: defaults)
        XCTAssertTrue(relaunched.hasSeenAuthoritative(uid: policyUserA), "survives a relaunch")
        // Clean up the Keychain item when the host can write one.
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
    }
}


/// M3, L4, single price table.
@MainActor
final class CosmeticFollowupReviewTests: XCTestCase {
    private var savedProfile: PlayerProfile?
    private var savedUID: String?
    private let duck = "quack_attack.tapButton"

    override func setUp() async throws {
        savedProfile = PlayerProfile.load()
        savedUID = OfflineBackend.shared.uid
        OfflineBackend.shared.uid = policyUserA
        var p = PlayerProfile()
        p.uid = policyUserA
        p.ownedItems = [duck]
        p.save()
    }

    override func tearDown() async throws {
        OfflineBackend.shared.uid = savedUID
        if let savedProfile { savedProfile.save() } else { PlayerProfile.clearSaved() }
        CosmeticLoadoutStore.shared.refresh()
    }

    func testServerCopyRequestedBeforeAStudioPurchaseIsIgnored() {
        let economy = EconomyManager.shared
        let before = economy.studioPurchaseGeneration(uid: policyUserA)
        economy.bumpStudioPurchaseGeneration(uid: policyUserA)     // purchase starts
        let during = economy.studioPurchaseGeneration(uid: policyUserA)
        economy.bumpStudioPurchaseGeneration(uid: policyUserA)     // purchase ends
        var server = PlayerProfile()
        server.uid = policyUserA
        server.ownedItems = []                       // requested before / during the purchase
        economy.applyServerCosmetics(server, fetchGeneration: before)
        economy.applyServerCosmetics(server, fetchGeneration: during)
        XCTAssertTrue(economy.currentProfile().ownedItems.contains(duck), "a stale copy never removes the new item")
        XCTAssertEqual(economy.studioPurchaseGeneration(uid: policyUserB), 0, "per uid")
        economy.applyServerCosmetics(server, fetchGeneration: economy.studioPurchaseGeneration(uid: policyUserA))
        XCTAssertFalse(economy.currentProfile().ownedItems.contains(duck), "a copy requested afterwards is the truth")
    }

    func testThemedChallengeIsNeverCompletedOnAnUndeterminedPath() {
        XCTAssertFalse(GameViewModel.canCompleteChallenge(rewardTheme: "theme_fire", path: .undetermined))
        XCTAssertTrue(GameViewModel.canCompleteChallenge(rewardTheme: "theme_fire", path: .legacy))
        XCTAssertTrue(GameViewModel.canCompleteChallenge(rewardTheme: "theme_fire", path: .authoritative))
        XCTAssertTrue(GameViewModel.canCompleteChallenge(rewardTheme: nil, path: .undetermined),
                      "coin-only rewards are queued / held, never lost")
    }

    func testSessionUidMustMatchTheTokenSubject() {
        func jwt(sub: String) -> String {
            let payload = try! JSONSerialization.data(withJSONObject: ["sub": sub, "role": "authenticated"])
            let b64 = payload.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            return "eyJhbGciOiJIUzI1NiJ9.\(b64).sig"
        }
        XCTAssertEqual(SupabaseEconomyRemote.tokenSubject(jwt(sub: policyUserA)), policyUserA)
        XCTAssertNil(SupabaseEconomyRemote.tokenSubject("not-a-jwt"))
        XCTAssertTrue(SupabaseEconomyRemote.sessionMatches(userID: policyUserA.uppercased(),
                                                           accessToken: jwt(sub: policyUserA), expectedUID: policyUserA))
        XCTAssertFalse(SupabaseEconomyRemote.sessionMatches(userID: policyUserA, accessToken: jwt(sub: policyUserB),
                                                            expectedUID: policyUserA), "token of another account")
        XCTAssertFalse(SupabaseEconomyRemote.sessionMatches(userID: policyUserB, accessToken: jwt(sub: policyUserB),
                                                            expectedUID: policyUserA), "session switched")
        XCTAssertFalse(SupabaseEconomyRemote.sessionMatches(userID: policyUserA, accessToken: "x",
                                                            expectedUID: policyUserA), "unreadable token")
    }

    func testSeasonItemRewardsFollowThePathForEveryItemType() {
        for type in [SeasonReward.RewardType.avatar("avatar_cool"), .theme("fire"), .badge("badge_x")] {
            XCTAssertTrue(SeasonPassView.itemRewardIsServerGranted(type, authoritative: true), "\(type)")
            XCTAssertFalse(SeasonPassView.itemRewardIsServerGranted(type, authoritative: false),
                           "\(type): legacy grants it locally (the old where clause skipped avatar/theme)")
        }
        XCTAssertFalse(SeasonPassView.itemRewardIsServerGranted(.coins(10), authoritative: true))
    }

    func testStudioDisplayPricesComeFromTheCatalogOnly() {
        for item in CosmeticCatalog.items where !item.isDefault {
            XCTAssertEqual(ShopItem.cosmeticPrice(item.id), item.proposedPrice, item.id)
        }
        for bundle in CosmeticCatalog.bundles {
            XCTAssertEqual(ShopItem.cosmeticBundlePrice(bundle), bundle.proposedPrice, bundle.id)
        }
        let forged = CosmeticBundle(id: "bundle.forged", collectionID: "quack_attack", itemIDs: [], proposedPrice: 1)
        XCTAssertEqual(ShopItem.cosmeticBundlePrice(forged), 0)
    }
}


/// Season Pass: the coin grant uses the path decided before the claim.
@MainActor
final class DecidedPathGrantTests: XCTestCase {
    func testDecidedPathDrivesTheGrantButNeverUndoesAuthoritative() {
        var live: EconomyCoinPath = .undetermined
        var profile = PlayerProfile()
        profile.coins = 100
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("decided-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = LedgerEconomyService(
            coinPath: { live }, currentUserID: { policyUserA }, remote: FakeEconomyRemote(), outboxDirectory: dir,
            loadProfile: { profile }, saveProfile: { profile = $0 }, persistLegacy: { profile = $0 },
            defaults: UserDefaults(suiteName: "decided-\(UUID().uuidString)")!, rewardedPollDelays: [],
            requestPolicyRefresh: {}, requestCosmeticSync: {}, awaitPolicyRefresh: {},
            commerceGate: { _ in .open }, onCommerceClosed: {}, observeForeground: false)
        let tier = EconomyGrant.seasonTier(seasonID: "s1", tier: 3)

        service.recordGrant(tier, legacyCoins: 50, countsTowardTotalEarned: true, profile: &profile, decidedPath: .legacy)
        XCTAssertEqual(profile.coins, 150, "decided legacy ⇒ credited locally like the item grant")
        XCTAssertEqual(service.currentOutbox()?.events.count ?? 0, 0)

        service.recordGrant(tier, legacyCoins: 50, countsTowardTotalEarned: true, profile: &profile,
                            decidedPath: .authoritative)
        XCTAssertEqual(profile.coins, 150)
        XCTAssertEqual(service.currentOutbox()?.events.count, 1, "decided authoritative ⇒ season_tier event")

        live = .authoritative
        service.recordGrant(tier, legacyCoins: 50, countsTowardTotalEarned: true, profile: &profile, decidedPath: .legacy)
        XCTAssertEqual(profile.coins, 150, "the sticky authoritative path is never overridden by a stale decision")
        XCTAssertEqual(service.currentOutbox()?.events.count, 2)
    }
}
