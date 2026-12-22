import XCTest

/// Verifies the opt-in App Store terms confirmation alert in English and Simplified Chinese,
/// ensuring Cancel dismisses without accepting while Accept triggers confirmation feedback.
@MainActor
final class TermsConfirmationTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testTermsConfirmationAlertEnglishCancelFlow() throws {
        let app = launchTermsFixture(language: "en", locale: "en_US")
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        let alert = app.alerts["Accept App Store Terms"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "Expected English terms confirmation alert")
        XCTAssertTrue(
            alert.staticTexts.allElementsBoundByIndex.contains {
                $0.label.contains("alex.tokyo.store@example.jp") && $0.label.contains("JP")
            },
            "Alert message should identify the Apple ID email and storefront region"
        )
        XCTAssertTrue(alert.buttons["Accept"].exists)
        XCTAssertTrue(alert.buttons["Cancel"].exists)

        attachScreenshot(named: "terms_alert_en")

        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 3), "Tapping Cancel should dismiss the alert")
        XCTAssertFalse(
            app.staticTexts["Accepted App Store terms"].exists,
            "Tapping Cancel must not trigger the accepted confirmation toast"
        )
        app.terminate()
    }

    func testTermsConfirmationAlertChineseAcceptFlow() throws {
        let app = launchTermsFixture(language: "zh-Hans", locale: "zh_Hans_CN")
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        let alert = app.alerts["同意 App Store 条款"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "Expected Chinese terms confirmation alert")
        XCTAssertTrue(
            alert.staticTexts.allElementsBoundByIndex.contains {
                $0.label.contains("alex.tokyo.store@example.jp") && $0.label.contains("JP")
            },
            "Alert message should identify the Apple ID email and storefront region"
        )
        XCTAssertTrue(alert.buttons["同意"].exists)
        XCTAssertTrue(alert.buttons["取消"].exists)

        attachScreenshot(named: "terms_alert_zh")

        alert.buttons["同意"].tap()
        XCTAssertTrue(
            app.staticTexts["已同意 App Store 条款"].waitForExistence(timeout: 3),
            "Tapping Accept should execute confirmPendingTermsAcceptance and show the accepted toast"
        )
        XCTAssertTrue(alert.waitForNonExistence(timeout: 3), "Tapping Accept should dismiss the alert")
        app.terminate()
    }

    private func launchTermsFixture(language: String, locale: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale,
            "-ui-fixture", "terms_confirm_alert",
        ]
        app.launch()
        return app
    }

    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
