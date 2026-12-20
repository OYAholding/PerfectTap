import StoreKitTest
import XCTest

/// 1.2.1 G: owner-review screenshots of the screens the other screenshot
/// classes cannot reach. ALWAYS offline (`-PTUITestOfflineBackend
/// -PTUITestNoAds`); the DEBUG-only `-PTUITestReviewScene <name>` opens the real
/// screen with sample data (ReviewScene.swift). Every test proves the intended
/// screen is visible before it captures. Never buys, claims or accepts anything.
/// Run on iOS 18.5 or 26.2: the local StoreKit session of test_01 fails on 26.5.
final class MissingScreensScreenshotTests: XCTestCase {

    private var app: XCUIApplication!
    private var storeKitSession: SKTestSession?

    override func setUpWithError() throws {
        continueAfterFailure = false   // never attach a screenshot of the wrong screen
    }

    override func tearDown() {
        storeKitSession = nil
        super.tearDown()
    }

    // MARK: Store

    func test_01_store_coin_packs_and_remove_ads() throws {
        let config = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("StoreKit/PerfectTap.storekit")
        let session = try SKTestSession(contentsOf: config)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        storeKitSession = session

        launchHome(["-PTIAPPreview"])
        tapHomeButton("SHOP")
        tap(app.buttons["BUY COINS"])
        for pack in ["500", "1200", "3000", "8000"] {
            let price = app.staticTexts["iap.com.perfecttap.coins.\(pack).price"]
            waitVisible(price, timeout: 20)
            XCTAssertTrue(price.label.contains("$"), "Coin pack \(pack) has no StoreKit price: \(price.label)")
        }
        let removeAds = app.buttons["iap.removeAds.price"]
        waitVisible(removeAds)
        XCTAssertTrue(removeAds.label.contains("$"), "Remove Ads has no StoreKit price: \(removeAds.label)")
        shot("store-coin-packs-remove-ads")
    }

    // MARK: Friends

    func test_02_friends_list() {
        openFriends()
        shot("friends-list", showing: ["Maya", "Dana", "Tal", "Omer", "Lior"].map {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", $0 + ", level")).firstMatch
        })
    }

    /// Friend requests and duel invites share one tab and fit on one screen.
    func test_03_friends_requests_and_duel_invites() {
        openFriends(tab: "Requests")
        shot("friends-requests-and-duel-invites", showing: [
            app.buttons["Accept friend request from Noam"], app.buttons["Cancel friend request to Adi"],
            app.staticTexts["DUEL INVITES"], app.buttons["Accept duel from Maya"],
            app.buttons["Cancel duel invite to Dana"],
        ])
    }

    func test_04_friends_recent() {
        openFriends(tab: "Recent")
        waitVisible(app.staticTexts["RECENT OPPONENTS"])
        waitVisible(app.staticTexts["Maya"])
        shot("friends-recent")
    }

    func test_05_friends_history() {
        openFriends(tab: "History")
        for label in ["Win against Maya", "Loss against Gal", "Tie against Dana"] {
            waitVisible(element(labelPrefix: label))
        }
        shot("friends-history-win-loss-tie")
    }

    func test_06_friends_history_empty() {
        openFriends(scene: "friendsEmpty", tab: "History")
        waitVisible(app.staticTexts["No completed duels yet"])
        shot("friends-history-empty")
    }

    func test_07_friends_search_no_results() {
        openFriends()
        let field = app.textFields["Search players by username"]
        tap(field)
        field.typeText("nobody42\n")
        waitVisible(app.staticTexts["No players found"])
        shot("friends-search-no-results")
    }

    func test_08_blocked_players_empty() {
        openFriends(scene: "friendsEmpty")
        tap(app.buttons["Blocked players"])
        waitVisible(app.staticTexts["BLOCKED"])
        waitVisible(app.staticTexts["No blocked players"])
        shot("blocked-players-empty")
    }

    func test_09_friend_detail() {
        launch(scene: "friendDetail")
        waitVisible(app.staticTexts["MAYA"])
        waitVisible(app.staticTexts["Level 12"])
        shot("friend-detail")
        app.swipeUp()
        waitVisible(app.staticTexts["YOU VS MAYA"])
        shot("friend-detail-scrolled")
    }

    // MARK: Duel lobby

    func test_10_duel_lobby_waiting() {
        launch(scene: "duelLobbyWaiting")
        tap(app.buttons["CREATE DUEL"])
        waitVisible(app.staticTexts["K7M2QX"])
        waitVisible(app.staticTexts["Waiting for opponent…"])
        shot("duel-lobby-waiting")
    }

    func test_11_duel_lobby_joined() {
        launch(scene: "duelLobbyJoined")
        tap(app.buttons["CREATE DUEL"])
        waitVisible(app.staticTexts["joined!"])
        waitVisible(app.buttons["TAP TO PLAY →"])
        shot("duel-lobby-opponent-joined")
    }

    // MARK: Duel results

    func test_12_duel_results_win() { duelResult("duelWin", "YOU WIN!", "duel-results-win") }
    func test_13_duel_results_loss() { duelResult("duelLoss", "You Lose", "duel-results-loss") }
    func test_14_duel_results_tie() { duelResult("duelTie", "TIE!", "duel-results-tie") }

    // MARK: Leaderboard

    func test_15_leaderboard() {
        launch(scene: "leaderboard")
        waitVisible(app.staticTexts["LEADERBOARD"])
        // Text formats the number for the locale: "9,800" or "9800".
        waitVisible(app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "9.?800")).firstMatch)
        waitVisible(app.staticTexts["Maya"])
        shot("leaderboard-filled")
    }

    func test_16_leaderboard_load_failure() {
        launch(scene: "leaderboardError")
        waitVisible(element(labelPrefix: "Couldn't load the leaderboard"))
        shot("leaderboard-load-failure")
    }

    func test_17_leaderboard_empty() {
        launch(scene: "leaderboardEmpty")
        waitVisible(app.staticTexts["No scores yet. Be the first!"])
        shot("leaderboard-empty")
    }

    // MARK: Offline

    func test_18_offline_banner() {
        launchHome(["-PTUITestPresentationSample", "offlineError"])
        waitVisible(element(labelPrefix: "You're offline"), timeout: 20)
        shot("offline-banner-home")
    }

    /// The real path (ConnectivityMonitor), not a sample: shown on Home, Retry
    /// while still offline shows it again, and it leaves by itself.
    func test_18b_offline_banner_live() {
        launchHome(["-PTUITestNetworkLost"])
        let banner = element(labelPrefix: "You're offline")
        waitVisible(banner, timeout: 20)
        tap(app.buttons["Retry connection"].firstMatch)
        waitVisible(banner, timeout: 10)
        shot("offline-banner-live")
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: banner)
        wait(for: [gone], timeout: 20)
        XCTAssertTrue(app.buttons["PLAY"].isHittable)
    }

    func test_19_leaderboard_offline_with_banner() {
        launch(scene: "leaderboardError", ["-PTUITestPresentationSample", "offlineError"])
        waitVisible(element(labelPrefix: "Couldn't load the leaderboard"))
        waitVisible(element(labelPrefix: "You're offline"), timeout: 20)
        shot("leaderboard-offline-banner")
    }

    // MARK: Game Over

    func test_20_game_over_level_up() {
        launch(scene: "gameOverLevelUp")
        waitVisible(element(labelContains: "LEVEL UP! Level 8!"))
        shot("game-over-level-up")
    }

    func test_21_game_over_new_achievements() {
        launch(scene: "gameOverAchievements")
        waitVisible(app.staticTexts["NEW ACHIEVEMENTS!"])
        for title in ["Unstoppable", "Combo Master", "Sharpshooter"] { waitVisible(app.staticTexts[title]) }
        shot("game-over-new-achievements")
    }

    func test_22_game_over_duel_session() {
        launch(scene: "gameOverDuel")
        waitVisible(app.buttons["SEE DUEL RESULTS"])
        shot("game-over-duel-session")
    }

    // MARK: Tutorial

    func test_23_tutorial_pages() {
        launchHome()
        tapHomeButton("HOW TO PLAY")
        let titles = ["Welcome to PerfectTap!", "Accuracy Zones", "Build Combos", "Earn Coins", "14 Game Modes"]
        for (index, title) in titles.enumerated() {
            waitVisible(app.staticTexts[title])
            if index == titles.count - 1 { waitVisible(app.staticTexts["CHOOSE A FREE STARTER COSMETIC"]) }
            shot("tutorial-page-\(index + 1)")
            if index < titles.count - 1 { tap(app.buttons["NEXT"]) }
        }
    }

    // MARK: Progression

    func test_24_daily_rewards() {
        launch(scene: "dailyRewards")
        waitVisible(app.staticTexts["3 day streak"])
        waitVisible(app.buttons["CLAIM TODAY'S REWARD"])
        shot("daily-rewards-claimed-claimable-locked")
    }

    func test_25_season_pass() {
        launch(scene: "seasonPass")
        waitVisible(app.staticTexts["SEASON PASS"])
        shot("season-pass-claimed-claimable-locked", showing: [
            app.staticTexts["CLAIMED"], app.buttons["CLAIM"], app.staticTexts["LOCKED"].firstMatch,
        ])
    }

    // MARK: Mode select

    func test_26_mode_select_all_cards() {
        launchHome()
        tap(app.buttons["PLAY"])
        waitVisible(app.staticTexts["SELECT MODE"])
        var missing: Set<String> = ["CLASSIC", "PRACTICE SESSION", "ENDLESS", "TIMED", "SUDDEN DEATH", "COMBO FRENZY",
                                    "ZEN", "PRECISION", "CHAOS", "MIRROR", "INVISIBLE ZONE", "RUSH", "HARDCORE COMBO",
                                    "TINY WINDOW", "MINIMAL"]
        for page in 1...6 where !missing.isEmpty {
            let screen = app.windows.firstMatch.frame
            let shown = missing.filter { title in
                // The whole card, not only its title, must be on screen.
                let card = app.buttons.containing(.staticText, identifier: title).firstMatch
                let labelled = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
                let target = card.exists ? card : labelled
                return target.exists && screen.contains(target.frame)
            }
            if !shown.isEmpty { shot("mode-select-\(page)") }
            missing.subtract(shown)
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            from.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTAssertTrue(missing.isEmpty, "Mode cards never fully visible: \(missing.sorted())")
    }

    // MARK: Helpers

    private func duelResult(_ scene: String, _ title: String, _ name: String) {
        launch(scene: scene)
        waitVisible(app.staticTexts["DUEL RESULTS"])
        waitVisible(element(labelContains: title))
        waitVisible(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "rematch invite")).firstMatch)
        shot(name)
    }

    private func openFriends(scene: String = "friends", tab: String? = nil) {
        launch(scene: scene)
        waitVisible(app.staticTexts["FRIENDS"].firstMatch)
        guard let tab else { return }
        // The label gains ", N pending" when the tab has a badge.
        tap(app.buttons.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", tab, tab + ",")).firstMatch)
    }

    /// Starts the app; the review scene opens by itself once Home is ready.
    private func launch(scene: String, _ extra: [String] = []) {
        start(["-PTUITestReviewScene", scene] + extra)
    }

    private func launchHome(_ extra: [String] = []) {
        start(extra)
        waitVisible(app.buttons["PLAY"], timeout: 20)
    }

    private func start(_ extra: [String]) {
        app = XCUIApplication()
        app.launchArguments += ["-PTUITestOfflineBackend", "-PTUITestNoAds"] + extra
        app.launch()
        // First launch on this simulator only: choose a name, then skip the tutorial.
        let chooseName = app.staticTexts["Choose Your Name"]
        let play = app.buttons["PLAY"]
        let skip = app.buttons["Skip"]
        let deadline = Date().addingTimeInterval(40)
        while Date() < deadline {
            if chooseName.exists {
                let field = app.textFields.element(boundBy: 0)
                tap(field)
                field.typeText("Omer")
                tap(app.buttons["LET'S GO!"])
                // The tutorial follows only if this simulator has not shown it yet; else Home.
                let named = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: chooseName)
                wait(for: [named], timeout: 15)
            }
            if skip.exists { skip.tap(); return }
            if play.exists && play.isHittable { return }
            if app.buttons["Back"].exists { return }   // the review scene may open over Home before PLAY is seen
            if app.staticTexts["GAME OVER"].exists { return }   // a Game Over scene may open before Home is seen
            _ = play.waitForExistence(timeout: 0.5)
        }
        XCTFail("Home not reached")
    }

    private func element(labelPrefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", labelPrefix)).firstMatch
    }

    private func element(labelContains text: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// Exists and is really on screen (not covered, not scrolled away).
    private func waitVisible(_ element: XCUIElement, timeout: TimeInterval = 15,
                             file: StaticString = #filePath, line: UInt = #line) {
        let visible = expectation(for: NSPredicate(format: "exists == true AND isHittable == true"), evaluatedWith: element)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: timeout), .completed,
                       "Not visible: \(element)", file: file, line: line)
    }

    private func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        waitVisible(element, file: file, line: line)
        element.tap()
    }

    private func tapHomeButton(_ label: String) {
        let button = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
        for _ in 0..<4 where !(button.exists && button.isHittable) { app.swipeUp() }
        tap(button)
    }

    /// Every element must be visible. On a small screen some are below the fold:
    /// then the top is captured first and the rest after scrolling ("-scrolled").
    private func shot(_ name: String, showing elements: [XCUIElement]) {
        waitVisible(app.staticTexts.firstMatch)
        func isVisible(_ element: XCUIElement, _ timeout: TimeInterval) -> Bool {
            let visible = expectation(for: NSPredicate(format: "exists == true AND isHittable == true"), evaluatedWith: element)
            return XCTWaiter.wait(for: [visible], timeout: timeout) == .completed
        }
        let below = elements.enumerated().filter { !isVisible($0.element, $0.offset == 0 ? 10 : 2) }.map(\.element)
        shot(name)
        guard !below.isEmpty else { return }
        for element in below {
            for _ in 0..<4 where !(element.exists && element.isHittable) { app.swipeUp() }
            waitVisible(element)
        }
        shot(name + "-scrolled")
    }

    private func shot(_ name: String) {
        sleep(1)   // let push / fade animations settle
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
