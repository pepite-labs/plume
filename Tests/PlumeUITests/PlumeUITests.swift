import XCTest

/// UI tests of the main window, in English (`-AppleLanguages (en)`), plus one smoke test each in French and Dutch
/// (product decision P7). Elements are found by accessibility identifier, never by their text. CI copies the corpus
/// files they use into a folder passed as TEST_RUNNER_PLUME_UITEST_DIR (xcodebuild strips the prefix), also passes the
/// corpus folder as TEST_RUNNER_PLUME_CORPUS_DIR, and sets TEST_RUNNER_PLUME_REQUIRE_CORPUS, which turns a missing
/// corpus into a failure. Each test has its own subfolder (`queue`, `cancel`, `quit`, `fr`, `nl`). The test runner may be
/// sandboxed with read-only access: it only launches the app on those files and checks the results with fileExists;
/// the app itself removes the outputs of an earlier test or attempt (`-PlumeUITestRemoveOutputs`).
///
/// Element queries are scoped to the main window; `app.windows`, the menu items and the accessibility audit are
/// application-wide. An application-wide snapshot also walks the menu bar, and on CI images where the icon services
/// are wedged, opening the Apple menu's recent items for inspection blocks the app's main thread (spindump of the
/// first Intel run); CI clears the recent items and restarts the icon agent before these tests.
///
/// Accessibility audit policy: strict on Apple silicon (the native arm64 CI job), where every issue fails the test
/// except documented false positives (see `isHostingViewGroup` and `isSystemChrome`). On Intel runners the audit did not complete
/// in time while iconservicesagent crash-looped (actions/runner-images#14751); CI applies a workaround, and can set
/// TEST_RUNNER_PLUME_SKIP_AUDIT so the test skips only the audit, with a note in the test report.
///
/// The Intel CI job retries a failing test once: every launch asks the app to remove earlier outputs first.
final class PlumeUITests: XCTestCase {
    /// The default mode (the last-used mode outlives the app between tests), no output left by an earlier test or
    /// attempt next to the files given with -PlumeUITestOpen, and no « quit anyway? » alert when a test ends while
    /// the queue runs (XCTest quits the app between tests).
    private static let baseArguments = ["-PlumeUITestResetSettings", "YES", "-PlumeUITestRemoveOutputs", "YES",
                                        "-PlumeUITestNoQuitConfirmation", "YES"]

    /// The app language and the formats' locale of a launch.
    private struct Language {
        let code: String
        let locale: String

        static let english = Language(code: "en", locale: "en_US")
        static let french = Language(code: "fr", locale: "fr_FR")
        static let dutch = Language(code: "nl", locale: "nl_NL")

        var arguments: [String] { ["-AppleLanguages", "(\(code))", "-AppleLocale", locale] }
    }

    /// The width of the main window's content at its minimum size (600 pt, ContentView padding 20 pt each side).
    private static let minimumContentWidth: CGFloat = 600 - 2 * 20

    /// The files of `testQueue`: one compressed, one already optimised, two refused.
    private static let queueFiles = ["phone-photos.pdf", "already-optimised.pdf", "encrypted.pdf", "signed.pdf"]
    /// The files of `testCancel` (never compressed: the test cancels before the first one finishes).
    private static let cancelFiles = ["mixed-text-photos.pdf", "scan-colour-300dpi.pdf", "scan-grey-300dpi.pdf"]
    /// The file of `testQuitConfirmation` (never compressed: the test quits while it waits).
    private static let quitFiles = ["phone-photos.pdf"]

    private struct CorpusMissing: Error, CustomStringConvertible {
        var description: String { "PLUME_REQUIRE_CORPUS is set but neither PLUME_UITEST_DIR nor PLUME_CORPUS_DIR is" }
    }

    // MARK: Helpers

    /// Launches the app in `language` with `arguments` and waits for its window, with a generous timeout for slow CI
    /// machines.
    @MainActor
    private func launch(_ app: XCUIApplication, language: Language = .english,
                        arguments: [String] = [], quitConfirmation: Bool = false) -> XCUIElement {
        var base = Self.baseArguments
        if quitConfirmation, let flag = base.firstIndex(of: "-PlumeUITestNoQuitConfirmation") {
            base.removeSubrange(flag...base.index(after: flag))
        }
        app.launchArguments = language.arguments + base + arguments
        app.launch()
        app.activate()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 60), "main window")
        return window
    }

    /// `-PlumeUITestOpen <path>` for each file, in order.
    private static func openArguments(_ names: [String], in folder: URL) -> [String] {
        names.flatMap { ["-PlumeUITestOpen", folder.appendingPathComponent($0).path(percentEncoded: false)] }
    }

    /// The test's own folder `subfolder`, holding `names` (prepared by CI, or copied from the corpus locally).
    @MainActor
    private func uiTestFolder(_ subfolder: String, with names: [String]) throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        let fileManager = FileManager.default
        let folder: URL
        if let prepared = environment["PLUME_UITEST_DIR"], !prepared.isEmpty {
            folder = URL(fileURLWithPath: prepared, isDirectory: true)
                .appendingPathComponent(subfolder, isDirectory: true)
        } else if let corpus = environment["PLUME_CORPUS_DIR"], !corpus.isEmpty {
            // Local fallback: a copy in the runner's temporary folder.
            folder = fileManager.temporaryDirectory
                .appendingPathComponent("plume-uitest-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent(subfolder, isDirectory: true)
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            let root = folder.deletingLastPathComponent()
            addTeardownBlock {
                try? FileManager.default.removeItem(at: root)
            }
            let source = URL(fileURLWithPath: corpus, isDirectory: true)
            for name in names {
                try fileManager.copyItem(at: source.appendingPathComponent(name),
                                         to: folder.appendingPathComponent(name))
            }
        } else {
            if let required = environment["PLUME_REQUIRE_CORPUS"], !required.isEmpty {
                throw CorpusMissing()
            }
            throw XCTSkip("PLUME_UITEST_DIR and PLUME_CORPUS_DIR are not set")
        }
        for name in names {
            XCTAssertTrue(fileManager.fileExists(atPath: folder.appendingPathComponent(name).path(percentEncoded: false)),
                          "input file \(name)")
        }
        return folder
    }

    /// The names of the compressed files in `folder` (« (compressed », or `marker` for another language), sorted; a
    /// listing error fails the test.
    private func outputs(in folder: URL, marker: String = "(compressed") -> [String] {
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
            return names.filter { $0.contains(marker) }.sorted()
        } catch {
            XCTFail("cannot list \(folder.path(percentEncoded: false)): \(error)")
            return []
        }
    }

    @MainActor
    private func element(_ identifier: String, in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// The text of a SwiftUI Text: on macOS usually its value; the app also sets it as the label.
    @MainActor
    private func text(of element: XCUIElement) -> String {
        if let value = element.value as? String, !value.isEmpty { return value }
        return element.label
    }

    /// Clicks the segment titled `title` of the mode picker.
    @MainActor
    private func clickSegment(_ title: String, of picker: XCUIElement, in window: XCUIElement) {
        let byTitle = NSPredicate(format: "label == %@ OR title == %@", title, title)
        var segment = picker.descendants(matching: .any).matching(byTitle).firstMatch
        if !segment.waitForExistence(timeout: 5) {
            // The identifier may sit on the segments rather than on their container.
            segment = window.descendants(matching: .any).matching(byTitle).firstMatch
        }
        XCTAssertTrue(segment.waitForExistence(timeout: 10), "mode segment \(title)")
        segment.click()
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

    /// The strict accessibility audit (see the class comment), unless PLUME_SKIP_AUDIT is set.
    @MainActor
    private func audit(_ app: XCUIApplication, window: XCUIElement) throws {
        if let skip = ProcessInfo.processInfo.environment["PLUME_SKIP_AUDIT"], !skip.isEmpty {
            XCTContext.runActivity(named: "Accessibility audit skipped: PLUME_SKIP_AUDIT is set on this runner") { _ in
            }
            return
        }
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

    /// The Open… button and the segmented mode picker sit on one row; neither stretches, so their width does not
    /// depend on the window's. That row must fit in the content width of the smallest window (600 pt), also with the
    /// longer French and Dutch labels.
    @MainActor
    private func checkModeRowFitsMinimumWidth(in window: XCUIElement) {
        let openButton = window.buttons["openButton"]
        let modePicker = element("modePicker", in: window)
        XCTAssertTrue(openButton.waitForExistence(timeout: 10), "Open… button")
        XCTAssertTrue(modePicker.waitForExistence(timeout: 10), "mode picker")
        let width = modePicker.frame.maxX - openButton.frame.minX
        XCTAssertLessThanOrEqual(width, Self.minimumContentWidth,
                                 "Open… and the mode picker need \(width) pt, the smallest window has "
                                 + "\(Self.minimumContentWidth) pt")
    }

    @MainActor
    private func attachScreenshot(of window: XCUIElement, named name: String) {
        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    // MARK: Tests

    @MainActor
    func testMainWindow() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let window = launch(app)

        let dropZone = element("dropZone", in: window)
        let openButton = window.buttons["openButton"]
        let modePicker = element("modePicker", in: window)
        XCTAssertTrue(dropZone.waitForExistence(timeout: 30), "drop zone")
        XCTAssertTrue(openButton.waitForExistence(timeout: 10), "Open… button")
        XCTAssertTrue(modePicker.waitForExistence(timeout: 10), "mode picker")

        // Change the mode to E-mail, then back to Screen.
        for title in ["E-mail", "Screen"] {
            clickSegment(title, of: modePicker, in: window)
        }

        checkModeRowFitsMinimumWidth(in: window)
        try audit(app, window: window)
        attachScreenshot(of: window, named: "main-window")
    }

    /// Four files at once: phone photos (compressed), an already optimised file, a file that needs a password and a
    /// signed file (both refused), each with its result in its row, then the summary line.
    @MainActor
    func testQueue() throws {
        continueAfterFailure = false
        let folder = try uiTestFolder("queue", with: Self.queueFiles)

        let app = XCUIApplication()
        let window = launch(app, arguments: Self.openArguments(Self.queueFiles, in: folder))

        // The summary line appears once every file is finished.
        let summary = element("summaryLine", in: window)
        XCTAssertTrue(summary.waitForExistence(timeout: 240), "summary line")

        let expected = ["Saved as", "already optimised", "password", "signed"]
        for (index, fragment) in expected.enumerated() {
            let status = element("rowStatus-\(index)", in: window)
            XCTAssertTrue(status.waitForExistence(timeout: 10), "status of row \(index)")
            let statusText = text(of: status)
            XCTAssertTrue(statusText.localizedCaseInsensitiveContains(fragment),
                          "row \(index) (\(Self.queueFiles[index])): \(statusText)")
        }
        XCTAssertTrue(element("row-0", in: window).exists, "row 0")
        XCTAssertTrue(element("showInFinder-0", in: window).exists, "Show in Finder of row 0")
        XCTAssertTrue(element("openResult-0", in: window).exists, "Open of row 0")
        XCTAssertFalse(element("showInFinder-1", in: window).exists, "no Show in Finder without a saved file")

        let output = folder.appendingPathComponent("phone-photos (compressed).pdf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path(percentEncoded: false)),
                      "output next to the input")
        XCTAssertEqual(outputs(in: folder), ["phone-photos (compressed).pdf"], "only one output")

        try audit(app, window: window)
        attachScreenshot(of: window, named: "queue-results")
    }

    /// Three files, each delayed by 120 s: Cancel stops the running one (the sleep ends at once) and the waiting ones;
    /// nothing is saved. The long delay leaves the test all the time it needs to find and click Cancel.
    @MainActor
    func testCancel() throws {
        continueAfterFailure = false
        let folder = try uiTestFolder("cancel", with: Self.cancelFiles)

        let app = XCUIApplication()
        let window = launch(app, arguments: Self.openArguments(Self.cancelFiles, in: folder)
                                + ["-PlumeUITestDelay", "120"])

        let cancel = window.buttons["cancelButton"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 30), "Cancel button")
        cancel.click()

        let summary = element("summaryLine", in: window)
        XCTAssertTrue(summary.waitForExistence(timeout: 60), "summary line")
        for index in Self.cancelFiles.indices {
            let status = element("rowStatus-\(index)", in: window)
            XCTAssertTrue(status.waitForExistence(timeout: 10), "status of row \(index)")
            let statusText = text(of: status)
            XCTAssertTrue(statusText.localizedCaseInsensitiveContains("Cancelled"),
                          "row \(index) (\(Self.cancelFiles[index])): \(statusText)")
        }
        XCTAssertFalse(cancel.exists, "no Cancel button once the queue is idle")
        XCTAssertEqual(outputs(in: folder), [], "no « (compressed) » file")
    }

    /// Quitting while a file is being compressed asks first: ⌘Q shows the alert, Cancel keeps the app running, then
    /// ⌘Q and Quit end it within 10 s (the queue is cancelled; nothing is saved). The file is delayed by 120 s, so
    /// the queue is still running throughout.
    @MainActor
    func testQuitConfirmation() throws {
        continueAfterFailure = false
        let folder = try uiTestFolder("quit", with: Self.quitFiles)

        let app = XCUIApplication()
        let window = launch(app, arguments: Self.openArguments(Self.quitFiles, in: folder)
                                + ["-PlumeUITestDelay", "120"], quitConfirmation: true)
        XCTAssertTrue(window.buttons["cancelButton"].waitForExistence(timeout: 30), "Cancel button: queue running")

        // First ⌘Q: the alert, then Cancel.
        app.typeKey("q", modifierFlags: .command)
        var alert = try quitAlert(of: app, window: window)
        alert.buttons["Cancel"].click()
        XCTAssertTrue(waitUntil(timeout: 10) { !alert.exists }, "the alert closes after Cancel")
        XCTAssertNotEqual(app.state, .notRunning, "Plume still runs after Cancel")
        XCTAssertTrue(window.buttons["cancelButton"].exists, "the queue still runs after Cancel")

        // Second ⌘Q: the alert, then Quit.
        app.typeKey("q", modifierFlags: .command)
        alert = try quitAlert(of: app, window: window)
        alert.buttons["Quit"].click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10), "Plume quits within 10 s after Quit")
        XCTAssertEqual(outputs(in: folder), [], "no « (compressed) » file")
    }

    /// The « quit anyway? » alert: a sheet on the main window, or an alert window when no window is open.
    @MainActor
    private func quitAlert(of app: XCUIApplication, window: XCUIElement) throws -> XCUIElement {
        let sheet = window.sheets.firstMatch
        let dialog = app.dialogs.firstMatch
        var found: XCUIElement?
        _ = waitUntil(timeout: 10) {
            if sheet.exists { found = sheet } else if dialog.exists { found = dialog }
            return found != nil
        }
        let alert = try XCTUnwrap(found, "the « quit anyway? » alert after ⌘Q")
        XCTAssertTrue(alert.buttons["Cancel"].exists, "Cancel in the alert")
        XCTAssertTrue(alert.buttons["Quit"].exists, "Quit in the alert")
        return alert
    }

    /// Polls `condition` every 0.25 s until it holds or `timeout` seconds have passed; its last result.
    @MainActor
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return true
    }

    /// The « Fit under… » mode and its size menu.
    @MainActor
    func testTargetSizeMenu() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let window = launch(app)

        let modePicker = element("modePicker", in: window)
        XCTAssertTrue(modePicker.waitForExistence(timeout: 30), "mode picker")
        clickSegment("Fit under…", of: modePicker, in: window)

        let menu = element("targetSizeMenu", in: window)
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "target size menu")
        for number in ["20", "10"] {
            menu.click()
            let byNumber = NSPredicate(format: "label BEGINSWITH %@ OR title BEGINSWITH %@", number, number)
            var item = menu.menuItems.matching(byNumber).firstMatch
            if !item.waitForExistence(timeout: 5) {
                item = app.menuItems.matching(byNumber).firstMatch
            }
            XCTAssertTrue(item.waitForExistence(timeout: 10), "menu item \(number) MB")
            let clicked = "label \(item.label.debugDescription), title \(item.title.debugDescription)"
            print("testTargetSizeMenu: clicking the menu item for \(number) MB: \(clicked)")
            item.click()
            // The menu shows the chosen size (its value; its title or label on some systems). SwiftUI updates the
            // label asynchronously: re-read it for up to 5 s.
            var shown: [String] = []
            let deadline = Date().addingTimeInterval(5)
            repeat {
                shown = [menu.value as? String ?? "", menu.title, menu.label]
                if shown.contains(where: { $0.contains(number) }) { break }
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            } while Date() < deadline
            XCTAssertTrue(shown.contains { $0.contains(number) },
                          "menu 5 s after choosing \(number) MB (clicked item: \(clicked)): \(shown)")
        }

        attachScreenshot(of: window, named: "target-size")
    }

    // MARK: French and Dutch

    /// French: the drop zone and the result in French, the output named « (compressé) », nothing clipped (the strict
    /// audit), and the mode row fits the smallest window.
    @MainActor
    func testFrenchSmoke() throws {
        try smokeTest(language: .french, folderName: "fr", dropZone: "Déposer des fichiers PDF ici",
                      savedAs: "Enregistré sous", output: "phone-photos (compressé).pdf", marker: "(compressé",
                      screenshot: "main-window-fr")
    }

    /// Dutch: the same in Dutch, with the output named « (gecomprimeerd) ».
    @MainActor
    func testDutchSmoke() throws {
        try smokeTest(language: .dutch, folderName: "nl", dropZone: "Sleep PDF-bestanden hierheen",
                      savedAs: "Opgeslagen als", output: "phone-photos (gecomprimeerd).pdf", marker: "(gecomprimeerd",
                      screenshot: "main-window-nl")
    }

    /// One phone-photos file compressed with the app in `language` (see `testFrenchSmoke`).
    @MainActor
    private func smokeTest(language: Language, folderName: String, dropZone dropZoneText: String, savedAs: String,
                           output: String, marker: String, screenshot: String) throws {
        continueAfterFailure = false
        let input = "phone-photos.pdf"
        let folder = try uiTestFolder(folderName, with: [input])

        let app = XCUIApplication()
        let window = launch(app, language: language, arguments: Self.openArguments([input], in: folder))

        let dropZone = element("dropZone", in: window)
        XCTAssertTrue(dropZone.waitForExistence(timeout: 30), "drop zone")
        XCTAssertEqual(dropZone.label, dropZoneText, "drop zone label in \(language.code)")

        let summary = element("summaryLine", in: window)
        XCTAssertTrue(summary.waitForExistence(timeout: 240), "summary line")
        let status = element("rowStatus-0", in: window)
        XCTAssertTrue(status.waitForExistence(timeout: 10), "status of row 0")
        let statusText = text(of: status)
        XCTAssertTrue(statusText.contains(savedAs), "row 0 in \(language.code): \(statusText)")
        XCTAssertTrue(statusText.contains(output), "row 0 names the output: \(statusText)")

        let outputURL = folder.appendingPathComponent(output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path(percentEncoded: false)),
                      "\(output) next to the input")
        XCTAssertEqual(outputs(in: folder, marker: marker), [output], "only one output")
        XCTAssertEqual(outputs(in: folder), [], "no English « (compressed) » name")

        checkModeRowFitsMinimumWidth(in: window)
        try audit(app, window: window)
        attachScreenshot(of: window, named: screenshot)
    }
}
