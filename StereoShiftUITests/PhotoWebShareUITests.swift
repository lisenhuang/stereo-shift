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
    func testHiddenPhotoThroughSystemPicker() async throws {
        try await verifyHiddenSelection(video: false)
    }

    @MainActor
    func testHiddenVideoThroughSystemPicker() async throws {
        try await verifyHiddenSelection(video: true)
    }

    // Hide the HEIC and portrait movie fixtures in a disposable simulator's Photos library.
    // Send a simulated biometric match when the system picker opens its Hidden album.
    @MainActor
    private func verifyHiddenSelection(video: Bool) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STEREOSHIFT_HIDDEN_PICKER_TEST"] == "1",
                          "Requires a seeded Hidden photo and video, a simulated biometric match and the gallery certificate fingerprint")
        let app = launchWithWebShareAccess()
        defer { app.terminate() }
        app.buttons["Gallery"].tap()
        app.buttons["Start Network Share"].tap()
        app.buttons["manageSharedPhotos"].tap()
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Selected photos and videos")).firstMatch.tap()
        app.buttons["Choose Photos & Videos"].tap()
        let collection = app.buttons.matching(NSPredicate(format: "label == 'Collections' OR label == 'Albums'")).firstMatch
        XCTAssertTrue(collection.waitForExistence(timeout: 7), app.debugDescription)
        collection.tap()
        let hidden = app.buttons["Hidden"]
        for _ in 0..<4 where !hidden.isHittable { app.swipeUp() }
        XCTAssertTrue(hidden.isHittable, app.debugDescription)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let album = app.navigationBars["Hidden"]
        for _ in 0..<3 {
            // The first tap can stop scrolling before the system picker opens the album.
            origin.withOffset(CGVector(dx: hidden.frame.midX, dy: hidden.frame.midY)).tap()
            if album.waitForExistence(timeout: 2) { break }
        }
        XCTAssertTrue(album.exists, app.debugDescription)
        let unlock = app.buttons["View Album"]
        if unlock.waitForExistence(timeout: 3) {
            origin.withOffset(CGVector(dx: unlock.frame.midX, dy: unlock.frame.midY)).tap()
        }
        func hiddenItem(_ kind: String) -> XCUIElement {
            app.images.matching(NSPredicate(format: "label CONTAINS[c] %@ AND label CONTAINS ','", kind)).firstMatch
        }
        // Both sources still belong to Hidden, including after the preceding share.
        let photo = hiddenItem("photo")
        let movie = hiddenItem("video")
        XCTAssertTrue(photo.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(movie.exists, app.debugDescription)
        let item = video ? movie : photo
        origin.withOffset(CGVector(dx: item.frame.midX, dy: item.frame.midY)).tap()
        let pickerDone = app.navigationBars["Hidden"].buttons.matching(NSPredicate(format: "label == 'Done' OR label == 'Add'")).firstMatch
        XCTAssertTrue(pickerDone.exists && pickerDone.isEnabled, app.debugDescription)
        pickerDone.tap()
        let save = app.navigationBars["Manage Shared Photos"].buttons["Done"]
        let ready = NSPredicate(format: "exists == true AND enabled == true AND hittable == true")
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: ready, object: save)], timeout: 20)
        save.tap()
        let share = app.switches["shareIPhonePhotos"]
        XCTAssertTrue(share.isEnabled)
        share.tap()
        let digest = try XCTUnwrap(ProcessInfo.processInfo.environment["STEREOSHIFT_LAN_CERT_SHA256"])
        let (base, client) = try await openViewer(app, fingerprint: digest)
        defer { client.invalidateAndCancel() }
        let itemsURL = try XCTUnwrap(URL(string: "api/items?source=photos", relativeTo: base))
        let (data, _) = try await client.data(from: itemsURL)
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let items = try XCTUnwrap(list["items"] as? [[String: Any]])
        XCTAssertEqual(items.compactMap { $0["type"] as? String }, [video ? "video" : "image"])
        let thumbnail = try XCTUnwrap(items.first?["thumbnailPath"] as? String)
        let cover = try await client.data(from: XCTUnwrap(URL(string: thumbnail, relativeTo: base)))
        XCTAssertEqual(cover.1.mimeType, "image/jpeg")
        XCTAssertNotNil(UIImage(data: cover.0))
        let path = try XCTUnwrap(items.first?["mediaPath"] as? String)
        let mediaURL = try XCTUnwrap(URL(string: path, relativeTo: base))
        if video {
            // The seeded portrait fixture is 14 seconds. Seek near the end of the stream.
            let tail = mediaURL.appending(queryItems: [URLQueryItem(name: "start", value: "12")])
            let (bytes, response) = try await client.data(from: tail)
            XCTAssertEqual(response.mimeType, "video/mp4")
            XCTAssertNotNil(bytes.range(of: Data("moof".utf8)))
        } else {
            let (bytes, response) = try await client.data(from: mediaURL)
            XCTAssertEqual(response.mimeType, "image/jpeg")
            XCTAssertNotNil(UIImage(data: bytes))
        }
        app.buttons["Done"].tap()
        share.tap()
        let (_, revoked) = try await client.data(from: mediaURL)
        XCTAssertEqual((revoked as? HTTPURLResponse)?.statusCode, 403)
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
        let (base, client) = try await openViewer(app, fingerprint: fingerprint)
        defer { client.invalidateAndCancel() }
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

    @MainActor
    private func openViewer(_ app: XCUIApplication, fingerprint: String) async throws -> (URL, URLSession) {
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
        _ = try await client.data(from: XCTUnwrap(URL(string: "session-auth?pin=" + pin, relativeTo: base)))
        return (base, client)
    }
}
