import XCTest

/// Navigation-only UI regression. It never adds credentials, sends a generation
/// request, restores a backup, claims rewards, or changes gateway settings.
@MainActor
final class NavigationSmokeTests: XCTestCase {
    func testSixNativePagesAndSettingsOpenWithoutExternalCredentials() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.navigationBars["All In"].waitForExistence(timeout: 20))
        capture(app, name: "01-home")
        let gatewayURL = app.staticTexts["gateway-local-url"]
        XCTAssertTrue(gatewayURL.exists)
        XCTAssertEqual(gatewayURL.label, "http://127.0.0.1:3425/v1",
                       "A URL must preserve ASCII digits without locale separators")
        let runningStatus = app.descendants(matching: .any)["gateway-status"]
        XCTAssertTrue(runningStatus.waitForExistence(timeout: 30), "Gateway status must be visible")
        XCTAssertTrue(runningStatus.label.contains("运行中"), "A fresh install must start the configured local gateway")
        XCTAssertFalse(app.descendants(matching: .any)["gateway-state-error"].exists,
                       "Fresh launch must initialize Keychain credentials without locking the gateway")

        let pages = [("接入", "接入"), ("供应商", "供应商"), ("路由", "路由"),
                     ("治理", "治理"), ("隐私", "隐私")]
        for (index, page) in pages.enumerated() {
            try openTab(page.0, in: app)
            XCTAssertTrue(app.navigationBars[page.1].waitForExistence(timeout: 10),
                          "The native \(page.1) page must be reachable")
            capture(app, name: String(format: "%02d-page", index + 2))
        }

        let settings = app.buttons["设置"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        capture(app, name: "07-settings")
        app.buttons["完成"].tap()
        XCTAssertTrue(app.navigationBars["隐私"].waitForExistence(timeout: 5))
    }

    private func openTab(_ title: String, in app: XCUIApplication) throws {
        let direct = app.tabBars.buttons[title].firstMatch
        if direct.exists && direct.isHittable {
            direct.tap()
            return
        }
        // UIKit's native tab bar may place the sixth destination in More.
        let more = app.tabBars.buttons.matching(
            NSPredicate(format: "label == %@ OR label == %@", "更多", "More")
        ).firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 5), "Missing tab or More menu: \(title)")
        more.tap()
        let destination = app.staticTexts[title].firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 5), "Missing More destination: \(title)")
        destination.tap()
    }

    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
