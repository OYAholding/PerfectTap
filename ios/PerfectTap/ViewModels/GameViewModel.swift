import Foundation
import QuartzCore
import Combine

// TapAccuracy lives in Utils/TimingEngine.swift (pure, unit-tested).

// MARK: - Game phase (single source of truth for the session lifecycle)
//
//   countdown(3→2→1) ──GO──▶ playing ──out of lives, revive available──▶ revive
//          │                  │  ▲                                        │   │
//          │ quit             │  └──────────── acceptRevive ──────────────┘   │
//          ▼                  ▼ quit / timer ends / out of lives (no revive)  │ declineRevive
//       finished ◀────────────┴───────────────────────────────────────────────┘
//
// `finished` is terminal and is entered ONLY through `finish()`, which reports
// the result exactly once.
//
// App lifecycle (background / inactive) is an orthogonal region tracked by
// `isSuspended`: it freezes the clock in countdown and playing without changing
// the phase, so the countdown overlay / revive modal stay on screen while
// e.g. Control Center is pulled down.
enum GamePhase: Equatable {
    case countdown(Int)   // 3, 2, 1
    case playing
    case revive           // out of lives, revive modal showing, clock frozen
    case finished
}

// MARK: - Result passed to GameOverView
struct GameResult {
    let id = UUID()   // unique ID for NavigationStack hashing
    var score: Int
    var maxCombo: Int
    var mode: GameMode
    var coinsEarned: Int
    var xpEarned: Int
    var leveledUp: Int?           // new level number if leveled up
    var newAchievements: [Achievement]
    var isNewBest: Bool
    /// Best of this mode before the round (device or server copy, the higher);
    /// 0 = none yet, or the server copy is not known on this device.
    var previousBest: Int = 0
    var isDuelSession: Bool = false
    /// Timing statistics for this round (nil if no taps). On-device only.
    var metrics: SessionMetrics? = nil
    /// Authoritative economy only: outbox key of this round's gameplay/duel
    /// event (coins are pending until the server confirms). Nil on the legacy path.
    var economyEventKey: UUID? = nil
    /// The player ended the round with QUIT (cosmetic game-over effects skip it).
    var endedByQuit: Bool = false
}

// MARK: - Indicator relay (separate ObservableObject for 60fps updates)
// Only TapBarView observes this, so only the tap bar re-renders at 60fps.
// GameView does NOT observe this, preventing full-view re-renders every frame.
final class IndicatorRelay: ObservableObject {
    @Published var position: Double = 0.0
}

// MARK: - GameViewModel (core game state machine)
@MainActor
final class GameViewModel: ObservableObject {

    // MARK: Published state (drives SwiftUI views — updated sparingly)
    @Published private(set) var phase: GamePhase = .countdown(3)
    @Published var score: Int = 0
    @Published var combo: Int = 0
    @Published var lives: Int = 3
    @Published var timeLeft: Double = GameConfig.timedDuration
    @Published var lastTapAccuracy: TapAccuracy? = nil
    /// EARLY/LATE hint for the last non-PERFECT tap (nil for PERFECT).
    @Published private(set) var lastTapTiming: TapTiming? = nil
    @Published var lastTapPoints: Int = 0
    /// Increments on every scored tap — drives feedback even when the
    /// accuracy repeats (onChange(of: lastTapAccuracy) misses PERFECT→PERFECT).
    @Published private(set) var tapSequence: Int = 0
    /// Derived from `phase` — never stored separately.
    var showReviveModal: Bool { phase == .revive }
    @Published var zenPerfects: Int = 0
    @Published var zenGreats: Int = 0
    @Published var zenTotal: Int = 0
    @Published var speedLevel: Int = 1
    @Published var tapBarPerfectZoneScale: Double = 1.0
    /// Signed error of the last tap in ms (Practice Session only; nil elsewhere).
    @Published private(set) var lastTapErrorMs: Double? = nil

    // MARK: Indicator position — separate observable
    // Updated at 60fps by CADisplayLink. Uses a separate IndicatorRelay object
    // so only TapBarView re-renders each frame, not the entire GameView.
    let indicatorRelay = IndicatorRelay()
    var indicatorPosition: Double { indicatorRelay.position }

    // MARK: Private state (refs for use inside CADisplayLink — no re-renders)
    private var positionRef: Double = 0.0
    private var directionRef: Double = 1.0
    private var speedRef: Double = 1.2
    private var livesRef: Int = 3
    private var scoreRef: Int = 0
    private var comboRef: Int = 0
    private var maxComboRef: Int = 0
    private var tapsRef: Int = 0
    private var perfectStreakRef: Int = 0
    private var missCountRef: Int = 0
    private var totalTapsRef: Int = 0
    private var perfectCountRef: Int = 0
    /// Game fact (not lifecycle state): at most one revive per session.
    private var hasUsedRevive: Bool = false
    private var perfectsInFirst20Ref: Int = 0
    /// Signed timing error (ms) of every scored tap, for SessionMetrics.
    private var tapErrorsMs: [Double] = []
    private var hitsRef: Int = 0
    /// The round was ended with QUIT (not by its timer or lives).
    private var endedByQuit = false
    /// Mode timer length, captured once at setup (Practice reads it from settings).
    private var timerDurationRef: Double = 0
    /// Server-issued session (Cloud Function `startGame`), requested at GO.
    private var scoreSessionTask: Task<String?, Never>? = nil
    private var duelSessionTask: Task<String?, Never>? = nil
    /// True while the 3-2-1 shown after a revive or app resume runs: GO then
    /// returns to play without starting new server sessions.
    private var isResumeCountdown = false
    /// Last accepted tap (touch timestamp). Rejects a second finger landing in
    /// the same instant, which used to score twice.
    private var lastAcceptedTapAt: CFTimeInterval = 0
    static let minTapInterval: CFTimeInterval = 0.04

    // Timing — use a proxy object to break retain cycle
    private var displayLink: CADisplayLink?
    private var displayLinkProxy: DisplayLinkProxy?
    private var lastTimestamp: CFTimeInterval = 0
    private var lastFrameDuration: CFTimeInterval = 1.0 / 60.0

    // Clocks are accumulated from display-link deltas while the clock is
    // running (countdown/playing, not suspended), so every pause — background,
    // inactive, revive modal — is excluded automatically. No start-time shifting.
    private var countdownElapsed: CFTimeInterval = 0
    private var playElapsed: CFTimeInterval = 0
    /// Extra seconds granted to the mode timer (revive bonus).
    private var timerBonus: CFTimeInterval = 0
    /// Orthogonal lifecycle region: app is background/inactive.
    private var isSuspended: Bool = false

    private static let countdownStart = 3

    // Mode
    private(set) var mode: GameMode = .classic
    private var scoreMultiplier: Double = 1.0
    private var activeChallenge: Challenge? = nil
    private var duelContext: DuelContext? = nil

    // Completion callback — set by GameView before starting
    var onGameFinished: ((GameResult) -> Void)?

    // Sound & haptics (injected)
    var soundEngine: SoundEngine?
    var hapticsEngine: HapticsEngine?

    // Chaos mode: next tap count at which speed randomizes
    private var chaosNextSpeedChange: Int = 0

    // Dynamic difficulty state
    private var precisionZoneScale: Double = 1.0   // shrinks over taps (Precision mode)
    private var tinyWindowZoneScale: Double = 0.5  // shrinks further (Tiny Window mode)
    private var hardcoreBaseDrift: Double = 0.0    // cumulative base speed decay (Hardcore Combo)
    private var hardcoreBreakShock: Double = 0.0   // temporary speed shock after combo break
    private var hardcorePenaltyTapsRemaining: Int = 0 // temporary tighter perfect window
    private var focusBaseSpeed: Double = 1.1       // decays over time (Focus mode)

    #if DEBUG
    private let perfTickThresholdMs: Double = 5.0
    private let perfTapThresholdMs: Double = 5.0
    #endif

    // MARK: - Setup
    /// - Parameter cosmetics: the resolved loadout for this round (read once by
    ///   the view). Only selects/preloads the sound pack and haptic style here,
    ///   before play — it never influences scoring, timing or lives.
    func setup(mode: GameMode, profile: PlayerProfile, cosmetics: ResolvedCosmetics = .defaults) {
        soundEngine?.setActiveSoundPack(cosmetics.soundPackID)
        hapticsEngine?.setActiveHapticStyle(cosmetics.hapticStyleID)
        self.mode = mode
        self.speedRef = mode.initialSpeed
        self.livesRef = mode.initialLives ?? 999
        self.lives = livesRef
        self.score = 0
        self.scoreRef = 0
        self.combo = 0
        self.comboRef = 0
        self.maxComboRef = 0
        self.timerDurationRef = mode.timerDuration
        self.timeLeft = mode.hasTimer ? timerDurationRef : GameConfig.timedDuration
        self.tapErrorsMs = []
        self.tapErrorsMs.reserveCapacity(512)
        self.hitsRef = 0
        self.endedByQuit = false
        self.lastTapErrorMs = nil
        self.positionRef = 0.0
        self.directionRef = 1.0
        self.hasUsedRevive = false
        self.countdownElapsed = 0
        self.playElapsed = 0
        self.timerBonus = 0
        self.isSuspended = false
        self.chaosNextSpeedChange = Int.random(in: 3...6)
        self.precisionZoneScale = 1.0
        self.tinyWindowZoneScale = 0.5
        self.hardcoreBaseDrift = 0.0
        self.hardcoreBreakShock = 0.0
        self.hardcorePenaltyTapsRemaining = 0
        self.focusBaseSpeed = mode.initialSpeed
        syncTapBarPerfectZoneScale()

        // Duel context hardening: only keep context if it matches this launched mode.
        // Also requires a one-shot pending-launch marker set by duel entry points.
        // This blocks stale context from hijacking normal sessions.
        let loadedContext = DuelContext.load()
        let launchedFromDuelIntent = DuelContext.consumePendingLaunchMarker()
        if let loadedContext,
           !loadedContext.duelId.isEmpty,
           loadedContext.mode == mode,
           launchedFromDuelIntent {
            duelContext = loadedContext
        } else {
            duelContext = nil
            if loadedContext != nil {
                DuelContext.clear()
            }
        }

        // Apply boost (classic only)
        if mode == .classic, let boost = profile.boost, !boost.used {
            scoreMultiplier = boost.value
        } else {
            scoreMultiplier = 1.0
        }

        phase = .countdown(Self.countdownStart)
        if Perf.probeEnabled {
            FrameMonitor.shared.noteGameStarted()
            FrameMonitor.shared.isInGameplay = true
            FrameMonitor.shared.context = "countdown:\(mode.rawValue)"
        }
        AdManager.shared.isGameplayActive = true
        soundEngine?.play(.countdown)
        // The display link drives the countdown too, so it honours suspension
        // (previously an asyncAfter chain kept running in the background).
        startGameLoop()
    }

    // MARK: - Transitions
    // Every phase change goes through one of these. Each guards its source phase.

    /// countdown → countdown(n-1) | playing. Called from the display-link tick.
    private func advanceCountdown(by delta: CFTimeInterval) {
        guard case .countdown(let shown) = phase else { return }
        countdownElapsed += delta
        let remaining = Self.countdownStart - Int(countdownElapsed)
        if remaining <= 0 {
            enterPlaying()
        } else if remaining != shown {
            phase = .countdown(remaining)
            soundEngine?.play(.countdown)
        }
    }

    /// countdown → playing (GO).
    private func enterPlaying() {
        guard case .countdown = phase else { return }
        soundEngine?.play(.countdownGo)
        if isResumeCountdown {
            isResumeCountdown = false
            lastTimestamp = 0
            phase = .playing
            return
        }
        let launchedMode = mode
        scoreSessionTask = Task {
            await Backend.shared.startGameSession(mode: launchedMode, duelId: nil)
        }
        // Duel runs get their own server-timed session bound to the duel, so the
        // backend can bound the duel score by real elapsed time (Supabase only).
        if let ctx = duelContext, ctx.mode == launchedMode, !ctx.duelId.isEmpty {
            let duelId = ctx.duelId
            duelSessionTask = Task {
                await Backend.shared.startGameSession(mode: launchedMode, duelId: duelId)
            }
        } else {
            duelSessionTask = nil
        }
        phase = .playing
        if Perf.probeEnabled { FrameMonitor.shared.context = "playing:\(mode.rawValue)" }
        Perf.measure("analytics.gameStart") {
            AnalyticsService.logGameStart(mode: mode.rawValue)
        }
    }

    /// playing → revive | finished.
    private func handleOutOfLives() {
        guard phase == .playing else { return }
        // No revives in duels: both players get exactly one run.
        if !hasUsedRevive && mode.supportsRevive && duelContext == nil {
            phase = .revive
        } else {
            finish()
        }
    }

    /// revive → playing.
    func acceptRevive() {
        guard phase == .revive else { return }
        hasUsedRevive = true
        AnalyticsService.logReviveUsed(mode: mode.rawValue)
        livesRef = mode.initialLives ?? livesRef
        lives = livesRef
        if mode == .timed {
            timerBonus += GameConfig.reviveBonusSeconds
            timeLeft += GameConfig.reviveBonusSeconds
        }
        lastTimestamp = 0   // don't count the time spent on the modal
        startResumeCountdown()
    }

    /// Short 3-2-1 before play continues (after revive / returning to the app),
    /// so the player isn't dropped straight into a moving indicator.
    private func startResumeCountdown() {
        isResumeCountdown = true
        countdownElapsed = 0
        lastTimestamp = 0
        phase = .countdown(Self.countdownStart)
        soundEngine?.play(.countdown)
    }

    /// revive → finished.
    func declineRevive() {
        guard phase == .revive else { return }
        hasUsedRevive = true
        finish()
    }

    /// any (countdown | playing | revive) → finished. Quit button.
    func quit() {
        if phase != .finished { endedByQuit = true }
        finish()
    }

    /// The ONLY way into `.finished`. Idempotent: reports exactly once.
    private func finish() {
        guard phase != .finished else { return }
        phase = .finished
        displayLink?.invalidate()
        if Perf.probeEnabled {
            FrameMonitor.shared.isInGameplay = false
            FrameMonitor.shared.context = "roundEnd:\(mode.rawValue)"
        }
        AdManager.shared.isGameplayActive = false
        // Equipped pack's game-over sting (default pack: silent). Enqueue only.
        // Not on QUIT: a deliberate exit is not a "game over" moment.
        if !endedByQuit { soundEngine?.playGameOverCosmetic() }
        PerfRoundEnd.pending = Perf.begin("nav.roundEndToGameOver")
        Perf.measure("game.finish") {
            finalizeAndReport()
        }
    }

    // MARK: - CADisplayLink game loop (60fps)
    // Uses DisplayLinkProxy to avoid retain cycle: RunLoop → CADisplayLink → Proxy (weak→ self)
    private func startGameLoop() {
        displayLink?.invalidate()
        lastTimestamp = 0

        let proxy = DisplayLinkProxy { [weak self] link in
            self?.gameLoopTick(link)
        }
        displayLinkProxy = proxy
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        } else {
            link.preferredFramesPerSecond = 60
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func gameLoopTick(_ link: CADisplayLink) {
        #if DEBUG
        let tickStartedAt = CACurrentMediaTime()
        defer {
            let tickElapsedMs = (CACurrentMediaTime() - tickStartedAt) * 1000
            if tickElapsedMs >= perfTickThresholdMs {
                print("[Perf][GameLoop] \(String(format: "%.2f", tickElapsedMs))ms mode=\(mode.rawValue)")
            }
        }
        #endif

        step(now: link.timestamp, frameDuration: link.targetTimestamp - link.timestamp)
    }

    /// One simulation frame. Internal (not private) so tests can drive the
    /// state machine with synthetic timestamps instead of a real display link.
    func step(now: CFTimeInterval, frameDuration frame: CFTimeInterval = 1.0 / 60.0) {
        // Clock runs only in countdown/playing and only while not suspended.
        guard !isSuspended else { return }
        switch phase {
        case .countdown, .playing: break
        case .revive, .finished: return
        }

        if frame > 0, frame < 0.1 { lastFrameDuration = frame }
        if lastTimestamp == 0 { lastTimestamp = now }
        let delta = now - lastTimestamp
        lastTimestamp = now

        if case .countdown = phase {
            advanceCountdown(by: delta)
            return
        }

        playElapsed += delta
        let elapsed = playElapsed

        // Move indicator (reflects off edges, carrying overshoot)
        let moved = TimingEngine.advance(position: positionRef, direction: directionRef,
                                         dt: delta, speed: speedRef)
        positionRef = moved.position
        directionRef = moved.direction

        // Update position via relay — only TapBarView observes this,
        // so only the tap bar re-renders, not the entire GameView.
        indicatorRelay.position = positionRef

        // Endless: speed ramps over time
        if mode == .endless {
            speedRef = max(GameConfig.endlessMinSpeed, 1.2 - elapsed * 0.005)
        }

        // Mirror: direction flips increase over time + speed ramp
        if mode == .mirror {
            let flipChance = min(GameConfig.mirrorFlipCap,
                                 GameConfig.mirrorBaseFlipChance + elapsed * GameConfig.mirrorFlipGrowth)
            if Double.random(in: 0...1) < Self.mirrorFlipProbability(perFrameAt60Hz: flipChance, delta: delta) {
                directionRef *= -1
            }
            speedRef = max(GameConfig.mirrorSpeedFloor,
                           mode.initialSpeed - elapsed * GameConfig.mirrorSpeedRamp)
        }

        // Focus: oscillating speed (wave pattern)
        if mode == .focus {
            focusBaseSpeed = max(GameConfig.focusBaseFloor,
                                 mode.initialSpeed - elapsed * GameConfig.focusBaseDecay)
            speedRef = focusBaseSpeed + sin(elapsed * GameConfig.focusOscillationFreq) * GameConfig.focusOscillationAmp
            if speedRef < 0.2 { speedRef = 0.2 }
        }

        // Timed / Rush: count down
        if mode.hasTimer {
            let elapsed = playElapsed - timerBonus
            let duration = timerDurationRef
            let remaining = max(0, duration - elapsed)
            // Publish only when the displayed whole second changes: the HUD shows
            // ceil(timeLeft), and every publish re-renders the whole GameView
            // (was ~11×/s, now 1×/s).
            if ceil(timeLeft) != ceil(remaining) || remaining <= 0 {
                timeLeft = remaining
            }

            // Timed: speed ramps as time runs out ("Pressure Cooker")
            if mode == .timed {
                let progress = elapsed / duration  // 0→1 over full duration
                speedRef = max(GameConfig.timedSpeedFloor,
                               mode.initialSpeed - progress * GameConfig.timedSpeedRange)
            }

            // Rush: final sprint acceleration in last 10s
            if mode == .rush && remaining <= GameConfig.rushSprintSeconds {
                speedRef = max(GameConfig.rushSprintFloor,
                               mode.initialSpeed - (GameConfig.rushSprintSeconds - remaining) * GameConfig.rushSprintAccel)
            }

            if remaining <= 0 {
                finish()   // playing → finished (timer ended)
            }
        }
    }

    /// The Mirror flip chance was tuned as a per-frame probability at 60 fps.
    /// Applied per frame it made difficulty depend on frame rate (120 Hz =
    /// twice the flips; a dropped frame = fewer). Convert to the equivalent
    /// probability for the real elapsed time: identical at exactly 60 fps.
    nonisolated static func mirrorFlipProbability(perFrameAt60Hz p: Double, delta: Double) -> Double {
        guard p > 0, delta > 0 else { return 0 }
        return 1 - pow(1 - min(p, 1), delta * 60)
    }

    // MARK: - Tap handler
    /// - Parameter touchTimestamp: the UITouch timestamp (same clock as
    ///   CADisplayLink: CACurrentMediaTime). When provided, the tap is scored at
    ///   the indicator position the player was actually SEEING when the finger
    ///   landed: touch time minus one frame of display latency, extrapolated
    ///   from the last simulated frame. This removes the random 0–16 ms error
    ///   of "whatever the last tick was" and makes scoring deterministic.
    func handleTap(touchTimestamp: CFTimeInterval? = nil) {
        #if DEBUG
        let tapStartedAt = CACurrentMediaTime()
        defer {
            let tapElapsedMs = (CACurrentMediaTime() - tapStartedAt) * 1000
            if Perf.probeEnabled { FrameMonitor.shared.recordSpan("game.tap", ms: tapElapsedMs) }
            if tapElapsedMs >= perfTapThresholdMs {
                print("[Perf][Tap] \(String(format: "%.2f", tapElapsedMs))ms mode=\(mode.rawValue)")
            }
        }
        #endif

        guard phase == .playing, !isSuspended else { return }
        let tapAt = touchTimestamp ?? CACurrentMediaTime()
        if lastAcceptedTapAt > 0, tapAt - lastAcceptedTapAt < Self.minTapInterval { return }
        lastAcceptedTapAt = tapAt

        var pos = positionRef
        var dirAtTap = directionRef
        if let touchTimestamp, lastTimestamp > 0 {
            let seenAt = touchTimestamp - lastFrameDuration * TimingEngine.displayLatencyFrames
            let dt = seenAt - lastTimestamp
            if abs(dt) <= TimingEngine.maxTouchExtrapolation {
                let seen = TimingEngine.advance(position: positionRef, direction: directionRef,
                                                dt: dt, speed: speedRef)
                pos = seen.position
                dirAtTap = seen.direction
            }
        }

        // Dynamic zone scaling for Precision and Tiny Window modes
        let dynamicPerfectScale: Double
        if mode == .precision {
            dynamicPerfectScale = precisionZoneScale
        } else if mode == .tinyWindow {
            dynamicPerfectScale = tinyWindowZoneScale
        } else if mode == .hardcoreCombo, hardcorePenaltyTapsRemaining > 0 {
            dynamicPerfectScale = GameConfig.hardcorePenaltyPerfectScale
        } else {
            dynamicPerfectScale = mode.perfectZoneScale
        }
        // Zones are fractions of the full bar width from center — the same
        // geometry TapBarView draws (fixes the port bug that halved every window).
        let accuracy = TimingEngine.accuracy(at: pos,
                                             perfectScale: dynamicPerfectScale,
                                             strictPerfectOnly: mode == .precision)
        let points = TimingEngine.basePoints(for: accuracy)
        let errorMs = SessionMetrics.signedErrorMs(position: pos, direction: dirAtTap, speed: speedRef)
        tapErrorsMs.append(errorMs)
        if accuracy != .miss { hitsRef += 1 }

        // Combo
        let prevCombo = comboRef
        if mode == .zen {
            comboRef = 0
        } else if mode == .comboFrenzy {
            comboRef = (accuracy != .miss) ? comboRef + 1 : 0
        } else if mode == .hardcoreCombo {
            comboRef = (accuracy == .perfect || accuracy == .great) ? comboRef + 1 : 0
        } else {
            comboRef = (accuracy == .perfect || accuracy == .great) ? comboRef + 1 : 0
        }
        if comboRef > maxComboRef { maxComboRef = comboRef }
        combo = comboRef
        let didHardcoreBreak = mode == .hardcoreCombo
            && prevCombo >= GameConfig.hardcoreBreakThresholdCombo
            && comboRef == 0

        // Scoring
        let multiplier = GameConfig.comboMultiplier(combo: comboRef, isComboFrenzy: mode == .comboFrenzy)
        let finalPoints = mode.trackScore ? Int(Double(points) * multiplier * scoreMultiplier) : 0
        scoreRef += finalPoints
        if mode.trackScore { score = scoreRef }

        // Zen stats
        if mode == .zen {
            zenTotal += 1
            if accuracy == .perfect { zenPerfects += 1 }
            else if accuracy == .great { zenGreats += 1 }
        }

        // Tracking
        if accuracy == .perfect { perfectStreakRef += 1 } else { perfectStreakRef = 0 }
        if accuracy == .miss    { missCountRef += 1 }
        totalTapsRef += 1
        if accuracy == .perfect { perfectCountRef += 1 }
        if totalTapsRef <= 20 && accuracy == .perfect { perfectsInFirst20Ref += 1 }

        // Speed
        if mode.trackScore {
            tapsRef += 1

            switch mode {
            case .suddenDeath:
                if tapsRef % GameConfig.suddenSpeedEvery == 0 {
                    speedRef = max(GameConfig.minSpeed, speedRef - GameConfig.suddenSpeedStep)
                }

            case .classic, .duel:
                if tapsRef % GameConfig.classicSpeedEvery == 0 {
                    speedRef = max(GameConfig.minSpeed + 0.15, speedRef - GameConfig.classicSpeedStep)
                }

            case .chaos:
                if tapsRef >= chaosNextSpeedChange {
                    speedRef = Double.random(in: 0.35...1.4)
                    chaosNextSpeedChange = tapsRef + Int.random(in: 3...6)
                }

            case .comboFrenzy:
                // Speed tied to combo — higher combo = faster
                speedRef = max(GameConfig.comboFrenzySpeedFloor,
                               mode.initialSpeed - Double(comboRef) * GameConfig.comboFrenzySpeedPerCombo)

            case .precision:
                // Zone shrinks every N taps
                if tapsRef % GameConfig.precisionShrinkEvery == 0 {
                    precisionZoneScale = max(GameConfig.precisionShrinkFloor,
                                             precisionZoneScale - GameConfig.precisionShrinkStep)
                }
                // Gentle speed increase
                if tapsRef % GameConfig.precisionSpeedEvery == 0 {
                    speedRef = max(GameConfig.precisionSpeedFloor,
                                   speedRef - GameConfig.precisionSpeedStep)
                }

            case .invisibleZone:
                // Classic-like speed ramp (hidden zones + speed = brutal)
                if tapsRef % GameConfig.invisibleSpeedEvery == 0 {
                    speedRef = max(GameConfig.invisibleSpeedFloor,
                                   speedRef - GameConfig.invisibleSpeedStep)
                }

            case .hardcoreCombo:
                // Combo break punishment: immediate speed shock + temporary tighter PERFECT window.
                if didHardcoreBreak {
                    hardcoreBreakShock = min(0.45, hardcoreBreakShock + GameConfig.hardcoreBreakShockStep)
                    hardcorePenaltyTapsRemaining = GameConfig.hardcorePenaltyTaps
                } else if hardcorePenaltyTapsRemaining > 0 {
                    hardcorePenaltyTapsRemaining -= 1
                }

                // Base speed slowly decays
                if tapsRef % GameConfig.hardcoreBaseDecayEvery == 0 {
                    hardcoreBaseDrift += GameConfig.hardcoreBaseDecayStep
                }
                // Speed from combo + base drift + break shock.
                let baseSpeed = mode.initialSpeed - hardcoreBaseDrift
                speedRef = max(GameConfig.hardcoreSpeedFloor,
                               baseSpeed
                               - Double(comboRef) * GameConfig.hardcoreSpeedPerCombo
                               - hardcoreBreakShock)
                if hardcoreBreakShock > 0, !didHardcoreBreak {
                    hardcoreBreakShock = max(0, hardcoreBreakShock - GameConfig.hardcoreBreakShockDecay)
                }

            case .tinyWindow:
                // Zone keeps shrinking
                if tapsRef % GameConfig.tinyWindowShrinkEvery == 0 {
                    tinyWindowZoneScale = max(GameConfig.tinyWindowShrinkFloor,
                                              tinyWindowZoneScale - GameConfig.tinyWindowShrinkStep)
                }
                // Speed ramps
                if tapsRef % GameConfig.tinyWindowSpeedEvery == 0 {
                    speedRef = max(GameConfig.tinyWindowSpeedFloor,
                                   speedRef - GameConfig.tinyWindowSpeedStep)
                }

            default:
                break  // Timed, Rush, Mirror, Focus, Endless handled in gameLoopTick
            }

            let newLevel = min(20, (tapsRef / GameConfig.classicSpeedEvery) + 1)
            if newLevel != speedLevel { speedLevel = newLevel }
        }
        syncTapBarPerfectZoneScale()

        // Lives
        if accuracy == .miss && mode.usesLives {
            livesRef -= 1
            lives = livesRef
            if livesRef <= 0 { handleOutOfLives() }
        }

        // Sound + haptics: gameplay reports *what happened*; the equipped sound
        // pack / haptic style decide what plays (default = pre-Studio feedback).
        let outcome = Self.tapOutcome(accuracy: accuracy, prevCombo: prevCombo, combo: comboRef,
                                      didHardcoreBreak: didHardcoreBreak, usesLives: mode.usesLives)
        // A round that ended on this tap has already queued the pack's game-over
        // sting in finish(); don't stack this tap's sound on top of it (one
        // primary voice). Default pack has no sting, so it keeps the old sound.
        let endedOnThisTap = phase == .finished
        if !(endedOnThisTap && (soundEngine?.activePackHasGameOverSound ?? false)) {
            soundEngine?.playTapOutcome(outcome)
        }
        hapticsEngine?.playTapOutcome(outcome)

        lastTapAccuracy = accuracy
        lastTapTiming = accuracy == .perfect ? nil : TimingEngine.timing(position: pos, direction: dirAtTap)
        lastTapPoints = finalPoints
        if mode == .practice { lastTapErrorMs = errorMs }
        tapSequence &+= 1
    }

    /// N2: a challenge whose reward includes a theme is completed only on a
    /// known coin path. While undetermined it stays active (retried in a
    /// later game, online), so the item is never lost to a wrong guess.
    nonisolated static func canCompleteChallenge(rewardTheme: String?, path: EconomyCoinPath) -> Bool {
        rewardTheme == nil || path != .undetermined
    }

    /// Feedback classification of a scored tap. Pure, so the mapping is unit-
    /// tested; priority (combo break > miss > milestone > accuracy) is applied by
    /// the sound/haptic routers exactly as the old if/else chain did.
    nonisolated static func tapOutcome(accuracy: TapAccuracy, prevCombo: Int, combo: Int,
                                       didHardcoreBreak: Bool, usesLives: Bool) -> TapSoundOutcome {
        TapSoundOutcome(accuracy: accuracy,
                        lostLife: accuracy == .miss && usesLives,
                        comboBroken: didHardcoreBreak || (accuracy == .miss && prevCombo >= 3),
                        milestone: combo == 5 || combo == 10 || combo == 20)
    }

    // MARK: - Report (called only from finish())
    private func finalizeAndReport() {
        var profile = PlayerProfile.load() ?? PlayerProfile()

        let isNewBest = scoreRef > profile.bestScore(for: mode) && scoreRef > 0
        let previousBest = KnownServerBests.bestToBeat(for: mode, local: profile.bestScore(for: mode),
                                                       uid: Backend.shared.currentUID)
        profile.updateBestScore(scoreRef, for: mode)
        if mode.trackScore { LastPlayedMode.record(mode) }

        // Every coin grant below goes through the economy seam: flag OFF it is
        // the unchanged local arithmetic; flag ON it only enqueues outbox events
        // (in memory + one small file write, at round end — never per tap).
        let economy = EconomyManager.shared.service
        let hasValidDuelContext = duelContext?.mode == mode && !(duelContext?.duelId.isEmpty ?? true)
        var coinsEarned = 0
        coinsEarned = GameConfig.calcGameCoins(score: scoreRef, maxCombo: maxComboRef, mode: mode)
        var gameplayEventKey: UUID? = nil
        if mode.earnCoins {
            let grant: EconomyGrant
            if hasValidDuelContext, let duelID = duelContext?.duelId {
                grant = .duel(duelID: duelID)
            } else {
                grant = .gameplay(GameplayFacts(
                    mode: mode, score: scoreRef, maxCombo: maxComboRef, perfects: perfectCountRef,
                    taps: totalTapsRef, durationMs: Int(playElapsed * 1_000), playedAt: Date(),
                    sessionID: UUID().uuidString.lowercased()))
            }
            gameplayEventKey = economy.recordGrant(grant, legacyCoins: coinsEarned,
                                                   countsTowardTotalEarned: false, profile: &profile)
        }

        profile.stats.totalGames += 1
        if maxComboRef > profile.stats.highestCombo { profile.stats.highestCombo = maxComboRef }
        profile.stats.totalCoinsEarned += coinsEarned
        profile.stats.perfectTaps += perfectCountRef

        var xpEarned = 0
        var leveledUp: Int? = nil
        if mode.earnXP {
            xpEarned = GameConfig.calcGameXP(score: scoreRef, maxCombo: maxComboRef, mode: mode)
            var xp = profile.xp + xpEarned
            var level = profile.level
            var didLevelUp = false
            while xp >= GameConfig.xpForLevel(level) {
                xp -= GameConfig.xpForLevel(level)
                level += 1
                didLevelUp = true
            }
            profile.xp = xp
            profile.level = level
            if didLevelUp { leveledUp = level }
        }

        if mode.earnXP {
            let sxp = GameConfig.calcSeasonXP(score: scoreRef, maxCombo: maxComboRef, mode: mode)
            profile.seasonXP += sxp
            let newTier = min(GameConfig.seasonMaxTiers, profile.seasonXP / GameConfig.seasonXPPerTier)
            profile.seasonTier = newTier
        }

        if scoreRef > 0 && mode != .zen {
            let entry = ScoreEntry(score: scoreRef, date: ISO8601DateFormatter().string(from: Date()))
            profile.scoreHistory.insert(entry, at: 0)
            if profile.scoreHistory.count > 10 {
                profile.scoreHistory = Array(profile.scoreHistory.prefix(10))
            }
        }

        let gameData = GameData(score: scoreRef, maxCombo: maxComboRef, mode: mode)
        let newAchievements = Achievement.check(gameData: gameData, profile: profile)
        for ach in newAchievements {
            profile.achievements.append(ach.id)
            economy.recordGrant(.achievement(id: ach.id), legacyCoins: ach.reward,
                                countsTowardTotalEarned: false, profile: &profile)
        }

        if !profile.activeChallenge.isEmpty,
           let challenge = Challenge.all.first(where: { $0.id == profile.activeChallenge }),
           !profile.completedChallenges.contains(challenge.id) {
            let elapsed = playElapsed
            let currentSpeedLevel = min(20, (tapsRef / GameConfig.classicSpeedEvery) + 1)
            if Challenge.checkCompletion(
                challenge: challenge, score: scoreRef, maxCombo: maxComboRef,
                mode: mode, missCount: missCountRef, perfectsInFirst20: perfectsInFirst20Ref,
                speedLevel: currentSpeedLevel, elapsedSeconds: elapsed
            ), Self.canCompleteChallenge(rewardTheme: Challenge.parseReward(challenge.rewardLabel).theme,
                                         path: economy.coinPath) {
                profile.completedChallenges.append(challenge.id)
                let reward = Challenge.parseReward(challenge.rewardLabel)
                economy.recordGrant(.challenge(id: challenge.id), legacyCoins: reward.coins,
                                    countsTowardTotalEarned: true, profile: &profile)
                // Authoritative: the server adds the theme with the challenge
                // grant. Legacy (known): granted here. Never decided on a guess.
                if economy.coinPath == .legacy, let theme = reward.theme, !profile.ownedItems.contains(theme) {
                    profile.ownedItems.append(theme)
                }
                profile.activeChallenge = ""
            }
        }

        var quests = DailyQuest.loadSaved() ?? DailyQuest.generateForToday()
        DailyQuest.updateProgress(quests: &quests, score: scoreRef, maxCombo: maxComboRef,
                                  mode: mode, coinsEarned: coinsEarned, perfects: perfectCountRef)
        let questDay = EconomyDates.utcDay()
        for i in quests.indices where quests[i].completed && !quests[i].rewardClaimed {
            economy.recordGrant(.quest(id: quests[i].id, difficulty: quests[i].difficulty, serverDay: questDay),
                                legacyCoins: quests[i].reward, countsTowardTotalEarned: false, profile: &profile)
            quests[i].rewardClaimed = true
        }
        DailyQuest.save(quests: quests)

        EconomyManager.shared.persistProfile(profile, syncCloud: false)

        // Analytics
        AnalyticsService.logGameEnd(mode: mode.rawValue, score: scoreRef, maxCombo: maxComboRef, coinsEarned: coinsEarned)
        if let lvl = leveledUp { AnalyticsService.logLevelUp(newLevel: lvl) }
        for ach in newAchievements { AnalyticsService.logAchievementUnlocked(achievementId: ach.id) }

        let isDuelSession = hasValidDuelContext
        let metrics = makeSessionMetrics()
        if let metrics { SessionMetricsStore.shared.record(metrics) }
        let result = GameResult(
            score: scoreRef, maxCombo: maxComboRef, mode: mode,
            coinsEarned: coinsEarned, xpEarned: xpEarned,
            leveledUp: leveledUp, newAchievements: newAchievements, isNewBest: isNewBest,
            previousBest: previousBest, isDuelSession: isDuelSession, metrics: metrics,
            economyEventKey: economy.isAuthoritative ? gameplayEventKey : nil,
            endedByQuit: endedByQuit)

        Task {
            await Backend.shared.saveProfile(profile)
            let sessionId = await scoreSessionTask?.value
            await Backend.shared.submitScore(mode: mode, score: scoreRef, maxCombo: maxComboRef,
                                                     taps: totalTapsRef, perfects: perfectCountRef,
                                                     sessionId: sessionId)
            if hasValidDuelContext, let ctx = duelContext {
                let duelSessionId = await duelSessionTask?.value
                // Durable: if this fails (offline / app killed) Home retries it later.
                await DuelSettlement.submit(PendingDuel(
                    duelId: ctx.duelId, role: ctx.role.rawValue, score: scoreRef, maxCombo: maxComboRef,
                    taps: totalTapsRef, perfects: perfectCountRef, sessionId: duelSessionId,
                    submitted: false, playedAt: Date().timeIntervalSince1970))
                // NOTE: Do NOT clear DuelContext here — DuelResultsView reads it on appear.
                // Context is overwritten on the next duel and cleaned up on account deletion.
            }
        }

        onGameFinished?(result)
        // Off the render path: the flush starts after the Game Over transition.
        economy.scheduleFlush(reason: .gameOver)
    }

    /// Timing statistics for the round just finished. Internal for tests.
    func makeSessionMetrics() -> SessionMetrics? {
        let key = mode == .practice
            ? PracticeSession.protocolKey(duration: Int(timerDurationRef))
            : mode.rawValue
        return SessionMetrics.compute(mode: mode, protocolKey: key, durationSec: playElapsed,
                                      errorsMs: tapErrorsMs, hits: hitsRef,
                                      perfects: perfectCountRef, completed: !endedByQuit)
    }

    /// True when the clock is not running although the round is unfinished —
    /// e.g. a full-screen cover (consent form, ad) made GameView disappear and
    /// `cleanup()` stopped the display link.
    var needsLoopRestart: Bool {
        phase != .finished && displayLink == nil
    }

    /// GameView re-appeared after an interruption: restart the clock. A round
    /// that was mid-play gets the usual short 3-2-1 instead of resuming instantly.
    /// Previously nothing restarted the link and the screen stayed frozen.
    func resumeAfterViewReappeared() {
        guard needsLoopRestart else { return }
        if Perf.probeEnabled { FrameMonitor.shared.isInGameplay = true }
        AdManager.shared.isGameplayActive = true
        startGameLoop()
        if phase == .playing { startResumeCountdown() }
    }

    // MARK: - Cleanup
    /// View teardown. Stops the clock; the display link was the only driver of
    /// countdown and gameplay, so nothing can advance the phase afterwards.
    func cleanup() {
        if Perf.probeEnabled { FrameMonitor.shared.isInGameplay = false }
        AdManager.shared.isGameplayActive = false
        displayLink?.invalidate()
        displayLink = nil
        displayLinkProxy = nil
    }

    // MARK: - App lifecycle (orthogonal region: suspended / running)
    /// Applies in every non-terminal phase — including countdown, which
    /// previously kept ticking in the background and started the timer there.
    func appDidMoveToBackground() {
        guard phase != .finished, !isSuspended else { return }
        isSuspended = true
    }

    func appDidBecomeActive() {
        guard isSuspended else { return }
        if Perf.probeEnabled { FrameMonitor.shared.context = "resumed:\(mode.rawValue)" }
        isSuspended = false
        lastTimestamp = 0   // first frame after resume has delta 0
        if phase == .playing { startResumeCountdown() }
    }

    deinit {
        displayLink?.invalidate()
    }

    private func currentTapBarPerfectZoneScale() -> Double {
        if mode == .precision {
            return precisionZoneScale
        }
        if mode == .tinyWindow {
            return tinyWindowZoneScale
        }
        if mode == .hardcoreCombo, hardcorePenaltyTapsRemaining > 0 {
            return GameConfig.hardcorePenaltyPerfectScale
        }
        return mode.perfectZoneScale
    }

    private func syncTapBarPerfectZoneScale() {
        let newScale = currentTapBarPerfectZoneScale()
        if abs(tapBarPerfectZoneScale - newScale) > 0.0001 {
            tapBarPerfectZoneScale = newScale
        }
    }
}

/// Holds the open "round end → Game Over visible" interval across views.
@MainActor
enum PerfRoundEnd {
    static var pending: PerfInterval?
    static func complete() {
        pending?.end()
        pending = nil
    }
}

// MARK: - DisplayLinkProxy (breaks RunLoop → CADisplayLink → ViewModel retain cycle)
private class DisplayLinkProxy {
    private let callback: (CADisplayLink) -> Void

    init(callback: @escaping (CADisplayLink) -> Void) {
        self.callback = callback
    }

    @objc func tick(_ link: CADisplayLink) {
        callback(link)
    }
}
