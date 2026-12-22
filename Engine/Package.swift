// swift-tools-version: 6.2
// PlumeEngine: the PDF compression engine of Plume, independent of the user interface.
// The CQPDF binary target is produced by tools/qpdf/build-qpdf.sh (Vendor/ is git-ignored).
import PackageDescription

let package = Package(
    name: "PlumeEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PlumeEngine", targets: ["PlumeEngine"]),
    ],
    targets: [
        .binaryTarget(name: "CQPDF", path: "Vendor/CQPDF.xcframework"),
        .target(
            name: "PlumeEngine",
            dependencies: ["CQPDF"],
            linkerSettings: [.linkedLibrary("c++"), .linkedLibrary("z")]
        ),
        .testTarget(name: "PlumeEngineTests", dependencies: ["PlumeEngine"]),
    ],
    swiftLanguageModes: [.v6]
)
