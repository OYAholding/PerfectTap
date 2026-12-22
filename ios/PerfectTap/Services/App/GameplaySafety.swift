import Combine
import SwiftUI

// MARK: - GameplaySafety (PerfectTap 1.2.1, plan §8.1–8.2)
//
// One observable answer to "may anything interrupt the player right now?".
//
//   isProtected = a round is running (GameViewModel.phase ∈ {countdown, playing, revive},
//                 or `.finished` while the game route is still on the stack, plus
//                 one run-loop turn after Game Over replaces it: F-W2-4)
//                 OR a full-screen ad is on screen
//                 OR a system sheet is open (StoreKit, Sign in with Apple, ATT, UMP)
//   isBusy      = the tutorial, a Home sheet or a purchase flow is active
//
// While `isProtected` nothing may present, play feedback, announce, animate or
// decode notification art (PresentationCenter / FeedbackEngine enforce it).
// While `isBusy` queued presentations wait (they would land under the sheet).
//
// This type only OBSERVES. It never changes gameplay, timing or navigation:
// GameView reports `vm.phase` through one additive `.onReceive` line, and the
// router binding only notices that the game route left the stack.

/// Released when ended explicitly or, as a safety net, when deallocated.
final class GameplaySafetyToken {
    fileprivate let id = UUID()
    private weak var owner: GameplaySafety?

    fileprivate init(owner: GameplaySafety) { self.owner = owner }

    /// Ends this registration. Idempotent.
    @MainActor func end() { owner?.release(id) }

    deinit {
        let id = id
        let owner = owner
        Task { @MainActor in owner?.release(id) }
    }
}

@MainActor
final class GameplaySafety: ObservableObject {

    static let shared = GameplaySafety()

    /// Something presented by the system or an SDK above the app.
    enum SystemSheet: String, CaseIterable {
        case fullScreenAd, storeKit, signInWithApple, trackingAuthorization, consentForm, other
    }

    /// App UI that queued presentations should wait for (not a protection).
    enum BusyReason: String, CaseIterable {
        case tutorial, homeSheet, purchaseFlow, other
    }

    @Published private(set) var isProtected = false
    @Published private(set) var isBusy = false

    /// `!isProtected && !isBusy`: queued cards, modals and celebrations may show.
    var isIdle: Bool { !isProtected && !isBusy }

    /// Last phase reported by the on-screen GameView (nil = no game screen).
    private(set) var gamePhase: GamePhase?
    /// The game route is on the navigation stack (covers the moment between
    /// push and the first phase report).
    private(set) var isGameRouteActive = false
    /// F-W2-4: the round finished and the game route has just been replaced
    /// (game → Game Over). Protection is held until the next main run-loop
    /// turn, so nothing presents, plays feedback or announces inside the
    /// synchronous finish path (`finish()` → `onGameFinished` → `replaceStack`).
    private(set) var isHandingOffRoundEnd = false
    private var handOffGeneration = 0

    private var sheets: [UUID: SystemSheet] = [:]
    private var busy: [UUID: BusyReason] = [:]
    private var observers: [UUID: @MainActor (_ isProtected: Bool, _ isBusy: Bool) -> Void] = [:]
    private var bindings: Set<AnyCancellable> = []
    private var boundTokens: [String: GameplaySafetyToken] = [:]

    init() {}

    // MARK: Inputs

    /// Called by GameView for every phase it publishes (observation only).
    func reportGamePhase(_ phase: GamePhase) {
        gamePhase = phase
        recompute()
    }

    /// Router side: the game route entered/left the stack. Leaving clears the
    /// last phase, so an abandoned screen can never keep protection on.
    func setGameRouteActive(_ active: Bool) {
        guard active != isGameRouteActive || (!active && gamePhase != nil) else { return }
        // Leaving a finished round (the Game Over route replaces it) is still
        // inside the finish path: hold protection for one run-loop turn.
        let leavingFinishedRound = !active && isGameRouteActive && gamePhase == .finished
        isGameRouteActive = active
        if !active { gamePhase = nil }
        if leavingFinishedRound { beginRoundEndHandOff() }
        recompute()
    }

    /// Holds protection until the next main run-loop turn (F-W2-4). By then
    /// the navigation change has been committed and the Game Over screen is
    /// the one on screen; queued items are pumped from there.
    private func beginRoundEndHandOff() {
        handOffGeneration += 1
        let generation = handOffGeneration
        isHandingOffRoundEnd = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.handOffGeneration == generation else { return }
            self.isHandingOffRoundEnd = false
            self.recompute()
        }
    }

    /// Marks a system sheet / full-screen ad as open until the token ends.
    func beginSystemSheet(_ sheet: SystemSheet) -> GameplaySafetyToken {
        let token = GameplaySafetyToken(owner: self)
        sheets[token.id] = sheet
        recompute()
        return token
    }

    /// Marks app UI as busy until the token ends.
    func beginBusy(_ reason: BusyReason) -> GameplaySafetyToken {
        let token = GameplaySafetyToken(owner: self)
        busy[token.id] = reason
        recompute()
        return token
    }

    /// Runs `operation` with `sheet` registered as open for its whole duration.
    func whileSystemSheet<T>(_ sheet: SystemSheet, _ operation: () async throws -> T) async rethrows -> T {
        let token = beginSystemSheet(sheet)
        defer { token.end() }
        return try await operation()
    }

    fileprivate func release(_ id: UUID) {
        let removedSheet = sheets.removeValue(forKey: id) != nil
        let removedBusy = busy.removeValue(forKey: id) != nil
        if removedSheet || removedBusy { recompute() }
    }

    // MARK: Observation (synchronous, after the new state is stored)

    /// Called after every change of `isProtected` / `isBusy`. Unlike `$isProtected`
    /// (willSet), the properties already hold the new values when this runs.
    func observe(_ handler: @escaping @MainActor (_ isProtected: Bool, _ isBusy: Bool) -> Void) -> AnyCancellable {
        let id = UUID()
        observers[id] = handler
        return AnyCancellable { [weak self] in
            Task { @MainActor in self?.observers[id] = nil }
        }
    }

    var openSystemSheets: [SystemSheet] { Array(sheets.values) }
    var busyReasons: [BusyReason] { Array(busy.values) }

    // MARK: App wiring (PerfectTapApp only)

    /// Observes the router and existing published app state. Nothing observed
    /// here is modified.
    func bindAppSources(router: AppRouter,
                        purchaseInProgress: AnyPublisher<Bool, Never>,
                        appleSignInInProgress: AnyPublisher<Bool, Never>) {
        bindings.removeAll()
        router.$path
            .map { path in path.contains { if case .game = $0 { return true } else { return false } } }
            .removeDuplicates()
            .sink { [weak self] active in self?.setGameRouteActive(active) }
            .store(in: &bindings)
        purchaseInProgress
            .removeDuplicates()
            .sink { [weak self] active in
                // The StoreKit sheet is open inside the purchase flow; protect
                // for the whole flow and also mark the app busy.
                self?.setBound("storeKit", active: active) { $0.beginSystemSheet(.storeKit) }
                self?.setBound("purchaseFlow", active: active) { $0.beginBusy(.purchaseFlow) }
            }
            .store(in: &bindings)
        appleSignInInProgress
            .removeDuplicates()
            .sink { [weak self] active in
                self?.setBound("siwa", active: active) { $0.beginSystemSheet(.signInWithApple) }
            }
            .store(in: &bindings)
    }

    private func setBound(_ key: String, active: Bool, make: (GameplaySafety) -> GameplaySafetyToken) {
        if active {
            if boundTokens[key] == nil { boundTokens[key] = make(self) }
        } else {
            boundTokens.removeValue(forKey: key)?.end()
        }
    }

    // MARK: State

    static func isProtectedPhase(_ phase: GamePhase?) -> Bool {
        switch phase {
        case .countdown?, .playing?, .revive?: return true
        case .finished?, nil: return false
        }
    }

    private func recompute() {
        let gameProtected: Bool
        if let gamePhase {
            // F-W2-4: `.finished` on a game screen that is still on the stack
            // is the round-finish path (GameView reports the phase synchronously
            // inside `finish()`, before `onGameFinished`). It stays protected
            // until the game route leaves (Game Over replaces it).
            gameProtected = Self.isProtectedPhase(gamePhase)
                || (gamePhase == .finished && isGameRouteActive)
        } else {
            // Game route pushed, GameView not reported yet: the round is starting.
            gameProtected = isGameRouteActive
        }
        let newProtected = gameProtected || isHandingOffRoundEnd || !sheets.isEmpty
        let newBusy = !busy.isEmpty
        guard newProtected != isProtected || newBusy != isBusy else { return }
        if newProtected != isProtected { isProtected = newProtected }
        if newBusy != isBusy { isBusy = newBusy }
        for handler in observers.values { handler(newProtected, newBusy) }
    }
}

// MARK: - View helper

private struct GameplayBusyModifier: ViewModifier {
    let reason: GameplaySafety.BusyReason
    let isActive: Bool
    @State private var token: GameplaySafetyToken?

    func body(content: Content) -> some View {
        content
            .onAppear { update(isActive) }
            .onChange(of: isActive) { update($0) }
            .onDisappear { token?.end(); token = nil }
    }

    private func update(_ active: Bool) {
        if active {
            if token == nil { token = GameplaySafety.shared.beginBusy(reason) }
        } else {
            token?.end()
            token = nil
        }
    }
}

extension View {
    /// Marks the app busy (`GameplaySafety.isBusy`) while `isActive` is true and
    /// this view is on screen. Queued presentations wait meanwhile.
    func gameplayBusy(_ reason: GameplaySafety.BusyReason, isActive: Bool) -> some View {
        modifier(GameplayBusyModifier(reason: reason, isActive: isActive))
    }
}
