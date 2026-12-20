// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "bltgit",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "bltgit", targets: ["bltgit"]),
        .library(name: "BltGitKit", targets: ["BltGitKit"]),
    ],
    targets: [
        // All behaviour lives in the library so it can be exercised by tests.
        // The executable is a thin argv -> Command shim.
        .target(
            name: "BltGitKit"
        ),
        .executableTarget(
            name: "bltgit",
            dependencies: ["BltGitKit"]
        ),
        .testTarget(
            name: "bltgitTests",
            dependencies: ["BltGitKit"]
        ),
    ]
)
