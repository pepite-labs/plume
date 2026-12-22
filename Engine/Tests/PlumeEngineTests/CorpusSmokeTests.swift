import Foundation
import Testing
@testable import PlumeEngine

/// The generated corpus (tools/corpus/make_corpus.py), when PLUME_CORPUS_DIR names it. With PLUME_REQUIRE_CORPUS set
/// (as in CI), a missing corpus is a failure instead of a skip.
enum Corpus {
    static let folder: URL? = {
        guard let path = ProcessInfo.processInfo.environment["PLUME_CORPUS_DIR"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }()

    static var required: Bool {
        ProcessInfo.processInfo.environment["PLUME_REQUIRE_CORPUS"].map { !$0.isEmpty } ?? false
    }

    /// The corpus file `name`, or nil (after recording an issue when the corpus is required).
    static func file(_ name: String) -> URL? {
        guard let folder else {
            if required { Issue.record("PLUME_REQUIRE_CORPUS is set but PLUME_CORPUS_DIR is not") }
            return nil
        }
        let url = folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            Issue.record("corpus file missing: \(name)")
            return nil
        }
        return url
    }
}

/// M0 step 3: the qpdf library links and runs. The full corpus expectations come with the real engine.
@Suite struct CorpusSmokeTests {
    @Test func linkedQpdfVersion() {
        #expect(QPDFLosslessEngine.qpdfVersion == "12.4.4")
    }

    @Test(arguments: ["text-only.pdf", "vector-only.pdf", "mixed-text-photos.pdf", "edge-cases.pdf"])
    func losslessRewriteKeepsPages(name: String) async throws {
        guard let input = Corpus.file(name) else { return }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("plume-smoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("out.pdf")

        _ = try await QPDFLosslessEngine().compress(input: input, output: output, preset: .screen)
        let pagesIn = CompressionPipeline.pageCount(input)
        #expect(pagesIn != nil)
        #expect(CompressionPipeline.pageCount(output) == pagesIn)
    }

    @Test func encryptedFileIsRefused() async throws {
        guard let input = Corpus.file("encrypted.pdf") else { return }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("plume-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: output) }
        await #expect(throws: PlumeError.encrypted) {
            _ = try await QPDFLosslessEngine().compress(input: input, output: output, preset: .screen)
        }
        #expect(!FileManager.default.fileExists(atPath: output.path(percentEncoded: false)))
    }

    /// The pipeline end to end on a file with nothing to gain: nothing may be written next to the original.
    @Test func textOnlyIsAlreadyOptimised() async throws {
        guard let source = Corpus.file("text-only.pdf") else { return }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("plume-smoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("text-only.pdf")
        try FileManager.default.copyItem(at: source, to: input)

        let outcome = try await CompressionPipeline.run(input: input, preset: .screen, engine: QPDFLosslessEngine())
        if case .compressed(let output, _, _, _) = outcome {
            // A lossless rewrite may still gain more than 5 % on a generated file: then the result must be valid.
            #expect(CompressionPipeline.pageCount(output) == CompressionPipeline.pageCount(input))
        }
        #expect(try Data(contentsOf: input) == Data(contentsOf: source))
    }
}
