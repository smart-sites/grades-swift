// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "GradesKit",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
        .tvOS(.v15),
        .watchOS(.v8),
    ],
    products: [
        .library(name: "GradesKit", targets: ["GradesKit"]),
    ],
    targets: [
        .target(name: "GradesKit"),
        .testTarget(name: "GradesKitTests", dependencies: ["GradesKit"]),
    ]
)
