import SwiftUI

// MARK: - ReviveModal (shown when player runs out of lives)
// Wired to AdManager:
// - if ad inventory is unavailable, no rewarded revive is granted
// - an ad closed before the reward does NOT revive (it used to)
// Duels never show this modal (GameViewModel disables revive for duel runs).
// Limit: 1 revive per game session (handled by GameViewModel.hasUsedReviveRef).
// Daily placement cap is checked against a server-verified day.
struct ReviveModalView: View {
    let mode: GameMode
    let onRevive: () -> Void
    let onDecline: () -> Void

    @State private var isLoadingAd = false
    @State private var adUnavailableMessage: String? = nil
    var body: some View {
        ZStack {
            Color.black.opacity(0.7).ignoresSafeArea()

            VStack(spacing: 24) {
                if ReviveHeart.isShown {
                    ReviveHeart()
                } else {
                    Text("💀")
                        .font(.system(size: 64))
                }

                VStack(spacing: 8) {
                    Text("CONTINUE?")
                        .font(.system(size: 24, weight: .black))
                        .tracking(3)
                        .foregroundColor(.white)

                    Text(reviveDescription)
                        .font(.system(size: 14))
                        .multilineTextAlignment(.center)
                        .foregroundColor(.white.opacity(0.5))
                        .padding(.horizontal)
                }

                VStack(spacing: 12) {
                    // Main revive button
                    Button {
                        attemptRevive()
                    } label: {
                        HStack(spacing: 8) {
                            if isLoadingAd {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: "play.rectangle.fill")
                                    .font(.system(size: 16))
                                Text("WATCH OPTIONAL AD TO CONTINUE")
                                    .font(.system(size: 15, weight: .black))
                                    .tracking(1)
                            }
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                        .background(
                            LinearGradient(
                                colors: [Color(red: 0.59, green: 0.28, blue: 0.98), Color(red: 0.18, green: 0.78, blue: 0.97)],
                                startPoint: .leading, endPoint: .trailing
                            )
                        )
                        .cornerRadius(16)
                    }
                    .disabled(isLoadingAd)

                    if let message = adUnavailableMessage {
                        Text(message)
                            .font(.system(size: 12))
                            .foregroundColor(.orange.opacity(0.85))
                            .multilineTextAlignment(.center)
                    }

                    Button(action: onDecline) {
                        Text("Give Up")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white.opacity(0.4))
                    }
                    .disabled(isLoadingAd)
                }
            }
            .padding(32)
            .background(
                RoundedRectangle(cornerRadius: 28)
                    .fill(Color(red: 0.08, green: 0.08, blue: 0.12))
                    .overlay(RoundedRectangle(cornerRadius: 28).stroke(Color.white.opacity(0.08)))
            )
            .padding(32)
        }
    }

    private func attemptRevive() {
        isLoadingAd = true
        adUnavailableMessage = nil

        Task {
            let verification = await Backend.shared.authoritativeDayVerification(forceRefresh: true)
            guard let day = verification.dayKey else {
                isLoadingAd = false
                adUnavailableMessage = "Connect to verify today's optional reward limit."
                return
            }
            guard RewardClaimLimiter.shared.canClaim(.revive, day: day, userID: Backend.shared.currentUID) else {
                isLoadingAd = false
                adUnavailableMessage = "Today's revive rewards have been used."
                return
            }
            guard AdManager.shared.isAdReady(for: .reviveReward) else {
                isLoadingAd = false
                adUnavailableMessage = "No optional ad is available right now."
                return
            }
            // Revive grants no coins; with the authoritative economy the claim is
            // recorded server side through AdMob SSV (cap 3/day).
            let claimIndex = RewardClaimLimiter.shared.nextClaimIndex(
                for: .revive, day: day, userID: Backend.shared.currentUID)
            let ssv = EconomyManager.shared.service.rewardedVerification(
                for: .revive, claimIndex: claimIndex, referenceEventKey: nil)
            let watched = await AdManager.shared.showRewardedAd(placement: .reviveReward, verification: ssv)
            isLoadingAd = false

            if watched {
                if RewardClaimLimiter.shared.record(.revive, day: day, userID: Backend.shared.currentUID) {
                    onRevive()
                }
            } else {
                // Closed early or failed mid-flow: no reward. The modal stays so
                // the player can try again or give up.
                adUnavailableMessage = "The ad didn't finish, so no revive this time."
            }
        }
    }

    private var reviveDescription: String {
        switch mode {
        case .rush: return "Restore lives and keep rushing. No time bonus."
        default:
            let lives = mode.initialLives ?? 3
            return "Restore \(lives) lives and keep your score."
        }
    }
}

// MARK: - Revive heart (PREVIEW ONLY until the owner approves this screen, O4)

/// Red heart with a gentle heartbeat, in the place of the skull. Same height as
/// the skull, so no button moves. Art approval (O3) alone does not turn it on:
/// `isScreenApproved` changes only with the owner's separate approval of the
/// game screen. Previews use `-PTUITestReviveHeart` (DEBUG, offline backend).
struct ReviveHeart: View {
    static let isScreenApproved = false

    static var isShown: Bool { isShown(hasArt: ArtResolver.imageName(.reviveSecondChance) != nil) }

    static func isShown(hasArt: Bool, arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        guard hasArt else { return false }
        #if DEBUG
        if arguments.contains("-PTUITestOfflineBackend"), arguments.contains("-PTUITestReviveHeart") { return true }
        #endif
        return isScreenApproved
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.effectsLevel) private var effects
    @State private var arrived = false
    @State private var beating = false

    private var animates: Bool { effects.animatesFeedback && !reduceMotion }

    var body: some View {
        ArtImage(.reviveSecondChance, size: 76, decorative: true) { EmptyView() }
            .scaleEffect(beating ? 1.07 : 1)
            .shadow(color: .red.opacity(effects.showsGlow ? (beating ? 0.6 : 0.25) : 0), radius: beating ? 18 : 10)
            .scaleEffect(arrived || !animates ? 1 : 0.7)
            .opacity(arrived || !animates ? 1 : 0)
            .onAppear {
                guard animates else { return }
                withAnimation(.spring(response: 0.5, dampingFraction: 0.65)) { arrived = true }
                withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true).delay(0.5)) { beating = true }
            }
    }
}
