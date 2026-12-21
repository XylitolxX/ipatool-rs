import XCTest

/// Visual screenshot capture harness for iPhone Duo foldable postures (Closed / Outer,
/// Partially Open / Tabletop, and Fully Open / Inner displays) using Xcode 27's `XCUIHinge` API.
@MainActor
final class DuoPostureTests: XCTestCase {
    private var outputDirectory: URL? {
        guard let raw = ProcessInfo.processInfo.environment["DUO_SCREENSHOT_OUT_DIR"],
              !raw.isEmpty
        else {
            return nil
        }
        return URL(fileURLWithPath: raw, isDirectory: true)
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testCaptureIphoneDuoUnfoldedAndTabletopMatrix() throws {
        #if compiler(>=6.4)
        guard let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("XCUIDevice.shared.hinge is only available on foldable devices (iPhone Duo).")
        }

        if let outDir = outputDirectory {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        }

        // 1. Fully Open (Inner 7.6" display, ~180°)
        hinge.angle = .pi
        Thread.sleep(forTimeInterval: 1.5)

        let innerScenes = [
            "search_empty",
            "search_results",
            "library_populated",
            "detail_search",
            "detail_purchased",
            "downloads_populated",
            "account_signed_in",
            "toast_banner",
            "ca_guide_sheet",
        ]

        for scene in innerScenes {
            let app = launchFixture(scene: scene, language: "en", locale: "en_US")
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "App failed to launch scene \(scene)")
            Thread.sleep(forTimeInterval: 1.4)
            captureScreenshot(name: "inner_\(scene)_en")
            app.terminate()
        }

        // 2. Chinese locale spot-check on Inner display
        for scene in ["search_results", "downloads_populated", "detail_purchased"] {
            let app = launchFixture(scene: scene, language: "zh-Hans", locale: "zh_Hans_CN")
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
            Thread.sleep(forTimeInterval: 1.4)
            captureScreenshot(name: "inner_\(scene)_zh")
            app.terminate()
        }

        // 3. Partially Open / Tabletop posture (~105° = 1.83 rad)
        hinge.angle = 1.83
        Thread.sleep(forTimeInterval: 1.2)
        do {
            let app = launchFixture(scene: "downloads_populated", language: "en", locale: "en_US")
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
            Thread.sleep(forTimeInterval: 1.4)
            captureScreenshot(name: "tabletop_downloads_populated_en")
            app.terminate()
        }

        // 4. Live Fold -> Unfold continuity check (Closed -> Open while app stays running)
        hinge.angle = 0.0
        Thread.sleep(forTimeInterval: 1.2)
        let liveApp = launchFixture(scene: "search_results", language: "en", locale: "en_US")
        XCTAssertTrue(liveApp.wait(for: .runningForeground, timeout: 10))
        Thread.sleep(forTimeInterval: 1.2)
        captureScreenshot(name: "continuity_1_closed")

        hinge.angle = .pi
        Thread.sleep(forTimeInterval: 1.8)
        XCTAssertEqual(liveApp.state, .runningForeground, "App should stay foreground after unfolding iPhone Duo")
        captureScreenshot(name: "continuity_2_unfolded")
        liveApp.terminate()

        // Leave device folded cleanly after test
        hinge.angle = 0.0
        #else
        throw XCTSkip("XCUIDevice.shared.hinge requires Xcode 27+ SDK.")
        #endif
    }

    private func launchFixture(scene: String, language: String, locale: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(\(language))",
            "-AppleLocale", locale,
            "-ui-fixture", scene,
        ]
        app.launch()
        return app
    }

    private func captureScreenshot(name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        if let outDir = outputDirectory {
            let dest = outDir.appendingPathComponent("\(name).png")
            try? screenshot.pngRepresentation.write(to: dest, options: .atomic)
        }
    }
}
