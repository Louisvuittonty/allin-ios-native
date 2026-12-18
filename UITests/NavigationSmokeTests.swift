import XCTest

/// Navigation/runtime smoke. Uses only a synthetic local gateway key and stops
/// the listener before exit; it never adds provider credentials or sends upstream calls.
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
        let gatewayStatus = app.descendants(matching: .any)["gateway-status"]
        XCTAssertTrue(gatewayStatus.waitForExistence(timeout: 30), "Gateway status must be visible")
        XCTAssertTrue(gatewayStatus.label.contains("已停止"), "A fresh install must wait for explicit listener activation")
        XCTAssertFalse(app.descendants(matching: .any)["gateway-state-error"].exists,
                       "Fresh launch must initialize Keychain credentials without locking the gateway")
        let gatewayToggle = app.switches["启动或停止网关"]
        XCTAssertTrue(gatewayToggle.waitForExistence(timeout: 5))
        gatewayToggle.tap()
        let running = app.descendants(matching: .any).matching(identifier: "gateway-status")
            .matching(NSPredicate(format: "label CONTAINS %@", "运行中")).firstMatch
        XCTAssertTrue(running.waitForExistence(timeout: 30), "The explicit toggle must start the local listener")
        capture(app, name: "01a-gateway-running")
        gatewayToggle.tap()
        let stopped = app.descendants(matching: .any).matching(identifier: "gateway-status")
            .matching(NSPredicate(format: "label CONTAINS %@", "已停止")).firstMatch
        XCTAssertTrue(stopped.waitForExistence(timeout: 30), "The explicit toggle must stop the local listener")

        let pages = [("接入", "接入"), ("供应商", "供应商"), ("路由", "路由"),
                     ("治理", "治理"), ("隐私", "隐私")]
        for (index, page) in pages.enumerated() {
            try openTab(page.0, in: app)
            XCTAssertTrue(app.navigationBars[page.1].waitForExistence(timeout: 10),
                          "The native \(page.1) page must be reachable")
            capture(app, name: String(format: "%02d-page", index + 2))
            if page.0 == "供应商" {
                app.buttons["添加供应商"].tap()
                let copilotEntry = app.buttons["add-copilot-device"]
                XCTAssertTrue(copilotEntry.waitForExistence(timeout: 5))
                copilotEntry.tap()
                XCTAssertTrue(app.navigationBars["Copilot 授权"].waitForExistence(timeout: 5))
                XCTAssertTrue(app.buttons["copilot-login-start"].exists)
                XCTAssertFalse(app.buttons["copilot-login-save"].isEnabled, "No credential may be saved before explicit device authorization")
                XCTAssertFalse(app.staticTexts["copilot-user-code"].exists, "Opening the page must not request a live device code")
                capture(app, name: "03a-copilot-before-authorization")
                app.buttons["copilot-login-cancel"].tap()
                XCTAssertTrue(app.navigationBars["供应商"].waitForExistence(timeout: 5))
            }
            if page.0 == "治理" {
                XCTAssertTrue(app.descendants(matching: .any)["usage-hourly-records-chart"].waitForExistence(timeout: 5),
                              "Governance should expose the local hourly records chart")
                XCTAssertTrue(app.staticTexts["usage-hourly-empty"].exists,
                              "A fresh local ledger should show the hourly chart empty state")
                XCTAssertTrue(app.staticTexts["usage-token-observation-note"].exists,
                              "Governance must disclose how many filtered records lack token accounting")
            }
        }

        let settings = app.buttons["设置"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        capture(app, name: "07-settings")
        let promptLink = app.descendants(matching: .any)["settings-system-prompt"].firstMatch
        XCTAssertTrue(promptLink.waitForExistence(timeout: 5))
        promptLink.tap()
        XCTAssertTrue(app.navigationBars["系统提示词"].waitForExistence(timeout: 5))
        let promptToggle = app.switches["system-prompt-enabled"]
        XCTAssertTrue(promptToggle.exists)
        XCTAssertEqual(promptToggle.value as? String, "0", "A fresh install must not inject instructions")
        // Enable while the keyboard is absent, and prove the interaction before saving.
        XCTAssertTrue(promptToggle.isHittable)
        let toggleEvidence = XCTAttachment(string: promptToggle.debugDescription)
        toggleEvidence.name = "system-prompt-native-switch-before-tap"
        toggleEvidence.lifetime = .keepAlways
        add(toggleEvidence)
        promptToggle.tap()
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: promptToggle)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed,
                       "The visible switch must actually enable the draft before entering text")
        let promptText = app.textViews["system-prompt-text"]
        XCTAssertTrue(promptText.exists)
        promptText.tap(); promptText.typeText("ui-fixture-policy")
        XCTAssertEqual(promptToggle.value as? String, "1", "Typing must not reset the enabled draft")
        XCTAssertEqual(promptText.value as? String, "ui-fixture-policy")
        capture(app, name: "07a-system-prompt-before-save")
        app.buttons["system-prompt-save"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        promptLink.tap()
        XCTAssertTrue(app.navigationBars["系统提示词"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["system-prompt-enabled"].value as? String, "1")
        XCTAssertEqual(app.textViews["system-prompt-text"].value as? String, "ui-fixture-policy")
        capture(app, name: "07b-system-prompt-reopened")
        app.buttons["system-prompt-cancel"].tap()
        app.buttons["完成"].tap()
        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["All In"].waitForExistence(timeout: 20))
        app.buttons["设置"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        app.descendants(matching: .any)["settings-system-prompt"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["系统提示词"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["system-prompt-enabled"].value as? String, "1", "Enabled policy must reload from disk after process restart")
        XCTAssertEqual(app.textViews["system-prompt-text"].value as? String, "ui-fixture-policy")
        capture(app, name: "07c-system-prompt-after-restart")
        XCTAssertTrue(app.switches["system-prompt-enabled"].isHittable)
        app.switches["system-prompt-enabled"].tap()
        XCTAssertEqual(app.switches["system-prompt-enabled"].value as? String, "0", "The disabled draft must be real before saving")
        app.buttons["system-prompt-save"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        try verifyParameterOverrides(in: app)
        app.buttons["完成"].tap()
        XCTAssertTrue(app.navigationBars["All In"].waitForExistence(timeout: 5))
    }

    private func verifyParameterOverrides(in app: XCUIApplication) throws {
        let link = app.descendants(matching: .any)["settings-parameter-overrides"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 5)); XCTAssertTrue(link.isHittable)
        link.tap()
        XCTAssertTrue(app.navigationBars["参数覆写"].waitForExistence(timeout: 5))
        let toggle = app.switches["parameter-override-enabled"]
        XCTAssertEqual(toggle.value as? String, "0", "Parameter overrides must be off by default")
        XCTAssertTrue(toggle.isHittable)
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "1", "A normal tap must really enable the draft")
        let json = #"[{"protocol":"chat","path":"temperature","action":"set","value":0.25}]"#
        let editor = app.textViews["parameter-override-rules"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap(); editor.typeText(json)
        try assertParameterRules(in: app)
        let save = app.buttons["parameter-override-save"]
        XCTAssertTrue(save.isEnabled)
        capture(app, name: "08-parameters-before-save")
        save.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        link.tap()
        XCTAssertTrue(app.navigationBars["参数覆写"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["parameter-override-enabled"].value as? String, "1")
        try assertParameterRules(in: app)
        app.buttons["parameter-override-cancel"].tap()
        app.buttons["完成"].tap()
        app.terminate(); app.launch()
        XCTAssertTrue(app.navigationBars["All In"].waitForExistence(timeout: 20))
        app.buttons["设置"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        app.descendants(matching: .any)["settings-parameter-overrides"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["参数覆写"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["parameter-override-enabled"].value as? String, "1", "Policy must reload from disk")
        try assertParameterRules(in: app)
        capture(app, name: "08a-parameters-after-restart")
        XCTAssertTrue(app.switches["parameter-override-enabled"].isHittable)
        app.switches["parameter-override-enabled"].tap()
        XCTAssertEqual(app.switches["parameter-override-enabled"].value as? String, "0")
        app.buttons["parameter-override-save"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
    }

    private func assertParameterRules(in app: XCUIApplication) throws {
        let text = try XCTUnwrap(app.textViews["parameter-override-rules"].value as? String)
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        XCTAssertEqual(rules.count, 1)
        let rule = try XCTUnwrap(rules.first)
        XCTAssertEqual(rule["protocol"] as? String, "chat")
        XCTAssertEqual(rule["path"] as? String, "temperature")
        XCTAssertEqual(rule["action"] as? String, "set")
        XCTAssertEqual(rule["value"] as? Double, 0.25)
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
