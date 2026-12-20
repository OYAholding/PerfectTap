import Combine
import Foundation

// MARK: - PresentationBootstrap (called once from PerfectTapApp)
//
// Connects the 1.2.1 presentation layer to existing app state by OBSERVING it:
//   AuthViewModel.$currentUID              → AccountSession (epoch)
//   AppRouter.$path                        → GameplaySafety (game route)
//   PurchaseManager.$purchaseInProgress    → GameplaySafety (StoreKit sheet + busy)
//   AuthViewModel.$isLinkingApple          → GameplaySafety (SIWA sheet)
// and clears live reward intents on every account switch. Nothing observed here
// is modified.

@MainActor
enum PresentationBootstrap {
    private static var started = false
    private static var subscriptions: Set<AnyCancellable> = []

    static func start(router: AppRouter) {
        guard !started else { return }
        started = true

        let auth = AuthViewModel.shared
        AccountSession.shared.bind(to: auth.$currentUID.eraseToAnyPublisher())
        GameplaySafety.shared.bindAppSources(
            router: router,
            purchaseInProgress: PurchaseManager.shared.$purchaseInProgress.eraseToAnyPublisher(),
            appleSignInInProgress: auth.$isLinkingApple.eraseToAnyPublisher())
        AccountSession.shared.observeSwitches { _ in
            RewardIntentStore.shared.removeAll()
        }.store(in: &subscriptions)
        // Instantiate so it observes safety/session from launch.
        _ = PresentationCenter.shared
        // E1: background IAP credits are presented app-wide (first credit, owner only).
        EconomyPresentationBootstrap.start()
        ConnectivityMonitor.shared.start()
        #if DEBUG
        // UI-test review samples (`-PTUITestPresentationSample`); no-op otherwise.
        PresentationReviewSamples.startIfRequested(router: router)
        // Owner-review screens (`-PTUITestReviewScene`); no-op otherwise.
        ReviewSceneLauncher.startIfRequested(router: router)
        #endif
    }
}
