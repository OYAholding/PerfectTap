import SwiftUI

// MARK: - FriendsView
// Tabs: Friends · Requests · Recent · History. Everything about matches and
// relationships comes from the server; playing a duel never creates a
// friendship — only an explicit Add Friend + Accept does.
struct FriendsView: View {
    @EnvironmentObject var router: AppRouter
    @State private var profile: PlayerProfile = PlayerProfile.load() ?? PlayerProfile()

    // Friend list
    @State private var friendProfiles: [PlayerProfile] = []

    // Requests
    @State private var incomingRequests: [FriendRequest] = []
    @State private var outgoingRequests: [FriendRequest] = []
    /// Requests that left "pending" while this screen was open, with their outcome.
    @State private var resolvedRequests: [ResolvedRequest] = []
    @State private var locallyResolvedIds: Set<String> = []

    // Duel invitations (shown under Requests)
    @State private var incomingDuelInvitesRaw: [DuelInvitation] = []
    @State private var outgoingDuelInvitesRaw: [DuelInvitation] = []
    @State private var activeIncomingDuelInvites: [DuelInvitation] = []
    @State private var activeOutgoingDuelInvites: [OutgoingDuelInviteItem] = []
    @State private var duelRefreshTask: Task<Void, Never>? = nil

    // Recent players
    @State private var recentPlayers: [RecentPlayer] = []
    @State private var recentLoaded = false

    // Match history
    @State private var history: [MatchHistoryEntry] = []
    @State private var historyLoaded = false
    @State private var historyHasMore = false
    @State private var isLoadingHistory = false
    @State private var rematchSentDuelIds: Set<String> = []
    private static let historyPageSize = 20

    // Player search
    @State private var searchText = ""
    @State private var searchResults: [PlayerSearchResult] = []
    @State private var isSearching = false
    @State private var searchedQuery: String? = nil
    @State private var searchTask: Task<Void, Never>? = nil

    /// Friendship changes made here, applied over server-provided row states
    /// until the next reload.
    @State private var stateOverrides: [String: FriendshipState] = [:]
    @State private var processingPlayerUID: String? = nil

    // Add friend by code
    @State private var addCode = ""
    @State private var isLoading = false
    @State private var errorMsg: String? = nil
    @State private var successMsg: String? = nil

    // Action loading states
    @State private var processingRequestId: String? = nil
    @State private var processingInviteId: String? = nil

    // Listeners (scoped to view visibility)
    @State private var incomingReqListener: Any? = nil
    @State private var outgoingReqListener: Any? = nil
    @State private var incomingInviteListener: Any? = nil
    @State private var outgoingInviteListener: Any? = nil

    // Tabs
    @State private var selectedTab: Tab = .friends
    enum Tab: String, CaseIterable {
        case friends = "Friends"
        case requests = "Requests"
        case recent = "Recent"
        case history = "History"
    }

    var body: some View {
        ZStack {
            SocialStyle.background.ignoresSafeArea()
            VStack(spacing: 0) {
                navBar(title: "FRIENDS") { router.pop() }

                // My friend code
                VStack(spacing: 6) {
                    Text("Your Friend Code")
                        .font(.system(size: 11)).tracking(2).foregroundColor(.white.opacity(0.4))
                    Text(profile.friendCode)
                        .font(.system(size: 28, weight: .black, design: .monospaced))
                        .tracking(6).foregroundColor(SocialStyle.purple)
                    Text("Share this with friends to connect")
                        .font(.system(size: 11)).foregroundColor(.white.opacity(0.3))
                }
                .padding(.bottom, 16)

                // Add friend input
                HStack(spacing: 10) {
                    TextField("Enter friend's code", text: $addCode)
                        .autocapitalization(.allCharacters).autocorrectionDisabled()
                        .font(.system(size: 16, weight: .bold, design: .monospaced))
                        .tracking(3).foregroundColor(.white)
                        .padding(14)
                        .background(Color.white.opacity(0.06))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.10)))
                        .cornerRadius(12)
                        .onChange(of: addCode) { newValue in addCode = String(newValue.prefix(6)).uppercased() }

                    Button {
                        Task { await sendRequest() }
                    } label: {
                        if isLoading {
                            ProgressView().tint(.white).frame(width: 48, height: 48)
                        } else {
                            Image(systemName: "person.badge.plus").font(.system(size: 18)).foregroundColor(.white)
                                .frame(width: 48, height: 48)
                        }
                    }
                    .background(SocialStyle.blue)
                    .cornerRadius(12)
                    .disabled(addCode.count < 6 || isLoading)
                    .accessibilityLabel("Send friend request by code")
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)

                if let err = errorMsg { Text(err).font(.system(size: 12)).foregroundColor(.red.opacity(0.8)).padding(.bottom, 6) }
                if let ok = successMsg { Text(ok).font(.system(size: 12)).foregroundColor(SocialStyle.green).padding(.bottom, 6) }

                // Tab selector
                tabSelector
                    .padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 8)

                Divider().background(Color.white.opacity(0.08)).padding(.horizontal, 20).padding(.bottom, 8)

                // Tab content
                ScrollView(showsIndicators: false) {
                    switch selectedTab {
                    case .friends:   friendsListSection
                    case .requests:  requestsSection
                    case .recent:    recentSection
                    case .history:   historySection
                    }
                }

                Spacer()
            }
        }
        .navigationBarHidden(true)
        .onAppear {
            startListeners()
            startDuelRefreshTask()
            Task {
                await loadFriends()
                await refreshDuelLists()
            }
            Task { await loadRecent() }
            Task { await loadHistory(reset: true) }
        }
        .onDisappear {
            searchTask?.cancel()
            stopDuelRefreshTask()
            stopListeners()
        }
    }

    // MARK: - Tab Selector
    private var tabSelector: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases, id: \.self) { tab in
                let count = badgeCount(for: tab)
                Button {
                    selectedTab = tab
                } label: {
                    HStack(spacing: 4) {
                        Text(tab.rawValue)
                            .font(.system(size: 12, weight: selectedTab == tab ? .black : .medium))
                            .tracking(0.5)
                            .lineLimit(1).minimumScaleFactor(0.8)
                        if count > 0 {
                            Text("\(count)")
                                .font(.system(size: 9, weight: .black))
                                .foregroundColor(.white)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(SocialStyle.red)
                                .clipShape(Capsule())
                        }
                    }
                    .foregroundColor(selectedTab == tab ? .white : .white.opacity(0.4))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(selectedTab == tab ? Color.white.opacity(0.08) : Color.clear)
                    .cornerRadius(10)
                }
                .accessibilityLabel(count > 0 ? "\(tab.rawValue), \(count) pending" : tab.rawValue)
                .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
            }
        }
    }

    private func badgeCount(for tab: Tab) -> Int {
        switch tab {
        case .friends, .recent, .history: return 0
        case .requests:
            return incomingRequests.count
                + activeIncomingDuelInvites.count
                + activeOutgoingDuelInvites.filter { $0.presentationState == .readyToPlay }.count
        }
    }

    // MARK: - Friends List (+ player search, blocked players)
    private var friendsListSection: some View {
        VStack(spacing: 8) {
            searchField
            searchResultsSection

            if friendProfiles.isEmpty {
                ArtImage(.emptyFriends, size: 96, decorative: true) { EmptyView() }
                Text("No friends yet. Send a request using their code!")
                    .font(.system(size: 13)).foregroundColor(.white.opacity(0.3)).multilineTextAlignment(.center)
                    .padding(.horizontal, 40).padding(.top, 24)
            } else {
                socialSectionHeader("FRIENDS")
                ForEach(friendProfiles, id: \.uid) { fp in
                    Button {
                        router.push(.friendDetail(fp.uid))
                    } label: {
                        FriendRow(profile: fp)
                    }
                    .accessibilityLabel("\(fp.username), level \(fp.level). Open profile")
                }
            }

            Button {
                router.push(.blockedPlayers)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised").font(.system(size: 11))
                    Text("Blocked Players").font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(.white.opacity(0.35))
                .padding(.vertical, 12)
            }
            .accessibilityLabel("Blocked players")
            .padding(.top, 8)
        }
        .padding(.horizontal, 20)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundColor(.white.opacity(0.35))
            TextField("Search players by username", text: $searchText)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.system(size: 14)).foregroundColor(.white)
                .submitLabel(.search)
                .onSubmit { scheduleSearch(immediate: true) }
                .onChange(of: searchText) { _ in scheduleSearch(immediate: false) }
                .accessibilityLabel("Search players by username")
            if isSearching {
                ProgressView().tint(.white).scaleEffect(0.8)
            } else if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundColor(.white.opacity(0.3))
                }
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(Color.white.opacity(0.06))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.10)))
        .cornerRadius(12)
    }

    @ViewBuilder
    private var searchResultsSection: some View {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if SocialPresentation.normalizedSearchQuery(trimmed) == nil {
                Text("Type at least 3 letters, numbers or _")
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.3))
                    .padding(.vertical, 4)
            } else if searchedQuery != nil {
                socialSectionHeader("SEARCH RESULTS")
                if searchResults.isEmpty && !isSearching {
                    ArtImage(.emptySearch, size: 64, decorative: true) { EmptyView() }
                    Text("No players found")
                        .font(.system(size: 12)).foregroundColor(.white.opacity(0.3))
                        .padding(.vertical, 8)
                }
                ForEach(searchResults) { result in
                    let state = effectiveState(result.uid, server: result.friendshipState)
                    SocialPlayerRow(avatar: result.avatar, title: result.username, subtitle: "Lv.\(result.level)") {
                        FriendshipControl(
                            state: state, username: result.username,
                            isProcessing: processingPlayerUID == result.uid,
                            onAdd: { Task { await addFriend(uid: result.uid) } },
                            onAccept: { Task { await acceptFrom(uid: result.uid) } }
                        )
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { openProfile(result.uid, state: state) }
                    .accessibilityAction(named: "Open profile") { openProfile(result.uid, state: state) }
                }
            }
        }
    }

    // MARK: - Requests Section
    private var requestsSection: some View {
        VStack(spacing: 12) {
            if !incomingRequests.isEmpty {
                socialSectionHeader("INCOMING")
                ForEach(incomingRequests, id: \.id) { req in
                    IncomingRequestRow(
                        request: req,
                        isProcessing: processingRequestId == req.id,
                        onAccept: { Task { await acceptRequest(req) } },
                        onReject: { Task { await rejectRequest(req) } }
                    )
                }
            }

            if !outgoingRequests.isEmpty {
                socialSectionHeader("SENT")
                ForEach(outgoingRequests, id: \.id) { req in
                    OutgoingRequestRow(
                        request: req,
                        isProcessing: processingRequestId == req.id,
                        onCancel: { Task { await cancelRequest(req) } }
                    )
                }
            }

            if !activeIncomingDuelInvites.isEmpty || !activeOutgoingDuelInvites.isEmpty {
                socialSectionHeader("DUEL INVITES")

                ForEach(activeIncomingDuelInvites, id: \.id) { invite in
                    IncomingDuelRow(
                        invitation: invite,
                        isProcessing: processingInviteId == invite.id,
                        onAccept: { Task { await acceptDuelInvite(invite) } },
                        onReject: { Task { await rejectDuelInvite(invite) } }
                    )
                }

                ForEach(activeOutgoingDuelInvites) { item in
                    OutgoingDuelRow(
                        invitation: item.invitation,
                        presentationState: item.presentationState,
                        isProcessing: processingInviteId == item.invitation.id,
                        onCancel: { Task { await cancelDuelInvite(item.invitation) } },
                        onReady: { Task { await launchOutgoingInvite(item.invitation) } }
                    )
                }
            }

            if !resolvedRequests.isEmpty {
                socialSectionHeader("RECENTLY ANSWERED")
                ForEach(resolvedRequests) { item in
                    SocialPlayerRow(avatar: item.avatar, title: item.username, subtitle: item.subtitle, dimmed: true) {
                        SocialStateTag(title: item.status.rawValue.uppercased(), color: item.tagColor)
                    }
                    .accessibilityElement(children: .combine)
                }
            }

            if incomingRequests.isEmpty && outgoingRequests.isEmpty
                && activeIncomingDuelInvites.isEmpty && activeOutgoingDuelInvites.isEmpty
                && resolvedRequests.isEmpty {
                Text("No pending requests")
                    .font(.system(size: 13)).foregroundColor(.white.opacity(0.3))
                    .padding(.top, 24)
            }
        }
        .padding(.horizontal, 20)
    }

    // MARK: - Recent Players
    private var recentSection: some View {
        VStack(spacing: 8) {
            if recentPlayers.isEmpty {
                Text(recentLoaded ? "No recent opponents yet. Finish a duel to see them here." : "Loading…")
                    .font(.system(size: 13)).foregroundColor(.white.opacity(0.3)).multilineTextAlignment(.center)
                    .padding(.horizontal, 40).padding(.top, 24)
            } else {
                socialSectionHeader("RECENT OPPONENTS")
                ForEach(recentPlayers) { player in
                    let state = effectiveState(player.uid, server: player.friendshipState)
                    SocialPlayerRow(avatar: player.avatar, title: player.username, subtitle: recentSubtitle(player)) {
                        FriendshipControl(
                            state: state, username: player.username,
                            isProcessing: processingPlayerUID == player.uid,
                            onAdd: { Task { await addFriend(uid: player.uid) } },
                            onAccept: { Task { await acceptFrom(uid: player.uid) } }
                        )
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { openProfile(player.uid, state: state) }
                    .accessibilityAction(named: "Open profile") { openProfile(player.uid, state: state) }
                }
            }
        }
        .padding(.horizontal, 20)
    }

    private func recentSubtitle(_ player: RecentPlayer) -> String {
        var parts = ["Lv.\(player.level)", "You \(SocialPresentation.recordText(player.headToHead))"]
        if let date = SocialDateFormat.text(player.lastPlayedAt) { parts.append(date) }
        return parts.joined(separator: "  •  ")
    }

    // MARK: - Match History
    private var historySection: some View {
        VStack(spacing: 8) {
            if history.isEmpty {
                if historyLoaded { ArtImage(.emptyHistory, size: 96, decorative: true) { EmptyView() } }
                Text(historyLoaded ? "No completed duels yet" : "Loading…")
                    .font(.system(size: 13)).foregroundColor(.white.opacity(0.3))
                    .padding(.top, 24)
            } else {
                socialSectionHeader("MATCH HISTORY")
                ForEach(history) { entry in
                    MatchHistoryRow(
                        entry: entry,
                        state: entry.opponent.uid.map { effectiveState($0, server: entry.friendshipState) } ?? entry.friendshipState,
                        rematchSent: rematchSentDuelIds.contains(entry.duelId),
                        isProcessing: processingPlayerUID == entry.duelId
                            || (entry.opponent.uid != nil && processingPlayerUID == entry.opponent.uid),
                        onOpen: { if let uid = entry.opponent.uid { openProfile(uid, state: entry.friendshipState) } },
                        onRematch: { Task { await rematch(entry) } },
                        onAddFriend: { if let uid = entry.opponent.uid { Task { await addFriend(uid: uid) } } }
                    )
                }
                if historyHasMore {
                    Button {
                        Task { await loadHistory(reset: false) }
                    } label: {
                        Group {
                            if isLoadingHistory {
                                ProgressView().tint(.white)
                            } else {
                                Text("LOAD MORE").font(.system(size: 11, weight: .black)).tracking(1)
                            }
                        }
                        .foregroundColor(.white.opacity(0.6))
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(Color.white.opacity(0.05)).cornerRadius(12)
                    }
                    .disabled(isLoadingHistory)
                    .accessibilityLabel("Load older matches")
                }
            }
        }
        .padding(.horizontal, 20)
    }

    // MARK: - Navigation

    private func openProfile(_ uid: String, state: FriendshipState) {
        guard state != .unavailable, state != .deleted, !uid.isEmpty else { return }
        router.push(.friendDetail(uid))
    }

    private func effectiveState(_ uid: String, server: FriendshipState) -> FriendshipState {
        stateOverrides[uid.lowercased()] ?? server
    }

    // MARK: - Actions

    private func sendRequest() async {
        isLoading = true; errorMsg = nil; successMsg = nil
        do {
            try await Backend.shared.sendFriendRequest(friendCode: addCode)
            successMsg = "Friend request sent!"
            addCode = ""
        } catch {
            errorMsg = error.localizedDescription
        }
        isLoading = false
    }

    /// Explicit Add Friend for any player (recent / history / search).
    private func addFriend(uid: String) async {
        let id = uid.lowercased()
        processingPlayerUID = id; errorMsg = nil; successMsg = nil
        do {
            try await Backend.shared.sendFriendRequest(toUID: id)
            stateOverrides[id] = .pendingOut
            successMsg = "Friend request sent!"
        } catch {
            errorMsg = error.localizedDescription
        }
        processingPlayerUID = nil
    }

    /// Accept from a player row: the pending request is the one from this uid.
    private func acceptFrom(uid: String) async {
        let id = uid.lowercased()
        var request = incomingRequests.first { $0.fromUID.lowercased() == id }
        if request == nil {
            incomingRequests = await Backend.shared.loadIncomingFriendRequests()
            request = incomingRequests.first { $0.fromUID.lowercased() == id }
        }
        guard let request else {
            errorMsg = "This request is no longer pending."
            return
        }
        processingPlayerUID = id
        await acceptRequest(request)
        processingPlayerUID = nil
    }

    private func acceptRequest(_ req: FriendRequest) async {
        processingRequestId = req.id; errorMsg = nil
        do {
            try await Backend.shared.acceptFriendRequest(req)
            stateOverrides[req.fromUID.lowercased()] = .friend
            recordResolved(req, status: .accepted, incoming: true)
            await loadFriends()
        } catch {
            errorMsg = error.localizedDescription
        }
        processingRequestId = nil
    }

    private func rejectRequest(_ req: FriendRequest) async {
        processingRequestId = req.id; errorMsg = nil
        do {
            try await Backend.shared.rejectFriendRequest(req)
            stateOverrides[req.fromUID.lowercased()] = FriendshipState.none
            recordResolved(req, status: .rejected, incoming: true)
        } catch {
            errorMsg = error.localizedDescription
        }
        processingRequestId = nil
    }

    private func cancelRequest(_ req: FriendRequest) async {
        processingRequestId = req.id; errorMsg = nil
        do {
            try await Backend.shared.cancelFriendRequest(req)
            stateOverrides[req.toUID.lowercased()] = FriendshipState.none
            recordResolved(req, status: .cancelled, incoming: false)
        } catch {
            errorMsg = error.localizedDescription
        }
        processingRequestId = nil
    }

    private func recordResolved(_ req: FriendRequest, status: FriendRequest.Status, incoming: Bool) {
        locallyResolvedIds.insert(req.id)
        incomingRequests.removeAll { $0.id == req.id }
        outgoingRequests.removeAll { $0.id == req.id }
        resolvedRequests.removeAll { $0.id == req.id }
        resolvedRequests.insert(ResolvedRequest(
            id: req.id,
            username: incoming ? req.fromUsername : req.toUsername,
            avatar: incoming ? req.fromAvatar : req.toAvatar,
            incoming: incoming,
            status: status
        ), at: 0)
    }

    /// A sent request left "pending" without us acting on it: the server only
    /// lists pending requests, so the outcome is known only when it was accepted
    /// (the player is now a friend). Anything else is not guessed.
    private func resolveVanishedOutgoing(_ vanished: [FriendRequest]) async {
        guard !vanished.isEmpty else { return }
        let friendUIDs = Set(await Backend.shared.loadFriendUIDs().map { $0.lowercased() })
        for req in vanished where friendUIDs.contains(req.toUID.lowercased()) {
            stateOverrides[req.toUID.lowercased()] = .friend
            recordResolved(req, status: .accepted, incoming: false)
        }
        if vanished.contains(where: { friendUIDs.contains($0.toUID.lowercased()) }) {
            await loadFriends()
        }
    }

    private func rematch(_ entry: MatchHistoryEntry) async {
        processingPlayerUID = entry.duelId; errorMsg = nil; successMsg = nil
        do {
            _ = try await Backend.shared.sendRematch(duelId: entry.duelId)
            rematchSentDuelIds.insert(entry.duelId)
            successMsg = "Rematch invite sent!"
        } catch {
            errorMsg = error.localizedDescription
        }
        processingPlayerUID = nil
    }

    private func acceptDuelInvite(_ invite: DuelInvitation) async {
        processingInviteId = invite.id
        do {
            try await Backend.shared.acceptDuelInvitation(invite)
            // Save DuelContext and route directly to game — skip lobby
            DuelContext.save(duelId: invite.duelId, role: .guest, mode: invite.mode)
            router.push(.game(invite.mode))
        } catch {
            errorMsg = error.localizedDescription
        }
        processingInviteId = nil
    }

    private func rejectDuelInvite(_ invite: DuelInvitation) async {
        processingInviteId = invite.id
        try? await Backend.shared.rejectDuelInvitation(invite)
        processingInviteId = nil
    }

    private func cancelDuelInvite(_ invite: DuelInvitation) async {
        processingInviteId = invite.id
        try? await Backend.shared.cancelDuelInvitation(invite)
        await refreshDuelLists()
        processingInviteId = nil
    }

    private func launchOutgoingInvite(_ invite: DuelInvitation) async {
        processingInviteId = invite.id
        defer { processingInviteId = nil }

        let duel = await Backend.shared.loadDuel(duelId: invite.duelId)
        let state = invite.presentationState(
            currentUID: Backend.shared.currentUID,
            duel: duel,
            isHandled: DuelInviteLaunchReceiptStore.isHandled(inviteId: invite.id, duelId: invite.duelId)
        )
        guard state == .readyToPlay else {
            errorMsg = "This duel is no longer playable."
            await refreshDuelLists()
            return
        }

        DuelInviteLaunchReceiptStore.markHandled(inviteId: invite.id, duelId: invite.duelId)
        DuelContext.save(duelId: invite.duelId, role: .host, mode: invite.mode)
        _ = await Backend.shared.markDuelInvitationInProgress(invite.id)
        await refreshDuelLists()
        router.push(.game(invite.mode))
    }

    @MainActor
    private func refreshDuelLists() async {
        let incomingInvites = incomingDuelInvitesRaw
        let outgoingInvites = outgoingDuelInvitesRaw
        let outgoingDuelIds = outgoingInvites
            .filter { $0.status == .accepted || $0.status == .inProgress }
            .map(\.duelId)
        let duelsById = await Backend.shared.loadDuels(duelIds: outgoingDuelIds)
        let currentUID = Backend.shared.currentUID

        // Finished/expired invitations are no longer listed here: completed
        // matches live in History (server match history).
        activeIncomingDuelInvites = incomingInvites.filter { !$0.isExpired }
        activeOutgoingDuelInvites = outgoingInvites.compactMap { invite in
            let handled = DuelInviteLaunchReceiptStore.isHandled(inviteId: invite.id, duelId: invite.duelId)
            let state = invite.presentationState(currentUID: currentUID, duel: duelsById[invite.duelId], isHandled: handled)
            return state == .history ? nil : OutgoingDuelInviteItem(invitation: invite, presentationState: state)
        }
    }

    private func startDuelRefreshTask() {
        stopDuelRefreshTask()
        duelRefreshTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await refreshDuelLists()
            }
        }
    }

    private func stopDuelRefreshTask() {
        duelRefreshTask?.cancel()
        duelRefreshTask = nil
    }

    // MARK: - Search

    private func scheduleSearch(immediate: Bool) {
        searchTask?.cancel()
        guard let query = SocialPresentation.normalizedSearchQuery(searchText) else {
            searchResults = []; searchedQuery = nil; isSearching = false
            return
        }
        searchTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled else { return }
            }
            isSearching = true
            do {
                let results = try await Backend.shared.searchPlayers(query: query)
                guard !Task.isCancelled else { return }
                let me = Backend.shared.currentUID?.lowercased()
                searchResults = results.filter { $0.uid != me && $0.friendshipState != .unavailable }
                searchedQuery = query
            } catch {
                guard !Task.isCancelled else { return }
                errorMsg = error.localizedDescription
            }
            isSearching = false
        }
    }

    // MARK: - Data Loading

    private func loadFriends() async {
        profile = PlayerProfile.load() ?? PlayerProfile()
        let friendUIDs = await Backend.shared.loadFriendUIDs()
        friendProfiles = await Backend.shared.loadFriendProfiles(uids: friendUIDs)
    }

    private func loadRecent() async {
        // nil = unreachable: keep what is on screen.
        if let players = await Backend.shared.loadRecentPlayers(limit: 30) {
            recentPlayers = players.filter { $0.friendshipState != .unavailable && $0.friendshipState != .deleted }
        }
        recentLoaded = true
    }

    private func loadHistory(reset: Bool) async {
        guard !isLoadingHistory else { return }
        isLoadingHistory = true
        defer { isLoadingHistory = false; historyLoaded = true }
        let cursor = reset ? nil : SocialPresentation.historyCursor(history)
        guard let page = await Backend.shared.loadMatchHistory(limit: Self.historyPageSize, before: cursor) else { return }
        history = reset ? page : SocialPresentation.mergeHistory(history, page: page)
        historyHasMore = page.count >= Self.historyPageSize
    }

    // MARK: - Listeners (scoped to view visibility)

    private func startListeners() {
        incomingReqListener = Backend.shared.listenIncomingFriendRequests { requests in
            incomingRequests = requests.filter { !locallyResolvedIds.contains($0.id) }
        }
        outgoingReqListener = Backend.shared.listenOutgoingFriendRequests { requests in
            let newIds = Set(requests.map(\.id))
            let vanished = outgoingRequests.filter { !newIds.contains($0.id) && !locallyResolvedIds.contains($0.id) }
            outgoingRequests = requests.filter { !locallyResolvedIds.contains($0.id) }
            Task { await resolveVanishedOutgoing(vanished) }
        }
        incomingInviteListener = Backend.shared.listenIncomingDuelInvitations { invites in
            incomingDuelInvitesRaw = invites
            Task { await refreshDuelLists() }
        }
        outgoingInviteListener = Backend.shared.listenOutgoingDuelInvitations { invites in
            outgoingDuelInvitesRaw = invites
            Task { await refreshDuelLists() }
        }
    }

    private func stopListeners() {
        Backend.shared.removeListener(incomingReqListener)
        Backend.shared.removeListener(outgoingReqListener)
        Backend.shared.removeListener(incomingInviteListener)
        Backend.shared.removeListener(outgoingInviteListener)
        incomingReqListener = nil
        outgoingReqListener = nil
        incomingInviteListener = nil
        outgoingInviteListener = nil
        incomingDuelInvitesRaw = []
        outgoingDuelInvitesRaw = []
        activeIncomingDuelInvites = []
        activeOutgoingDuelInvites = []
    }
}

// MARK: - History / resolved rows

private struct ResolvedRequest: Identifiable {
    let id: String
    let username: String
    let avatar: String
    let incoming: Bool
    let status: FriendRequest.Status

    var subtitle: String { incoming ? "request received" : "request sent" }

    var tagColor: Color {
        switch status {
        case .accepted: return SocialStyle.green
        case .rejected: return .red.opacity(0.6)
        case .cancelled, .pending: return .white.opacity(0.45)
        }
    }
}

private struct MatchHistoryRow: View {
    let entry: MatchHistoryEntry
    let state: FriendshipState
    let rematchSent: Bool
    let isProcessing: Bool
    let onOpen: () -> Void
    let onRematch: () -> Void
    let onAddFriend: () -> Void

    private var row: SocialPresentation.HistoryRow { SocialPresentation.historyRow(entry) }

    private var outcomeColor: Color {
        switch entry.outcome {
        case .win: return SocialStyle.gold
        case .loss: return .white.opacity(0.5)
        case .tie: return Color(red: 0.22, green: 0.82, blue: 0.98)
        }
    }

    private var subtitle: String {
        let mode = GameMode(rawValue: entry.mode)?.displayName ?? "Duel"
        if let date = SocialDateFormat.text(entry.completedAt) { return "\(mode)  •  \(date)" }
        return mode
    }

    var body: some View {
        let row = self.row
        let hidden = !row.canOpenProfile
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                AvatarView.orLegacy(id: hidden ? nil : entry.opponent.avatar, size: .s) { Text(hidden ? "👤" : ShopItem.avatarEmoji(for: entry.opponent.avatar)).font(.system(size: 24)) }
                    .opacity(hidden ? 0.5 : 1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.name).font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white.opacity(hidden ? 0.5 : 1)).lineLimit(1)
                        if row.showUnverifiedTag {
                            Text("UNVERIFIED").font(.system(size: 8, weight: .black)).tracking(0.5)
                                .foregroundColor(.orange.opacity(0.85))
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Color.orange.opacity(0.12)).cornerRadius(4)
                        }
                    }
                    Text(subtitle).font(.system(size: 11)).foregroundColor(.white.opacity(0.4)).lineLimit(1)
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(row.outcomeText.uppercased()).font(.system(size: 11, weight: .black)).tracking(0.5)
                        .foregroundColor(outcomeColor)
                    Text(row.scoreText).font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                }
                if row.canOpenProfile {
                    Image(systemName: "chevron.right").font(.system(size: 12)).foregroundColor(.white.opacity(0.2))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { if row.canOpenProfile { onOpen() } }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(row.outcomeText) against \(row.name), \(entry.myScore) to \(entry.opponentScore)\(row.showUnverifiedTag ? ", unverified" : "")")
            .accessibilityAddTraits(row.canOpenProfile ? .isButton : [])

            if row.showRematch || row.showAddFriend {
                HStack(spacing: 8) {
                    Spacer()
                    if isProcessing {
                        ProgressView().tint(.white)
                    } else {
                        if row.showAddFriend {
                            switch SocialPresentation.friendAction(for: state) {
                            case .addFriend:
                                SocialPillButton(title: "ADD FRIEND", color: SocialStyle.blue,
                                                 accessibilityLabel: "Add \(row.name) as a friend", action: onAddFriend)
                            case .requested:
                                SocialStateTag(title: "REQUESTED")
                            default:
                                EmptyView()
                            }
                        }
                        if row.showRematch {
                            if rematchSent {
                                SocialStateTag(title: "REMATCH SENT", color: SocialStyle.green)
                            } else {
                                SocialPillButton(title: "REMATCH", color: SocialStyle.red,
                                                 accessibilityLabel: "Send \(row.name) a rematch invite", action: onRematch)
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.04)))
    }
}

// MARK: - Row Components

private struct OutgoingDuelInviteItem: Identifiable {
    let invitation: DuelInvitation
    let presentationState: DuelInvitePresentationState

    var id: String { invitation.id }
}

private struct FriendRow: View {
    let profile: PlayerProfile
    private var avatarEmoji: String {
        ShopItem.avatarEmoji(for: profile.equippedAvatar)
    }
    var body: some View {
        HStack(spacing: 12) {
            AvatarView.orLegacy(id: profile.equippedAvatar, size: .m) { Text(avatarEmoji).font(.system(size: 28)) }
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.username).font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                Text("Lv.\(profile.level)  •  Best: \(profile.bestClassic)")
                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 12)).foregroundColor(.white.opacity(0.2))
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.04)))
    }
}

private struct IncomingRequestRow: View {
    let request: FriendRequest
    let isProcessing: Bool
    let onAccept: () -> Void
    let onReject: () -> Void

    private var avatarEmoji: String {
        ShopItem.avatarEmoji(for: request.fromAvatar)
    }

    var body: some View {
        HStack(spacing: 10) {
            AvatarView.orLegacy(id: request.fromAvatar, size: .s) { Text(avatarEmoji).font(.system(size: 24)) }
            VStack(alignment: .leading, spacing: 2) {
                Text(request.fromUsername).font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                Text("wants to be friends").font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
            }
            Spacer()
            if isProcessing {
                ProgressView().tint(.white)
            } else {
                Button(action: onReject) {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundColor(.red.opacity(0.8))
                        .frame(width: 32, height: 32)
                        .background(Color.red.opacity(0.15)).cornerRadius(8)
                }
                .accessibilityLabel("Reject friend request from \(request.fromUsername)")
                Button(action: onAccept) {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundColor(.green)
                        .frame(width: 32, height: 32)
                        .background(Color.green.opacity(0.15)).cornerRadius(8)
                }
                .accessibilityLabel("Accept friend request from \(request.fromUsername)")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.04)))
    }
}

private struct OutgoingRequestRow: View {
    let request: FriendRequest
    let isProcessing: Bool
    let onCancel: () -> Void

    private var avatarEmoji: String {
        ShopItem.avatarEmoji(for: request.toAvatar)
    }

    var body: some View {
        HStack(spacing: 10) {
            AvatarView.orLegacy(id: request.toAvatar, size: .s) { Text(avatarEmoji).font(.system(size: 24)) }
            VStack(alignment: .leading, spacing: 2) {
                Text(request.toUsername).font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                Text("pending...").font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
            }
            Spacer()
            if isProcessing {
                ProgressView().tint(.white)
            } else {
                Button(action: onCancel) {
                    Text("CANCEL").font(.system(size: 10, weight: .black)).tracking(0.5)
                        .foregroundColor(.white.opacity(0.5))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.white.opacity(0.08)).cornerRadius(8)
                }
                .accessibilityLabel("Cancel friend request to \(request.toUsername)")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.04)))
    }
}

private struct IncomingDuelRow: View {
    let invitation: DuelInvitation
    let isProcessing: Bool
    let onAccept: () -> Void
    let onReject: () -> Void

    private var avatarEmoji: String {
        ShopItem.avatarEmoji(for: invitation.fromAvatar)
    }

    var body: some View {
        HStack(spacing: 10) {
            AvatarView.orLegacy(id: invitation.fromAvatar, size: .s) { Text(avatarEmoji).font(.system(size: 24)) }
            VStack(alignment: .leading, spacing: 2) {
                Text(invitation.fromUsername).font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                if invitation.isExpired {
                    Text("expired").font(.system(size: 11)).foregroundColor(.red.opacity(0.6))
                } else {
                    Text("challenges you to \(invitation.mode.displayName)!")
                        .font(.system(size: 11)).foregroundColor(Color(red: 0.95, green: 0.24, blue: 0.37).opacity(0.8))
                }
            }
            Spacer()
            if invitation.isExpired {
                Text("EXPIRED").font(.system(size: 10, weight: .black)).foregroundColor(.red.opacity(0.5))
            } else if isProcessing {
                ProgressView().tint(.white)
            } else {
                Button(action: onReject) {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundColor(.red.opacity(0.8))
                        .frame(width: 32, height: 32)
                        .background(Color.red.opacity(0.15)).cornerRadius(8)
                }
                .accessibilityLabel("Decline duel from \(invitation.fromUsername)")
                Button(action: onAccept) {
                    Text("FIGHT").font(.system(size: 10, weight: .black)).tracking(0.5)
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(Color(red: 0.95, green: 0.24, blue: 0.37)).cornerRadius(8)
                }
                .accessibilityLabel("Accept duel from \(invitation.fromUsername)")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.04)))
    }
}

private struct OutgoingDuelRow: View {
    let invitation: DuelInvitation
    let presentationState: DuelInvitePresentationState
    let isProcessing: Bool
    let onCancel: () -> Void
    let onReady: () -> Void

    private var avatarEmoji: String {
        ShopItem.avatarEmoji(for: invitation.toAvatar)
    }

    var body: some View {
        HStack(spacing: 10) {
            AvatarView.orLegacy(id: invitation.toAvatar, size: .s) { Text(avatarEmoji).font(.system(size: 24)) }
            VStack(alignment: .leading, spacing: 2) {
                Text(invitation.toUsername).font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                if presentationState == .readyToPlay {
                    Text("\(invitation.mode.displayName) — ready to play!").font(.system(size: 11)).foregroundColor(.green)
                } else if presentationState == .waitingForOpponent {
                    Text("\(invitation.mode.displayName) — you finished, waiting for opponent…")
                        .font(.system(size: 11)).foregroundColor(.white.opacity(0.55))
                } else {
                    Text("\(invitation.mode.displayName) — waiting...").font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
                }
            }
            Spacer()
            if isProcessing {
                ProgressView().tint(.white)
            } else if presentationState == .readyToPlay {
                Button(action: onReady) {
                    Text("PLAY").font(.system(size: 10, weight: .black)).tracking(0.5)
                        .foregroundColor(.white)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.green).cornerRadius(8)
                }
                .accessibilityLabel("Play duel against \(invitation.toUsername)")
            } else if presentationState == .pending {
                Button(action: onCancel) {
                    Text("CANCEL").font(.system(size: 10, weight: .black)).tracking(0.5)
                        .foregroundColor(.white.opacity(0.5))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Color.white.opacity(0.08)).cornerRadius(8)
                }
                .accessibilityLabel("Cancel duel invite to \(invitation.toUsername)")
            } else {
                Text("WAITING")
                    .font(.system(size: 10, weight: .black))
                    .tracking(0.5)
                    .foregroundColor(.white.opacity(0.45))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color.white.opacity(0.08)).cornerRadius(8)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.04)))
    }
}

