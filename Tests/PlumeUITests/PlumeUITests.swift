import XCTest

/// UI tests of the main window. CI passes the generated corpus folder as TEST_RUNNER_PLUME_CORPUS_DIR (xcodebuild
/// strips the prefix) and sets TEST_RUNNER_PLUME_REQUIRE_CORPUS, which turns a missing corpus into a failure.
///
/// Element queries are scoped to the main window; `app.windows` and the accessibility audit are application-wide. An
/// application-wide snapshot also walks the menu bar, and on CI images where the icon services are wedged, opening the
/// Apple menu's recent items for inspection blocks the app's main thread (spindump of the first Intel run); CI
/// clears the recent items and restarts the icon agent before these tests.
///
/// Accessibility audit policy: strict on Apple silicon (the native arm64 CI job), where every issue fails the test
/// except documented false positives (see `isHostingViewGroup` and `isSystemChrome`). On Intel runners the audit did not complete
/// in time while iconservicesagent crash-looped (actions/runner-images#14751); CI applies a workaround, and can set
/// TEST_RUNNER_PLUME_SKIP_AUDIT so the test skips only the audit, with a note in the test report.
final class PlumeUITests: XCTestCase {
    /// Launches the app and waits for its window, with a generous timeout for slow CI machines.
    @MainActor
    private func launch(_ app: XCUIApplication) -> XCUIElement {
        app.launch()
        app.activate()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 60), "main window")
        return window
    }

    /// The one audit issue that is ignored: « Element has no description » on a group that covers the whole main
    /// window. That group is the SwiftUI hosting view, not app content (an accessibility label on the root view does
    /// not reach it). Any other issue, including on a smaller group, still fails the test.
    @MainActor
    private static func isHostingViewGroup(_ issue: XCUIAccessibilityAuditIssue, windowFrame: CGRect) -> Bool {
        guard issue.auditType == .sufficientElementDescription,
              let element = issue.element, element.elementType == .group else { return false }
        let frame = element.frame
        let tolerance: CGFloat = 2
        // The whole window, or its content area (the window minus a title bar of at most 40 pt).
        let sameSides = abs(frame.minX - windowFrame.minX) <= tolerance
            && abs(frame.maxX - windowFrame.maxX) <= tolerance
            && abs(frame.maxY - windowFrame.maxY) <= tolerance
        let top = frame.minY - windowFrame.minY
        return sameSides && top >= -tolerance && top <= 40
    }

    /// System chrome: an issue on an element that lies outside the window's content area (the window minus a title
    /// bar of at most 40 pt) belongs to what macOS draws around the app: the menu bar (« Element has no description »)
    /// and the title-bar buttons (« Parent/Child mismatch »), both seen on macOS 26 arm64. Those are recorded, not
    /// failed. An issue without an element or with an empty frame is never ignored.
    @MainActor
    private static func isSystemChrome(_ issue: XCUIAccessibilityAuditIssue, windowFrame: CGRect) -> Bool {
        guard let element = issue.element else { return false }
        let frame = element.frame
        guard !frame.isEmpty else { return false }
        let content = CGRect(x: windowFrame.minX, y: windowFrame.minY + 40,
                             width: windowFrame.width, height: max(windowFrame.height - 40, 0))
        return !content.insetBy(dx: -2, dy: -2).intersects(frame)
    }

    @MainActor
    private func element(_ identifier: String, in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    func testMainWindow() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let window = launch(app)

        let dropZone = element("dropZone", in: window)
        let openButton = window.buttons["openButton"]
        let presetPicker = element("presetPicker", in: window)
        XCTAssertTrue(dropZone.waitForExistence(timeout: 30), "drop zone")
        XCTAssertTrue(openButton.waitForExistence(timeout: 10), "Open… button")
        XCTAssertTrue(presetPicker.waitForExistence(timeout: 10), "quality picker")

        // Change the preset to E-mail, then back to Screen.
        for title in ["E-mail", "Screen"] {
            let byTitle = NSPredicate(format: "label == %@ OR title == %@", title, title)
            var segment = presetPicker.descendants(matching: .any).matching(byTitle).firstMatch
            if !segment.waitForExistence(timeout: 5) {
                // The identifier may sit on the segments rather than on their container.
                segment = window.descendants(matching: .any).matching(byTitle).firstMatch
            }
            XCTAssertTrue(segment.waitForExistence(timeout: 10), "preset segment \(title)")
            segment.click()
        }

        if let skip = ProcessInfo.processInfo.environment["PLUME_SKIP_AUDIT"], !skip.isEmpty {
            XCTContext.runActivity(named: "Accessibility audit skipped: PLUME_SKIP_AUDIT is set on this runner") { _ in
            }
        } else {
            let windowFrame = window.frame
            try app.performAccessibilityAudit(for: .all) { issue in
                guard Self.isHostingViewGroup(issue, windowFrame: windowFrame)
                    || Self.isSystemChrome(issue, windowFrame: windowFrame) else { return false }
                XCTContext.runActivity(named: "Ignored audit issue: \(issue.compactDescription)") { activity in
                    let note = XCTAttachment(string: issue.detailedDescription)
                    note.name = "ignored-audit-issue"
                    note.lifetime = .keepAlways
                    activity.add(note)
                }
                return true
            }
        }

        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.name = "main-window"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testCompressCorpusFile() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let fileManager = FileManager.default
        let folder: URL
        var temporaryFolder: URL?
        defer {
            if let temporaryFolder { try? fileManager.removeItem(at: temporaryFolder) }
        }
        if let prepared = environment["PLUME_UITEST_DIR"], !prepared.isEmpty {
            // CI copies phone-photos.pdf into this folder: the test runner may be sandboxed, so it only launches the
            // app on that file and checks the result with fileExists.
            folder = URL(fileURLWithPath: prepared, isDirectory: true)
        } else if let corpus = environment["PLUME_CORPUS_DIR"], !corpus.isEmpty {
            // Local fallback: a copy in the runner's temporary folder.
            folder = fileManager.temporaryDirectory
                .appendingPathComponent("plume-uitest-\(UUID().uuidString)", isDirectory: true)
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            temporaryFolder = folder
            try fileManager.copyItem(at: URL(fileURLWithPath: corpus, isDirectory: true)
                                        .appendingPathComponent("phone-photos.pdf"),
                                     to: folder.appendingPathComponent("phone-photos.pdf"))
        } else {
            if let required = environment["PLUME_REQUIRE_CORPUS"], !required.isEmpty {
                XCTFail("PLUME_REQUIRE_CORPUS is set but neither PLUME_UITEST_DIR nor PLUME_CORPUS_DIR is")
                return
            }
            throw XCTSkip("PLUME_UITEST_DIR and PLUME_CORPUS_DIR are not set")
        }
        let input = folder.appendingPathComponent("phone-photos.pdf")
        let output = folder.appendingPathComponent("phone-photos (compressed).pdf")
        XCTAssertTrue(fileManager.fileExists(atPath: input.path(percentEncoded: false)), "input file")
        XCTAssertFalse(fileManager.fileExists(atPath: output.path(percentEncoded: false)), "no earlier output")

        let app = XCUIApplication()
        app.launchArguments = ["-PlumeUITestOpen", input.path(percentEncoded: false)]
        let window = launch(app)

        // Wait for the final result line (not the "Compressing …" one). On macOS the text of a SwiftUI Text is
        // usually exposed as the value; the app also sets it as the label.
        let resultLine = window.staticTexts["resultLine"]
        XCTAssertTrue(resultLine.waitForExistence(timeout: 60), "result line")
        let finished = NSPredicate(
            format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@ OR label CONTAINS[c] %@ OR value CONTAINS[c] %@"
                + " OR label BEGINSWITH %@ OR value BEGINSWITH %@",
            "Saved as", "Saved as", "already optimised", "already optimised", "Plume could not", "Plume could not")
        let waiter = XCTNSPredicateExpectation(predicate: finished, object: resultLine)
        XCTAssertEqual(XCTWaiter.wait(for: [waiter], timeout: 120), .completed, "compression finished")

        let text: String
        if let value = resultLine.value as? String, !value.isEmpty {
            text = value
        } else {
            text = resultLine.label
        }
        XCTAssertFalse(text.hasPrefix("Plume could not"), text)
        if text.contains("Saved as") {
            XCTAssertTrue(text.contains("compressed"), text)
            XCTAssertTrue(fileManager.fileExists(atPath: output.path(percentEncoded: false)),
                          "output next to the input")
        } else {
            // M0 stand-in engine (lossless rewrite): photos rarely gain 5 %, and then nothing may be written.
            XCTAssertFalse(fileManager.fileExists(atPath: output.path(percentEncoded: false)), "nothing saved")
        }

        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.name = "result"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
