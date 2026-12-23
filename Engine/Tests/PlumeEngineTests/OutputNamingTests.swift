import Foundation
import Testing
@testable import PlumeEngine

@Suite struct OutputNamingTests {
    let folder = URL(fileURLWithPath: "/tmp/plume-naming", isDirectory: true)

    @Test func firstCandidate() {
        let input = folder.appendingPathComponent("Report.pdf")
        let first = OutputNaming.firstAvailable(for: input) { _ in false }
        #expect(first?.lastPathComponent == "Report (compressed).pdf")
        #expect(first?.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL)
    }

    @Test func collisionGivesNumberedName() {
        let input = folder.appendingPathComponent("Report.pdf")
        let taken: Set<String> = ["Report (compressed).pdf", "Report (compressed 2).pdf"]
        let next = OutputNaming.firstAvailable(for: input) { taken.contains($0.lastPathComponent) }
        #expect(next?.lastPathComponent == "Report (compressed 3).pdf")
    }

    @Test func keepsExtensionCase() {
        let input = folder.appendingPathComponent("SCAN.PDF")
        #expect(OutputNaming.firstAvailable(for: input) { _ in false }?.lastPathComponent == "SCAN (compressed).PDF")
    }

    @Test func noExtensionGetsPdf() {
        let input = folder.appendingPathComponent("notes")
        #expect(OutputNaming.firstAvailable(for: input) { _ in false }?.lastPathComponent == "notes (compressed).pdf")
    }

    @Test func oddNames() {
        let names = ["a.b.c.pdf": "a.b.c (compressed).pdf",
                     "Été 2026 — photos.pdf": "Été 2026 — photos (compressed).pdf",
                     "with  two spaces.pdf": "with  two spaces (compressed).pdf"]
        for (name, expected) in names {
            let input = folder.appendingPathComponent(name)
            #expect(OutputNaming.firstAvailable(for: input) { _ in false }?.lastPathComponent == expected)
        }
    }

    @Test func allTakenGivesNil() {
        let input = folder.appendingPathComponent("Report.pdf")
        #expect(OutputNaming.firstAvailable(for: input) { _ in true } == nil)
        #expect(Array(OutputNaming.candidates(for: input)).count == OutputNaming.maxCandidates)
    }
}
