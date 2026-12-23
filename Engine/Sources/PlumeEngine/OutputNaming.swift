import Foundation

/// Names of the compressed file, next to the original (product decision P5): "name (compressed).pdf", then
/// "name (compressed 2).pdf" … up to `maxCandidates`. The suffix follows the app language (product decision P7): the
/// app passes a `Label` built from its string catalog; the engine default is English (tests, the benchmark). Pure: the
/// file system is only consulted by the caller.
public enum OutputNaming {
    public static let maxCandidates = 999
    /// The longest accepted label, in UTF-8 bytes (a file name has at most 255).
    public static let maxLabelBytes = 64

    /// The suffix of a compressed file's name, with its parentheses: « (compressed) » for the first candidate and
    /// « (compressed n) » for the next ones. A label that could not be part of a file name (blank, longer than
    /// `maxLabelBytes`, or with a `/`, a `:`, a control or a format character) falls back to English. Labels are
    /// normalised to NFC. A whole name longer than the file system allows (255 UTF-8 bytes on APFS) is not shortened:
    /// the move fails with ENAMETOOLONG and the file is reported as « could not be saved » (`PlumeError.cannotSave`).
    public struct Label: Sendable {
        private let first: String
        private let numbered: @Sendable (Int) -> String

        /// « (compressed) » / « (compressed n) »: the engine default.
        public static let english = Label(first: "(compressed)", numbered: { "(compressed \($0))" })

        /// `first` is the first candidate's suffix, `numbered(n)` the suffix of candidate n (2…`maxCandidates`).
        /// When `first`, `numbered(2)` or `numbered(maxCandidates)` is not a valid name part, or `numbered(2)` equals
        /// `first`, the whole label is English.
        public init(first: String, numbered: @escaping @Sendable (Int) -> String) {
            let firstText = first.precomposedStringWithCanonicalMapping
            let second = numbered(2).precomposedStringWithCanonicalMapping
            let last = numbered(OutputNaming.maxCandidates).precomposedStringWithCanonicalMapping
            if Self.isValid(firstText), Self.isValid(second), Self.isValid(last), second != firstText {
                self.first = firstText
                self.numbered = numbered
            } else {
                self.first = "(compressed)"
                self.numbered = { "(compressed \($0))" }
            }
        }

        /// The suffix of candidate `n` (1 = the first), NFC. A numbered suffix that turns out invalid for this `n` is
        /// replaced by the English one.
        public func suffix(_ n: Int) -> String {
            if n <= 1 { return first }
            let text = numbered(n).precomposedStringWithCanonicalMapping
            return Self.isValid(text) ? text : "(compressed \(n))"
        }

        /// Not blank, at most `maxLabelBytes` UTF-8 bytes, and without `/`, `:`, a control character (Unicode
        /// category Cc) or a format character (Cf: invisible marks such as bidirectional controls), so that it stays
        /// one visible part of a file name (the Finder shows a `:` of the file system as `/`).
        static func isValid(_ text: String) -> Bool {
            guard !text.trimmingCharacters(in: .whitespaces).isEmpty,
                  text.utf8.count <= OutputNaming.maxLabelBytes else { return false }
            return !text.unicodeScalars.contains { scalar in
                let category = scalar.properties.generalCategory
                return scalar == "/" || scalar == ":" || category == .control || category == .format
            }
        }
    }

    /// The candidate URLs, in order of preference. The original extension and its case are kept; an input without an
    /// extension gets ".pdf".
    public static func candidates(for input: URL, label: Label = .english) -> some Sequence<URL> {
        let folder = input.deletingLastPathComponent()
        let ext = input.pathExtension
        let base = ext.isEmpty ? input.lastPathComponent : input.deletingPathExtension().lastPathComponent
        let outExt = ext.isEmpty ? "pdf" : ext
        return (1...maxCandidates).lazy.map { n in
            folder.appendingPathComponent("\(base) \(label.suffix(n)).\(outExt)", isDirectory: false)
        }
    }

    /// The first candidate for which `exists` is false, or nil when all are taken.
    public static func firstAvailable(for input: URL, label: Label = .english, exists: (URL) -> Bool) -> URL? {
        candidates(for: input, label: label).first { !exists($0) }
    }
}
