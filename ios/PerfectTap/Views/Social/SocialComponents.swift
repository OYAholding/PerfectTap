import SwiftUI

// Small building blocks shared by the social screens. They reuse the existing
// Friends styling (row card, black pill buttons, section headers); no new design.

enum SocialStyle {
    static let background = Color(red: 0.039, green: 0.039, blue: 0.059)
    static let purple = Color(red: 0.59, green: 0.28, blue: 0.98)
    static let blue = Color(red: 0.22, green: 0.53, blue: 0.98)
    static let red = Color(red: 0.95, green: 0.24, blue: 0.37)
    static let green = Color(red: 0.22, green: 0.82, blue: 0.49)
    static let gold = Color(red: 0.98, green: 0.73, blue: 0.26)
}

func socialSectionHeader(_ title: String) -> some View {
    HStack {
        Text(title)
            .font(.system(size: 10, weight: .black)).tracking(2)
            .foregroundColor(.white.opacity(0.3))
        Spacer()
    }
    .padding(.top, 8)
}

/// The black capsule button used by the Friends rows (CANCEL / FIGHT / PLAY).
struct SocialPillButton: View {
    let title: String
    var color: Color = Color.white.opacity(0.08)
    var textColor: Color = .white
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 10, weight: .black)).tracking(0.5)
                .foregroundColor(textColor)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(color).cornerRadius(8)
        }
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Non-interactive state label in the same capsule shape (REQUESTED, FRIEND...).
struct SocialStateTag: View {
    let title: String
    var color: Color = .white.opacity(0.45)

    var body: some View {
        Text(title).font(.system(size: 10, weight: .black)).tracking(0.5)
            .foregroundColor(color)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.white.opacity(0.06)).cornerRadius(8)
    }
}

/// Avatar + name + subtitle card used by Recent, Search, Blocked and History rows.
struct SocialPlayerRow<Trailing: View>: View {
    let avatar: String?
    let title: String
    let subtitle: String?
    var dimmed: Bool = false
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 10) {
            AvatarView.orLegacy(id: avatar, size: .s) {   // a dimmed player is not a locked item
                Text(avatar.map { ShopItem.avatarEmoji(for: $0) } ?? "👤").font(.system(size: 24))
            }
                .opacity(dimmed ? 0.5 : 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white.opacity(dimmed ? 0.5 : 1))
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(.system(size: 11)).foregroundColor(.white.opacity(0.4)).lineLimit(2)
                }
            }
            Spacer(minLength: 6)
            trailing()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.04)))
    }
}

/// Trailing friendship control for a player row (Recent / Search).
struct FriendshipControl: View {
    let state: FriendshipState
    let username: String
    let isProcessing: Bool
    let onAdd: () -> Void
    let onAccept: () -> Void

    var body: some View {
        if isProcessing {
            ProgressView().tint(.white)
        } else {
            switch SocialPresentation.friendAction(for: state) {
            case .addFriend:
                SocialPillButton(title: "ADD FRIEND", color: SocialStyle.blue,
                                 accessibilityLabel: "Add \(username) as a friend", action: onAdd)
            case .requested:
                SocialStateTag(title: "REQUESTED")
                    .accessibilityLabel("Friend request sent to \(username)")
            case .accept:
                SocialPillButton(title: "ACCEPT", color: Color.green.opacity(0.8),
                                 accessibilityLabel: "Accept friend request from \(username)", action: onAccept)
            case .friends:
                SocialStateTag(title: "FRIEND", color: SocialStyle.green)
            case .unblock:
                SocialStateTag(title: "BLOCKED", color: .red.opacity(0.6))
            case .unavailable:
                EmptyView()
            }
        }
    }
}

enum SocialDateFormat {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    static func text(_ date: Date?) -> String? {
        date.map { formatter.string(from: $0) }
    }
}
