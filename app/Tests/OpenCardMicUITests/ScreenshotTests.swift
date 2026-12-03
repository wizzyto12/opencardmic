import XCTest

/// Launches the DEBUG app once per UI fixture (`-UIFixture <name>`, see UIFixture.swift) and saves a PNG of the screen.
/// Dark mode, default Dynamic Type; a few states are repeated at the largest accessibility size (`-ax` suffix).
/// PNGs go to $SCREENSHOT_DIR (CI sets it through TEST_RUNNER_SCREENSHOT_DIR) and are also attached to the result bundle.
final class ScreenshotTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private var outputDir: URL {
        let path = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"] ?? (NSTemporaryDirectory() + "ocm-screens")
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func shoot(_ fixture: String, accessibilitySize: Bool = false, scrolledToEnd: Bool = false) throws {
        let app = XCUIApplication()
        var args = ["-UIFixture", fixture, "-AppleInterfaceStyle", "Dark", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if accessibilitySize {
            args += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launchArguments = args
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20), "app did not start for \(fixture)")
        // Sheets animate in; nothing here is timed by the app itself.
        Thread.sleep(forTimeInterval: 2.5)

        if scrolledToEnd {
            app.swipeUp()
            app.swipeUp()
            Thread.sleep(forTimeInterval: 1.0)
        }
        var name = accessibilitySize ? "\(fixture)-ax" : fixture
        if scrolledToEnd { name += "-lower" }
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try shot.pngRepresentation.write(to: outputDir.appendingPathComponent("\(name).png"))
        app.terminate()
    }

    func testHomeSyncing() throws { try shoot("home-syncing") }
    func testHomeIdle() throws { try shoot("home-idle") }
    func testHomeCharging() throws { try shoot("home-charging") }
    func testHomeLocked() throws { try shoot("home-locked") }
    func testHomeOffline() throws { try shoot("home-offline") }
    func testHomeUpdate() throws { try shoot("home-update") }
    func testSetupScan() throws { try shoot("setup-scan") }
    func testSetupConfirm() throws { try shoot("setup-confirm") }
    func testSetupFound() throws { try shoot("setup-found") }
    func testSetupPairing() throws { try shoot("setup-pairing-2of5") }
    func testSetupDone() throws { try shoot("setup-done") }
    func testUpdateReady() throws { try shoot("update-ready") }
    func testUpdateInstalling() throws { try shoot("update-installing") }
    func testUpdateDone() throws { try shoot("update-done") }
    func testSettings() throws { try shoot("settings") }
    func testSettingsDeviceInfo() throws { try shoot("settings-device-info") }
    func testLogs() throws { try shoot("logs") }
    func testUpdateDownloading() throws { try shoot("update-downloading") }
    func testUpdateRestarting() throws { try shoot("update-restarting") }
    func testUpdatePairing() throws { try shoot("update-pairing") }
    func testUpdateVerifying() throws { try shoot("update-verifying") }
    func testUpdateFailed() throws { try shoot("update-failed") }
    func testUpdateBlocked() throws { try shoot("update-blocked") }
    func testSettingsLower() throws { try shoot("settings", scrolledToEnd: true) }
    func testSettingsServer() throws { try shoot("settings-server") }
    func testSettingsDetection() throws { try shoot("settings-detection") }
    func testSettingsDeviceInfoLower() throws { try shoot("settings-device-info", scrolledToEnd: true) }

    // Largest accessibility text size.
    func testHomeIdleAX() throws { try shoot("home-idle", accessibilitySize: true) }
    func testHomeSyncingAX() throws { try shoot("home-syncing", accessibilitySize: true) }
    func testHomeLockedAX() throws { try shoot("home-locked", accessibilitySize: true) }
    func testUpdateReadyAX() throws { try shoot("update-ready", accessibilitySize: true) }
    func testSetupPairingAX() throws { try shoot("setup-pairing-2of5", accessibilitySize: true) }
}
