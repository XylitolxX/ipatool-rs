import XCTest

/// Visual screenshot capture harness for Search & Library top filter pill layering during
/// resting, mid-scroll, and pull-to-refresh gestures (inspected manually via Xcode attachments
/// or `SCROLL_TEST_OUT_DIR`, not an automated frame-collision assertion suite).
@MainActor
final class ScrollLayeringTests: XCTestCase {
    private var outputDirectory: URL? {
        guard let raw = ProcessInfo.processInfo.environment["SCROLL_TEST_OUT_DIR"],
              !raw.isEmpty
        else {
            return nil
        }
        return URL(fileURLWithPath: raw, isDirectory: true)
    }

    func testCaptureSearchAndLibraryScrollAndPullToRefresh() throws {
        if let outDir = outputDirectory {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        }

        // 1. Search Results: resting + scrolled down
        let searchApp = launch(scene: "search_results")
        XCTAssertTrue(searchApp.wait(for: .runningForeground, timeout: 10))
        Thread.sleep(forTimeInterval: 1.2)
        save("search_1_resting")

        let searchStart = searchApp.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let searchUp = searchApp.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
        searchStart.press(forDuration: 0.05, thenDragTo: searchUp)
        Thread.sleep(forTimeInterval: 0.6)
        save("search_2_scrolled")
        searchApp.terminate()

        // 2. Library Populated: resting + scrolled down + pull-to-refresh drag
        let libApp = launch(scene: "library_populated")
        XCTAssertTrue(libApp.wait(for: .runningForeground, timeout: 10))
        Thread.sleep(forTimeInterval: 1.2)
        save("library_1_resting")

        let libStart = libApp.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let libUp = libApp.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
        libStart.press(forDuration: 0.05, thenDragTo: libUp)
        Thread.sleep(forTimeInterval: 0.6)
        save("library_2_scrolled")

        // Scroll back to top, then pull down to trigger refresh
        let libTop = libApp.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32))
        let libDown = libApp.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        libTop.press(forDuration: 0.05, thenDragTo: libDown)
        Thread.sleep(forTimeInterval: 0.35)
        libTop.press(forDuration: 0.05, thenDragTo: libDown)
        Thread.sleep(forTimeInterval: 0.25)
        save("library_3_pull_refresh")
        libApp.terminate()
    }

    private func launch(scene: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-ui-fixture", scene,
        ]
        app.launch()
        return app
    }

    private func save(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let outDir = outputDirectory {
            try? shot.pngRepresentation.write(
                to: outDir.appendingPathComponent("\(name).png"),
                options: .atomic
            )
        }
    }
}
