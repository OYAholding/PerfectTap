import SwiftUI

// MARK: - Game Over progress (PerfectTap 1.2.1, V3 §1 Game Over gap, §10)
//
// Shows the quest, challenge and season progress that GameViewModel already
// computed and persisted when the round ended (GameViewModel.swift ~797-830).
// READ-ONLY consumption: nothing is recomputed here and GameViewModel / the
// finish path are unchanged (C-21: `roundEndToGameOver` < 150 ms). The
// section loads lazily, after the Game Over screen has appeared, from the
// stored profile and quests. "This round" deltas come from a small per-account
// snapshot taken at the previous Game Over (challenges and season XP only
// change at the end of a round).

struct GameOverProgressSnapshot: Codable, Equatable {
    var seasonXP: Int
    var completedChallenges: [String]
    var questDay: String
    var completedQuestIDs: [String]
}

struct GameOverProgressSummary: Equatable {
    struct QuestLine: Equatable, Identifiable {
        let id: String
        let title: String
        let progress: Int
        let goal: Int
        let completed: Bool
        let completedThisRound: Bool
    }

    var quests: [QuestLine]
    /// Challenge completed in this round (title), when known.
    var completedChallenge: String?
    /// Challenge still in progress (title).
    var activeChallenge: String?
    var seasonTier: Int
    var seasonXPInTier: Int
    var seasonXPPerTier: Int
    var seasonMaxed: Bool
    /// Season XP gained since the previous Game Over (nil on the first one).
    var seasonXPGained: Int?

    var isEmpty: Bool { quests.isEmpty && completedChallenge == nil && activeChallenge == nil && seasonXPGained == nil }

    /// Pure: what to show from the stored state and the previous snapshot.
    static func make(profile: PlayerProfile, quests: [DailyQuest], questDay: String,
                     previous: GameOverProgressSnapshot?,
                     challengeTitle: (String) -> String?) -> GameOverProgressSummary {
        let sameDay = previous?.questDay == questDay
        let doneBefore = Set(sameDay ? previous?.completedQuestIDs ?? [] : [])
        let lines = quests.map { quest in
            QuestLine(id: quest.id, title: quest.title, progress: min(quest.progress, quest.goal), goal: quest.goal,
                      completed: quest.completed,
                      completedThisRound: previous != nil && quest.completed && !doneBefore.contains(quest.id))
        }
        var completedChallenge: String?
        if let previous {
            let newlyCompleted = profile.completedChallenges.filter { !previous.completedChallenges.contains($0) }
            completedChallenge = newlyCompleted.last.flatMap(challengeTitle)
        }
        let active = profile.activeChallenge.isEmpty ? nil : challengeTitle(profile.activeChallenge)
        let perTier = max(1, GameConfig.seasonXPPerTier)
        let maxed = profile.seasonTier >= GameConfig.seasonMaxTiers
        let gained = previous.map { max(0, profile.seasonXP - $0.seasonXP) }
        return GameOverProgressSummary(
            quests: lines, completedChallenge: completedChallenge, activeChallenge: active,
            seasonTier: profile.seasonTier, seasonXPInTier: maxed ? perTier : profile.seasonXP % perTier,
            seasonXPPerTier: perTier, seasonMaxed: maxed, seasonXPGained: gained)
    }
}

/// Per-account snapshot of the progress shown at the last Game Over.
enum GameOverProgressStore {
    private static let prefix = "pt_gameover_progress_v1."

    static func load(accountID: String?, defaults: UserDefaults = .standard) -> GameOverProgressSnapshot? {
        guard let key = key(accountID), let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(GameOverProgressSnapshot.self, from: data)
    }

    static func save(_ snapshot: GameOverProgressSnapshot, accountID: String?, defaults: UserDefaults = .standard) {
        guard let key = key(accountID), let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: key)
    }

    private static func key(_ accountID: String?) -> String? {
        AccountSession.normalize(accountID).map { prefix + $0 }
    }
}

struct GameOverProgressSection: View {
    @State private var summary: GameOverProgressSummary?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let summary, !summary.isEmpty {
                content(summary)
                    .transition(.opacity)
            }
        }
        .task {
            // After the screen appeared: never on the round-end → Game Over path.
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            let loaded = Self.loadSummary()
            if reduceMotion { summary = loaded } else { withAnimation(.easeOut(duration: 0.25)) { summary = loaded } }
        }
    }

    @MainActor
    static func loadSummary() -> GameOverProgressSummary {
        let account = Backend.shared.currentUID
        let profile = PlayerProfile.load() ?? PlayerProfile()
        let quests = DailyQuest.loadSaved() ?? []
        let day = EconomyDates.utcDay()
        let previous = GameOverProgressStore.load(accountID: account)
        let summary = GameOverProgressSummary.make(
            profile: profile, quests: quests, questDay: day, previous: previous,
            challengeTitle: { id in Challenge.all.first { $0.id == id }?.title })
        GameOverProgressStore.save(GameOverProgressSnapshot(
            seasonXP: profile.seasonXP, completedChallenges: profile.completedChallenges, questDay: day,
            completedQuestIDs: quests.filter(\.completed).map(\.id)), accountID: account)
        return summary
    }

    private func content(_ summary: GameOverProgressSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("PROGRESS")
                .font(.system(size: 11, weight: .black))
                .tracking(2)
                .foregroundColor(.white.opacity(0.5))
                .accessibilityAddTraits(.isHeader)

            if let title = summary.completedChallenge {
                row(icon: "flag.checkered", text: "Challenge complete: \(title)", accent: true)
            } else if let title = summary.activeChallenge {
                row(icon: "flag.fill", text: "Challenge in progress: \(title)", accent: false)
            }

            ForEach(summary.quests) { quest in
                row(icon: quest.completed ? "checkmark.circle.fill" : "circle",
                    text: quest.completedThisRound ? "Quest complete: \(quest.title)"
                                                   : "\(quest.title) \(quest.progress)/\(quest.goal)",
                    accent: quest.completedThisRound)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(summary.seasonMaxed ? "Season tier \(summary.seasonTier) (max)" : "Season tier \(summary.seasonTier)")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white.opacity(0.75))
                    Spacer()
                    if let gained = summary.seasonXPGained, gained > 0 {
                        Text("+\(gained) season XP")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Color(red: 0.22, green: 0.82, blue: 0.98))
                    }
                }
                ProgressView(value: Double(summary.seasonXPInTier), total: Double(summary.seasonXPPerTier))
                    .tint(Color(red: 0.22, green: 0.82, blue: 0.98))
                    .accessibilityLabel("Season tier progress")
                    .accessibilityValue("\(summary.seasonXPInTier) of \(summary.seasonXPPerTier) XP")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20)
                .fill(Color.white.opacity(0.04))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.white.opacity(0.08)))
        )
        .accessibilityElement(children: .contain)
    }

    private func row(icon: String, text: String, accent: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundColor(accent ? Color(red: 0.29, green: 0.86, blue: 0.50) : .white.opacity(0.4))
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 13, weight: accent ? .bold : .medium))
                .foregroundColor(.white.opacity(accent ? 0.9 : 0.65))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}
