import SwiftUI
import UserNotifications
import GoogleMobileAds
import FirebaseCore

// MARK: - AppDelegate (Firebase + AdMob initialization)
// Firebase recommends configuring in UIApplicationDelegate.didFinishLaunchingWithOptions
// to ensure all system services are ready before Firebase starts.
class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        FirebaseApp.configure()
        FirebaseService.connectToLocalEmulatorsIfRequested()
        // Ads are NOT started here: ConsentManager (Google UMP + Apple ATT) starts them
        // once the app is active and consent has been handled. See ConsentManager.swift.
        // 1.2.1 push (docs/push/PUSH_1.2.1.md): only with PT_PUSH_ENABLED (YES in Release / Release-IAP, NO in Debug).
        if FeatureFlags.pushEnabled {
            UNUserNotificationCenter.current().delegate = NotificationCenterDelegateAdapter.shared
        }
        return true
    }

    // MARK: 1.2.1 push (inert while FeatureFlags.pushEnabled is NO)

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        guard FeatureFlags.pushEnabled else { return }
        Task { @MainActor in await PushRegistrar.shared.didRegister(deviceToken: deviceToken) }
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        guard FeatureFlags.pushEnabled else { return }
        Task { @MainActor in PushRegistrar.shared.didFailToRegister() }
    }

    /// Silent proof-of-possession challenge (content-available, no alert).
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard FeatureFlags.pushEnabled else { completionHandler(.noData); return }
        Task { @MainActor in
            switch await PushRegistrar.shared.handleSilentPush(userInfo) {
            case .newData: completionHandler(.newData)
            case .noData:  completionHandler(.noData)
            case .failed:  completionHandler(.failed)
            }
        }
    }
}

// MARK: - App Entry Point
@main
struct PerfectTapApp: App {

    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate

    @StateObject private var router = AppRouter()
    @StateObject private var themeManager = ThemeManager()
    @StateObject private var authVM = AuthViewModel.shared
    @StateObject private var duelAutoLaunchCoordinator = DuelAutoLaunchCoordinator()
    // 1.2.1 presentation layer (docs/architecture/PRESENTATION_1.2.1.md).
    @StateObject private var gameplaySafety = GameplaySafety.shared
    @StateObject private var accountSession = AccountSession.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .modifier(PurchaseEnvironmentAlert())
                // Single in-app presentation overlay; draws nothing (and takes no
                // touches) when idle, and never shows while a round is protected.
                .overlay { PresentationHost() }
                .environmentObject(router)
                .environmentObject(themeManager)
                .environmentObject(authVM)
                .environmentObject(duelAutoLaunchCoordinator)
                .environmentObject(gameplaySafety)
                .environmentObject(accountSession)
                .providesEffectsLevel()
                .onAppear { PresentationBootstrap.start(router: router) }
                .preferredColorScheme(.dark)
                .task {
                    FrameMonitor.shared.startIfEnabled()
                    // Load saved timing statistics off the main thread so the
                    // first round end does not read the file.
                    Task.detached(priority: .utility) { _ = SessionMetricsStore.shared.all() }
                    // Warm audio + haptics at launch (audio graph setup now runs
                    // off the main thread) instead of inside the first game's
                    // onAppear, where it cost ~330 ms of main-thread time.
                    SoundEngine.shared.warmUp()
                    HapticsEngine.shared.warmUp()
                }
                .task {
                    // First launch: scenePhase may already be .active, so onChange won't fire.
                    ConsentManager.shared.isPresentationBlocked = { [weak router] in
                        router?.isGameOnStack ?? false
                    }
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    await ConsentManager.shared.gatherConsentIfNeeded()
                }
                .task {
                    // 1.2.1 push: no-op while PT_PUSH_ENABLED is NO.
                    if FeatureFlags.pushEnabled { await PushRegistrar.shared.start() }
                }
                .task(id: authVM.currentUID) {
                    // The catalog can load before sign-in. Transaction handling
                    // waits inside start() for the UUID used as appAccountToken.
                    await PurchaseManager.shared.start()
                }
                .onChange(of: router.isGameOnStack) { gameOnStack in
                    guard !gameOnStack, scenePhase == .active else { return }
                    Task {
                        await ConsentManager.shared.gatherConsentIfNeeded()
                        ConsentManager.shared.refreshTrackingStatus()
                        await PurchaseManager.shared.resume()
                    }
                }
                .onChange(of: scenePhase) { phase in
                    FrameMonitor.shared.setPaused(phase != .active)
                    guard phase == .active else { return }
                    // Never put the consent form / ATT prompt over a running
                    // round: a full-screen cover stopped the game clock (freeze)
                    // and an alert pauses play. Retried when the round is gone.
                    guard !router.isGameOnStack else { return }
                    Task {
                        // ATT can only be shown while active; iPadOS may report "active"
                        // slightly before the window can present, so give it a moment.
                        try? await Task.sleep(nanoseconds: 600_000_000)
                        await ConsentManager.shared.gatherConsentIfNeeded()
                        ConsentManager.shared.refreshTrackingStatus()
                    }
                }
        }
    }
}

// MARK: - Root: handles auth state routing
// No login wall — device-based identity created automatically.
// Player goes straight to username selection on first launch,
// then directly to home on subsequent launches.
struct RootView: View {
    @EnvironmentObject var authVM: AuthViewModel
    @EnvironmentObject var router: AppRouter
    @EnvironmentObject var duelAutoLaunchCoordinator: DuelAutoLaunchCoordinator

    var body: some View {
        switch authVM.authState {
        case .loading:
            splashView

        case .needsUsername:
            SetUsernameView()

        case .authenticated:
            NavigationStack(path: $router.path) {
                HomeView()
                    .navigationDestination(for: AppRoute.self) { route in
                        route.destinationView()
                    }
            }
            .background(DuelAutoLaunchBootstrapView())
            .background(GameRenderWarmupView())
        }
    }

    private var splashView: some View {
        ZStack {
            Color(red: 0.039, green: 0.039, blue: 0.059).ignoresSafeArea()
            VStack(spacing: 12) {
                Image("Logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 80, height: 80)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                Text("PERFECTTAP")
                    .font(.system(size: 24, weight: .black)).tracking(6)
                    .foregroundColor(.white)
                ProgressView().tint(.white.opacity(0.5))
            }
        }
    }
}

/// Renders one invisible tap bar shortly after Home appears, once per launch.
/// The first tap bar render (rasterised glow via drawingGroup + zone graphics)
/// measured ~600–700 ms of main-thread time in the simulator; without this it
/// landed on the first opening of a game screen. Removed after it has drawn.
private struct GameRenderWarmupView: View {
    @EnvironmentObject var themeManager: ThemeManager
    @State private var done = GameRenderWarmupView.hasWarmed
    private static var hasWarmed = false

    var body: some View {
        if !done {
            // The equipped theme: premium skins draw a gradient indicator and a
            // track tint, whose first render otherwise landed in the first
            // countdown (measured 519 ms with Glitch Mode, docs/perf).
            TapBarView(indicatorRelay: IndicatorRelay(), theme: themeManager.current)
                .frame(width: 300)
                .opacity(0.01)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onAppear {
                    GameRenderWarmupView.hasWarmed = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { done = true }
                }
        }
    }
}

private struct DuelAutoLaunchBootstrapView: View {
    @EnvironmentObject var router: AppRouter
    @EnvironmentObject var duelAutoLaunchCoordinator: DuelAutoLaunchCoordinator

    var body: some View {
        Color.clear
            .onAppear {
                duelAutoLaunchCoordinator.start(router: router)
            }
            // Signed in later (e.g. launched offline): retry the listeners.
            // Account switches themselves restart them via AccountSession.
            .onReceive(AuthViewModel.shared.$currentUID) { uid in
                if uid != nil { duelAutoLaunchCoordinator.start(router: router) }
            }
            .onDisappear {
                duelAutoLaunchCoordinator.stop()
            }
    }
}

/// Owns the SocialInbox (1.2.1 D1, plan §8.4). It no longer navigates: an
/// accepted outgoing invite becomes a "{username} accepted, Play Now" action
/// card (PresentationCenter, high priority) that is shown only when no round
/// is protected and nothing is busy, after revalidation (loadDuel →
/// readyToPlay, not expired). Only the user's tap on "Play Now" launches the
/// duel (DuelInviteLauncher, the same flow as Friends / Player Profile).
/// Listeners restart on every account switch (AccountSession), including
/// sign-out without a remount, and duel local state is scoped to the account.
/// The only automatic navigation left in the app is onGameFinished → .gameOver.
@MainActor
final class DuelAutoLaunchCoordinator: ObservableObject {
    private weak var router: AppRouter?
    private(set) var inbox: SocialInbox!
    private var isStarted = false

    init(backend: SocialInboxBackend? = nil,
         session: AccountSession? = nil,
         center: PresentationCenter? = nil,
         launcher: DuelInviteLauncher? = nil) {
        let usesShared = backend == nil && session == nil
        let backend = backend ?? LiveSocialBackend.shared
        let session = session ?? .shared
        inbox = SocialInbox(
            backend: backend,
            session: session,
            center: center ?? .shared,
            launcher: launcher ?? (usesShared ? .shared : DuelInviteLauncher(backend: { backend }, session: { session })),
            router: { [weak self] in self?.router })
    }

    func start(router: AppRouter) {
        self.router = router
        if isStarted {
            inbox.ensureListening()
        } else {
            isStarted = true
            inbox.start()
        }
        if FeatureFlags.pushEnabled { connectPush() }
    }

    /// 1.2.1 push: notification opens go through this inbox (same cards and
    /// dedupe keys as Realtime); resolved items leave the notification list.
    private func connectPush() {
        NotificationRouter.shared.handler = { [weak self] in self?.inbox }
        inbox.onPushItemsResolved = { ids in
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
        Task { await NotificationRouter.shared.handlerDidBecomeAvailable() }
    }

    func stop() {
        inbox.stop()
        router = nil
        isStarted = false
    }
}
