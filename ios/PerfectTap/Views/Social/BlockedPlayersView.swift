import SwiftUI

// MARK: - BlockedPlayersView
/// Players the signed-in user blocked (server `get_blocked_players`), with Unblock.
struct BlockedPlayersView: View {
    @EnvironmentObject var router: AppRouter

    @State private var players: [BlockedPlayer] = []
    @State private var isLoaded = false
    @State private var processingUID: String? = nil
    @State private var errorMsg: String? = nil

    var body: some View {
        ZStack {
            SocialStyle.background.ignoresSafeArea()
            VStack(spacing: 0) {
                navBar(title: "BLOCKED") { router.pop() }

                if let err = errorMsg {
                    Text(err).font(.system(size: 12)).foregroundColor(.red.opacity(0.8)).padding(.bottom, 6)
                }

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 8) {
                        Text("Blocked players can't find you, invite you or send you requests.")
                            .font(.system(size: 11)).foregroundColor(.white.opacity(0.3))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 20).padding(.bottom, 8)

                        if !isLoaded {
                            ProgressView().tint(.white).padding(.top, 24)
                        } else if players.isEmpty {
                            ArtImage(.emptyBlocked, size: 96, decorative: true) { EmptyView() }
                            Text("No blocked players")
                                .font(.system(size: 13)).foregroundColor(.white.opacity(0.3))
                                .padding(.top, 24)
                        } else {
                            ForEach(players) { player in
                                SocialPlayerRow(avatar: player.avatar, title: player.username, subtitle: nil) {
                                    if processingUID == player.uid {
                                        ProgressView().tint(.white)
                                    } else {
                                        SocialPillButton(title: "UNBLOCK",
                                                         accessibilityLabel: "Unblock \(player.username)") {
                                            Task { await unblock(player) }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                }
            }
        }
        .navigationBarHidden(true)
        .task { await load() }
    }

    private func load() async {
        // nil = unreachable: keep what is on screen.
        if let list = await Backend.shared.loadBlockedPlayers() {
            players = list
            isLoaded = true
        } else if !isLoaded {
            errorMsg = BackendError.network.errorDescription
            isLoaded = true
        }
    }

    private func unblock(_ player: BlockedPlayer) async {
        processingUID = player.uid; errorMsg = nil
        do {
            try await Backend.shared.unblockPlayer(uid: player.uid)
            players.removeAll { $0.uid == player.uid }
        } catch {
            errorMsg = error.localizedDescription
        }
        processingUID = nil
    }
}
