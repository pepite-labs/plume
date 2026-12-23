// swift-tools-version: 6.2
// PlumeEngine: the PDF compression engine of Plume, independent of the user interface.
// The CQPDF binary target is produced by tools/qpdf/build-qpdf.sh (Vendor/ is git-ignored).
// PlumeMeasure (corpus manifest, page renders, PSNR, text extraction) and plume-bench are measurement tools for the
// tests and the engine comparison; the app links only PlumeEngine.
import PackageDescription

let package = Package(
    name: "PlumeEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PlumeEngine", targets: ["PlumeEngine"]),
        .executable(name: "plume-bench", targets: ["plume-bench"]),
    ],
    targets: [
        .binaryTarget(name: "CQPDF", path: "Vendor/CQPDF.xcframework"),
        .target(
            name: "PlumeEngine",
            dependencies: ["CQPDF"],
            linkerSettings: [.linkedLibrary("c++"), .linkedLibrary("z")]
        ),
        .target(name: "PlumeMeasure"),
        .executableTarget(name: "plume-bench", dependencies: ["PlumeEngine", "PlumeMeasure"]),
        .testTarget(name: "PlumeEngineTests", dependencies: ["PlumeEngine", "PlumeMeasure"]),
    ],
    swiftLanguageModes: [.v6]
)
