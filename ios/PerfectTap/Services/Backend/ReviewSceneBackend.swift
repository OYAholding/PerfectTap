#if DEBUG
import Foundation

// MARK: - ReviewSceneBackend (owner-review screenshots, 1.2.1)
//
// The single data seam for `-PTUITestReviewScene` (see ReviewScene.swift): an
// in-memory GameBackend with sample players, so the REAL screens render states
// that the empty OfflineBackend cannot reach. Used only together with
// `-PTUITestOfflineBackend`; compiled out of Release. Never touches the network
// and every action fails or does nothing, like OfflineBackend.
//
// It implements GameBackend directly instead of subclassing OfflineBackend: the
// protocol's default implementations (match history, search, ...) are bound to
// the conforming class, so overrides in a subclass would never be called.
@MainActor
final class ReviewSceneBackend: GameBackend {
    let scene: ReviewScene
    private let offline = OfflineBackend.shared
    /// Social rows are delivered only to listeners created after the scene is
    /// open. The app-wide SocialInbox listens from launch and would otherwise
    /// cover the screen with its invite / request cards.
    var deliversSocialRows = false

    init(scene: ReviewScene) { self.scene = scene }

    private var me: String { offline.currentUID ?? "" }
    private var hasSocialRows: Bool { scene == .friends }

    // MARK: Sample data

    func loadLeaderboardEntries(mode: GameMode, limit: Int) async throws -> [LeaderboardEntry] {
        switch scene {
        case .leaderboard: return ReviewSceneSamples.leaderboard
        case .leaderboardError: throw BackendError.network
        default: return []
        }
    }

    func authoritativeDayVerification(forceRefresh: Bool) async -> AuthoritativeDayVerificationResult {
        guard scene == .dailyRewards else { return await offline.authoritativeDayVerification(forceRefresh: forceRefresh) }
        return .init(dayKey: ReviewSceneSamples.utcDay(), source: .liveServer, failureReason: nil, usedFallback: false)
    }

    func loadFriendUIDs() async -> [String] {
        scene == .friends || scene == .friendDetail ? ReviewSceneSamples.friends.map(\.uid) : []
    }
    func loadFriendProfiles(uids: [String]) async -> [PlayerProfile] {
        ReviewSceneSamples.friends.filter { uids.contains($0.uid) }.map(ReviewSceneSamples.profile)
    }
    func loadPlayerProfile(uid: String) async -> PlayerProfile? {
        ReviewSceneSamples.players.first { $0.uid == uid }.map(ReviewSceneSamples.profile)
    }
    func loadIncomingFriendRequests() async -> [FriendRequest] {
        hasSocialRows && deliversSocialRows ? ReviewSceneSamples.incomingRequests(me: me) : []
    }
    func loadOutgoingFriendRequests() async -> [FriendRequest] {
        hasSocialRows && deliversSocialRows ? ReviewSceneSamples.outgoingRequests(me: me) : []
    }
    func loadIncomingDuelInvitations() async -> [DuelInvitation] {
        hasSocialRows && deliversSocialRows ? ReviewSceneSamples.incomingInvites(me: me) : []
    }
    func loadOutgoingDuelInvitations() async -> [DuelInvitation] {
        hasSocialRows && deliversSocialRows ? ReviewSceneSamples.outgoingInvites(me: me) : []
    }
    func listenIncomingFriendRequests(onChange: @escaping ([FriendRequest]) -> Void) -> Any? {
        Task { onChange(await loadIncomingFriendRequests()) }
    }
    func listenOutgoingFriendRequests(onChange: @escaping ([FriendRequest]) -> Void) -> Any? {
        Task { onChange(await loadOutgoingFriendRequests()) }
    }
    func listenIncomingDuelInvitations(onChange: @escaping ([DuelInvitation]) -> Void) -> Any? {
        Task { onChange(await loadIncomingDuelInvitations()) }
    }
    func listenOutgoingDuelInvitations(onChange: @escaping ([DuelInvitation]) -> Void) -> Any? {
        Task { onChange(await loadOutgoingDuelInvitations()) }
    }
    func removeListener(_ listener: Any?) { (listener as? Task<Void, Never>)?.cancel() }

    func loadMatchHistory(limit: Int, before: Date?) async -> [MatchHistoryEntry]? {
        scene == .friends && before == nil ? ReviewSceneSamples.history : []
    }
    func loadRecentPlayers(limit: Int) async -> [RecentPlayer]? {
        scene == .friends || scene.duelOutcome != nil ? ReviewSceneSamples.recentPlayers : []
    }
    func loadDuelRecord(uid: String?) async -> DuelRecordResponse? {
        scene == .friendDetail ? ReviewSceneSamples.duelRecord(uid: uid ?? me) : nil
    }
    func loadHeadToHead(with uid: String) async -> HeadToHead? {
        scene == .friendDetail ? ReviewSceneSamples.headToHead(uid: uid) : nil
    }
    func loadBlockedPlayers() async -> [BlockedPlayer]? { [] }
    func searchPlayers(query: String) async throws -> [PlayerSearchResult] { [] }

    // MARK: Sample duels

    func createDuel(hostName: String, hostAvatar: String?, mode: GameMode) async throws -> (duelId: String, code: String) {
        guard scene == .duelLobbyWaiting || scene == .duelLobbyJoined else { throw BackendError.network }
        return (ReviewSceneSamples.duelID, ReviewSceneSamples.duelCode)
    }
    func loadDuel(duelId: String) async -> Duel? { ReviewSceneSamples.duel(scene, me: me) }
    func loadDuels(duelIds: [String]) async -> [String: Duel] { [:] }
    func listenDuel(duelId: String, onChange: @escaping (Duel?) -> Void) -> Any? {
        Task {
            if scene == .duelLobbyJoined {
                // The opponent joins a moment after the code is shown.
                onChange(ReviewSceneSamples.duel(.duelLobbyWaiting, me: me))
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
            }
            onChange(ReviewSceneSamples.duel(scene, me: me))
        }
    }
    func removeDuelListener(_ listener: Any?) { removeListener(listener) }

    // MARK: Everything else behaves exactly like OfflineBackend

    var currentUID: String? { offline.currentUID }
    var currentUserEmail: String? { offline.currentUserEmail }
    var isLinkedToEmail: Bool { offline.isLinkedToEmail }
    var isPermanentAccount: Bool { offline.isPermanentAccount }
    func signInAnonymously() async -> String? { await offline.signInAnonymously() }
    func linkOrSignInWithApple(idToken: String, nonce: String?, fullName: PersonNameComponents?) async throws -> PermanentIdentityResult {
        try await offline.linkOrSignInWithApple(idToken: idToken, nonce: nonce, fullName: fullName)
    }
    func linkAnonymousAccount(email: String, password: String) async throws -> String { throw BackendError.network }
    func confirmEmailLink(email: String, code: String, password: String) async throws -> String { throw BackendError.network }
    func signInWithEmail(email: String, password: String) async throws -> String { throw BackendError.network }
    func signOut() async {}
    func deleteCurrentAccount() async -> BackendDeleteResult { .noUser }
    func reauthenticateAndDelete(email: String, password: String) async -> Bool { false }
    func isUsernameAvailable(_ username: String) async -> Bool { true }
    func loadProfile() async -> PlayerProfile? { nil }
    func saveProfile(_ profile: PlayerProfile) async { await offline.saveProfile(profile) }
    func startGameSession(mode: GameMode, duelId: String?) async -> String? { nil }
    func submitScore(mode: GameMode, score: Int, maxCombo: Int, taps: Int, perfects: Int, sessionId: String?) async {}
    func loadLeaderboard(mode: GameMode, limit: Int) async -> [(username: String, score: Int)] { [] }
    func joinDuel(code: String, guestName: String, guestAvatar: String?) async throws -> (duelId: String, hostName: String) { throw BackendError.network }
    func submitDuelScore(duelId: String, role: String, score: Int, maxCombo: Int,
                         taps: Int, perfects: Int, sessionId: String?) async -> Bool { false }
    func sendFriendRequest(friendCode: String) async throws { throw BackendError.network }
    func acceptFriendRequest(_ request: FriendRequest) async throws { throw BackendError.network }
    func rejectFriendRequest(_ request: FriendRequest) async throws {}
    func cancelFriendRequest(_ request: FriendRequest) async throws {}
    func sendDuelInvitation(toUID: String, toUsername: String, toAvatar: String, mode: GameMode) async throws -> DuelInvitation { throw BackendError.network }
    func acceptDuelInvitation(_ invitation: DuelInvitation) async throws { throw BackendError.network }
    func markDuelInvitationInProgress(_ invitationId: String) async -> Bool { false }
    func rejectDuelInvitation(_ invitation: DuelInvitation) async throws {}
    func cancelDuelInvitation(_ invitation: DuelInvitation) async throws {}
    func listenOutgoingDuelInvitation(toUID: String, onChange: @escaping (DuelInvitation?) -> Void) -> Any? { nil }
    func loadDuelInvitation(id: String) async -> DuelInvitation? { nil }
    func hasPendingDuelInvite(withUID otherUID: String) async -> DuelInvitation? { nil }
}
#endif
