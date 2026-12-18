import SwiftUI

// MARK: - HomeView (ported from Home.jsx)
struct HomeView: View {
    @EnvironmentObject var router: AppRouter
    @EnvironmentObject var themeManager: ThemeManager
    @State private var profile: PlayerProfile = PlayerProfile.load() ?? PlayerProfile()
    @State private var showTutorial = !UserDefaults.standard.bool(forKey: "perfecttap_tutorial_done")
    @State private var isWatchingAd = false
    @State private var showAdReward = false
    @State private var homeRewardClaimedToday = false
    @State private var pendingFriendRequests = 0
    @State private var pendingDuelInvitations = 0
    @State private var incomingRequestsRaw: [FriendRequest] = []
    @State private var incomingDuelInvitesRaw: [DuelInvitation] = []
    @State private var outgoingDuelInvitesRaw: [DuelInvitation] = []
    @State private var incomingReqListener: Any? = nil
    @State private var incomingInviteListener: Any? = nil
    @State private var outgoingInviteListener: Any? = nil
    @State private var badgeRefreshTask: Task<Void, Never>? = nil
    @State private var cloudRefreshTask: Task<Void, Never>? = nil
    @ObservedObject private var economyStatus = EconomyManager.shared.service.status
    /// `minSupportedBuild` notice (UX only, never blocks play).
    @ObservedObject private var economyRuntime = EconomyRuntime.shared
    @State private var updateNoticeDismissed = false
    @Environment(\.openURL) private var openURL
    /// 1.2.1 (E1, §9.3): rewarded-ad verification state (pending inline).
    @ObservedObject private var rewardTracker = RewardVerificationTracker.shared
    @State private var homeRewardEventKey: UUID? = nil
    /// Server-side bests per layer (verified / legacy / season / week); nil until loaded.
    @State private var bests: PlayerBests? = nil
    @State private var bestsUID: String? = nil
    @State private var showBests = false

    var body: some View {
        ZStack {
            Color(red: 0.039, green: 0.039, blue: 0.059).ignoresSafeArea()

            // Background glows
            Circle()
                .fill(Color(red: 0.37, green: 0.14, blue: 0.75).opacity(0.08))
                .frame(width: 400, height: 400)
                .blur(radius: 60)
                .offset(x: 0, y: -200)
            Circle()
                .fill(Color(red: 0.14, green: 0.64, blue: 0.85).opacity(0.08))
                .frame(width: 300, height: 300)
                .blur(radius: 60)
                .offset(x: 0, y: 200)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    Spacer(minLength: 40)

                    // Logo
                    logoSection

                    // Stats badges
                    ProfileSyncBanner { router.push(.settings) }.padding(.horizontal, 24)
                    statsBadges
                        .padding(.bottom, 28)

                    // Quick action row: Daily, Wheel, Duel, Friends, Challenges
                    quickActions
                        .padding(.bottom, 16)

                    // PLAY button
                    playButton
                        .padding(.bottom, 16)

                    // Secondary: Quests + Achievements
                    secondaryRow(
                        left:  ("scroll.fill", "QUESTS",  { router.push(.quests) }),
                        right: ("medal.fill",  "ACHIEVE", { router.push(.achievements) })
                    )
                    .padding(.bottom, 10)

                    // Tertiary: Season + Settings
                    secondaryRow(
                        left:  ("crown.fill",  "SEASON",   { router.push(.seasonPass) }),
                        right: ("gearshape.fill","SETTINGS",{ router.push(.settings) })
                    )
                    .padding(.bottom, 10)

                    // Profile, Leaderboard, Shop
                    secondaryRow(
                        left:  ("person.fill",     "PROFILE",     { router.push(.profile) }),
                        right: ("chart.bar.fill",  "LEADERBOARD", { router.push(.leaderboard) })
                    )
                    .padding(.bottom, 10)

                    secondaryRow(
                        left:  ("cart.fill",  "SHOP", { router.push(.shop) }),
                        right: ("chart.line.uptrend.xyaxis", "PROGRESS", { router.push(.timingProgress) })
                    )
                    .padding(.bottom, 10)

                    Button { showTutorial = true } label: {
                        Label("HOW TO PLAY", systemImage: "questionmark.circle.fill")
                            .font(.system(size: 11, weight: .bold))
                            .tracking(1.5)
                            .foregroundColor(.white.opacity(0.45))
                            .padding(.vertical, 8)
                    }

                    // Watch Ad for Coins
                    watchAdForCoinsButton
                        .padding(.bottom, 10)
                    if rewardTracker.isPending(homeRewardEventKey) {
                        PTPendingInline()
                            .padding(.bottom, 10)
                    }

                    // Tagline
                    Text("Test your precision")
                        .font(.system(size: 11))
                        .tracking(4)
                        .foregroundColor(.white.opacity(0.25))
                        .padding(.top, 32)

                    Spacer(minLength: 40)
                }
                .padding(.horizontal, 24)
            }
        }
        .fullScreenCover(isPresented: $showTutorial) {
            TutorialView { showTutorial = false }
        }
        // Never over a running round or the tutorial; dismissible, once per launch.
        .sheet(isPresented: $showBests) {
            BestScoresCard(profile: PlayerProfile.load() ?? profile, bests: bests)
        }
        // 1.2.1 (E1): the update notice is a Host modal. PresentationCenter
        // waits while a round is protected or the tutorial / a sheet is up.
        .onChange(of: economyRuntime.updateRequirement) { _ in presentUpdateNoticeIfNeeded() }
        // 1.2.1: queued presentations wait while the tutorial or a Home sheet is up.
        .gameplayBusy(.tutorial, isActive: showTutorial)
        .gameplayBusy(.homeSheet, isActive: showBests)
        .navigationBarHidden(true)
        .onAppear {
            if Perf.probeEnabled { FrameMonitor.shared.context = "home" }
            profile = PlayerProfile.load() ?? PlayerProfile()
            themeManager.apply(profile: profile)
            presentUpdateNoticeIfNeeded()
            startBadgeListeners()
            // QA-16: decode the equipped cosmetics' art and effect sprites off the
            // main thread before PLAY, so the round bootstrap only hits memory.
            DispatchQueue.main.async { CosmeticEffectAssets.warm(CosmeticLoadoutStore.shared.resolved) }
            // Cloud refresh in background; also retry unsent duel scores and
            // count results of duels the opponent finished meanwhile.
            cloudRefreshTask?.cancel()
            let bestsTask = Task { await KnownServerBests.refresh() }   // survives leaving Home
            cloudRefreshTask = Task {
                await DuelSettlement.settle()
                let fetchGeneration = Backend.shared.currentUID
                    .map { EconomyManager.shared.studioPurchaseGeneration(uid: $0) } ?? 0
                let uidNow = Backend.shared.currentUID
                if bestsUID != uidNow { bests = nil; bestsUID = uidNow }   // never another account's bests
                if let loaded = await bestsTask.value, !Task.isCancelled,
                   Backend.shared.currentUID == uidNow {
                    bests = loaded
                }
                let updated = await Backend.shared.loadProfile()
                // Home may already be covered by a game: changing the shared
                // theme then re-rendered the whole game screen mid-round.
                guard !Task.isCancelled, let updated else { return }
                // Server Studio ownership + loadout (revoked / stripped ids
                // fall back to Classic). Local data only, no extra request.
                EconomyManager.shared.applyServerCosmetics(updated, fetchGeneration: fetchGeneration)
                profile = updated
                themeManager.apply(profile: profile)
                // Flag ON only (no network with the legacy economy): show the
                // server-confirmed balance, never a local one.
                let economy = EconomyManager.shared.service
                if economy.isAuthoritative {
                    await economy.flush(reason: .foreground)
                    guard !Task.isCancelled else { return }
                    profile = PlayerProfile.load() ?? profile
                }
            }
        }
        .onDisappear {
            cloudRefreshTask?.cancel()
            cloudRefreshTask = nil
            stopBadgeListeners()
        }
    }

    // MARK: - Logo section
    private var logoSection: some View {
        VStack(spacing: 4) {
            logoTile
                .padding(.bottom, 8)

            Text("PERFECT")
                .font(.system(size: 48, weight: .black))
                .foregroundColor(.white)
            Text("TAP")
                .font(.system(size: 48, weight: .black))
                .foregroundStyle(
                    LinearGradient(colors: [Color(red: 0.63, green: 0.45, blue: 0.98), Color(red: 0.22, green: 0.82, blue: 0.98)],
                                   startPoint: .leading, endPoint: .trailing)
                )

            if !profile.username.isEmpty {
                let avatarGlyph = AvatarView.inlineText(id: profile.equippedAvatar, size: 24)
                Text("\(avatarGlyph) \(profile.username) • Lv.\(profile.level)")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white.opacity(0.4))
                    .padding(.top, 6)
            }
        }
        .padding(.bottom, 24)
    }

    /// The brand mark on its own dark plate with a bright rim (REVISE 2026-12-18):
    /// the mark's dark red / green sides keep their contrast whatever theme is
    /// equipped. The plate is as tall as the old tile, so nothing below moves.
    /// Until the mark is approved the previous tile is drawn, unchanged.
    @ViewBuilder private var logoTile: some View {
        let brand = [Color(red: 0.59, green: 0.28, blue: 0.98), Color(red: 0.22, green: 0.82, blue: 0.98)]
        if ArtResolver.imageName(.brandLogoMark) != nil {
            let plate = RoundedRectangle(cornerRadius: 20)
            plate
                .fill(Color(red: 0.075, green: 0.07, blue: 0.12))
                .frame(width: 132, height: 80)
                .overlay(
                    ArtImage(.brandLogoMark, size: 138) { EmptyView() }
                        .brightness(0.06).saturation(1.15)
                        .shadow(color: .white.opacity(0.75), radius: 0.8)
                )
                .clipShape(plate)
                .overlay(plate.strokeBorder(
                    LinearGradient(colors: brand, startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 2.5))
                .shadow(color: brand[0].opacity(0.55), radius: 18)
                .shadow(color: Color(red: 0.98, green: 0.54, blue: 0.12).opacity(0.35), radius: 10)
        } else {
            RoundedRectangle(cornerRadius: 20)
                .fill(LinearGradient(colors: brand, startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 80, height: 80)
                .overlay(ArtImage(.brandLogoMark, size: 56) { Text("🎯").font(.system(size: 36)) })
                .shadow(color: brand[0].opacity(0.3), radius: 20)
        }
    }

    // MARK: - Stats badges
    private var statsBadges: some View {
        HStack(spacing: 12) {
            // RC-3: Best of the last played mode, the highest of this device's
            // copy, the server copy and the verified / Firebase bests, labelled
            // with its provenance (never a lower server copy over a local best).
            let mode = LastPlayedMode.current
            let local = max(profile.bestScore(for: mode), PlayerProfile.load()?.bestScore(for: mode) ?? 0)
            if let best = BestResolver.resolve(key: mode.bestScoreKey, local: local, bests: bests) {
                HomeBestBadge(mode: mode, best: best) { showBests = true }
            }

            HStack(spacing: 6) {
                ArtImage(.coinSingle, size: 16) {
                    Image(systemName: "dollarsign.circle.fill").font(.system(size: 12)).foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
                }
                Text("\(profile.coins)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
                if economyStatus.pendingCoins > 0 {
                    Text("+\(economyStatus.pendingCoins) pending")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white.opacity(0.5))
                        .accessibilityLabel("\(economyStatus.pendingCoins) coins pending server confirmation")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color(red: 0.98, green: 0.73, blue: 0.26).opacity(0.1))
            .overlay(Capsule().stroke(Color(red: 0.98, green: 0.73, blue: 0.26).opacity(0.2)))
            .clipShape(Capsule())
        }
    }

    // MARK: - Quick action row (5 icons)
    private var quickActions: some View {
        HStack(spacing: 8) {
            quickActionButton(icon: "gift.fill",        label: "DAILY",     color: Color(red: 0.98, green: 0.45, blue: 0.0))    { router.push(.dailyRewards) }
            quickActionButton(icon: "circle.dotted",    label: "WHEEL",     color: Color(red: 0.98, green: 0.73, blue: 0.26))   { router.push(.wheel) }
            quickActionButton(icon: "bolt.fill",        label: "DUEL",      color: Color(red: 0.95, green: 0.24, blue: 0.37))   { router.push(.duelLobby) }
            quickActionBadgeButton(icon: "person.2.fill", label: "FRIENDS", color: Color(red: 0.22, green: 0.53, blue: 0.98), badge: pendingFriendRequests + pendingDuelInvitations) { router.push(.friends) }
            quickActionButton(icon: "flag.fill",        label: "CHALLENGE", color: Color(red: 0.22, green: 0.82, blue: 0.98))   { router.push(.challenges) }
        }
    }

    private func quickActionButton(icon: String, label: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 16))
                Text(label).font(.system(size: 8, weight: .black)).tracking(0.5)
            }
            .foregroundColor(color)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(color.opacity(0.10))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(color.opacity(0.25)))
            .cornerRadius(14)
        }
    }

    // MARK: - PLAY button
    private var playButton: some View {
        Button { router.push(.modeSelect) } label: {
            HStack(spacing: 12) {
                Image(systemName: "play.fill").font(.system(size: 22, weight: .bold))
                Text("PLAY")
                    .font(.system(size: 22, weight: .black))
                    .tracking(4)
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
            .background(
                LinearGradient(
                    colors: [Color(red: 0.47, green: 0.18, blue: 0.85), Color(red: 0.18, green: 0.55, blue: 0.96)],
                    startPoint: .leading, endPoint: .trailing
                )
            )
            .cornerRadius(24)
            .shadow(color: Color(red: 0.47, green: 0.18, blue: 0.85).opacity(0.3), radius: 24)
        }
    }

    // MARK: - 2-column secondary row
    private func secondaryRow(left: (String, String, () -> Void), right: (String, String, () -> Void)) -> some View {
        HStack(spacing: 10) {
            secondaryButton(icon: left.0, label: left.1, action: left.2)
            secondaryButton(icon: right.0, label: right.1, action: right.2)
        }
    }

    /// Update-required notice as a Host modal (once per dismissal).
    private func presentUpdateNoticeIfNeeded() {
        let requirement = economyRuntime.updateRequirement
        guard requirement != .none, !updateNoticeDismissed else { return }
        let open = openURL
        PresentationCenter.shared.show(.modal(ModalModel(
            title: requirement.title, message: requirement.message,
            confirm: PresentationButton(title: "Update on the App Store",
                                        accessibilityLabel: "Update on the App Store. Opens PerfectTap in the App Store") {
                updateNoticeDismissed = true
                open(AppUpdateRequirement.appStoreURL)
            },
            cancel: PresentationButton(title: "Keep playing", role: .cancel) { updateNoticeDismissed = true })),
            key: "app-update-notice")
    }

    // MARK: - Watch Ad for Coins
    private var watchAdForCoinsButton: some View {
        Button {
            guard !isWatchingAd else { return }
            isWatchingAd = true
            Task {
                let verification = await Backend.shared.authoritativeDayVerification(forceRefresh: true)
                guard let day = verification.dayKey,
                      RewardClaimLimiter.shared.canClaim(.homeCoins, day: day, userID: Backend.shared.currentUID) else {
                    isWatchingAd = false
                    homeRewardClaimedToday = true
                    return
                }
                let economy = EconomyManager.shared.service
                let claimIndex = RewardClaimLimiter.shared.nextClaimIndex(
                    for: .homeCoins, day: day, userID: Backend.shared.currentUID)
                let ssv = economy.rewardedVerification(for: .homeCoins, claimIndex: claimIndex,
                                                                 referenceEventKey: nil)
                // Live intent: the player started this reward in this session.
                let stamp = AccountSession.shared.stamp
                if let ssv { rewardTracker.beginIntent(eventKey: ssv.eventKey, stamp: stamp) }
                let watched = await AdManager.shared.showRewardedAd(placement: .homeCoins, verification: ssv)
                isWatchingAd = false
                if watched, RewardClaimLimiter.shared.record(.homeCoins, day: day, userID: Backend.shared.currentUID) {
                    // Flag OFF: local credit. Flag ON: the SSV callback credits
                    // the ledger; the amount shows as pending until confirmed.
                    economy.rewardedAdCompleted(.homeCoins, legacyCoins: EconomyConfig.current.homeRewardedCoins)
                    profile = PlayerProfile.load() ?? PlayerProfile()
                    homeRewardClaimedToday = true
                    if let ssv {
                        // Authoritative: no optimistic "+N COINS!"; "Verifying
                        // reward…" until the server answers (4 states, §9.3).
                        homeRewardEventKey = ssv.eventKey
                        rewardTracker.track(eventKey: ssv.eventKey, stamp: stamp)
                    } else {
                        // Legacy: credited locally just now.
                        showAdReward = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            showAdReward = false
                        }
                    }
                } else if let ssv {
                    rewardTracker.cancelIntent(eventKey: ssv.eventKey)
                }
            }
        } label: {
            HStack(spacing: 10) {
                if isWatchingAd {
                    ProgressView().tint(Color(red: 0.98, green: 0.73, blue: 0.26))
                } else if showAdReward {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(.green)
                    Text("+\(EconomyConfig.current.homeRewardedCoins) COINS!")
                        .font(.system(size: 14, weight: .black))
                        .tracking(1)
                        .foregroundColor(.green)
                } else {
                    Image(systemName: "play.rectangle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
                    Text(homeRewardClaimedToday ? "DAILY AD REWARD CLAIMED" : "WATCH OPTIONAL AD — +\(EconomyConfig.current.homeRewardedCoins) COINS")
                        .font(.system(size: 14, weight: .black))
                        .tracking(1)
                        .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(Color(red: 0.98, green: 0.73, blue: 0.26).opacity(0.08))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color(red: 0.98, green: 0.73, blue: 0.26).opacity(0.2)))
            .cornerRadius(16)
        }
        .disabled(isWatchingAd || showAdReward || homeRewardClaimedToday)
    }

    private func quickActionBadgeButton(icon: String, label: String, color: Color, badge: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 4) {
                    Image(systemName: icon).font(.system(size: 16))
                    Text(label).font(.system(size: 8, weight: .black)).tracking(0.5)
                }
                .foregroundColor(color)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(color.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(color.opacity(0.25)))
                .cornerRadius(14)

                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 9, weight: .black))
                        .foregroundColor(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color(red: 0.95, green: 0.24, blue: 0.37))
                        .clipShape(Capsule())
                        .offset(x: -4, y: 4)
                }
            }
        }
    }

    private func secondaryButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 20))
                Text(label).font(.system(size: 10, weight: .black)).tracking(1)
            }
            .foregroundColor(.white.opacity(0.7))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(Color.white.opacity(0.05))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.10)))
            .cornerRadius(16)
        }
    }

    // MARK: - Home badge listeners
    private func startBadgeListeners() {
        stopBadgeListeners()
        recomputeActionableBadgeCount()

        incomingReqListener = Backend.shared.listenIncomingFriendRequests { requests in
            incomingRequestsRaw = requests
            recomputeActionableBadgeCount()
        }
        incomingInviteListener = Backend.shared.listenIncomingDuelInvitations { invites in
            incomingDuelInvitesRaw = invites
            recomputeActionableBadgeCount()
        }
        outgoingInviteListener = Backend.shared.listenOutgoingDuelInvitations { invites in
            outgoingDuelInvitesRaw = invites
            recomputeActionableBadgeCount()
        }
    }

    private func stopBadgeListeners() {
        badgeRefreshTask?.cancel()
        badgeRefreshTask = nil

        Backend.shared.removeListener(incomingReqListener)
        Backend.shared.removeListener(incomingInviteListener)
        Backend.shared.removeListener(outgoingInviteListener)
        incomingReqListener = nil
        incomingInviteListener = nil
        outgoingInviteListener = nil

        incomingRequestsRaw = []
        incomingDuelInvitesRaw = []
        outgoingDuelInvitesRaw = []
        pendingFriendRequests = 0
        pendingDuelInvitations = 0
    }

    private func recomputeActionableBadgeCount() {
        badgeRefreshTask?.cancel()
        let incomingRequests = incomingRequestsRaw
        let incomingDuels = incomingDuelInvitesRaw
        let outgoingDuels = outgoingDuelInvitesRaw

        badgeRefreshTask = Task {
            let counts = await Backend.shared.loadActionablePendingCounts(
                incomingFriendRequests: incomingRequests,
                incomingDuelInvitations: incomingDuels,
                outgoingDuelInvitations: outgoingDuels
            )
            guard !Task.isCancelled else { return }
            pendingFriendRequests = counts.friendRequests
            pendingDuelInvitations = counts.duelInvitations
        }
    }
}

// MARK: - Update notice (minSupportedBuild, UX only)

/// "Update required" screen. Gameplay is never blocked: the player can close it
/// and keep playing. The App Store link opens PerfectTap's page.
struct AppUpdateNoticeView: View {
    let requirement: AppUpdateRequirement
    let onDismiss: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "arrow.down.app.fill")
                    .font(.system(size: 52))
                    .foregroundColor(Color(red: 0.22, green: 0.82, blue: 0.98))
                    .accessibilityHidden(true)
                Text(requirement.title)
                    .font(.title2.weight(.black))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text(requirement.message)
                    .font(.body)
                    .foregroundColor(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    openURL(AppUpdateRequirement.appStoreURL)
                } label: {
                    Text("Update on the App Store")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(Color(red: 0.98, green: 0.73, blue: 0.26))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .accessibilityHint("Opens PerfectTap in the App Store")
                Button("Keep playing", action: onDismiss)
                    .font(.headline)
                    .foregroundColor(.white.opacity(0.8))
                    .frame(minHeight: 44)
            }
            .padding(24)
        }
        .background(Color(red: 0.039, green: 0.039, blue: 0.059).ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("appUpdateNotice")
    }
}
