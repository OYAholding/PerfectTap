import Combine
import SwiftUI

// MARK: - 1.2.1 push: NOTIFICATIONS section (GameSettingsView, flag on only)
//
// Push is OFF until the player turns it on here; the iOS permission prompt
// appears only after that tap. Categories are per account (server, default
// off); "Show names on Lock Screen" is per device (default off).

/// What the main switch may show. Pure, unit-tested.
enum PushToggleState: Equatable {
    /// iOS permission not known yet: no switch position is drawn (never a guess).
    case checking
    case on, off

    /// - requested: the change the player just asked for, while it is running.
    ///   Off shows at once (releasing the binding may take seconds); on waits
    ///   for the iOS permission answer.
    static func resolve(optedIn: Bool, systemAuthorized: Bool?, requested: Bool?) -> PushToggleState {
        if let requested { return requested ? .checking : .off }
        guard optedIn else { return .off }
        guard let systemAuthorized else { return .checking }
        return systemAuthorized ? .on : .off
    }
}

@MainActor
final class PushSettingsModel: ObservableObject {
    @Published var preferences = PushPreferences.off
    /// Running switch change (PushToggleState.resolve), nil when idle.
    @Published private var requested: Bool?
    @Published var message: String?

    private let registrar: PushRegistrar
    private var registrarChanges: AnyCancellable?

    init(registrar: PushRegistrar = .shared) {
        self.registrar = registrar
        // The binding arrives after opt-in (APNs token → server): re-render, so
        // "Show names on Lock Screen" becomes available without leaving Settings.
        registrarChanges = registrar.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    static let blockedInIOSMessage = "Notifications are off for PerfectTap in iOS Settings."

    var isBusy: Bool { requested != nil }
    var toggle: PushToggleState {
        .resolve(optedIn: registrar.isOptedIn, systemAuthorized: registrar.isSystemAuthorized, requested: requested)
    }
    /// On here AND confirmed allowed by iOS.
    var isOptedIn: Bool { toggle == .on }
    var canSetNames: Bool { isOptedIn && registrar.bindingID(for: AccountSession.shared.currentAccountID) != nil }

    /// Settings appeared or the app became active: re-check iOS permission.
    /// Display only: the opt-in and the server binding are left untouched.
    func refresh() async {
        guard registrar.isOptedIn else { return }
        let authorized = await registrar.refreshAuthorization()
        if !authorized {
            message = Self.blockedInIOSMessage
        } else if message == Self.blockedInIOSMessage {
            message = nil
        }
    }

    func load() async {
        await refresh()
        guard isOptedIn else { return }
        if let p = try? await registrar.loadPreferences() { preferences = p }
    }

    func setEnabled(_ on: Bool) async {
        guard requested == nil else { return }
        requested = on
        message = nil
        if on {
            let granted = await registrar.optIn()
            requested = nil
            guard granted else {
                message = Self.blockedInIOSMessage
                return
            }
            await load()
        } else {
            await registrar.optOut()
            requested = nil
        }
    }

    func save(_ updated: PushPreferences) async {
        var confirmed = preferences   // what the server is known to hold
        preferences = updated
        do {
            if updated.lockScreenNames != confirmed.lockScreenNames {
                // false = the server has no such binding any more: not saved.
                guard try await registrar.setLockScreenNames(updated.lockScreenNames) else {
                    throw PushBackendError.invalidResponse
                }
                confirmed.lockScreenNames = updated.lockScreenNames
            }
            if updated != confirmed { preferences = try await registrar.savePreferences(updated) }
            message = nil
        } catch {
            preferences = confirmed
            message = "Could not save. Check your connection and try again."
        }
    }
}

struct PushSettingsSection: View {
    @StateObject private var model = PushSettingsModel()
    @Environment(\.scenePhase) private var scenePhase

    private let accent = Color(red: 0.59, green: 0.28, blue: 0.98)

    var body: some View {
        VStack(spacing: 0) {
            row("Push Notifications", icon: "bell.fill", isOn: Binding(
                get: { model.isOptedIn },
                set: { on in Task { await model.setEnabled(on) } }),
                isKnown: model.toggle != .checking)
                .disabled(model.isBusy || model.toggle == .checking)
                .accessibilityIdentifier("settings.push.enabled")

            if model.isOptedIn {
                divider
                category("Friend requests", icon: "person.badge.plus", \.friendRequests)
                divider
                category("Duel invitations", icon: "bolt.fill", \.duelInvites)
                divider
                category("Invitation accepted", icon: "checkmark.circle.fill", \.inviteAccepted)
                divider
                category("Rematch requests", icon: "arrow.triangle.2.circlepath", \.rematch)
                divider
                category("Show names on Lock Screen", icon: "lock.fill", \.lockScreenNames)
                    .disabled(!model.canSetNames)
                Text("Off: notifications say only \"New friend request\" or \"You have a new duel invitation\". "
                     + "On: the sender's username appears on this device's Lock Screen. Usernames are chosen by "
                     + "other players. If you sign out while offline, names can keep appearing on this device "
                     + "until the app is next opened online with that account signed in (at most 30 days).")
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            }
            if let message = model.message {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
        .task { await model.load() }
        .onChange(of: scenePhase) { phase in
            // Back from iOS Settings: reflect a permission change at once.
            if phase == .active { Task { await model.load() } }
        }
    }

    private var divider: some View { Divider().background(Color.white.opacity(0.06)) }

    private func category(_ label: String, icon: String, _ key: WritableKeyPath<PushPreferences, Bool>) -> some View {
        row(label, icon: icon, isOn: Binding(
            get: { model.preferences[keyPath: key] },
            set: { value in
                var updated = model.preferences
                updated[keyPath: key] = value
                Task { await model.save(updated) }
            }))
    }

    private func row(_ label: String, icon: String, isOn: Binding<Bool>, isKnown: Bool = true) -> some View {
        HStack {
            Image(systemName: icon).font(.body).foregroundColor(accent).frame(minWidth: 28)
                .accessibilityHidden(true)
            Text(label).font(.subheadline.weight(.medium)).foregroundColor(.white)
            Spacer()
            // Unknown: keep the switch's space but draw no position.
            Toggle(label, isOn: isOn).labelsHidden().tint(accent)
                .opacity(isKnown ? 1 : 0)
                .accessibilityHidden(!isKnown)
                .animation(nil, value: isKnown)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }
}
