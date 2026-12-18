import Foundation

#if DEBUG
// MARK: - PresentationReviewSamples (DEBUG only; compiled out of Release)
//
// Owner-review screenshots of the 1.2.1 popups on the OFFLINE backend, where
// no real invite / reward / error can happen. UI tests launch with
//   -PTUITestOfflineBackend -PTUITestNoAds -PTUITestPresentationSample <name>
// and, once Home is reached (signed in, nothing pushed), ONE sample request is
// enqueued through the normal PresentationCenter (same queue, same rules, same
// views). Buttons do nothing but dismiss. Without the launch argument (and in
// every Release build) this file does nothing.
//
// Samples: invite, playNow, personalBest, collectionComplete, rewardToast, offlineError.

@MainActor
enum PresentationReviewSamples {

    enum Sample: String, CaseIterable {
        case invite, playNow, personalBest, collectionComplete, rewardToast, offlineError
    }

    static let launchArgument = "-PTUITestPresentationSample"

    static func requestedSample(_ arguments: [String] = ProcessInfo.processInfo.arguments) -> Sample? {
        guard arguments.contains("-PTUITestOfflineBackend"),
              let index = arguments.firstIndex(of: launchArgument), index + 1 < arguments.count else { return nil }
        return Sample(rawValue: arguments[index + 1])
    }

    private static var started = false

    static func startIfRequested(router: AppRouter, center: PresentationCenter = .shared) {
        guard !started, let sample = requestedSample() else { return }
        started = true
        Task { @MainActor in
            // Wait for Home: authenticated, nothing pushed (max ~90 s).
            for _ in 0..<180 {
                if AuthViewModel.shared.authState == .authenticated, router.path.isEmpty { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            center.enqueue(request(sample, stamp: center.currentStamp))
        }
    }

    /// Long dwell so a screenshot can be taken; the user can still dismiss.
    private static let reviewDwell: TimeInterval = 120

    static func request(_ sample: Sample, stamp: AccountStamp, now: Date = Date()) -> PresentationRequest {
        let key = "review-sample:\(sample.rawValue):\(UUID().uuidString)"
        switch sample {
        case .invite:
            let name = "Maya"
            let mode = GameMode.classic.displayName
            let card = ActionCardModel(
                eyebrow: "Duel invite", title: name, subtitle: "\(mode) duel",
                avatarID: "avatar_ninja",
                expiry: .init(startsAt: now.addingTimeInterval(-60), expiresAt: now.addingTimeInterval(540)),
                primary: PresentationButton(title: "Accept", accessibilityLabel: "Accept duel from \(name)"),
                secondary: PresentationButton(title: "Decline", role: .secondary,
                                              accessibilityLabel: "Decline duel from \(name)"),
                dismiss: SocialInbox.laterButton(accessibilityLabel: "Later. The invite stays in Friends"),
                accessibilitySummary: "\(name) invited you to a \(mode) duel")
            return PresentationRequest(key: key, content: .actionCard(card), stamp: stamp, priority: .high,
                                       feedback: .invitation, dwell: reviewDwell)
        case .playNow:
            let name = "Maya"
            let card = ActionCardModel(
                eyebrow: "Duel accepted", title: "\(name) accepted",
                subtitle: "\(GameMode.classic.displayName) duel", avatarID: "avatar_wizard", tone: .success,
                expiry: .init(startsAt: now.addingTimeInterval(-60), expiresAt: now.addingTimeInterval(540)),
                primary: PresentationButton(title: "Play Now", accessibilityLabel: "Play duel with \(name) now"),
                secondary: PresentationButton(title: "Later", role: .secondary),
                accessibilitySummary: "\(name) accepted your duel invite. Play Now.")
            return PresentationRequest(key: key, content: .actionCard(card), stamp: stamp, priority: .high,
                                       feedback: .success, dwell: reviewDwell)
        case .personalBest:
            return PresentationRequest(
                key: key, content: .celebration(PersonalBestPresentation.celebration(mode: .classic, storedBest: 4070, previousBest: 3955)),
                stamp: stamp, feedback: .personalBest)
        case .collectionComplete:
            return CollectionCelebration.request(for: CosmeticCatalog.collections[1], stamp: stamp, persistent: false)
        case .rewardToast:
            var request = EconomyNotices.rewardConfirmed(eventKey: UUID(), coins: 50, stamp: stamp)
            request.dwell = reviewDwell
            return request
        case .offlineError:
            let banner = BannerModel(title: "You're offline",
                                     message: "Check your connection and try again.",
                                     tone: .error,
                                     action: PresentationButton(title: "Retry", accessibilityLabel: "Retry connection"))
            return PresentationRequest(key: key, content: .banner(banner), stamp: stamp, priority: .medium,
                                       allowWhileBusy: true)
        }
    }
}
#endif
