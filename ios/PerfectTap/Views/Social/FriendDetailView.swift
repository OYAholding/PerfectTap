import SwiftUI

// MARK: - FriendDetailView (Player Profile)
// Opens for ANY player uid: a friend, a recent opponent, a match-history
// opponent or a search result. Records are the server's verified duel record;
// the old self-reported duelWins/duelLosses/duelTies are never shown for others.
struct FriendDetailView: View {
    @EnvironmentObject var router: AppRouter
    let friendUID: String

    @State private var friendProfile: PlayerProfile? = nil
    @State private var isLoading = true
    @State private var errorMsg: String? = nil
    @State private var isInviting = false
    @State private var pendingInvite: DuelInvitation? = nil
    @State private var pendingInviteDuel: Duel? = nil
    @State private var pendingInviteState: DuelInvitePresentationState = .history
    @State private var inviteSent = false
    @State private var selectedDuelMode: GameMode = .duel
    @State private var inviteListener: Any? = nil

    // Server social data
    @State private var duelRecord: DuelRecordResponse? = nil
    @State private var headToHead: HeadToHead? = nil
    @State private var friendshipState: FriendshipState = .none
    @State private var incomingRequest: FriendRequest? = nil
    @State private var blockedName: String? = nil
    @State private var isActing = false

    private var playerUID: String { friendUID.lowercased() }
    private var isMe: Bool { Backend.shared.currentUID?.lowercased() == playerUID }

    private var displayName: String {
        if friendshipState == .unavailable { return "Player unavailable" }
        if friendshipState == .deleted { return "Deleted player" }
        return friendProfile?.username ?? blockedName ?? "Player"
    }

    private var avatarEmoji: String {
        guard let fp = friendProfile, friendshipState != .unavailable, friendshipState != .deleted else { return "👤" }
        return ShopItem.avatarEmoji(for: fp.equippedAvatar)
    }

    /// Avatar id for art (nil → `avatar_default`, the art counterpart of 👤).
    private var avatarArtID: String? {
        guard let fp = friendProfile, friendshipState != .unavailable, friendshipState != .deleted else { return nil }
        return fp.equippedAvatar
    }

    var body: some View {
        ZStack {
            SocialStyle.background.ignoresSafeArea()
            VStack(spacing: 0) {
                navBar(title: isLoading ? "PLAYER" : displayName.uppercased()) { router.pop() }

                if isLoading {
                    Spacer()
                    ProgressView().tint(.white)
                    Spacer()
                } else if friendshipState == .unavailable || friendshipState == .deleted {
                    Spacer()
                    Text(displayName)
                        .font(.system(size: 14)).foregroundColor(.white.opacity(0.4))
                    Spacer()
                } else if friendProfile != nil || friendshipState == .blocked {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 20) {
                            profileHeader
                            if friendshipState != .blocked, let fp = friendProfile {
                                statsSection(fp)
                                bestScoresSection(fp)
                                duelRecordSection
                                headToHeadSection
                            }
                            actionsSection

                            if let err = errorMsg {
                                Text(err).font(.system(size: 12)).foregroundColor(.red.opacity(0.8))
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 16)
                        .padding(.bottom, 40)
                    }
                } else {
                    Spacer()
                    Text("Could not load profile")
                        .font(.system(size: 14)).foregroundColor(.white.opacity(0.4))
                    Spacer()
                }
            }
        }
        .navigationBarHidden(true)
        .onAppear {
            Task { await loadData() }
            startInviteListener()
        }
        .onDisappear {
            Backend.shared.removeListener(inviteListener)
            inviteListener = nil
        }
    }

    // MARK: - Profile Header
    private var profileHeader: some View {
        VStack(spacing: 10) {
            AvatarView.orLegacy(id: avatarArtID, size: .l) { Text(avatarEmoji).font(.system(size: 56)) }

            Text(displayName)
                .font(.system(size: 22, weight: .black))
                .foregroundColor(.white)

            if let fp = friendProfile, friendshipState != .blocked {
                Text("Level \(fp.level)")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white.opacity(0.4))

                // Equipped cosmetics display: badge glyph (art-gated) and the
                // theme's procedural swatch (plan §6), not raw emoji.
                let cosmetics = Self.equippedCosmetics(fp)
                if !cosmetics.isEmpty {
                    HStack(spacing: 12) {
                        ForEach(cosmetics, id: \.id) { item in
                            ShopItemIcon(item: item, size: 18)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(cosmetics.map { "\($0.category == .badges ? "Badge" : "Theme"): \($0.name)" }
                        .joined(separator: ", "))
                }
            }

            if let tag = relationshipTag {
                SocialStateTag(title: tag.0, color: tag.1)
            }
        }
        .padding(.bottom, 8)
    }

    /// Equipped badge and non-default theme shown under the name (badge first).
    /// `equippedTheme` stores the theme NAME ("fire"); item ids are "theme_fire".
    static func equippedCosmetics(_ fp: PlayerProfile) -> [ShopItem] {
        var items: [ShopItem] = []
        if !fp.equippedBadge.isEmpty, let badge = ShopItem.badges.first(where: { $0.id == fp.equippedBadge }) {
            items.append(badge)
        }
        if let theme = ShopItem.item(id: ShopItem.themeID(forName: fp.equippedTheme)),
           theme.category == .themes, theme.id != "theme_default" {
            items.append(theme)
        }
        return items
    }

    private var relationshipTag: (String, Color)? {
        guard !isMe else { return nil }
        switch friendshipState {
        case .friend: return ("FRIEND", SocialStyle.green)
        case .pendingOut: return ("REQUEST SENT", .white.opacity(0.45))
        case .pendingIn: return ("WANTS TO BE FRIENDS", SocialStyle.blue)
        case .blocked: return ("BLOCKED", .red.opacity(0.6))
        case .none, .unavailable, .deleted: return nil
        }
    }

    // MARK: - Stats
    @ViewBuilder
    private func statsSection(_ fp: PlayerProfile) -> some View {
        if fp.stats.totalGames > 0 || fp.stats.perfectTaps > 0 || fp.stats.highestCombo > 0 {
            VStack(spacing: 8) {
                sectionTitle("STATS")
                HStack(spacing: 8) {
                    statCard(label: "Games", value: "\(fp.stats.totalGames)", color: SocialStyle.blue)
                    statCard(label: "Perfect Taps", value: "\(fp.stats.perfectTaps)", color: SocialStyle.purple)
                    statCard(label: "Best Combo", value: "\(fp.stats.highestCombo)", color: SocialStyle.gold)
                }
            }
        }
    }

    /// All-time VERIFIED bests per mode (get_player_profiles returns only verified bests).
    private func bestScoresSection(_ fp: PlayerProfile) -> some View {
        VStack(spacing: 8) {
            sectionTitle("VERIFIED BEST SCORES")
            let scores: [(String, Int)] = GameMode.allCases
                .filter { $0 != .zen && $0 != .practice }
                .map { ($0.displayName, fp.bestScore(for: $0)) }
                .filter { $0.1 > 0 }

            if scores.isEmpty {
                Text("No verified scores yet")
                    .font(.system(size: 12)).foregroundColor(.white.opacity(0.3))
                    .padding(.vertical, 8)
            } else {
                ForEach(scores, id: \.0) { name, score in
                    HStack {
                        Text(name).font(.system(size: 13)).foregroundColor(.white.opacity(0.6))
                        Spacer()
                        Text("\(score)").font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.white.opacity(0.03))
                    .cornerRadius(10)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    // MARK: - Duel record (server, verified matches only)
    private var duelRecordSection: some View {
        let record = duelRecord?.verified ?? .empty
        return VStack(spacing: 8) {
            sectionTitle("DUEL RECORD")
            HStack(spacing: 8) {
                statCard(label: "W–L–T", value: duelRecord == nil ? "—" : SocialPresentation.recordText(record), color: .green)
                statCard(label: "Win Rate", value: SocialPresentation.winRateText(record.winRate), color: SocialStyle.gold)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Duel record \(record.wins) wins, \(record.losses) losses, \(record.ties) ties. Win rate \(SocialPresentation.winRateText(record.winRate))")
            if let unverified = SocialPresentation.unverifiedText(record.unverifiedMatches) {
                infoLine(unverified + " (not counted)")
            }
            if let legacy = SocialPresentation.legacyText(duelRecord?.legacy) {
                infoLine(legacy)
            }
            if duelRecord == nil {
                infoLine("Record unavailable right now")
            }
        }
    }

    // MARK: - Head to head
    @ViewBuilder
    private var headToHeadSection: some View {
        if !isMe, let h2h = headToHead {
            VStack(spacing: 8) {
                sectionTitle("YOU VS \(displayName.uppercased())")
                HStack {
                    // A12 `badge_h2h`: nothing is drawn until the art is approved (O3).
                    ArtImage(.badgeH2h, size: 20, decorative: true) { EmptyView() }
                    Text(SocialPresentation.recordText(h2h.record))
                        .font(.system(size: 16, weight: .black, design: .monospaced)).foregroundColor(.white)
                    Spacer()
                    Text("Win rate \(SocialPresentation.winRateText(h2h.record.winRate))")
                        .font(.system(size: 12, weight: .semibold)).foregroundColor(.white.opacity(0.5))
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color.white.opacity(0.03))
                .cornerRadius(10)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Your record against \(displayName): \(h2h.record.wins) wins, \(h2h.record.losses) losses, \(h2h.record.ties) ties")

                if let unverified = SocialPresentation.unverifiedText(h2h.record.unverifiedMatches) {
                    infoLine(unverified + " (not counted)")
                }

                if h2h.recent.isEmpty {
                    infoLine("You haven't played each other yet")
                } else {
                    ForEach(h2h.recent) { entry in
                        headToHeadRow(entry)
                    }
                }
            }
        }
    }

    private func headToHeadRow(_ entry: MatchHistoryEntry) -> some View {
        let row = SocialPresentation.historyRow(entry)
        let mode = GameMode(rawValue: entry.mode)?.displayName ?? "Duel"
        return HStack(spacing: 8) {
            Text(row.outcomeText.uppercased())
                .font(.system(size: 11, weight: .black)).tracking(0.5)
                .foregroundColor(entry.outcome == .win ? SocialStyle.gold : entry.outcome == .loss ? .white.opacity(0.5) : Color(red: 0.22, green: 0.82, blue: 0.98))
                .frame(width: 40, alignment: .leading)
            Text(row.scoreText).font(.system(size: 13, weight: .bold, design: .monospaced)).foregroundColor(.white)
            if row.showUnverifiedTag {
                Text("UNVERIFIED").font(.system(size: 8, weight: .black)).tracking(0.5)
                    .foregroundColor(.orange.opacity(0.85))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Color.orange.opacity(0.12)).cornerRadius(4)
            }
            Spacer()
            Text([mode, SocialDateFormat.text(entry.completedAt)].compactMap { $0 }.joined(separator: " • "))
                .font(.system(size: 11)).foregroundColor(.white.opacity(0.4)).lineLimit(1)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color.white.opacity(0.03))
        .cornerRadius(10)
        .accessibilityElement(children: .combine)
    }

    private func infoLine(_ text: String) -> some View {
        HStack {
            Text(text).font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
            Spacer()
        }
    }

    // MARK: - Actions by friendship state
    @ViewBuilder
    private var actionsSection: some View {
        if !isMe {
            let actions = SocialPresentation.profileActions(for: friendshipState)
            VStack(spacing: 10) {
                if actions.contains(.inviteToDuel), let fp = friendProfile {
                    duelInviteButton(fp)
                }
                if isActing {
                    ProgressView().tint(.white).padding(.vertical, 8)
                } else {
                    ForEach(actions.filter { $0 != .inviteToDuel }, id: \.self) { action in
                        actionButton(action)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func actionButton(_ action: PlayerProfileAction) -> some View {
        switch action {
        case .addFriend:
            wideButton("ADD FRIEND", icon: "person.badge.plus", color: SocialStyle.blue, filled: true,
                       label: "Add \(displayName) as a friend") { Task { await addFriend() } }
        case .requested:
            HStack(spacing: 8) {
                Image(systemName: "clock").foregroundColor(.white.opacity(0.5))
                Text("FRIEND REQUEST SENT").font(.system(size: 13, weight: .black)).tracking(1)
                    .foregroundColor(.white.opacity(0.5))
            }
            .frame(maxWidth: .infinity).padding(.vertical, 14)
            .background(Color.white.opacity(0.05)).cornerRadius(14)
            .accessibilityElement(children: .combine)
        case .accept:
            wideButton("ACCEPT FRIEND REQUEST", icon: "checkmark", color: .green, filled: true,
                       label: "Accept friend request from \(displayName)") { Task { await accept() } }
        case .removeFriend:
            wideButton("REMOVE FRIEND", icon: "person.badge.minus", color: .white, filled: false,
                       label: "Remove \(displayName) from friends") { confirmRemove() }
        case .block:
            wideButton("BLOCK", icon: "hand.raised", color: .red, filled: false,
                       label: "Block \(displayName)") { confirmBlock() }
        case .unblock:
            wideButton("UNBLOCK", icon: "hand.raised.slash", color: .white, filled: false,
                       label: "Unblock \(displayName)") { Task { await unblock() } }
        case .inviteToDuel:
            EmptyView()
        }
    }

    private func wideButton(_ title: String, icon: String, color: Color, filled: Bool,
                            label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 14))
                Text(title).font(.system(size: 13, weight: .black)).tracking(1)
            }
            .foregroundColor(filled ? .white : color.opacity(0.7))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(filled ? color.opacity(0.85) : Color.white.opacity(0.05))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(filled ? Color.clear : color.opacity(0.15)))
            .cornerRadius(14)
        }
        .accessibilityLabel(label)
    }

    // MARK: - Duel Mode Picker
    /// All competitive modes except zen — available for duel invites
    private static let duelModes: [GameMode] = GameMode.allCases.filter { $0 != .zen && $0 != .practice }

    private var duelModePicker: some View {
        VStack(spacing: 8) {
            sectionTitle("DUEL MODE")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Self.duelModes, id: \.self) { mode in
                        Button {
                            selectedDuelMode = mode
                        } label: {
                            HStack(spacing: 4) {
                                ArtImage(mode.artID, size: 16) { Text(mode.emoji).font(.system(size: 14)) }
                                Text(mode.displayName.uppercased())
                                    .font(.system(size: 10, weight: .black)).tracking(0.5)
                            }
                            .foregroundColor(selectedDuelMode == mode ? .white : .white.opacity(0.5))
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(selectedDuelMode == mode ? Color(red: 0.59, green: 0.28, blue: 0.98).opacity(0.4) : Color.white.opacity(0.06))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(selectedDuelMode == mode ? Color(red: 0.59, green: 0.28, blue: 0.98).opacity(0.6) : Color.white.opacity(0.08)))
                            .cornerRadius(10)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Duel Invite Button
    private func duelInviteButton(_ fp: PlayerProfile) -> some View {
        Group {
            if let existing = pendingInvite {
                if pendingInviteState == .readyToPlay {
                    Button {
                        Task { await launchPendingInviteIfActionable(existing) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "bolt.fill").foregroundColor(.white)
                            Text("READY TO PLAY!")
                                .font(.system(size: 14, weight: .black)).tracking(1)
                                .foregroundColor(.white)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Color.green)
                        .cornerRadius(16)
                    }
                } else if pendingInviteState == .waitingForOpponent {
                    HStack(spacing: 8) {
                        ProgressView().tint(Color(red: 0.95, green: 0.24, blue: 0.37))
                        Text("YOU FINISHED — WAITING FOR OPPONENT...")
                            .font(.system(size: 14, weight: .black)).tracking(1)
                            .foregroundColor(Color(red: 0.95, green: 0.24, blue: 0.37).opacity(0.7))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Color(red: 0.95, green: 0.24, blue: 0.37).opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color(red: 0.95, green: 0.24, blue: 0.37).opacity(0.2)))
                    .cornerRadius(16)
                } else if pendingInviteState == .history {
                    duelModePicker
                    inviteButtonUI(fp)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().tint(Color(red: 0.95, green: 0.24, blue: 0.37))
                        Text("DUEL INVITE PENDING...")
                            .font(.system(size: 14, weight: .black)).tracking(1)
                            .foregroundColor(Color(red: 0.95, green: 0.24, blue: 0.37).opacity(0.7))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Color(red: 0.95, green: 0.24, blue: 0.37).opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color(red: 0.95, green: 0.24, blue: 0.37).opacity(0.2)))
                    .cornerRadius(16)
                }
            } else if inviteSent {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text("DUEL INVITE SENT!")
                        .font(.system(size: 14, weight: .black)).tracking(1)
                        .foregroundColor(.green)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(Color.green.opacity(0.1))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.green.opacity(0.3)))
                .cornerRadius(16)
            } else {
                duelModePicker
                inviteButtonUI(fp)
            }
        }
        .padding(.top, 8)
    }

    private func inviteButtonUI(_ fp: PlayerProfile) -> some View {
        Button {
            Task { await sendInvite(fp) }
        } label: {
            HStack(spacing: 10) {
                if isInviting {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "bolt.fill").font(.system(size: 18))
                    Text("CHALLENGE TO DUEL")
                        .font(.system(size: 14, weight: .black)).tracking(1)
                }
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(
                LinearGradient(
                    colors: [Color(red: 0.95, green: 0.24, blue: 0.37), Color(red: 0.85, green: 0.14, blue: 0.27)],
                    startPoint: .leading, endPoint: .trailing
                )
            )
            .cornerRadius(16)
            .shadow(color: Color(red: 0.95, green: 0.24, blue: 0.37).opacity(0.3), radius: 12)
        }
        .disabled(isInviting)
        .accessibilityLabel("Invite \(fp.username) to a \(selectedDuelMode.displayName) duel")
    }

    // MARK: - Helpers

    private func sectionTitle(_ title: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 10, weight: .black)).tracking(2)
                .foregroundColor(.white.opacity(0.3))
            Spacer()
        }
    }

    private func statCard(label: String, value: String, color: Color) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.system(size: 18, weight: .black))
                .foregroundColor(color)
            Text(label)
                .font(.system(size: 9, weight: .bold)).tracking(0.5)
                .foregroundColor(.white.opacity(0.4))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(color.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(color.opacity(0.15)))
        .cornerRadius(12)
    }

    // MARK: - Data

    private func loadData() async {
        isLoading = true
        let uid = playerUID
        async let profileTask = Backend.shared.loadPlayerProfile(uid: uid)
        async let recordTask = Backend.shared.loadDuelRecord(uid: uid)
        async let h2hTask = Backend.shared.loadHeadToHead(with: uid)
        friendProfile = await profileTask
        duelRecord = await recordTask
        headToHead = await h2hTask
        await refreshFriendshipState()
        isLoading = false
    }

    /// There is no single relationship RPC: derive from friends / pending
    /// requests / blocked list, and let the server's per-match state flag a
    /// player who blocked us or deleted their account.
    private func refreshFriendshipState() async {
        let uid = playerUID
        let friendUIDs = await Backend.shared.loadFriendUIDs()
        let incoming = await Backend.shared.loadIncomingFriendRequests()
        let outgoing = await Backend.shared.loadOutgoingFriendRequests()
        let blocked = await Backend.shared.loadBlockedPlayers() ?? []

        incomingRequest = incoming.first { $0.fromUID.lowercased() == uid }
        blockedName = blocked.first { $0.uid.lowercased() == uid }?.username
        var state = SocialPresentation.deriveFriendshipState(
            uid: uid,
            friendUIDs: friendUIDs,
            incomingFromUIDs: incoming.map(\.fromUID),
            outgoingToUIDs: outgoing.map(\.toUID),
            blockedUIDs: blocked.map(\.uid)
        )
        // The server's answer wins. No answer (player unavailable, or the
        // request failed) offers no actions: fail closed, never "Add Friend"
        // from an empty list that may just be a failed load.
        if let serverState = headToHead?.friendshipState {
            state = serverState
        } else if headToHead == nil {
            state = .unavailable
        }
        friendshipState = state
    }

    private func addFriend() async {
        isActing = true; errorMsg = nil
        do {
            try await Backend.shared.sendFriendRequest(toUID: playerUID)
            friendshipState = .pendingOut
            SocialToast.show("Friend request sent!")
        } catch {
            errorMsg = error.localizedDescription
        }
        isActing = false
    }

    private func accept() async {
        isActing = true; errorMsg = nil
        if incomingRequest == nil { await refreshFriendshipState() }
        if let request = incomingRequest {
            do {
                try await Backend.shared.acceptFriendRequest(request)
                friendshipState = .friend
                incomingRequest = nil
            } catch {
                errorMsg = error.localizedDescription
            }
        } else {
            errorMsg = "This request is no longer pending."
        }
        isActing = false
    }

    // Confirmations go through PresentationCenter (1.2.1 D1, F inventory #12/#13).
    private func confirmRemove() {
        SocialConfirm.show(
            key: "friend-remove:\(playerUID)",
            ModalModel(title: "Remove \(displayName) from your friends?",
                       confirm: PresentationButton(title: "Remove Friend", role: .destructive) {
                           Task { await removeFriend() }
                       }))
    }

    private func confirmBlock() {
        SocialConfirm.show(
            key: "friend-block:\(playerUID)",
            ModalModel(title: "Block \(displayName)?",
                       message: "They will be removed from your friends and can't invite you, send you requests or find you.",
                       confirm: PresentationButton(title: "Block", role: .destructive) {
                           Task { await block() }
                       }))
    }

    private func removeFriend() async {
        isActing = true; errorMsg = nil
        do {
            try await Backend.shared.removeFriend(uid: playerUID)
            friendshipState = .none
        } catch {
            errorMsg = error.localizedDescription
        }
        isActing = false
    }

    private func block() async {
        isActing = true; errorMsg = nil
        do {
            try await Backend.shared.blockPlayer(uid: playerUID)
            blockedName = friendProfile?.username ?? blockedName
            friendshipState = .blocked
        } catch {
            errorMsg = error.localizedDescription
        }
        isActing = false
    }

    private func unblock() async {
        isActing = true; errorMsg = nil
        do {
            try await Backend.shared.unblockPlayer(uid: playerUID)
            friendProfile = await Backend.shared.loadPlayerProfile(uid: playerUID) ?? friendProfile
            duelRecord = await Backend.shared.loadDuelRecord(uid: playerUID) ?? duelRecord
            headToHead = await Backend.shared.loadHeadToHead(with: playerUID) ?? headToHead
            friendshipState = .none
            await refreshFriendshipState()
        } catch {
            errorMsg = error.localizedDescription
        }
        isActing = false
    }


    private func startInviteListener() {
        inviteListener = Backend.shared.listenOutgoingDuelInvitation(toUID: friendUID) { invite in
            Task { @MainActor in
                pendingInvite = invite
                await refreshPendingInviteState()
            }
        }
    }

    @MainActor
    private func refreshPendingInviteState() async {
        guard let invite = pendingInvite else {
            pendingInviteDuel = nil
            pendingInviteState = .history
            return
        }

        if invite.status == .accepted || invite.status == .inProgress {
            pendingInviteDuel = await Backend.shared.loadDuel(duelId: invite.duelId)
        } else {
            pendingInviteDuel = nil
        }

        pendingInviteState = invite.presentationState(
            currentUID: Backend.shared.currentUID,
            duel: pendingInviteDuel,
            isHandled: DuelInviteLaunchReceiptStore.isHandled(inviteId: invite.id, duelId: invite.duelId)
        )
    }

    private func launchPendingInviteIfActionable(_ invite: DuelInvitation) async {
        // Shared launch flow (C-14, DuelInviteLauncher).
        let outcome = await DuelInviteLauncher.shared.launchOutgoing(invite, router: router)
        if outcome == .notPlayable {
            errorMsg = "This duel is no longer playable."
        }
        if outcome != .staleAccount { await refreshPendingInviteState() }
    }

    private func sendInvite(_ fp: PlayerProfile) async {
        isInviting = true; errorMsg = nil
        do {
            let invite = try await Backend.shared.sendDuelInvitation(
                toUID: fp.uid, toUsername: fp.username, toAvatar: fp.avatar, mode: selectedDuelMode
            )
            pendingInvite = invite
            pendingInviteDuel = nil
            pendingInviteState = .pending
            inviteSent = true
        } catch {
            errorMsg = error.localizedDescription
        }
        isInviting = false
    }
}
