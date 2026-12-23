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

    /// The app's localised labels (product decision P7): « (compressé) », then « (compressé 2) ».
    @Test func localisedLabel() {
        let label = OutputNaming.Label(first: "(compressé)", numbered: { "(compressé \($0))" })
        let input = folder.appendingPathComponent("facture.pdf")
        #expect(OutputNaming.firstAvailable(for: input, label: label) { _ in false }?.lastPathComponent
            == "facture (compressé).pdf")
        let taken: Set<String> = ["facture (compressé).pdf"]
        let second = OutputNaming.firstAvailable(for: input, label: label) { taken.contains($0.lastPathComponent) }
        #expect(second?.lastPathComponent == "facture (compressé 2).pdf")
        let dutch = OutputNaming.Label(first: "(gecomprimeerd)", numbered: { "(gecomprimeerd \($0))" })
        #expect(OutputNaming.firstAvailable(for: input, label: dutch) { _ in false }?.lastPathComponent
            == "facture (gecomprimeerd).pdf")
    }

    /// A decomposed « é » (e + U+0301) is written precomposed (NFC).
    @Test func labelIsNFC() {
        let decomposed = "(compresse\u{301})"
        let label = OutputNaming.Label(first: decomposed, numbered: { "(compresse\u{301} \($0))" })
        #expect(label.suffix(1).unicodeScalars.elementsEqual("(compress\u{E9})".unicodeScalars))
        #expect(label.suffix(2).unicodeScalars.elementsEqual("(compress\u{E9} 2)".unicodeScalars))
    }

    /// Labels that cannot be part of a file name fall back to English.
    @Test func invalidLabelsFallBackToEnglish() {
        let invalid: [(String, @Sendable (Int) -> String)] = [
            ("(a/b)", { "(a/b \($0))" }),
            ("(a:b)", { "(a:b \($0))" }),
            ("(a\nb)", { "(ab \($0))" }),
            ("(ok)", { "(ok\u{7}\($0))" }),
            ("", { "(x \($0))" }),
            ("   ", { "(x \($0))" }),
            ("(same)", { _ in "(same)" }),
            ("(a\u{202E}b)", { "(ab \($0))" }),
            ("(\u{200B}x)", { "(x \($0))" }),
            ("(" + String(repeating: "é", count: 40) + ")", { "(x \($0))" }),
        ]
        for (first, numbered) in invalid {
            let label = OutputNaming.Label(first: first, numbered: numbered)
            #expect(label.suffix(1) == "(compressed)", "first \(first.debugDescription)")
            #expect(label.suffix(2) == "(compressed 2)", "numbered of \(first.debugDescription)")
        }
        // 64 UTF-8 bytes is still accepted.
        let longest = "(" + String(repeating: "a", count: OutputNaming.maxLabelBytes - 2) + ")"
        #expect(OutputNaming.Label(first: longest, numbered: { "(b \($0))" }).suffix(1) == longest)
        // Valid for 2 and 999 but not for 7: only candidate 7 falls back.
        let odd = OutputNaming.Label(first: "(c)", numbered: { $0 == 7 ? "(c/7)" : "(c \($0))" })
        #expect(odd.suffix(6) == "(c 6)")
        #expect(odd.suffix(7) == "(compressed 7)")
    }

    @Test func allTakenGivesNil() {
        let input = folder.appendingPathComponent("Report.pdf")
        #expect(OutputNaming.firstAvailable(for: input) { _ in true } == nil)
        #expect(Array(OutputNaming.candidates(for: input)).count == OutputNaming.maxCandidates)
    }
}
