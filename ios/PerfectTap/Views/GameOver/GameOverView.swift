import SwiftUI

@inline(__always)
private func gameOverAdFlowLog(_ message: @autoclosure () -> String) {
    #if DEBUG
    print("[GameOverAdFlow] \(message())")
    #endif
}

// MARK: - GameOverView (ported from GameOver.jsx)
struct GameOverView: View {
    let result: GameResult
    @EnvironmentObject var router: AppRouter

    @State private var xpBarProgress: Double = 0
    @State private var isWatchingAd = false
    @State private var didDoubleCoins = false
    @State private var doubleCoinsUnavailableToday = false
    /// Blocks double taps on PLAY AGAIN / HOME while the (async) post-game
    /// interstitial check runs — otherwise two GameViews could be pushed.
    @State private var isNavigating = false

    @State private var profile: PlayerProfile = PlayerProfile.load() ?? PlayerProfile()

    @Environment(\.effectsLevel) private var effects
    /// 1.2.1 (§14): Reduce Motion → no XP-bar ease, fades instead of scale/move.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 1.2.1 (E1, §9.3): double-coins verification (authoritative economy only).
    @ObservedObject private var rewardTracker = RewardVerificationTracker.shared
    @State private var doubleCoinsEventKey: UUID? = nil
    /// Cosmetics with a themed Game Over effect (nil = default / none: nothing mounted).
    @State private var gameOverCosmetics: ResolvedCosmetics? = nil
    @State private var gameOverTrigger: CosmeticEffectTrigger? = nil
    /// Opens the personal-best celebration shortly after this screen settles.
    @State private var personalBestTask: Task<Void, Never>? = nil
    @State private var personalBestShown = false

    @MainActor
    private func navigateWithPostGameInterstitial(_ navigation: @escaping () -> Void) {
        guard !isNavigating else { return }
        isNavigating = true
        withdrawPersonalBest()
        gameOverAdFlowLog(
            "navigateWithPostGameInterstitial called: mode=\(result.mode.rawValue), isDuelSession=\(result.isDuelSession)"
        )
        Task { @MainActor in
            let didShowInterstitial = await AdManager.shared.maybeShowPostGameInterstitial(isDuelSession: result.isDuelSession)
            gameOverAdFlowLog("maybeShowPostGameInterstitial returned didShow=\(didShowInterstitial). Executing navigation closure.")
            navigation()
        }
    }

    var body: some View {
        ZStack {
            Color(red: 0.039, green: 0.039, blue: 0.059).ignoresSafeArea()

            // Background glow
            Circle()
                .fill(Color(red: 0.37, green: 0.14, blue: 0.75).opacity(0.08))
                .frame(width: 300, height: 300)
                .blur(radius: 60)
                .offset(y: -100)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 20) {
                    Spacer(minLength: 40)

                    // Title
                    titleSection

                    // Score card
                    scoreCard

                    // XP bar
                    if result.xpEarned > 0 {
                        xpSection
                    }

                    // New achievements
                    if !result.newAchievements.isEmpty {
                        achievementsSection
                    }

                    // Quests, challenge, season (read-only, loaded after appearance)
                    GameOverProgressSection(resultID: result.id.uuidString)

                    // Buttons
                    actionButtons

                    Spacer(minLength: 40)
                }
                .padding(.horizontal, 24)
            }
        }
        // Cosmetic Game Over effect: a one-shot overlay at the top of the screen.
        // Never delays the transition or blocks a button (no hit testing).
        .overlay(alignment: .top) {
            if let gameOverCosmetics {
                CosmeticEffectLayer(resolved: gameOverCosmetics, trigger: gameOverTrigger,
                                    origin: UnitPoint(x: 0.5, y: 0.4))
                    .frame(height: 280)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .navigationBarHidden(true)
        .onAppear {
            PerfRoundEnd.complete()
            prepareGameOverEffect()
            schedulePersonalBest()
            if Perf.probeEnabled { FrameMonitor.shared.context = "gameOver" }
            let target = profile.xp > 0 ? Double(profile.xp) / Double(GameConfig.xpForLevel(profile.level)) : 0
            if reduceMotion {
                xpBarProgress = target
            } else {
                withAnimation(.easeOut(duration: 0.8).delay(0.4)) { xpBarProgress = target }
            }
        }
        .onDisappear { withdrawPersonalBest() }
    }

    /// One celebration per finished round, only for a real record. The short
    /// wait lets the transition finish and the last gameplay taps land first.
    private func schedulePersonalBest() {
        guard personalBestTask == nil, !personalBestShown, !isNavigating,
              var request = PersonalBestPresentation.request(
                for: result, storedBest: profile.bestScore(for: result.mode),
                stamp: AccountSession.shared.stamp) else { return }
        // Runs right before display: a "Play Now" tap on a card shown first may be
        // leaving this screen, and then the pending request is withdrawn unseen.
        request.revalidate = {
            try? await Task.sleep(nanoseconds: 250_000_000)
            return !Task.isCancelled
        }
        personalBestTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            // A rewarded ad is starting: wait, or the ad would cut the celebration.
            while isWatchingAd, !Task.isCancelled { try? await Task.sleep(nanoseconds: 300_000_000) }
            guard !Task.isCancelled else { return }
            personalBestShown = true
            PresentationCenter.shared.enqueue(request)
            ConnectivityMonitor.shared.yieldToCelebration()
        }
    }

    private func withdrawPersonalBest() {
        guard let personalBestTask else { return }
        personalBestTask.cancel()
        self.personalBestTask = nil   // onAppear may schedule it again if it was never shown
        PresentationCenter.shared.withdraw(key: PersonalBestPresentation.key(resultID: result.id))
    }

    /// Arms the equipped Game Over effect once. The default item (style
    /// `.none`) and EffectsLevel.off mount nothing, so the screen is unchanged.
    private func prepareGameOverEffect() {
        guard gameOverCosmetics == nil, effects != .off, !result.endedByQuit else { return }
        let cosmetics = CosmeticLoadoutStore.shared.resolved
        let item = cosmetics.item(for: .gameOverEffect)
        guard !item.isDefault, let style = item.assets.effectStyle,
              style != .none, style != .legacyParticles else { return }
        gameOverCosmetics = cosmetics
        // Fire on the next run-loop turn so the layer is mounted first and sees
        // the trigger as a change (layers react to trigger changes).
        DispatchQueue.main.async {
            gameOverTrigger = CosmeticEffectTrigger(event: .gameOver, sequence: 1)
        }
    }

    // MARK: - Title
    private var titleSection: some View {
        VStack(spacing: 8) {
            Text(titleText)
                .font(.system(size: 13, weight: .bold))
                .tracking(4)
                .foregroundColor(.white.opacity(0.4))

            let storedBest = profile.bestScore(for: result.mode)
            if PersonalBestPresentation.shouldShow(isNewBest: result.isNewBest && result.score > result.previousBest, mode: result.mode, storedBest: storedBest) {
                HStack(spacing: 6) {
                    ArtImage(.crownBest, size: 16) {
                        Image(systemName: "trophy.fill")
                            .foregroundColor(.yellow)
                            .font(.system(size: 12))
                    }
                    Text(PersonalBestPresentation.badgeTitle(mode: result.mode))
                        .font(.system(size: 11, weight: .black))
                        .tracking(2)
                        .foregroundColor(.yellow)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(PersonalBestPresentation.valueText(storedBest))
                        .font(.system(size: 11, weight: .black, design: .monospaced))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Color.yellow.opacity(0.1))
                .overlay(Capsule().stroke(Color.yellow.opacity(0.3)))
                .clipShape(Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(PersonalBestPresentation.accessibilityLabel(mode: result.mode, storedBest: storedBest))
                .accessibilityIdentifier("gameOver.personalBest")
                .transition(reduceMotion ? AnyTransition.opacity : .scale.combined(with: .opacity))
            }
        }
    }

    // MARK: - Score card
    private var scoreCard: some View {
        VStack(spacing: 24) {
            if result.mode.trackScore {
                // Big score
                VStack(spacing: 4) {
                    Text("Your Score")
                        .font(.system(size: 11, weight: .medium))
                        .tracking(3)
                        .foregroundColor(.white.opacity(0.4))

                    Text("\(result.score)")
                        .font(.system(size: 72, weight: .black, design: .monospaced))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Color(red: 0.63, green: 0.45, blue: 0.98), Color(red: 0.22, green: 0.80, blue: 0.98)],
                                startPoint: .leading, endPoint: .trailing
                            )
                        )
                        .transition(reduceMotion ? AnyTransition.opacity : .move(edge: .bottom).combined(with: .opacity))
                }

                // Stats grid
                HStack(spacing: 12) {
                    if result.mode != .duel {   // duels keep no best score: it would always read 0
                        statCard(icon: "trophy.fill", label: "BEST", value: profile.bestScore(for: result.mode).formatted(), color: .yellow)
                    }
                    statCard(icon: "bolt.fill",  label: "COMBO", value: "×\(result.maxCombo)",                   color: Color(red: 0.22, green: 0.82, blue: 0.98))
                    if result.coinsEarned > 0 {
                        statCard(icon: "dollarsign.circle.fill", label: result.economyEventKey == nil ? "EARNED" : "PENDING", value: "+\(result.coinsEarned)", color: Color(red: 0.98, green: 0.73, blue: 0.26))
                    }
                }
            } else if result.mode == .practice {
                practiceSummary
            } else {
                VStack(spacing: 10) {
                    Text("NO SCORE MODE")
                        .font(.system(size: 18, weight: .black))
                        .tracking(2)
                        .foregroundColor(.white.opacity(0.75))
                    Text("This mode is about the feel of timing, not points.")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.45))
                        .multilineTextAlignment(.center)
                    statCard(icon: "bolt.fill", label: "MAX COMBO", value: "×\(result.maxCombo)", color: Color(red: 0.22, green: 0.82, blue: 0.98))
                }
            }
        }
        .padding(28)
        .background(
            RoundedRectangle(cornerRadius: 28)
                .fill(Color.white.opacity(0.04))
                .overlay(RoundedRectangle(cornerRadius: 28).stroke(Color.white.opacity(0.08)))
        )
    }

    // MARK: - Practice Session summary (game statistics, not a medical measure)
    @ViewBuilder
    private var practiceSummary: some View {
        VStack(spacing: 14) {
            if let m = result.metrics {
                Text("±\(Int(m.sdErrorMs.rounded())) ms")
                    .font(.system(size: 56, weight: .black, design: .monospaced))
                    .foregroundColor(.white)
                Text("TIMING SPREAD (LOWER = MORE CONSISTENT)")
                    .font(.system(size: 9, weight: .bold))
                    .tracking(1.5)
                    .foregroundColor(.white.opacity(0.4))
                HStack(spacing: 12) {
                    statCard(icon: "scope", label: "AVG OFF", value: "\(Int(m.meanAbsErrorMs.rounded())) ms", color: Color(red: 0.22, green: 0.82, blue: 0.98))
                    statCard(icon: "checkmark.circle.fill", label: "HITS", value: "\(Int((m.hitRate * 100).rounded()))%", color: Color(red: 0.29, green: 0.86, blue: 0.50))
                    statCard(icon: "hand.tap.fill", label: "TAPS", value: "\(m.taps)", color: .white.opacity(0.7))
                }
                Text(PracticeSummary.biasText(m.meanSignedErrorMs))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white.opacity(0.6))
            } else {
                Text("No taps recorded this session.")
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.5))
            }
            Button { router.replaceStack(with: [.timingProgress]) } label: {
                Label("SEE YOUR TREND", systemImage: "chart.line.uptrend.xyaxis")
                    .font(.system(size: 12, weight: .black))
                    .tracking(1.5)
                    .foregroundColor(Color(red: 0.36, green: 0.85, blue: 0.90))
            }
            Text(PracticeSummary.disclaimer)
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.35))
                .multilineTextAlignment(.center)
        }
    }

    private func statCard(icon: String, label: String, value: String, color: Color) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundColor(color)
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .tracking(2)
                .foregroundColor(.white.opacity(0.4))
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .monospaced))
                .foregroundColor(.white)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(Color.white.opacity(0.04))
        .cornerRadius(16)
    }

    // MARK: - XP section
    private var xpSection: some View {
        VStack(spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "star.fill")
                        .foregroundColor(Color(red: 0.63, green: 0.45, blue: 0.98))
                        .font(.system(size: 14))
                    Text("Level \(profile.level)")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white.opacity(0.6))
                }
                Spacer()
                Text("+\(result.xpEarned) XP")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Color(red: 0.63, green: 0.45, blue: 0.98))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.05)).frame(height: 8)
                    Capsule()
                        .fill(LinearGradient(
                            colors: [Color(red: 0.59, green: 0.28, blue: 0.98), Color(red: 0.22, green: 0.82, blue: 0.98)],
                            startPoint: .leading, endPoint: .trailing
                        ))
                        .frame(width: geo.size.width * xpBarProgress, height: 8)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.8).delay(0.4), value: xpBarProgress)
                }
            }
            .frame(height: 8)

            if let newLevel = result.leveledUp {
                Text("\(ArtText.glyph(.celebrateLevelUp, fallback: "🎉", size: 16)) LEVEL UP! Level \(newLevel)!")
                    .font(.system(size: 13, weight: .black))
                    .foregroundColor(.yellow)
                    .transition(reduceMotion ? AnyTransition.opacity : .scale.combined(with: .opacity))
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20)
                .fill(Color.white.opacity(0.04))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.white.opacity(0.08)))
        )
    }

    // MARK: - Achievements
    private var achievementsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "medal.fill")
                    .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
                    .font(.system(size: 14))
                Text("NEW ACHIEVEMENT\(result.newAchievements.count > 1 ? "S" : "")!")
                    .font(.system(size: 11, weight: .black))
                    .tracking(2)
                    .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
            }

            ForEach(result.newAchievements) { ach in
                HStack(spacing: 8) {
                    ArtImage(ach.artID, size: 22) { Text(ach.icon).font(.system(size: 18)) }
                    Text(ach.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white.opacity(0.8))
                    Spacer()
                    Text("+\(ach.reward) \(ArtText.glyph(.coinSingle, fallback: "🪙", size: 14))")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20)
                .fill(Color(red: 0.98, green: 0.73, blue: 0.26).opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color(red: 0.98, green: 0.73, blue: 0.26).opacity(0.2)))
        )
    }

    // MARK: - Action buttons
    private var actionButtons: some View {
        VStack(spacing: 12) {
            // Double Coins (watch ad)
            if result.coinsEarned > 0 && !didDoubleCoins && !doubleCoinsUnavailableToday {
                Button {
                    guard !isWatchingAd else { return }
                    isWatchingAd = true
                    Task {
                        let verification = await Backend.shared.authoritativeDayVerification(forceRefresh: true)
                        guard let day = verification.dayKey,
                              RewardClaimLimiter.shared.canClaim(.doubleCoins, day: day, userID: Backend.shared.currentUID) else {
                            isWatchingAd = false
                            doubleCoinsUnavailableToday = true
                            return
                        }
                        let economy = EconomyManager.shared.service
                        let claimIndex = RewardClaimLimiter.shared.nextClaimIndex(
                            for: .doubleCoins, day: day, userID: Backend.shared.currentUID)
                        // SSV grant = the referenced gameplay grant, once (contract).
                        let ssv = economy.rewardedVerification(
                            for: .doubleCoins, claimIndex: claimIndex, referenceEventKey: result.economyEventKey)
                        let stamp = AccountSession.shared.stamp
                        if let ssv { rewardTracker.beginIntent(eventKey: ssv.eventKey, stamp: stamp) }
                        let watched = await AdManager.shared.showRewardedAd(placement: .doubleCoins,
                                                                            verification: ssv)
                        isWatchingAd = false
                        if watched, RewardClaimLimiter.shared.record(.doubleCoins, day: day, userID: Backend.shared.currentUID) {
                            didDoubleCoins = true
                            economy.rewardedAdCompleted(.doubleCoins, legacyCoins: result.coinsEarned)
                            profile = PlayerProfile.load() ?? PlayerProfile()
                            if let ssv {
                                // Authoritative: "Verifying reward…" instead of an optimistic "COINS DOUBLED".
                                doubleCoinsEventKey = ssv.eventKey
                                rewardTracker.track(eventKey: ssv.eventKey, stamp: stamp)
                            }
                        } else if let ssv {
                            rewardTracker.cancelIntent(eventKey: ssv.eventKey)
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isWatchingAd {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "play.rectangle.fill")
                                .font(.system(size: 16))
                            Text("WATCH OPTIONAL AD — DOUBLE COINS (+\(result.coinsEarned))")
                                .font(.system(size: 15, weight: .black))
                                .tracking(1)
                        }
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 0.98, green: 0.65, blue: 0.0), Color(red: 0.98, green: 0.45, blue: 0.0)],
                            startPoint: .leading, endPoint: .trailing
                        )
                    )
                    .cornerRadius(16)
                    .shadow(color: Color(red: 0.98, green: 0.55, blue: 0.0).opacity(0.3), radius: 12)
                }
                .disabled(isWatchingAd)
            } else if didDoubleCoins && rewardTracker.isPending(doubleCoinsEventKey) {
                PTPendingInline()
            } else if didDoubleCoins && doubleCoinsEventKey == nil {
                // Legacy economy: doubled locally just now.
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16))
                    Text("COINS DOUBLED! +\(result.coinsEarned)")
                        .font(.system(size: 14, weight: .bold))
                        .tracking(1)
                }
                .foregroundColor(.green)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(Color.green.opacity(0.08))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.green.opacity(0.2)))
                .cornerRadius(16)
            }

            // Share
            ShareLink(item: "I scored \(result.score) in PerfectTap \(result.mode.displayName) mode! Can you beat it? 🎯") {
                HStack(spacing: 10) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 16))
                    Text("SHARE SCORE")
                        .font(.system(size: 16, weight: .bold))
                        .tracking(1)
                }
                .foregroundColor(.white.opacity(0.7))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(Color.white.opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.10)))
                .cornerRadius(16)
            }

            if result.isDuelSession {
                // Duel session: show results instead of play again
                Button {
                    gameOverAdFlowLog("Button tapped: SEE DUEL RESULTS")
                    navigateWithPostGameInterstitial {
                        gameOverAdFlowLog("Navigation start: SEE DUEL RESULTS")
                        router.replaceStack(with: [.duelResults])
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "person.2.fill")
                            .font(.system(size: 18, weight: .bold))
                        Text("SEE DUEL RESULTS")
                            .font(.system(size: 18, weight: .black))
                            .tracking(2)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 0.95, green: 0.24, blue: 0.37), Color(red: 0.98, green: 0.45, blue: 0.10)],
                            startPoint: .leading, endPoint: .trailing
                        )
                    )
                    .cornerRadius(20)
                    .shadow(color: Color(red: 0.95, green: 0.24, blue: 0.37).opacity(0.3), radius: 20)
                }
            } else {
                Button {
                    gameOverAdFlowLog("Button tapped: PLAY AGAIN")
                    navigateWithPostGameInterstitial {
                        gameOverAdFlowLog("Navigation start: PLAY AGAIN")
                        // One stack replacement — bounded stack, Home not re-mounted in between.
                        DuelContext.clear()
                        router.replaceStack(with: [.game(result.mode)])
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 18, weight: .bold))
                        Text("PLAY AGAIN")
                            .font(.system(size: 18, weight: .black))
                            .tracking(2)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 0.47, green: 0.18, blue: 0.85), Color(red: 0.20, green: 0.55, blue: 0.96)],
                            startPoint: .leading, endPoint: .trailing
                        )
                    )
                    .cornerRadius(20)
                    .shadow(color: Color(red: 0.47, green: 0.18, blue: 0.85).opacity(0.3), radius: 20)
                }
            }

            Button {
                gameOverAdFlowLog("Button tapped: HOME")
                navigateWithPostGameInterstitial {
                    gameOverAdFlowLog("Navigation start: HOME")
                    DuelContext.clear()
                    router.popToRoot()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "house.fill")
                        .font(.system(size: 16))
                    Text("HOME")
                        .font(.system(size: 16, weight: .semibold))
                }
                .foregroundColor(.white.opacity(0.7))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(Color.white.opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.10)))
                .cornerRadius(16)
            }
        }
    }

    // MARK: - Title text per mode
    private var titleText: String {
        switch result.mode {
        case .suddenDeath:   return "DEAD."
        case .comboFrenzy:   return "FRENZY OVER!"
        case .timed:         return "TIME'S UP!"
        case .endless:       return "ENDLESS RUN OVER"
        case .rush:          return "TIME'S UP!"
        case .precision:     return "PRECISION ENDED"
        case .hardcoreCombo: return "COMBO BROKEN!"
        case .mirror:        return "MIRRORED OUT"
        case .invisibleZone: return "REVEALED"
        case .chaos:         return "CHAOS ENDED"
        case .tinyWindow:    return "WINDOW CLOSED"
        case .focus:         return "SESSION COMPLETE"
        case .practice:      return "PRACTICE COMPLETE"
        case .zen:           return "SESSION COMPLETE"
        default:             return "GAME OVER"
        }
    }
}
