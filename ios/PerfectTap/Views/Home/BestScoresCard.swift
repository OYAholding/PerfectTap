import SwiftUI

/// Last mode the player finished a scored round in (device-local UI hint).
enum LastPlayedMode {
    private static let key = "perfecttap_last_played_mode"

    static func record(_ mode: GameMode) {
        guard !mode.bestScoreKey.isEmpty else { return }
        UserDefaults.standard.set(mode.rawValue, forKey: key)
    }

    static var current: GameMode {
        if let raw = UserDefaults.standard.string(forKey: key), let mode = GameMode(rawValue: raw),
           !mode.bestScoreKey.isEmpty {
            return mode
        }
        return .classic
    }
}

extension BestSource {
    var label: String {
        switch self {
        case .verified: return "Verified"
        case .firebase: return "Firebase era"
        case .unverified: return "Not verified"
        }
    }

    var symbol: String {
        switch self {
        case .verified: return "checkmark.seal.fill"
        case .firebase: return "clock.arrow.circlepath"
        case .unverified: return "iphone"
        }
    }
}

/// Home badge: the Best of the last played mode, with its mode and provenance.
struct HomeBestBadge: View {
    let mode: GameMode
    let best: DisplayedBest
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                ArtImage(.crownBest, size: 16) { Image(systemName: "trophy.fill").font(.system(size: 12)).foregroundColor(.yellow) }
                Text("Best · \(mode.displayName.uppercased()) ").foregroundColor(.white.opacity(0.6))
                    + Text("\(best.score)").fontWeight(.bold).foregroundColor(.white)
                Image(systemName: best.source.symbol)
                    .font(.system(size: 10))
                    .foregroundColor(best.source == .verified ? .green : .white.opacity(0.5))
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color.white.opacity(0.05))
            .overlay(Capsule().stroke(Color.white.opacity(0.10)))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Best score in \(mode.displayName): \(best.score), \(best.source.label). Shows all your bests.")
    }
}

/// Every best, per mode and per layer: All-Time (with provenance), Season,
/// Weekly, Multiplayer and Last Score. Values come from the server's
/// get_my_bests plus this device's copy; nothing is computed from counters.
struct BestScoresCard: View {
    let profile: PlayerProfile
    let bests: PlayerBests?
    @Environment(\.dismiss) private var dismiss

    private var modes: [GameMode] {
        GameMode.selectableModes.filter { !$0.bestScoreKey.isEmpty }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row("Multiplayer best", bests?.multiplayerBest.map(String.init) ?? "—",
                        note: "Verified duels")
                    row("Last score", (bests?.lastScore ?? profile.scoreHistory.first?.score).map(String.init) ?? "—")
                }
                ForEach(modes, id: \.self) { mode in
                    let key = mode.bestScoreKey
                    let allTime = BestResolver.resolve(key: key, local: profile.bestScore(for: mode), bests: bests)
                    Section(mode.displayName) {
                        row("All-time best", allTime.map { "\($0.score)" } ?? "—", note: allTime?.source.label)
                        row("Season best", bests?.season[key].map(String.init) ?? "—", note: bests?.seasonId)
                        row("Weekly best", bests?.week[key].map(String.init) ?? "—", note: bests?.weekId)
                        if let legacy = bests?.legacy[key], legacy > 0, legacy != allTime?.score {
                            row("Firebase-era best", "\(legacy)", note: "History")
                        }
                    }
                }
                Section {
                    Text("Verified scores come from games checked by the server. Season and weekly bests count verified games from PerfectTap 1.2.0 on. Scores from the earlier Firebase version are shown as history and never count on leaderboards.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Your bests")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func row(_ title: String, _ value: String, note: String? = nil) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let note { Text(note).font(.caption).foregroundColor(.secondary) }
            }
            Spacer()
            Text(value).fontWeight(.semibold).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

/// Shown when the server refused profile saves (e.g. after a lost session the
/// old username belongs to the previous account). Progress is not lost on the
/// device, but it is not reaching the server either.
struct ProfileSyncBanner: View {
    @ObservedObject var monitor = ProfileSyncMonitor.shared
    let onOpenSettings: () -> Void

    var body: some View {
        if monitor.needsAttention {
            Button(action: onOpenSettings) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.icloud.fill").foregroundColor(.orange)
                    Text("Your progress isn't syncing. Sign in with Apple in Settings to keep it safe.")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(Color.orange.opacity(0.18))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Your progress isn't syncing. Opens Settings.")
        }
    }
}

/// App-wide alert for a purchase whose StoreKit environment does not match the
/// signed-in account (kept for support, never credited here).
/// 1.2.1 (plan §10): waits while gameplay is protected and appears afterwards;
/// if a round starts while it is up, it is hidden and comes back after the round.
/// F-W2-13 (native by design, text and purchase logic unchanged): it also waits
/// while the app is busy (purchase flow, tutorial, sheets) and while the
/// PresentationHost shows a modal or celebration, so it never co-shows with
/// one. It is deduplicated per transaction and account by
/// `PurchaseEnvironmentNotice.markMismatch` (on disk), which is the only
/// place that raises it.
struct PurchaseEnvironmentAlert: ViewModifier {
    @ObservedObject private var notice = PurchaseEnvironmentNotice.shared
    @ObservedObject private var safety = GameplaySafety.shared
    @ObservedObject private var center = PresentationCenter.shared

    /// Pure gate (unit-tested): the alert may be on screen now.
    static func mayShow(pending: Bool, isProtected: Bool, isBusy: Bool,
                        hostKind: PresentationKind?) -> Bool {
        guard pending, !isProtected, !isBusy else { return false }
        switch hostKind {
        case .modal?, .celebration?: return false
        case .toast?, .banner?, .actionCard?, nil: return true
        }
    }

    @MainActor private var gateOpen: Bool {
        Self.mayShow(pending: notice.isPresented, isProtected: safety.isProtected,
                     isBusy: safety.isBusy, hostKind: center.current?.request.kind)
    }

    @MainActor private var isPresented: Binding<Bool> {
        Binding(
            get: { gateOpen },
            // Only a user dismissal (not the gate hiding it) clears the notice.
            set: { if !$0 && gateOpen { notice.isPresented = false } })
    }

    func body(content: Content) -> some View {
        content.alert("Purchase not added", isPresented: isPresented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(PurchaseEnvironmentNotice.message)
        }
    }
}
