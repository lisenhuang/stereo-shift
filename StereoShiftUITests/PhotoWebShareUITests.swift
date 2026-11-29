import UIKit
import XCTest

final class PhotoWebShareUITests: XCTestCase {
    @MainActor
    private func launchWithWebShareAccess() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-appLanguage", "english", "-AppleLanguages", "(en)", "-AppleLocale", "en_NZ"]
        app.launch()
        app.buttons["Upgrade"].tap()
        app.buttons["debugUnlockPaidAccess"].tap()
        app.buttons["Close"].tap()
        return app
    }

    @MainActor
    func testStartSharingWithoutChoosingASourceOnThePhone() {
        let app = launchWithWebShareAccess()
        app.buttons["Gallery"].tap()
        app.buttons["Start Network Share"].tap()
        let stop = app.buttons["Stop Web Share"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["confirmWebShare"].exists)
        XCTAssertEqual(app.switches["shareIPhonePhotos"].value as? String, "0")
        let enable = app.buttons["Enable Public Link"]
        XCTAssertTrue(enable.exists)
        enable.tap()
        let confirmation = app.alerts["Enable public link?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 3))
        XCTAssertTrue(confirmation.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "4-digit PIN")).firstMatch.exists)
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(enable.exists)
        XCTAssertFalse(app.buttons["Show public link QR code"].exists)
        stop.tap()
        XCTAssertTrue(app.buttons["Start Network Share"].exists)
    }

    @MainActor
    func testGrantedPhotosLibraryServesSeededVideoThumbnail() async throws {
        guard let fingerprint = ProcessInfo.processInfo.environment["STEREOSHIFT_LAN_CERT_SHA256"] else {
            throw XCTSkip("Requires an isolated simulator with a seeded Photos library and the gallery certificate fingerprint")
        }
        let app = launchWithWebShareAccess()
        defer { app.terminate() }
        app.buttons["Gallery"].tap()
        app.buttons["Start Network Share"].tap()
        app.buttons["manageSharedPhotos"].tap()
        let access = app.buttons["Allow Library Access"]
        if access.exists {
            access.tap()
            let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let allow = system.buttons.matching(NSPredicate(format:
                "label CONTAINS[c] 'full access' OR label CONTAINS[c] 'all photos' OR label == 'Allow'")).firstMatch
            XCTAssertTrue(allow.waitForExistence(timeout: 15), system.debugDescription)
            allow.tap()
        }
        XCTAssertTrue(app.staticTexts["Full library access"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Open Settings"].exists)
        app.buttons["Done"].tap()
        app.buttons["manageSharedPhotos"].tap()
        func scope(_ label: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
        }
        scope("Selected photos and videos").tap()
        XCTAssertTrue(app.buttons["Choose Photos & Videos"].exists)
        app.buttons["Done"].tap()
        app.buttons["manageSharedPhotos"].tap()
        XCTAssertTrue(app.buttons["Choose Photos & Videos"].exists)
        scope("All allowed photos and videos").tap()
        app.buttons["Done"].tap()
        let sharePhotos = app.switches["shareIPhonePhotos"]
        XCTAssertEqual(sharePhotos.value as? String, "0")
        XCTAssertTrue(sharePhotos.isEnabled)
        sharePhotos.tap()
        XCTAssertEqual(sharePhotos.value as? String, "1")
        let qr = app.buttons["Show QR Code"]
        XCTAssertTrue(qr.waitForExistence(timeout: 15), app.debugDescription)
        qr.tap()
        let address = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'http://'")).firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        let components = try XCTUnwrap(URLComponents(string: address.label))
        let host = try XCTUnwrap(components.host)
        let pin = try XCTUnwrap(components.queryItems?.first { $0.name == "code" }?.value)
        let base = try XCTUnwrap(URL(string: "https://\(host)/"))
        let client = URLSession(configuration: .ephemeral,
                                delegate: GalleryTestTrust(host: host, fingerprint: fingerprint), delegateQueue: nil)
        defer { client.invalidateAndCancel() }
        _ = try await client.data(from: XCTUnwrap(URL(string: "session-auth?pin=" + pin, relativeTo: base)))
        let (list, _) = try await client.data(from: XCTUnwrap(URL(string: "api/items?source=photos", relativeTo: base)))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: list) as? [String: Any])
        XCTAssertEqual(payload["photos"] as? Bool, true)
        let movie = try XCTUnwrap((payload["items"] as? [[String: Any]])?.first { $0["type"] as? String == "video" })
        let thumbnail = try XCTUnwrap(movie["thumbnailPath"] as? String)
        let (image, response) = try await client.data(from: XCTUnwrap(URL(string: thumbnail, relativeTo: base)))
        XCTAssertEqual(response.mimeType, "image/jpeg")
        XCTAssertNotNil(UIImage(data: image))

        app.buttons["Done"].tap()
        app.buttons["Stop Web Share"].tap()
        app.buttons["Start Network Share"].tap()
        XCTAssertTrue(sharePhotos.waitForExistence(timeout: 5))
        XCTAssertEqual(sharePhotos.value as? String, "0")
        XCTAssertTrue(sharePhotos.isEnabled)
    }
}
