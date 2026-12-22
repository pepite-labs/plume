import XCTest

/// UI tests of the main window. CI passes the generated corpus folder as TEST_RUNNER_PLUME_CORPUS_DIR (xcodebuild
/// strips the prefix) and sets TEST_RUNNER_PLUME_REQUIRE_CORPUS, which turns a missing corpus into a failure.
final class PlumeUITests: XCTestCase {
    @MainActor
    func testMainWindow() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.activate()

        let dropZone = app.descendants(matching: .any).matching(identifier: "dropZone").firstMatch
        let openButton = app.buttons["openButton"]
        let presetPicker = app.descendants(matching: .any).matching(identifier: "presetPicker").firstMatch
        XCTAssertTrue(dropZone.waitForExistence(timeout: 10), "drop zone")
        XCTAssertTrue(openButton.exists, "Open… button")
        XCTAssertTrue(presetPicker.exists, "quality picker")

        // Change the preset to E-mail, then back to Screen.
        for title in ["E-mail", "Screen"] {
            let segment = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@ OR title == %@", title, title))
                .firstMatch
            XCTAssertTrue(segment.waitForExistence(timeout: 5), "preset segment \(title)")
            segment.click()
        }

        try app.performAccessibilityAudit()

        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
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
        app.launch()
        app.activate()

        // Wait for the final result line (not the "Compressing …" one). On macOS the text of a SwiftUI Text is
        // usually exposed as the value; the app also sets it as the label.
        let resultLine = app.staticTexts["resultLine"]
        XCTAssertTrue(resultLine.waitForExistence(timeout: 30), "result line")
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
            XCTAssertTrue(fileManager.fileExists(atPath: output.path(percentEncoded: false)), "output next to the input")
        } else {
            // M0 stand-in engine (lossless rewrite): photos rarely gain 5 %, and then nothing may be written.
            XCTAssertFalse(fileManager.fileExists(atPath: output.path(percentEncoded: false)), "nothing saved")
        }

        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "result"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
