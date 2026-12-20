import XCTest

/// 1.2.1 G (UX gaps): owner-review screenshots of the popups and the screens
/// changed by docs/ux/GAPS_G_1.2.1.he.md. ALWAYS offline
/// (`-PTUITestOfflineBackend -PTUITestNoAds`). Popups that cannot happen
/// offline are enqueued by the DEBUG-only `-PTUITestPresentationSample <name>`
/// (PresentationReviewSamples) through the real PresentationCenter.
/// Never signs in, buys, claims or accepts anything. Screenshots are attached
/// (.keepAlways) exactly like DesignBaselineScreenshotTests.
final class UXReviewScreenshotTests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    // MARK: Popups (DEBUG samples)

    func test_01_popup_duel_invite() {
        sample("invite", waitFor: app_button("Accept"), shot: "popup-duel-invite")
    }

    func test_02_popup_play_now() {
        sample("playNow", waitFor: app_button("Play duel"), shot: "popup-duel-accepted-play-now")
    }

    func test_03_popup_personal_best() {
        sample("personalBest", waitFor: app_button("Continue"), shot: "popup-personal-best")
    }

    func test_04_popup_reward_toast() {
        sample("rewardToast", waitFor: { $0.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "coin")).firstMatch },
               shot: "popup-reward-confirmed-toast")
    }

    func test_05_popup_offline_error() {
        sample("offlineError", waitFor: app_button("Retry"), shot: "popup-offline-error-banner")
    }

    // MARK: Changed screens

    func test_06_shop_themes_and_tapfx_swatches() {
        launch()
        tapButton("SHOP", scroll: true)
        sleep(2)
        shot("shop-themes-swatches")
        let fx = app.buttons["Tap FX"]
        if fx.waitForExistence(timeout: 5) {
            fx.tap()
            sleep(1)
            shot("shop-tapfx-swatches")
        }
        let avatars = app.buttons["Avatars"]
        if avatars.waitForExistence(timeout: 5) {
            avatars.tap()
            sleep(1)
            shot("shop-avatars")
        }
    }

    func test_07_tutorial_starter_picker() {
        launch()
        tapButton("HOW TO PLAY", scroll: true)
        let next = app.buttons["NEXT"]
        for _ in 0..<6 where next.waitForExistence(timeout: 3) { next.tap(); sleep(1) }
        shot("tutorial-starter-picker")
    }

    func test_08_game_over_personal_best() {
        launch()
        XCTAssertTrue(openMode("CLASSIC"))
        let tap = app.buttons["TAP!"]
        XCTAssertTrue(tap.waitForExistence(timeout: 10))
        sleep(4)
        for _ in 0..<260 {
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
        XCTAssertTrue(app.waitForGameOver(timeout: 10))
        sleep(2)
        // The badge exists only when this round beat the stored best.
        if app.otherElements["gameOver.personalBest"].exists || app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "NEW CLASSIC BEST")).firstMatch.exists {
            shot("game-over-personal-best")
        } else {
            shot("game-over-no-new-best")
        }
    }

    func test_12_popup_collection_complete() {
        sample("collectionComplete", waitFor: app_button("Continue"), shot: "popup-collection-complete")
    }

    /// REVISE 2026-12-18: the celebration in the REAL flow. A round that beats an
    /// existing best opens it once; a tap outside the card closes it at once.
    func test_13_real_record_celebrates_once_and_closes_on_tap() {
        launch()
        for round in 1...4 {
            XCTAssertTrue(openMode("TIMED"), "round \(round)")
            let tap = app.buttons["TAP!"]
            XCTAssertTrue(tap.waitForExistence(timeout: 10))
            sleep(4)
            // Timed: a miss never ends the round, so more taps reliably score more.
            // The last round taps to the end: an earlier run on the same install may
            // have left a best that the shorter rounds cannot beat.
            for _ in 0..<(round == 4 ? 1_000 : round * 25 - 15) {
                guard tap.exists else { break }
                tap.tap()
            }
            // The round ends only when its 60-second timer does.
            let dismiss = app.buttons["celebration.dismiss"]
            let ended = NSPredicate { _, _ in self.app.buttons["HOME"].exists || dismiss.exists }
            wait(for: [expectation(for: ended, evaluatedWith: nil)], timeout: 75)
            if dismiss.waitForExistence(timeout: 4) {
                sleep(1)
                shot("game-over-record-celebration")
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
                XCTAssertTrue(dismiss.waitForNonExistence(timeout: 3), "a tap closes the celebration")
                XCTAssertTrue(app.buttons["HOME"].exists)
                XCTAssertFalse(dismiss.waitForExistence(timeout: 3), "never shown twice for one round")
                shot("game-over-after-celebration")
                return
            }
            XCTAssertTrue(app.buttons["HOME"].waitForExistence(timeout: 10))
            app.buttons["HOME"].tap()
        }
        XCTFail("no round beat an existing best in 4 rounds (a high best left by earlier runs? uninstall the app first)")
    }

    /// Above the card, and at the very bottom, outside the safe area. Not in the
    /// status bar: iOS keeps those taps (the same dimming gets the bottom ones).
    func test_15_celebration_closes_on_tap_anywhere() {
        for y in [0.15, 0.975] {
            launch(["-PTUITestPresentationSample", "personalBest"])
            let dismiss = app.buttons["celebration.dismiss"]
            XCTAssertTrue(dismiss.waitForExistence(timeout: 20))
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: y)).tap()
            XCTAssertTrue(dismiss.waitForNonExistence(timeout: 3), "a tap at y=\(y) closes it")
        }
    }

    /// The Revive modal as it ships: the approved red heart (O4).
    func test_14_revive_modal() {
        launch()
        XCTAssertTrue(openMode("CLASSIC"))
        let tap = app.buttons["TAP!"]
        XCTAssertTrue(tap.waitForExistence(timeout: 10))
        sleep(4)
        for _ in 0..<260 {
            if app.staticTexts["CONTINUE?"].exists { break }
            guard tap.exists else { break }
            tap.tap()
        }
        XCTAssertTrue(app.staticTexts["CONTINUE?"].waitForExistence(timeout: 5))
        sleep(1)
        shot("revive-modal")
        app.buttons["Give Up"].tap()
        XCTAssertTrue(app.waitForGameOver(timeout: 10))
    }

    func test_09_profile_and_friends_avatars() {
        launch()
        tapButton("PROFILE", scroll: true)
        sleep(2)
        shot("profile-avatar")
        launch()
        tapButton("FRIENDS", scroll: true)
        sleep(2)
        shot("friends-own-card-avatar")
    }

    // MARK: Helpers

    /// Buttons carry a fuller VoiceOver label ("Accept duel from Maya"), so match the prefix.
    private func app_button(_ label: String) -> (XCUIApplication) -> XCUIElement {
        { $0.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch }
    }

    private func sample(_ name: String, waitFor element: (XCUIApplication) -> XCUIElement, shot shotName: String) {
        launch(["-PTUITestPresentationSample", name])
        let target = element(app)
        XCTAssertTrue(target.waitForExistence(timeout: 20), "sample \(name) not shown")
        sleep(1)
        shot(shotName)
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
            field.typeText("uxreview")
            if app.buttons["LET'S GO!"].exists { app.buttons["LET'S GO!"].tap() }
        }
    }

    private func dismissTutorialIfNeeded() {
        let skip = app.buttons["Skip"]
        if skip.waitForExistence(timeout: 4) { skip.tap() }
    }
}
