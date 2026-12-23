import Foundation
import PlumeEngine
import PlumeMeasure

/// plume-bench: runs every engine × preset over the generated corpus and writes `comparison.md` and
/// `comparison.csv` (the M0 engine comparison, product decision P4).
///
///     plume-bench --corpus <corpus folder> --out <folder> [--gs <path to gs>] [--target-ratios 0.10,0.05,…]
///
/// Engines: qpdf-imageio with each preset, pdfkit (ignores presets), qpdf-lossless (what the clean-up alone gains)
/// and, when Ghostscript is given or found on PATH, `gs -dPDFSETTINGS=/ebook` and `/screen` run as an external
/// command — a reference only, never linked with or shipped by Plume. Runs are sequential (PDFKit is not shared
/// across threads). Measured per run: size before and after, pages kept, text kept (PDFKit's text of every page,
/// white space collapsed), PSNR of page 1 against the original (Core Graphics at 144 dpi, box-averaged to 72 dpi,
/// kept from M0 for continuity), SSIM and PSNR of page 1 rendered at 300 dpi (`ssim300`, `psnr300`), time, and the
/// engine's image and soft-mask counts.
///
/// With `--target-ratios`, it also runs every step of the target-size ladder (`TargetSize.ladder`, rows
/// « step-<dpi>/<quality> ») and the target-size mode itself at each ratio of each file's size (rows « target-<ratio> »:
/// the chosen step, the size, SSIM300 and the attempts), so that the quality floor (`TargetSize.floor`) can be set
/// against Ghostscript /ebook's SSIM300 on the same files.
@main
enum PlumeBench {
    @MainActor
    static func main() async {
        do {
            try await Bench(arguments: Array(CommandLine.arguments.dropFirst())).run()
        } catch {
            FileHandle.standardError.write(Data("plume-bench: \(error)\n".utf8))
            exit(1)
        }
    }
}

struct BenchError: Error, CustomStringConvertible {
    var description: String
}

/// One engine configuration of the comparison.
struct Run {
    enum Kind {
        case engine(any PdfCompressionEngine, CompressionSettings)
        case ghostscript(URL, setting: String)
    }

    var engine: String
    var preset: String
    var kind: Kind
}

/// One line of the comparison.
struct Row {
    var file: String
    var engine: String
    var preset: String
    var pagesIn: Int?
    var pagesOut: Int?
    var bytesIn: Int64
    var bytesOut: Int64?
    var textOK = "n/a"
    var psnr: Double?
    var ssim300: Double?
    var psnr300: Double?
    var milliseconds = 0.0
    var imagesRecoded: Int?
    var imagesSkipped: Int?
    var softMasksDownsampled: Int?
    var softMasksKept: Int?
    var skipDetail = ""
    var outcome = ""
    var notes = ""
    /// Target-size rows only: the target, the chosen ladder step, the number of attempts and each attempt
    /// (« step=bytes », « fits » when it fitted).
    var target: Int64?
    var step = ""
    var attempts: Int?
    var attemptDetail = ""

    var ratio: Double? {
        guard let bytesOut, bytesIn > 0 else { return nil }
        return Double(bytesOut) / Double(bytesIn)
    }

    var measured: Bool { bytesOut != nil }
}

@MainActor
struct Bench {
    let corpus: URL
    let out: URL
    let ghostscript: URL?
    /// Fractions of each file's size for the target-size runs; empty: no ladder or target-size runs.
    let targetRatios: [Double]

    init(arguments: [String]) throws {
        var corpusArg: URL?
        var outArg: URL?
        var ghostscriptArg: URL?
        var ratios: [Double] = []
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--corpus":
                corpusArg = iterator.next().map { URL(fileURLWithPath: $0, isDirectory: true) }
            case "--out":
                outArg = iterator.next().map { URL(fileURLWithPath: $0, isDirectory: true) }
            case "--gs":
                ghostscriptArg = iterator.next().map { URL(fileURLWithPath: $0, isDirectory: false) }
            case "--target-ratios":
                guard let list = iterator.next() else {
                    throw BenchError(description: "--target-ratios needs a list, for example 0.10,0.05")
                }
                ratios = try list.split(separator: ",").map { item in
                    guard let ratio = Double(item.trimmingCharacters(in: .whitespaces)), ratio > 0, ratio < 1 else {
                        throw BenchError(description: "--target-ratios: \(item) is not a number between 0 and 1")
                    }
                    return ratio
                }
            default:
                throw BenchError(description: "unknown argument \(argument)")
            }
        }
        guard let corpus = corpusArg, let out = outArg else {
            throw BenchError(description: "usage: plume-bench --corpus <folder> --out <folder> [--gs <path>] "
                + "[--target-ratios <r1,r2,…>]")
        }
        self.corpus = corpus
        self.out = out
        self.ghostscript = ghostscriptArg ?? Self.findOnPath("gs")
        self.targetRatios = ratios
    }

    func run() async throws {
        let fileManager = FileManager.default
        let manifest = try CorpusManifest.load(from: corpus)
        try fileManager.createDirectory(at: out, withIntermediateDirectories: true)
        let work = out.appendingPathComponent("work", isDirectory: true)
        try? fileManager.removeItem(at: work)
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }

        var runs: [Run] = Preset.allCases.map {
            Run(engine: "qpdf-imageio", preset: $0.rawValue, kind: .engine(QPDFImageEngine(), $0.settings))
        }
        runs.append(Run(engine: "pdfkit", preset: "-", kind: .engine(PdfKitEngine(), Preset.screen.settings)))
        runs.append(Run(engine: "qpdf-lossless", preset: "-",
                        kind: .engine(QPDFLosslessEngine(), Preset.screen.settings)))
        var ghostscriptVersion: String?
        if let ghostscript {
            ghostscriptVersion = Self.version(of: ghostscript)
            for setting in ["ebook", "screen"] {
                runs.append(Run(engine: "ghostscript", preset: "/" + setting,
                                kind: .ghostscript(ghostscript, setting: setting)))
            }
        }
        if !targetRatios.isEmpty {
            for step in TargetSize.ladder {
                runs.append(Run(engine: "qpdf-imageio", preset: Self.stepName(step),
                                kind: .engine(QPDFImageEngine(), step.settings)))
            }
        }

        var rows: [Row] = []
        var targetRows: [Row] = []
        for name in manifest.fileNames {
            guard let entry = manifest.files[name] else { continue }
            let input = corpus.appendingPathComponent(name, isDirectory: false)
            let bytesIn = Self.fileSize(input) ?? Int64(entry.bytes)
            let pagesIn = PDFInspector.pageCount(input)
            let textsIn = entry.hasText ? PDFInspector.pageTexts(input) : nil
            for run in runs {
                let row = await measure(run, file: name, entry: entry, input: input, bytesIn: bytesIn,
                                        pagesIn: pagesIn, textsIn: textsIn, work: work)
                print("\(name) \(run.engine) \(run.preset): \(row.outcome) \(Self.format(row.ratio, digits: 3))")
                rows.append(row)
            }
            for ratio in targetRatios {
                let row = await measureTarget(ratio: ratio, file: name, entry: entry, input: input, bytesIn: bytesIn,
                                              pagesIn: pagesIn, work: work)
                print("\(name) target \(Self.format(ratio, digits: 2)): \(row.outcome) \(row.step) "
                    + "\(Self.format(row.ratio, digits: 3)) (\(row.attempts.map { String($0) } ?? "-") attempts)")
                targetRows.append(row)
            }
        }

        let csv = Self.csv(rows + targetRows)
        let markdown = Self.markdown(rows, runs: runs, targetRows: targetRows, manifest: manifest,
                                     ghostscriptVersion: ghostscriptVersion)
        try csv.write(to: out.appendingPathComponent("comparison.csv"), atomically: true, encoding: .utf8)
        try markdown.write(to: out.appendingPathComponent("comparison.md"), atomically: true, encoding: .utf8)
        print("plume-bench: \(rows.count + targetRows.count) runs -> \(out.path(percentEncoded: false))")
    }

    func measure(_ run: Run, file: String, entry: CorpusManifest.File, input: URL, bytesIn: Int64, pagesIn: Int?,
                 textsIn: [String]?, work: URL) async -> Row {
        var row = Row(file: file, engine: run.engine, preset: run.preset, pagesIn: pagesIn, bytesIn: bytesIn)
        let refused = !Set(entry.expected.values).isDisjoint(with: ["passwordRequired", "restricted", "signed",
                                                                    "unreadable"])
        if case .ghostscript = run.kind, refused {
            row.outcome = "not run"
            row.notes = "Plume refuses this file"
            return row
        }

        let output = work.appendingPathComponent("\(UUID().uuidString).pdf", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: output) }
        let clock = ContinuousClock()
        let start = clock.now
        var report: CompressionReport?
        do {
            switch run.kind {
            case .engine(let engine, let settings):
                report = try await engine.compress(input: input, output: output, settings: settings)
            case .ghostscript(let executable, let setting):
                try Self.runGhostscript(executable, setting: setting, input: input, output: output)
            }
        } catch let error as PlumeError {
            row.milliseconds = Self.milliseconds(clock.now - start)
            switch error {
            case .passwordRequired: row.outcome = "refused: password required"
            case .restricted: row.outcome = "refused: restricted"
            case .signed: row.outcome = "refused: signed"
            case .unreadable: row.outcome = "refused: unreadable"
            default:
                row.outcome = "error"
                row.notes = "\(error)"
            }
            return row
        } catch {
            row.milliseconds = Self.milliseconds(clock.now - start)
            row.outcome = "error"
            row.notes = "\(error)"
            return row
        }
        row.milliseconds = Self.milliseconds(clock.now - start)

        row.bytesOut = Self.fileSize(output)
        row.pagesOut = PDFInspector.pageCount(output)
        if let report {
            row.imagesRecoded = report.imagesRecoded
            row.imagesSkipped = report.imagesSkipped.values.reduce(0, +)
            row.softMasksDownsampled = report.softMasksDownsampled
            row.softMasksKept = report.softMasksKept
            row.skipDetail = report.imagesSkipped.sorted { $0.key.rawValue < $1.key.rawValue }
                .map { "\($0.key.rawValue)=\($0.value)" }.joined(separator: " ")
            if !report.warnings.isEmpty {
                row.notes = "\(report.warnings.count) warning(s): \(report.warnings[0])"
            }
            if report.repaired {
                row.notes = row.notes.isEmpty ? "repaired" : "repaired; " + row.notes
            }
        }
        if entry.hasText {
            if let textsIn, let textsOut = PDFInspector.pageTexts(output) {
                row.textOK = textsIn == textsOut ? "yes" : "no"
            } else {
                row.textOK = "?"
            }
        }
        row.psnr = PDFInspector.psnr(original: input, output: output)
        if let fidelity = PDFInspector.fidelity(original: input, output: output) {
            row.ssim300 = fidelity.ssim
            row.psnr300 = fidelity.psnr
        }

        guard let ratio = row.ratio, row.pagesOut != nil, row.pagesOut == pagesIn else {
            row.outcome = "invalid"
            row.notes = "output missing, unreadable or with another page count"
            return row
        }
        // The pipeline's never-larger rule (P5): below a 5 % saving nothing is saved.
        row.outcome = ratio <= 1 - CompressionPipeline.minimumSaving ? "compressed" : "alreadyOptimised"
        if ratio > 1 {
            row.notes = row.notes.isEmpty ? "engine output larger" : row.notes + "; engine output larger"
        }
        return row
    }

    /// The target-size mode at `ratio` × the file's size, on a copy of the file in `work` (the winner is published
    /// next to the copy, never in the corpus folder).
    func measureTarget(ratio: Double, file: String, entry: CorpusManifest.File, input: URL, bytesIn: Int64,
                       pagesIn: Int?, work: URL) async -> Row {
        let preset = "target-" + Self.format(ratio, digits: 2)
        var row = Row(file: file, engine: "qpdf-imageio", preset: preset, pagesIn: pagesIn, bytesIn: bytesIn)
        let target = Int64((Double(bytesIn) * ratio).rounded(.down))
        row.target = target
        let refused = !Set(entry.expected.values).isDisjoint(with: ["passwordRequired", "restricted", "signed",
                                                                    "unreadable"])
        if refused {
            row.outcome = "not run"
            row.notes = "Plume refuses this file"
            return row
        }

        let folder = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent(file, isDirectory: false)
        let clock = ContinuousClock()
        let start = clock.now
        let search: TargetSize.Search
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: input, to: copy)
            search = try await TargetSize.run(input: copy, target: target, engine: QPDFImageEngine())
        } catch {
            row.milliseconds = Self.milliseconds(clock.now - start)
            row.outcome = "error"
            row.notes = "\(error)"
            return row
        }
        row.milliseconds = Self.milliseconds(clock.now - start)
        row.attempts = search.attempts.count
        row.attemptDetail = search.attempts.map { attempt in
            let name = TargetSize.ladder.indices.contains(attempt.step) ? "\(TargetSize.ladder[attempt.step])" : "?"
            return "\(name)=\(attempt.bytes)\(attempt.fits ? " fits" : "")"
        }.joined(separator: "; ")
        if let chosen = search.chosenStep, TargetSize.ladder.indices.contains(chosen) {
            row.step = "\(TargetSize.ladder[chosen])"
        }

        switch search.outcome {
        case .compressed(let output, _, let after, let report):
            row.bytesOut = after
            row.pagesOut = PDFInspector.pageCount(output)
            row.imagesRecoded = report.imagesRecoded
            row.imagesSkipped = report.imagesSkipped.values.reduce(0, +)
            row.psnr = PDFInspector.psnr(original: input, output: output)
            if let fidelity = PDFInspector.fidelity(original: input, output: output) {
                row.ssim300 = fidelity.ssim
                row.psnr300 = fidelity.psnr
            }
            row.outcome = "compressed"
        case .alreadyUnderTarget:
            row.outcome = "alreadyUnderTarget"
        case .targetUnreachable(_, _, let smallest):
            row.outcome = "targetUnreachable"
            row.notes = "smallest acceptable \(Self.megabytes(smallest))"
        case .alreadyOptimised(_, let bestAfter):
            row.outcome = "alreadyOptimised"
            row.notes = "best \(Self.megabytes(bestAfter))"
        }
        return row
    }

    // MARK: External commands

    static func findOnPath(_ name: String) -> URL? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for folder in path.split(separator: ":") where !folder.isEmpty {
            let candidate = URL(fileURLWithPath: String(folder), isDirectory: true).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate.path(percentEncoded: false)) {
                return candidate
            }
        }
        return nil
    }

    static func version(of executable: URL) -> String? {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func runGhostscript(_ executable: URL, setting: String, input: URL, output: URL) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "-sDEVICE=pdfwrite", "-dCompatibilityLevel=1.7", "-dPDFSETTINGS=/\(setting)",
            "-dNOPAUSE", "-dBATCH", "-dQUIET", "-dSAFER",
            "-sOutputFile=\(output.path(percentEncoded: false))", input.path(percentEncoded: false),
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw BenchError(description: "gs exited with status \(process.terminationStatus)")
        }
    }

    // MARK: Helpers

    nonisolated static func fileSize(_ url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)),
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    nonisolated static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    nonisolated static func format(_ value: Double?, digits: Int) -> String {
        guard let value else { return "" }
        if value.isInfinite { return "inf" }
        return String(format: "%.\(digits)f", value)
    }

    nonisolated static func text<Number: BinaryInteger>(_ value: Number?) -> String {
        value.map { String($0) } ?? ""
    }

    /// The row name of a ladder step: « step-144/0.70 ».
    nonisolated static func stepName(_ step: TargetSize.Step) -> String {
        "step-\(step)"
    }

    nonisolated static func megabytes(_ bytes: Int64?) -> String {
        guard let bytes else { return "" }
        return String(format: "%.2f MB", Double(bytes) / 1_000_000)
    }

    // MARK: Reports

    nonisolated static func csvField(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func csv(_ rows: [Row]) -> String {
        var lines = ["file,engine,preset,pages_in,pages_out,bytes_in,bytes_out,ratio,text_ok,psnr_p1_db,ssim300,"
            + "psnr300,ms,images_recoded,images_skipped,smasks_downsampled,smasks_kept,skip_detail,outcome,notes,"
            + "target_bytes,step,attempts,attempt_detail"]
        for row in rows {
            let fields: [String] = [
                row.file, row.engine, row.preset,
                text(row.pagesIn), text(row.pagesOut), String(row.bytesIn), text(row.bytesOut),
                format(row.ratio, digits: 4), row.textOK, format(row.psnr, digits: 2), format(row.ssim300, digits: 4),
                format(row.psnr300, digits: 2), format(row.milliseconds, digits: 0),
                text(row.imagesRecoded), text(row.imagesSkipped), text(row.softMasksDownsampled),
                text(row.softMasksKept), row.skipDetail, row.outcome, row.notes,
                text(row.target), row.step, text(row.attempts), row.attemptDetail,
            ]
            lines.append(fields.map { csvField($0) }.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    nonisolated static func markdownCell(_ value: String) -> String {
        value.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")
    }

    static func markdown(_ rows: [Row], runs: [Run], targetRows: [Row], manifest: CorpusManifest,
                         ghostscriptVersion: String?) -> String {
        let environment = ProcessInfo.processInfo.environment
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "other"
        #endif
        let ghostscript = ghostscriptVersion.map { "\($0) (external command, reference only)" }
            ?? "not found, not measured"
        var lines: [String] = [
            "# Plume engine comparison",
            "",
            "Generated by `plume-bench` on \(Date().formatted(.iso8601)).",
            "",
            "## Environment",
            "",
            "- macOS: \(ProcessInfo.processInfo.operatingSystemVersionString), \(architecture)",
            "- qpdf (linked): \(QPDFImageEngine.qpdfVersion)",
            "- Ghostscript: \(ghostscript)",
        ]
        if let image = environment["ImageOS"] {
            lines.append("- runner image: \(image) \(environment["ImageVersion"] ?? "")")
        }
        lines += [
            "- corpus: \(manifest.files.count) files\(manifest.small ? " (small: thresholds do not apply)" : "")",
            "",
            "## Method",
            "",
            "Each engine writes a new file from each corpus file. `ratio` = bytes out / bytes in; `outcome` applies the "
                + "app's never-larger rule (compressed only when at least 5 % smaller). `text` compares PDFKit's text of "
                + "every page (white space collapsed) with the original's. `PSNR` compares page 1 of both files, each "
                + "rendered by Core Graphics at 144 dpi then box-averaged 2 × 2 to 72 dpi, which removes the aliasing of "
                + "images drawn without interpolation (inf = identical); it is kept from M0 for continuity. `SSIM300` "
                + "and `PSNR300` compare page 1 rendered at 300 dpi without any filter: SSIM of the BT.601 luma, 8 × 8 "
                + "windows every 4 pixels (1 = identical). `recoded` / `skipped` are the engine's image counts and "
                + "`smasks` the soft masks downsampled with their image / kept at their size (qpdf-imageio only; "
                + "masks are not counted as images). pdfkit ignores presets; qpdf-lossless is the clean-up alone; "
                + "Ghostscript is a reference. With `--target-ratios`: `step-…` rows are the target-size ladder steps "
                + "(dpi / JPEG quality), and the « Target size » section runs the target-size mode at each ratio of "
                + "each file's size (at most 5 attempts; nothing is saved when even the floor does not fit).",
            "",
            "Timings come from the CI runner named above (a shared virtual machine): compare them between engines, "
                + "not as absolute speeds on a real Mac.",
            "",
            "## Totals",
            "",
            "| engine | preset | files measured | bytes in | bytes out | ratio | compressed | text kept | min PSNR (dB) "
                + "| min SSIM300 | min PSNR300 (dB) | time (ms) |",
            "|---|---|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|",
        ]
        for run in runs {
            let group = rows.filter { $0.engine == run.engine && $0.preset == run.preset && $0.measured }
            let bytesIn = group.reduce(Int64(0)) { $0 + $1.bytesIn }
            let bytesOut = group.reduce(Int64(0)) { $0 + ($1.bytesOut ?? 0) }
            let ratio = bytesIn > 0 ? Double(bytesOut) / Double(bytesIn) : nil
            let compressed = group.filter { $0.outcome == "compressed" }.count
            let withText = group.filter { $0.textOK != "n/a" }
            let textKept = "\(withText.filter { $0.textOK == "yes" }.count)/\(withText.count)"
            let minPSNR = group.compactMap(\.psnr).min()
            let minSSIM300 = group.compactMap(\.ssim300).min()
            let minPSNR300 = group.compactMap(\.psnr300).min()
            let time = group.reduce(0.0) { $0 + $1.milliseconds }
            lines.append("| \(run.engine) | \(run.preset) | \(group.count) | \(megabytes(bytesIn)) | "
                + "\(megabytes(bytesOut)) | \(format(ratio, digits: 3)) | \(compressed) | \(textKept) | "
                + "\(format(minPSNR, digits: 1)) | \(format(minSSIM300, digits: 4)) | "
                + "\(format(minPSNR300, digits: 1)) | \(format(time, digits: 0)) |")
        }
        for run in runs {
            lines += [
                "",
                "## \(run.engine) \(run.preset)",
                "",
                "| file | bytes in | bytes out | ratio | pages | text | PSNR p1 (dB) | SSIM300 | PSNR300 (dB) | ms "
                    + "| recoded | skipped | smasks (down / kept) | outcome | notes |",
                "|---|---:|---:|---:|---|---|---:|---:|---:|---:|---:|---|---:|---|---|",
            ]
            for row in rows where row.engine == run.engine && row.preset == run.preset {
                let pages = "\(row.pagesIn.map { String($0) } ?? "?") → \(row.pagesOut.map { String($0) } ?? "–")"
                let skipped = row.skipDetail.isEmpty ? text(row.imagesSkipped) : row.skipDetail
                let smasks = row.softMasksDownsampled.map { "\($0) / \(row.softMasksKept ?? 0)" } ?? ""
                let cells = [
                    row.file, megabytes(row.bytesIn), megabytes(row.bytesOut), format(row.ratio, digits: 3), pages,
                    row.textOK, format(row.psnr, digits: 1), format(row.ssim300, digits: 4),
                    format(row.psnr300, digits: 1), format(row.milliseconds, digits: 0),
                    text(row.imagesRecoded), skipped, smasks, row.outcome, row.notes,
                ].map { markdownCell($0) }
                lines.append("| " + cells.joined(separator: " | ") + " |")
            }
        }
        lines += targetSections(rows, targetRows: targetRows)
        return lines.joined(separator: "\n") + "\n"
    }

    /// The « Target size » section and the SSIM300 of every ladder step per file next to Ghostscript /ebook (empty
    /// without `--target-ratios`).
    static func targetSections(_ rows: [Row], targetRows: [Row]) -> [String] {
        guard !targetRows.isEmpty else { return [] }
        var lines: [String] = [
            "",
            "## Target size",
            "",
            "| file | target | bytes in | target bytes | outcome | step | bytes out | ratio | SSIM300 | attempts "
                + "| attempt detail | notes |",
            "|---|---|---:|---:|---|---|---:|---:|---:|---:|---|---|",
        ]
        for row in targetRows {
            let cells = [
                row.file, row.preset, megabytes(row.bytesIn), megabytes(row.target), row.outcome, row.step,
                megabytes(row.bytesOut), format(row.ratio, digits: 3), format(row.ssim300, digits: 4),
                text(row.attempts), row.attemptDetail, row.notes,
            ].map { markdownCell($0) }
            lines.append("| " + cells.joined(separator: " | ") + " |")
        }

        let columns = TargetSize.ladder.map { stepName($0) }
        lines += [
            "",
            "## SSIM300 per ladder step",
            "",
            "Page 1 at 300 dpi against the original, per file: the evidence for the quality floor "
                + "(`TargetSize.floor` = \(TargetSize.floor)), next to Ghostscript /ebook on the same file.",
            "",
            "| file | " + (columns + ["gs /ebook"]).joined(separator: " | ") + " |",
            "|---|" + String(repeating: "---:|", count: columns.count + 1),
        ]
        let files = rows.reduce(into: [String]()) { names, row in
            if !names.contains(row.file) { names.append(row.file) }
        }
        for file in files {
            let values = (columns.map { ("qpdf-imageio", $0) } + [("ghostscript", "/ebook")]).map { engine, preset in
                rows.first { $0.file == file && $0.engine == engine && $0.preset == preset }
                    .flatMap(\.ssim300)
            }
            guard values.contains(where: { $0 != nil }) else { continue }
            let cells = [file] + values.map { format($0, digits: 4) }
            lines.append("| " + cells.map { markdownCell($0) }.joined(separator: " | ") + " |")
        }
        return lines
    }
}
