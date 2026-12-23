import Foundation
import PlumeEngine

/// The choice in the mode picker: a quality preset, or « Fit under… » a target size (product decision P6).
/// Nonisolated: a plain value, stored with `@AppStorage` and read by the app delegate.
nonisolated enum ModeChoice: String, CaseIterable, Identifiable, Sendable {
    case screen
    case email
    case highQuality
    case fitUnder

    var id: String { rawValue }

    /// The name shown in the mode picker.
    var title: LocalizedStringResource {
        switch self {
        case .screen: "Screen"
        case .email: "E-mail"
        case .highQuality: "High quality"
        case .fitUnder: "Fit under…"
        }
    }
}

/// The last-used mode, kept in the app's own UserDefaults (local only: product decision P8). The views use these
/// keys with `@AppStorage`; `stored(in:)` gives the same mode to code outside the views (the Services entry,
/// « Open With », a drop on the Dock icon and the UI-test hook).
nonisolated enum ModeSettings {
    static let choiceKey = "mode"
    static let megabytesKey = "targetMegabytes"
    static let customKey = "targetCustom"
    static let allKeys = [choiceKey, megabytesKey, customKey]

    /// The sizes of the « Fit under… » menu, in MB; any other size is « Custom… ».
    static let menuMegabytes = [10, 20, 25]
    static let megabyteRange = 1...2000
    static let defaultMegabytes = 10

    /// N MB as N × 1 000 000 bytes (decimal megabytes, as the Finder and `.byteCount(style: .file)` count them), so
    /// that « 10 MB » prints back as « 10 MB ». N is clamped to `megabyteRange`.
    static func bytes(megabytes: Int) -> Int64 {
        Int64(clamped(megabytes)) * 1_000_000
    }

    static func clamped(_ megabytes: Int) -> Int {
        min(max(megabytes, megabyteRange.lowerBound), megabyteRange.upperBound)
    }

    /// A target size as the user reads it: « 10 MB » (always in MB, also above 1000 MB).
    static func sizeText(bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file, allowedUnits: .mb))
    }

    static func sizeText(megabytes: Int) -> String {
        sizeText(bytes: bytes(megabytes: megabytes))
    }

    /// The unit of `sizeText` alone (« MB », « Mo » in French), shown after the custom size field: taken from the same
    /// format as the menu's sizes, so that both always agree. The catalog's « MB » if the format gives no unit.
    static var megabyteUnitText: String {
        let unit = sizeText(megabytes: 1).filter { !$0.isNumber }.trimmingCharacters(in: .whitespaces)
        return unit.isEmpty ? String(localized: "MB") : unit
    }

    static func mode(choice: ModeChoice, megabytes: Int) -> CompressionMode {
        switch choice {
        case .screen: .preset(.screen)
        case .email: .preset(.email)
        case .highQuality: .preset(.highQuality)
        case .fitUnder: .targetSize(bytes: bytes(megabytes: megabytes))
        }
    }

    /// The last-used mode, as the picker shows it.
    static func stored(in defaults: UserDefaults = .standard) -> CompressionMode {
        let choice = defaults.string(forKey: choiceKey).flatMap(ModeChoice.init(rawValue:)) ?? .screen
        let megabytes = defaults.object(forKey: megabytesKey) as? Int ?? defaultMegabytes
        return mode(choice: choice, megabytes: megabytes)
    }
}
