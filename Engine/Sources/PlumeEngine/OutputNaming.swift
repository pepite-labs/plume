import Foundation

/// Names of the compressed file, next to the original (product decision P5): "name (compressed).pdf", then
/// "name (compressed 2).pdf" … up to `maxCandidates`. Pure: the file system is only consulted by the caller.
public enum OutputNaming {
    public static let maxCandidates = 999

    /// The candidate URLs, in order of preference. The original extension and its case are kept; an input without an
    /// extension gets ".pdf".
    public static func candidates(for input: URL) -> some Sequence<URL> {
        let folder = input.deletingLastPathComponent()
        let ext = input.pathExtension
        let base = ext.isEmpty ? input.lastPathComponent : input.deletingPathExtension().lastPathComponent
        let outExt = ext.isEmpty ? "pdf" : ext
        return (1...maxCandidates).lazy.map { n in
            let suffix = n == 1 ? "(compressed)" : "(compressed \(n))"
            return folder.appendingPathComponent("\(base) \(suffix).\(outExt)", isDirectory: false)
        }
    }

    /// The first candidate for which `exists` is false, or nil when all are taken.
    public static func firstAvailable(for input: URL, exists: (URL) -> Bool) -> URL? {
        candidates(for: input).first { !exists($0) }
    }
}
