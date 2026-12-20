import XCTest

/// 1.2.1 Wave 3 / Agent F (independent QA): Dynamic Type AX5, VoiceOver
/// accessibility audits and push-flag UI checks on key screens.
///
/// ALWAYS offline: `-PTUITestOfflineBackend` (no Supabase traffic, no anonymous
/// user) and `-PTUITestNoAds`. Never signs in, never buys, never claims, never
/// taps a push toggle (that would show the iOS permission prompt).
///
/// Audits RECORD issues (attachment + `F-AUDIT` log lines) and do not fail on
/// them: the issue list is a QA finding, not a regression gate. A test fails
/// only when its screen cannot be reached or a hard expectation is broken.
final class FQAAccessibilityUITests: XCTestCase {

    private var app: XCUIApplication!
    private static let ax5 = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    override func setUpWithError() throws {
        continueAfterFailure = true
        FQAOrientation.applyIfRequested()   // QA: TEST_RUNNER_PT_QA_ORIENTATION (no-op when unset)
    }

    // MARK: Dynamic Type AX5 (largest accessibility size)

    func test_ax5_home() {
        launch(Self.ax5)
        sleep(2)
        shot("ax5-home-top")
        XCTAssertTrue(app.buttons["PLAY"].isHittable, "PLAY not hittable at AX5")
        app.swipeUp()
        sleep(1)
        shot("ax5-home-scrolled")
    }

    func test_ax5_shop() {
        launch(Self.ax5)
        XCTAssertTrue(tapButton("SHOP"))
        sleep(2)
        shot("ax5-shop")
    }

    func test_ax5_friends() {
        launch(Self.ax5)
        XCTAssertTrue(tapButton("FRIENDS"))
        sleep(2)
        shot("ax5-friends")
    }

    func test_ax5_game_over() {
        launch(Self.ax5)
        XCTAssertTrue(reachGameOver(), "Game Over not reached at AX5")
        sleep(2)
        shot("ax5-game-over-top")
        XCTAssertTrue(app.buttons["HOME"].exists)
        app.swipeUp()
        sleep(1)
        shot("ax5-game-over-scrolled")
    }

    func test_ax5_settings() {
        launch(Self.ax5)
        XCTAssertTrue(tapButton("SETTINGS"))
        sleep(2)
        shot("ax5-settings-top")
        app.swipeUp()
        sleep(1)
        shot("ax5-settings-scrolled")
    }

    // MARK: VoiceOver / accessibility audit (Xcode 15+, iOS 17+)

    func test_audit_home() throws { launch(); sleep(2); try audit("home") }

    func test_audit_shop() throws {
        launch()
        XCTAssertTrue(tapButton("SHOP"))
        sleep(2)
        try audit("shop")
    }

    func test_audit_friends() throws {
        launch()
        XCTAssertTrue(tapButton("FRIENDS"))
        sleep(2)
        try audit("friends")
    }

    func test_audit_settings() throws {
        launch()
        XCTAssertTrue(tapButton("SETTINGS"))
        sleep(2)
        try audit("settings")
    }

    func test_audit_game_over() throws {
        launch()
        XCTAssertTrue(reachGameOver(), "Game Over not reached")
        sleep(2)
        try audit("game-over")
    }

    // MARK: Push flag (D2) UI checks

    /// Flag OFF (the shipped value in every configuration): no NOTIFICATIONS
    /// section and no permission prompt.
    func test_push_flag_off_settings_has_no_notifications_section() {
        launch()
        XCTAssertFalse(springboardAlertShown(), "a system alert appeared at launch with the push flag OFF")
        XCTAssertTrue(tapButton("SETTINGS"))
        sleep(2)
        for _ in 0..<4 {
            XCTAssertFalse(app.staticTexts["NOTIFICATIONS"].exists, "NOTIFICATIONS section visible with flag OFF")
            XCTAssertFalse(app.switches["settings.push.enabled"].exists)
            app.swipeUp()
        }
        shot("push-flag-off-settings")
    }

    /// DEBUG-only `-PTPushEnabled`: the permission prompt is never shown at
    /// launch (only from the Settings toggle, which this test does NOT tap);
    /// the section renders at default size and AX5 and is audited.
    func test_push_flag_on_no_prompt_at_launch_and_section_renders() throws {
        launch(["-PTPushEnabled"])
        sleep(2)
        XCTAssertFalse(springboardAlertShown(), "a system alert (permission prompt?) appeared at launch")
        XCTAssertTrue(tapButton("SETTINGS"))
        sleep(2)
        let header = app.staticTexts["NOTIFICATIONS"]
        for _ in 0..<5 where !header.exists { app.swipeUp() }
        XCTAssertTrue(header.exists, "NOTIFICATIONS section missing with -PTPushEnabled")
        XCTAssertFalse(springboardAlertShown(), "a system alert appeared while showing the section")
        shotPushSection("push-flag-on-settings-section")
        try audit("settings-push-section")
    }

    func test_push_flag_on_section_ax5() {
        launch(["-PTPushEnabled"] + Self.ax5)
        XCTAssertTrue(tapButton("SETTINGS"))
        sleep(2)
        let header = app.staticTexts["NOTIFICATIONS"]
        for _ in 0..<8 where !header.exists { app.swipeUp() }
        XCTAssertTrue(header.exists, "NOTIFICATIONS section missing at AX5")
        shotPushSection("ax5-push-settings-section")
        XCTAssertFalse(springboardAlertShown())
    }

    // MARK: Helpers

    /// `exists` is also true for text below the fold, so scroll until it is really
    /// on screen: first the main switch, then the end of the explanation under it.
    /// At AX5 the two do not fit together on a small screen.
    private func shotPushSection(_ name: String) {
        let toggle = app.switches["settings.push.enabled"]
        let note = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Friend requests, duel invitations")).firstMatch
        let bottom = app.windows.firstMatch.frame.maxY - 20
        func scroll(until visible: () -> Bool) {
            for _ in 0..<14 where !visible() { app.swipeUp(velocity: .slow) }
        }
        scroll { toggle.isHittable && toggle.frame.maxY <= bottom }
        XCTAssertTrue(toggle.isHittable, "the push switch is not on screen")
        shot(name)
        scroll { note.exists && note.frame.maxY <= bottom }
        XCTAssertTrue(note.exists && note.frame.maxY <= bottom, "the explanation is not fully on screen")
        shot(name + "-explanation")
    }

    private func audit(_ screen: String) throws {
        guard #available(iOS 17.0, *) else {
            print("F-AUDIT-SUMMARY \(screen) skipped (performAccessibilityAudit needs iOS 17)")
            return
        }
        try runAudit(screen)
    }

    @available(iOS 17.0, *)
    private func runAudit(_ screen: String) throws {
        var lines: [String] = []
        try app.performAccessibilityAudit(for: .all) { issue in
            let element = issue.element.map { "\($0.elementType.rawValue):\($0.label.prefix(40))" } ?? "-"
            let line = "F-AUDIT \(screen) | \(Self.name(of: issue.auditType)) | \(issue.compactDescription) | \(element)"
            lines.append(line)
            print(line)
            return true   // record, do not fail
        }
        print("F-AUDIT-SUMMARY \(screen) issues=\(lines.count)")
        let a = XCTAttachment(string: (["screen=\(screen) issues=\(lines.count)"] + lines).joined(separator: "\n"))
        a.name = "audit-\(screen)"
        a.lifetime = .keepAlways
        add(a)
        shot("audit-\(screen)")
    }

    @available(iOS 17.0, *)
    private static func name(of t: XCUIAccessibilityAuditType) -> String {
        switch t {
        case .contrast: return "contrast"
        case .elementDetection: return "elementDetection"
        case .hitRegion: return "hitRegion"
        case .sufficientElementDescription: return "sufficientElementDescription"
        case .dynamicType: return "dynamicType"
        case .textClipped: return "textClipped"
        case .trait: return "trait"
        default: return "other(\(t.rawValue))"
        }
    }

    private func springboardAlertShown() -> Bool {
        XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.waitForExistence(timeout: 2)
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

    private func reachGameOver() -> Bool {
        guard app.buttons["PLAY"].waitForExistence(timeout: 12) else { return false }
        app.buttons["PLAY"].tap()
        guard app.staticTexts["SELECT MODE"].waitForExistence(timeout: 8) else { return false }
        var opened = false
        for _ in 0..<8 {
            let card = app.buttons.containing(.staticText, identifier: "CLASSIC").firstMatch
            if card.exists { card.tap(); opened = true; break }
            let text = app.staticTexts["CLASSIC"]
            if text.exists { text.tap(); opened = true; break }
            app.swipeUp()
        }
        guard opened else { return false }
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
        return app.waitForGameOver(timeout: 12)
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
