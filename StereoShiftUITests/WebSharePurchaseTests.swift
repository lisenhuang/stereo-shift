import StoreKitTest
import XCTest

extension XCTestCase {
    @MainActor
    func webShareStore(app: XCUIApplication, purchase: String? = nil) async throws -> SKTestSession {
        // Register the app with the simulator before attaching StoreKit's test session.
        app.launch()
        app.terminate()
        let url = try XCTUnwrap(Bundle(for: WebSharePurchaseTests.self)
            .url(forResource: "WebSharePlans", withExtension: "storekit"))
        let store = try SKTestSession(contentsOf: url)
        store.resetToDefaultState()
        store.clearTransactions()
        store.disableDialogs = true
        store.timeRate = .realTime
        addTeardownBlock { store.clearTransactions(); store.resetToDefaultState() }
        if let purchase {
            // Let the app attach to the configured test storefront before recording the purchase.
            app.launch()
            _ = try await store.buyProduct(identifier: "com.huanglisen.stereoshift.video." + purchase)
            app.terminate()
        }
        return store
    }
}

@MainActor
final class WebSharePurchaseTests: XCTestCase {
    private func gallery(_ app: XCUIApplication) {
        app.launch()
        app.buttons["Gallery"].tap()
        XCTAssertTrue(app.buttons["Start Network Share"].waitForExistence(timeout: 10))
    }

    func testFreeAccountAndRefundedLifetimePurchase() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-appLanguage", "english", "-AppleLanguages", "(en)"]
        let store = try await webShareStore(app: app)
        gallery(app)
        let start = app.buttons["Start Network Share"]
        start.tap()
        XCTAssertTrue(app.navigationBars["Upgrade"].waitForExistence(timeout: 8))
        app.buttons["Close"].tap()
        XCTAssertFalse(app.buttons["Stop Web Share"].exists)
        XCTAssertFalse(app.buttons["Enable Public Link"].exists)

        _ = try await store.buyProduct(identifier: "com.huanglisen.stereoshift.video.lifetime")
        XCTAssertTrue(app.buttons["manageSharedPhotos"].waitForExistence(timeout: 15))
        start.tap()
        XCTAssertTrue(app.buttons["Stop Web Share"].waitForExistence(timeout: 8))
        let purchase = try XCTUnwrap(store.allTransactions().first)
        try store.refundTransaction(identifier: purchase.identifier)
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["Enable Public Link"].exists)
        start.tap()
        XCTAssertTrue(app.navigationBars["Upgrade"].waitForExistence(timeout: 8))
    }

    func testWeeklyRenewalKeepsAnOpenShare() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-appLanguage", "english", "-AppleLanguages", "(en)"]
        let store = try await webShareStore(app: app)
        gallery(app)
        store.timeRate = .oneRenewalEveryMinute
        _ = try await store.buyProduct(identifier: "com.huanglisen.stereoshift.video.weekly")
        XCTAssertTrue(app.buttons["manageSharedPhotos"].waitForExistence(timeout: 10))
        app.buttons["Start Network Share"].tap()
        let stop = app.buttons["Stop Web Share"]
        XCTAssertTrue(stop.waitForExistence(timeout: 8))
        let deadline = Date().addingTimeInterval(85)
        while store.allTransactions().count < 2, Date() < deadline {
            XCTAssertTrue(stop.exists)
            try await Task.sleep(for: .seconds(1))
        }
        XCTAssertGreaterThanOrEqual(store.allTransactions().count, 2)
        try await Task.sleep(for: .seconds(3))
        XCTAssertTrue(stop.exists)
    }

    func testWeeklySubscriptionAndExpiration() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-appLanguage", "english", "-AppleLanguages", "(en)"]
        let store = try await webShareStore(app: app)
        gallery(app)
        store.timeRate = .oneRenewalEveryMinute
        _ = try await store.buyProduct(identifier: "com.huanglisen.stereoshift.video.weekly")
        let purchase = try XCTUnwrap(store.allTransactions().first)
        try store.disableAutoRenewForTransaction(identifier: purchase.identifier)
        XCTAssertTrue(app.buttons["manageSharedPhotos"].waitForExistence(timeout: 10))
        let start = app.buttons["Start Network Share"]
        start.tap()
        XCTAssertTrue(app.buttons["Stop Web Share"].waitForExistence(timeout: 8))
        // Keep the session open until the actual paid period ends on the test clock.
        XCTAssertTrue(start.waitForExistence(timeout: 85))
        start.tap()
        XCTAssertTrue(app.navigationBars["Upgrade"].waitForExistence(timeout: 8))
    }
}
