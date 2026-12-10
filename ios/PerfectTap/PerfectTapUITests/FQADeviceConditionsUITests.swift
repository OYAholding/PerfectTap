import XCTest

/// 1.2.1 G / Agent F (independent QA): device conditions (orientation, Reduce
/// Motion) for the existing screenshot / accessibility classes.
///
/// ALWAYS offline: `-PTUITestOfflineBackend` (no Supabase traffic, no anonymous
/// user) and `-PTUITestNoAds`. Never signs in, never buys, never claims.
///
/// Environment (pass as `TEST_RUNNER_<name>` to xcodebuild):
/// - `PT_QA_ORIENTATION` = `landscapeLeft` | `landscapeRight` | `portrait`:
///   applied in `setUp` of this class and of DesignBaselineScreenshotTests,
///   FQAAccessibilityUITests and CosmeticStudioQAUITests.
/// - `PT_QA_EXPECT_RM` = `1` | `0`: expected iOS Reduce Motion state (set on
///   the simulator before the run). When absent the state is only recorded.
enum FQAOrientation {
    static var requested: UIDeviceOrientation? {
        switch ProcessInfo.processInfo.environment["PT_QA_ORIENTATION"] {
        case "landscapeLeft": return .landscapeLeft
        case "landscapeRight": return .landscapeRight
        case "portrait": return .portrait
        default: return nil
        }
    }

    static func applyIfRequested() {
        guard let o = requested else { return }
        if XCUIDevice.shared.orientation != o { XCUIDevice.shared.orientation = o }
    }
}

final class FQADeviceConditionsUITests: XCTestCase {

    private var app: XCUIApplication!
    private static let rmOnText = "Reduce Motion is on in iOS settings"
    private static let rmOffText = "Reduced or Off removes particles"

    override func setUpWithError() throws {
        continueAfterFailure = true
        FQAOrientation.applyIfRequested()
    }

    // MARK: Orientation

    /// The app window really is landscape when landscape was requested.
    func test_00_orientation_effective() {
        launch()
        sleep(1)
        let frame = app.windows.firstMatch.frame
        print("F-ORIENT requested=\(ProcessInfo.processInfo.environment["PT_QA_ORIENTATION"] ?? "-") device=\(XCUIDevice.shared.orientation.rawValue) window=\(frame)")
        shot("orientation-home")
        switch FQAOrientation.requested {
        case .landscapeLeft?, .landscapeRight?:
            XCTAssertGreaterThan(frame.width, frame.height, "window is not landscape: \(frame)")
        case .portrait?:
            XCTAssertGreaterThan(frame.height, frame.width, "window is not portrait: \(frame)")
        default: break
        }
    }

    // MARK: Reduce Motion

    /// Settings → VISUAL EFFECTS shows a Reduce-Motion-specific caption driven by
    /// SwiftUI `\.accessibilityReduceMotion`: proves whether RM reaches the app.
    func test_01_reduce_motion_reaches_app() {
        launch()
        XCTAssertTrue(tapButton("SETTINGS"))
        sleep(2)
        let on = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", Self.rmOnText)).firstMatch
        let off = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", Self.rmOffText)).firstMatch
        for _ in 0..<8 where !on.exists && !off.exists { app.swipeUp() }
        let state = on.exists ? "ON" : (off.exists ? "OFF" : "NOT-FOUND")
        print("F-RM settings_caption=\(state)")
        shot("rm-settings-visual-effects-\(state)")
        XCTAssertNotEqual(state, "NOT-FOUND", "VISUAL EFFECTS caption not found")
        switch ProcessInfo.processInfo.environment["PT_QA_EXPECT_RM"] {
        case "1": XCTAssertEqual(state, "ON", "Reduce Motion expected ON in the app")
        case "0": XCTAssertEqual(state, "OFF", "Reduce Motion expected OFF in the app")
        default: break
        }
    }

    /// Game Over: XP bar (0.8 s ease after 0.4 s delay without RM, instant with RM)
    /// and scale/move transitions. Burst of screenshots from the moment HOME exists.
    func test_02_game_over_burst() {
        launch()
        XCTAssertTrue(reachGameOver(), "Game Over not reached")
        let t0 = Date()
        for (i, delay) in [0.0, 0.15, 0.3, 0.5, 0.8, 1.6].enumerated() {
            let wait = delay - Date().timeIntervalSince(t0)
            if wait > 0 { usleep(UInt32(wait * 1_000_000)) }
            shot(String(format: "rm-gameover-%02d-t%.2f", i, Date().timeIntervalSince(t0)))
        }
    }

    /// Gameplay: legacy particles / feedback animation are off at EffectsLevel
    /// `.reduced` (RM caps Full to Reduced). Shots right after each tap.
    func test_03_gameplay_feedback_burst() {
        launch()
        XCTAssertTrue(openMode("ZEN"))
        let tap = app.buttons["TAP!"]
        XCTAssertTrue(tap.waitForExistence(timeout: 10))
        sleep(4)
        let point = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: tap.frame.midX, dy: tap.frame.midY))
        let perfectTexts = app.staticTexts.matching(identifier: "PERFECT")
        let idle = perfectTexts.count
        var shots = 0
        for i in 0..<150 where shots < 3 {
            point.tap()
            if perfectTexts.count > idle {
                shot("rm-gameplay-perfect-\(shots)")
                shots += 1
                usleep(600_000)
            }
            usleep(UInt32(90_000 + (i % 7) * 37_000))
        }
        print("F-RM gameplay_perfect_shots=\(shots)")
        if shots == 0 { shot("rm-gameplay-no-perfect") }
    }

    /// Lucky Wheel: result appears after 0.3 s with RM, 3.6 s without. Needs a
    /// server day; the offline backend has none, so the spin is normally UNAVAILABLE.
    func test_04_lucky_wheel_timing() throws {
        launch()
        XCTAssertTrue(tapButton("WHEEL"))
        sleep(3)
        shot("rm-wheel")
        let spin = app.buttons["SPIN!"]
        guard spin.exists, spin.isEnabled else {
            let label = app.buttons.matching(NSPredicate(format: "label IN %@", ["UNAVAILABLE", "COME BACK TOMORROW"])).firstMatch.label
            print("F-RM wheel spin_unavailable label=\(label)")
            throw XCTSkip("Wheel cannot spin offline (button: \(label)); RM wheel timing not observable without a backend")
        }
        let t0 = Date()
        spin.tap()
        let won = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "You won")).firstMatch
        let appeared = won.waitForExistence(timeout: 8)
        print("F-RM wheel result_after=\(Date().timeIntervalSince(t0)) appeared=\(appeared)")
        shot("rm-wheel-after-spin")
    }

    // MARK: Helpers

    private func launch(_ extra: [String] = []) {
        app = XCUIApplication()
        app.launchArguments += ["-PTUITestOfflineBackend", "-PTUITestNoAds"] + extra
        app.launch()
        completeOnboardingIfNeeded()
        dismissTutorialIfNeeded()
        XCTAssertTrue(app.buttons["PLAY"].waitForExistence(timeout: 20), "Home not reached")
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    @discardableResult
    private func tapButton(_ label: String) -> Bool {
        for _ in 0..<6 {
            let exact = app.buttons[label]
            if exact.exists && exact.isHittable { exact.tap(); return true }
            let contains = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
            if contains.exists && contains.isHittable { contains.tap(); return true }
            app.swipeUp()
        }
        XCTFail("button not found: \(label)")
        return false
    }

    private func openMode(_ title: String) -> Bool {
        guard app.buttons["PLAY"].waitForExistence(timeout: 12) else { return false }
        app.buttons["PLAY"].tap()
        guard app.staticTexts["SELECT MODE"].waitForExistence(timeout: 8) else { return false }
        for _ in 0..<8 {
            let card = app.buttons.containing(.staticText, identifier: title).firstMatch
            if card.exists { card.tap(); return true }
            let text = app.staticTexts[title]
            if text.exists { text.tap(); return true }
            app.swipeUp()
        }
        return false
    }

    private func reachGameOver() -> Bool {
        guard openMode("CLASSIC") else { return false }
        let tap = app.buttons["TAP!"]
        guard tap.waitForExistence(timeout: 10) else { return false }
        sleep(4)
        for _ in 0..<300 {
            if app.staticTexts["CONTINUE?"].exists {
                let giveUp = app.buttons["Give Up"]
                let enabled = NSPredicate(format: "isEnabled == true")
                _ = XCTWaiter.wait(for: [expectation(for: enabled, evaluatedWith: giveUp)], timeout: 8)
                giveUp.tap()
                break
            }
            if app.buttons["HOME"].exists { break }
            guard tap.exists else { break }
            tap.tap()
        }
        return app.buttons["HOME"].waitForExistence(timeout: 12)
    }

    private func completeOnboardingIfNeeded() {
        let chooseName = app.staticTexts["Choose Your Name"]
        let play = app.buttons["PLAY"]
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline && !chooseName.exists && !play.exists { _ = chooseName.waitForExistence(timeout: 1) }
        guard chooseName.exists else { return }
        let field = app.textFields.element(boundBy: 0)
        if field.waitForExistence(timeout: 3) {
            field.tap()
            field.typeText("fqa")
            if app.buttons["LET'S GO!"].exists { app.buttons["LET'S GO!"].tap() }
        }
    }

    private func dismissTutorialIfNeeded() {
        let skip = app.buttons["Skip"]
        if skip.waitForExistence(timeout: 4) { skip.tap() }
    }
}
