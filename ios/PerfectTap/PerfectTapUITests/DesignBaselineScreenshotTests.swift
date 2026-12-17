import XCTest

/// 1.2.1 Wave 1 / A1: baseline screenshots for docs/ux/AUDIT_1.2.1.he.md.
/// Read-only tour of existing screens. ALWAYS offline: `-PTUITestOfflineBackend`
/// (no Supabase traffic, no anonymous user) and `-PTUITestNoAds`. It never signs
/// in, never buys, never claims a reward and never spins the wheel.
/// Screenshots are attached (.keepAlways) and exported from the .xcresult into
/// docs/ux/screens/1.2.1-baseline/.
final class DesignBaselineScreenshotTests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = true
        FQAOrientation.applyIfRequested()   // QA: TEST_RUNNER_PT_QA_ORIENTATION (no-op when unset)
    }

    // MARK: Screens

    func test_01_onboarding_and_tutorial() {
        app = XCUIApplication()
        app.launchArguments += ["-PTUITestOfflineBackend", "-PTUITestNoAds"]
        app.launch()
        let chooseName = app.staticTexts["Choose Your Name"]
        if chooseName.waitForExistence(timeout: 30) {
            shot("onboarding-set-username")
            let field = app.textFields.element(boundBy: 0)
            if field.waitForExistence(timeout: 3) {
                field.tap()
                field.typeText("baseline")
                if app.buttons["LET'S GO!"].exists { app.buttons["LET'S GO!"].tap() }
            }
        }
        if app.buttons["Skip"].waitForExistence(timeout: 6) {
            sleep(1)
            shot("tutorial-first-launch")
            app.buttons["Skip"].tap()
        }
        XCTAssertTrue(app.buttons["PLAY"].waitForExistence(timeout: 20))
    }

    func test_02_home() {
        launch()
        sleep(2)
        shot("home-top")
        app.swipeUp()
        sleep(1)
        shot("home-scrolled")
    }

    func test_03_home_tutorial_replay() {
        launch()
        tapButton("HOW TO PLAY", scroll: true)
        sleep(1)
        shot("tutorial-how-to-play")
    }

    func test_04_mode_select() {
        launch()
        app.buttons["PLAY"].tap()
        XCTAssertTrue(app.staticTexts["SELECT MODE"].waitForExistence(timeout: 6))
        sleep(1)
        shot("mode-select")
    }

    func test_05_game_revive_gameover() {
        launch()
        XCTAssertTrue(openMode("CLASSIC"))
        let tap = app.buttons["TAP!"]
        XCTAssertTrue(tap.waitForExistence(timeout: 10))
        shot("game-countdown")
        sleep(4)
        shot("game-idle-hud")
        var sawRevive = false
        for _ in 0..<260 {
            if app.staticTexts["CONTINUE?"].exists { sawRevive = true; break }
            if app.buttons["HOME"].exists { break }
            guard tap.exists else { break }
            tap.tap()
        }
        if sawRevive {
            sleep(1)
            shot("revive-modal")
            let giveUp = app.buttons["Give Up"]
            let enabled = NSPredicate(format: "isEnabled == true")
            _ = XCTWaiter.wait(for: [expectation(for: enabled, evaluatedWith: giveUp)], timeout: 8)
            giveUp.tap()
        }
        XCTAssertTrue(app.buttons["HOME"].waitForExistence(timeout: 10))
        sleep(2)
        shot("game-over-top")
        app.swipeUp()
        sleep(1)
        shot("game-over-scrolled")
    }

    func test_06_shop_and_studio() {
        launch()
        tapButton("SHOP", scroll: true)
        sleep(2)
        shot("shop")
        let studio = app.buttons["Studio"]
        if studio.waitForExistence(timeout: 8) {
            studio.tap()
            sleep(2)
            shot("studio")
        }
    }

    func test_07_profile() { simple("PROFILE", "profile") }
    func test_08_friends() { simple("FRIENDS", "social-friends") }
    func test_09_duel_lobby() { simple("DUEL", "social-duel-lobby") }
    func test_10_leaderboard() { simple("LEADERBOARD", "leaderboard", wait: 6) }
    func test_11_quests() { simple("QUESTS", "progression-quests") }
    func test_12_challenges() { simple("CHALLENGE", "progression-challenges") }
    func test_13_season() { simple("SEASON", "progression-season") }
    func test_14_daily() { simple("DAILY", "progression-daily") }
    func test_15_wheel() { simple("WHEEL", "progression-wheel") }
    func test_16_achievements() { simple("ACHIEVE", "progression-achievements") }
    func test_17_timing_progress() { simple("PROGRESS", "progression-timing") }
    func test_18_settings() {
        simple("SETTINGS", "settings-top")
        app.swipeUp()
        sleep(1)
        shot("settings-scrolled")
    }

    /// Accessibility spot check: largest accessibility text size on Home.
    func test_19_home_ax_xxxl() {
        launch(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        sleep(2)
        shot("home-a11y-xxxl")
    }

    // MARK: Helpers

    private func simple(_ button: String, _ name: String, wait: UInt32 = 2) {
        launch()
        tapButton(button, scroll: true)
        sleep(wait)
        shot(name)
    }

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

    private func tapButton(_ label: String, scroll: Bool) {
        for _ in 0..<4 {
            let exact = app.buttons[label]
            if exact.exists && exact.isHittable { exact.tap(); return }
            let contains = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
            if contains.exists && contains.isHittable { contains.tap(); return }
            if scroll { app.swipeUp() } else { break }
        }
        XCTFail("button not found: \(label)")
    }

    private func openMode(_ title: String) -> Bool {
        guard app.buttons["PLAY"].waitForExistence(timeout: 12) else { return false }
        app.buttons["PLAY"].tap()
        guard app.staticTexts["SELECT MODE"].waitForExistence(timeout: 6) else { return false }
        for _ in 0..<8 {
            let card = app.buttons.containing(.staticText, identifier: title).firstMatch
            if card.exists { card.tap(); return true }
            let text = app.staticTexts[title]
            if text.exists { text.tap(); return true }
            app.swipeUp()
        }
        return false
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
            field.typeText("baseline")
            if app.buttons["LET'S GO!"].exists { app.buttons["LET'S GO!"].tap() }
        }
    }

    private func dismissTutorialIfNeeded() {
        let skip = app.buttons["Skip"]
        if skip.waitForExistence(timeout: 4) { skip.tap() }
    }
}
