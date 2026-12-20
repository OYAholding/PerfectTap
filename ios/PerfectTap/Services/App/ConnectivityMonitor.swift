import Foundation
import Network
import UIKit

// MARK: - ConnectivityMonitor (PerfectTap 1.2.1: "You're offline" banner)
//
// Watches whether the device has a network path and shows the offline banner
// through PresentationCenter, so the usual rules hold: never during a round, one
// thing at a time, below celebrations and invitations. One banner per loss of
// connection; it leaves by itself, and at once when the connection returns.
//
// It knows only about the device's own connection. A server problem or a Wi-Fi
// network without internet may still look "online" to iOS; those cases keep their
// own messages (for example on the leaderboard).

@MainActor
final class ConnectivityMonitor {

    static let shared = ConnectivityMonitor()

    /// A shorter loss (switching between Wi-Fi and mobile data) is not reported.
    static let settleTime: TimeInterval = 2

    private let center: PresentationCenter
    private let onReconnect: @MainActor () -> Void
    private let settle: @MainActor () async -> Void
    private var monitor: NWPathMonitor?
    private var pending: Task<Void, Never>?
    private var bannerCount = 0
    private var bannerKey: String?
    private(set) var isOnline = true

    init(center: PresentationCenter? = nil,
         onReconnect: (@MainActor () -> Void)? = nil,
         settle: (@MainActor () async -> Void)? = nil) {
        self.center = center ?? .shared
        self.onReconnect = onReconnect ?? { ConnectivityMonitor.syncNow() }
        self.settle = settle ?? { try? await Task.sleep(nanoseconds: UInt64(Self.settleTime * 1_000_000_000)) }
    }

    func start(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard monitor == nil else { return }
        #if DEBUG
        // UI tests never depend on the host's network; one argument simulates a loss.
        if arguments.contains("-PTUITestOfflineBackend") {
            if arguments.contains("-PTUITestNetworkLost") { pathChanged(isOnline: false) }
            return
        }
        #endif
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.pathChanged(isOnline: online) }
        }
        monitor.start(queue: DispatchQueue(label: "perfecttap.connectivity", qos: .utility))
        self.monitor = monitor
    }

    func pathChanged(isOnline online: Bool) {
        guard online != isOnline else { return }
        isOnline = online
        pending?.cancel()
        pending = nil
        if online {
            let reported = bannerKey != nil
            if let bannerKey { center.withdraw(key: bannerKey) }
            bannerKey = nil
            if reported { onReconnect() }
        } else {
            pending = Task { [weak self] in
                await self?.settle()
                guard !Task.isCancelled, let self, !self.isOnline else { return }
                self.showBanner()
            }
        }
    }

    /// Tests: waits until a reported loss has been shown or cancelled.
    func settled() async { await pending?.value }

    /// A record celebration was just queued: the banner leaves and comes back
    /// after it, if the device is still offline.
    func yieldToCelebration() {
        guard let bannerKey, center.isActive(key: bannerKey) else { return }
        center.withdraw(key: bannerKey)
        showBanner()
    }

    private func showBanner() {
        bannerCount += 1
        let key = "offline:\(bannerCount)"   // each loss of connection may be reported
        bannerKey = key
        center.enqueue(PresentationRequest(
            key: key, content: .banner(Self.banner { [weak self] in self?.retry() }),
            stamp: center.currentStamp, priority: .low,
            dwell: UIAccessibility.isVoiceOverRunning ? 20 : 10,
            // Waited behind a round or a sheet: still true when it would appear?
            revalidate: { [weak self] in self?.isOnline == false }))
    }

    private func retry() {
        if isOnline { onReconnect() } else { showBanner() }
    }

    static func banner(retry: @escaping @MainActor () -> Void = {}) -> BannerModel {
        BannerModel(title: "You're offline",
                    message: "Check your connection and try again.",
                    tone: .error,
                    action: PresentationButton(title: "Retry", accessibilityLabel: "Retry connection", action: retry))
    }

    /// The same refreshes the app already runs when it returns to the foreground.
    private static func syncNow() {
        LedgerEconomyService.shared.scheduleFlush(reason: .foreground)
        Task { await EconomyRuntime.shared.refresh() }
        Task { await PushRegistrar.shared.resume() }
    }
}
