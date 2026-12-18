import SwiftUI

// MARK: - DuelResultsView
struct DuelResultsView: View {
    @EnvironmentObject var router: AppRouter
    @State private var duel: Duel? = nil
    @State private var listener: Any? = nil

    @State private var profile: PlayerProfile = PlayerProfile.load() ?? PlayerProfile()
    @State private var statsRecorded = false
    @State private var submitFailed = false
    @State private var isRetrying = false

    // Rematch / Add Friend (explicit actions only: playing never creates a friendship)
    @State private var isSendingRematch = false
    @State private var rematchSent = false
    @State private var rematchError: String? = nil
    @State private var friendUIDs: Set<String>? = nil
    /// Server view of the opponent (recent players): nil until known. A missing
    /// entry means unavailable (blocked / deleted / other environment): no actions.
    @State private var opponentState: FriendshipState? = nil
    @State private var opponentStateLoaded = false
    @State private var isSendingFriendRequest = false
    @State private var friendRequestMessage: String? = nil
    @State private var friendRequestFailed = false
    /// DuelContext may already be cleared (Home button, app restart); fall back
    /// to the last duel played on this device.
    private var duelId: String { DuelContext.load()?.duelId ?? PendingDuelStore.mostRecentDuelId ?? "" }

    var body: some View {
        ZStack {
            Color(red: 0.039, green: 0.039, blue: 0.059).ignoresSafeArea()

            VStack(spacing: 24) {
                navBar(title: "DUEL RESULTS") { router.popToRoot() }

                if let duel = duel, duel.isComplete {
                    resultContent(duel)
                } else {
                    // Waiting for opponent to finish
                    VStack(spacing: 16) {
                        if submitFailed { submitFailedBanner }
                        ProgressView().tint(Color(red: 0.95, green: 0.24, blue: 0.37)).scaleEffect(1.5)
                        Text("Waiting for opponent to finish…")
                            .font(.system(size: 14)).foregroundColor(.white.opacity(0.5))
                        Text("You can leave — the result is counted when they finish.")
                            .font(.system(size: 12)).foregroundColor(.white.opacity(0.3))
                    }
                    .padding(.top, 60)
                }
                Spacer()
            }
        }
        .navigationBarHidden(true)
        .onAppear {
            guard !duelId.isEmpty else { return }
            refreshSubmitState()
            Task {
                let uids = await Backend.shared.loadFriendUIDs()
                friendUIDs = Set(uids.map { $0.lowercased() })
            }
            Task { await loadOpponentState() }
            listener = Backend.shared.listenDuel(duelId: duelId) { d in
                duel = d
                recordDuelStatsIfNeeded(d)
            }
        }
        .onDisappear {
            Backend.shared.removeDuelListener(listener)
            DuelContext.clear()
        }
    }

    /// Records win/loss/tie exactly once per duel (shared receipt with Home's settlement).
    private func recordDuelStatsIfNeeded(_ duel: Duel?) {
        guard let duel = duel, duel.isComplete, !statsRecorded else { return }
        statsRecorded = true
        if DuelSettlement.recordStatsIfNeeded(duel, uid: profile.uid) {
            profile = PlayerProfile.load() ?? profile
        }
    }

    private func refreshSubmitState() {
        submitFailed = PendingDuelStore.all().contains { $0.duelId == duelId && !$0.submitted }
    }

    private var submitFailedBanner: some View {
        VStack(spacing: 10) {
            Text("Your score hasn't reached the server yet.")
                .font(.system(size: 13)).foregroundColor(.orange.opacity(0.9))
            Button {
                isRetrying = true
                Task {
                    await DuelSettlement.settle()
                    refreshSubmitState()
                    isRetrying = false
                }
            } label: {
                Text(isRetrying ? "RETRYING…" : "RETRY")
                    .font(.system(size: 13, weight: .black)).foregroundColor(.white)
                    .padding(.horizontal, 24).padding(.vertical, 10)
                    .background(Color.white.opacity(0.12)).cornerRadius(10)
            }
            .disabled(isRetrying)
        }
    }

    private func resultContent(_ duel: Duel) -> some View {
        VStack(spacing: 20) {
            let isHost = duel.hostId == profile.uid
            let myScore = isHost ? duel.hostScore : duel.guestScore
            let theirScore = isHost ? duel.guestScore : duel.hostScore
            let myName = isHost ? duel.hostName : (duel.guestName ?? "Opponent")
            let theirName = isHost ? (duel.guestName ?? "Opponent") : duel.hostName
            let myAvatar = isHost ? duel.hostAvatar : duel.guestAvatar
            let theirAvatar = isHost ? duel.guestAvatar : duel.hostAvatar
            let myResult = duel.result(forUID: profile.uid)

            // Result badge
            Group {
                switch myResult {
                case .win:
                    Text("\(ArtText.glyph(.resultVictory, fallback: "🏆", size: 36)) YOU WIN!")
                        .font(.system(size: 32, weight: .black)).tracking(4)
                        .foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26))
                case .loss:
                    Text("\(ArtText.glyph(.resultDefeat, fallback: "😔", size: 32)) You Lose")
                        .font(.system(size: 28, weight: .black)).tracking(3)
                        .foregroundColor(.white.opacity(0.6))
                case .tie:
                    Text("\(ArtText.glyph(.resultDraw, fallback: "🤝", size: 32)) TIE!")
                        .font(.system(size: 28, weight: .black)).tracking(3)
                        .foregroundColor(Color(red: 0.22, green: 0.82, blue: 0.98))
                default:
                    EmptyView()
                }
            }

            // Score comparison
            HStack(spacing: 0) {
                scoreColumn(name: myName, avatar: myAvatar, score: myScore ?? 0, isMe: true, isWinner: myResult == .win, hasWinner: myResult == .win || myResult == .loss)
                Text("VS").font(.system(size: 18, weight: .black)).foregroundColor(.white.opacity(0.3)).padding(.horizontal, 16)
                scoreColumn(name: theirName, avatar: theirAvatar, score: theirScore ?? 0, isMe: false, isWinner: myResult == .loss, hasWinner: myResult == .win || myResult == .loss)
            }
            .padding(24)
            .background(RoundedRectangle(cornerRadius: 24).fill(Color.white.opacity(0.04)).overlay(RoundedRectangle(cornerRadius: 24).stroke(Color.white.opacity(0.08))))
            .padding(.horizontal, 20)

            let opponentUID = Self.opponentUID(in: duel, myUID: profile.uid)

            // Buttons
            VStack(spacing: 12) {
                if opponentUID == nil || SocialActionRules.canRematch(opponentState) {
                    rematchButton(duel: duel, opponentUID: opponentUID, opponentName: theirName)
                } else if opponentStateLoaded {
                    Text("This player isn't available for a rematch.")
                        .font(.system(size: 12)).foregroundColor(.white.opacity(0.5))
                }

                if let opponentUID, opponentState == FriendshipState.none {
                    addFriendButton(opponentUID: opponentUID, opponentName: theirName)
                }

                Button { router.popToRoot() } label: {
                    Text("HOME")
                        .font(.system(size: 14, weight: .semibold)).foregroundColor(.white.opacity(0.5))
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(Color.white.opacity(0.05))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.08)))
                        .cornerRadius(14)
                }
            }
            .padding(.horizontal, 20)
        }
    }

    /// The other participant's uid; nil when the duel never had an opponent.
    static func opponentUID(in duel: Duel, myUID: String) -> String? {
        let me = myUID.lowercased()
        let other = duel.hostId.lowercased() == me ? duel.guestId : duel.hostId
        guard let other, !other.isEmpty, other.lowercased() != me else { return nil }
        return other.lowercased()
    }

    private var rematchGradient: LinearGradient {
        LinearGradient(colors: [Color(red: 0.95, green: 0.24, blue: 0.37), Color(red: 0.98, green: 0.45, blue: 0.10)], startPoint: .leading, endPoint: .trailing)
    }

    private func loadOpponentState() async {
        // The duel may still be loading: wait briefly for the opponent id.
        for _ in 0..<10 where duel == nil { try? await Task.sleep(nanoseconds: 300_000_000) }
        guard let duel, let opponent = Self.opponentUID(in: duel, myUID: profile.uid) else { return }
        guard let recent = await Backend.shared.loadRecentPlayers(limit: 50) else { return }   // unknown: no actions
        opponentState = recent.first { $0.uid == opponent.lowercased() }?.friendshipState
        opponentStateLoaded = true
    }

    @ViewBuilder
    private func rematchButton(duel: Duel, opponentUID: String?, opponentName: String) -> some View {
        if opponentUID == nil {
            // No opponent to invite: fall back to the lobby.
            Button { router.push(.duelLobby) } label: {
                Text("REMATCH")
                    .font(.system(size: 16, weight: .black)).tracking(2)
                    .foregroundColor(.white).frame(maxWidth: .infinity).padding(.vertical, 18)
                    .background(rematchGradient)
                    .cornerRadius(16)
            }
            .accessibilityLabel("Rematch: open the duel lobby")
        } else if rematchSent {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                Text("REMATCH INVITE SENT!")
                    .font(.system(size: 14, weight: .black)).tracking(1)
                    .foregroundColor(.green)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(Color.green.opacity(0.1))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.green.opacity(0.3)))
            .cornerRadius(16)
            .accessibilityElement(children: .combine)
        } else {
            VStack(spacing: 6) {
                Button {
                    Task { await sendRematch(duel) }
                } label: {
                    Group {
                        if isSendingRematch {
                            ProgressView().tint(.white)
                        } else {
                            Text("REMATCH").font(.system(size: 16, weight: .black)).tracking(2)
                        }
                    }
                    .foregroundColor(.white).frame(maxWidth: .infinity).padding(.vertical, 18)
                    .background(rematchGradient)
                    .cornerRadius(16)
                }
                .disabled(isSendingRematch)
                .accessibilityLabel("Send \(opponentName) a rematch invite")
                if let rematchError {
                    Text(rematchError).font(.system(size: 12)).foregroundColor(.red.opacity(0.8))
                        .multilineTextAlignment(.center)
                }
            }
        }
    }

    @ViewBuilder
    private func addFriendButton(opponentUID: String, opponentName: String) -> some View {
        if let message = friendRequestMessage {
            Text(message)
                .font(.system(size: 12))
                .foregroundColor(friendRequestFailed ? .red.opacity(0.8) : Color(red: 0.22, green: 0.82, blue: 0.49))
                .multilineTextAlignment(.center)
        }
        if friendRequestMessage == nil || friendRequestFailed {
            Button {
                Task { await sendFriendRequest(to: opponentUID) }
            } label: {
                HStack(spacing: 8) {
                    if isSendingFriendRequest {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "person.badge.plus").font(.system(size: 14))
                        Text("ADD FRIEND").font(.system(size: 14, weight: .black)).tracking(1)
                    }
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(Color(red: 0.22, green: 0.53, blue: 0.98).opacity(0.85))
                .cornerRadius(14)
            }
            .disabled(isSendingFriendRequest)
            .accessibilityLabel("Add \(opponentName) as a friend")
        }
    }

    private func sendRematch(_ duel: Duel) async {
        isSendingRematch = true; rematchError = nil
        do {
            _ = try await Backend.shared.sendRematch(duelId: duel.id.isEmpty ? duelId : duel.id)
            rematchSent = true
        } catch {
            rematchError = (error as? BackendError)?.errorDescription ?? error.localizedDescription
        }
        isSendingRematch = false
    }

    private func sendFriendRequest(to uid: String) async {
        isSendingFriendRequest = true; friendRequestFailed = false
        do {
            try await Backend.shared.sendFriendRequest(toUID: uid)
            friendRequestMessage = "Friend request sent!"
        } catch {
            friendRequestFailed = true
            friendRequestMessage = (error as? BackendError)?.errorDescription ?? error.localizedDescription
        }
        isSendingFriendRequest = false
    }

    private func scoreColumn(name: String, avatar: String?, score: Int, isMe: Bool, isWinner: Bool, hasWinner: Bool) -> some View {
        VStack(spacing: 6) {
            let emoji = ShopItem.avatarEmoji(for: avatar)
            AvatarView.orLegacy(id: avatar, size: .m) { Text(emoji).font(.system(size: 28)) }
            Text(isMe ? "You" : name)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(isMe ? Color(red: 0.63, green: 0.45, blue: 0.98) : .white.opacity(0.5))
            Text("\(score)")
                .font(.system(size: 40, weight: .black, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.5)   // "1,840" broke onto two lines on iPhone SE
                .foregroundColor(isWinner ? Color(red: 0.98, green: 0.73, blue: 0.26) : .white)
            if hasWinner {   // both columns keep the trophy's space, so the scores stay level
                ArtImage(.trophyGold, size: 20) { Image(systemName: "trophy.fill").font(.system(size: 16)).foregroundColor(Color(red: 0.98, green: 0.73, blue: 0.26)) }
                    .opacity(isWinner ? 1 : 0)
                    .accessibilityHidden(!isWinner)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
