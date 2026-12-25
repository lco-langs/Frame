// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FrameTests",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "t_frame", targets: ["FrameTestFlows"]),
        .executable(name: "t_roots", targets: ["RootsTests"])
    ],
    dependencies: [
        .package(url: "https://github.com/swift-lco/Errors.git", branch: "master"),
        .package(url: "https://github.com/swift-langs/Grammar.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/IO.git", branch: "master"),
        .package(url: "https://github.com/swift-langs/Parsing.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Position.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Primitives.git", branch: "master"),
        .package(url: "https://github.com/swift-tooling/TestFlows.git", branch: "master"),
        .package(url: "https://github.com/swift-lco/Writers.git", branch: "master"),
        .package(path: ".."),
    ],
    targets: [
        .executableTarget(name: "FrameTestFlows", dependencies: [
            .product(name: "Errors", package: "Errors"),
            .product(name: "Frame", package: "Frame"),
            .product(name: "FrameShell", package: "Frame"),
            .product(name: "Grammar", package: "Grammar"),
            .product(name: "GrammarParsing", package: "Parsing"),
            .product(name: "GrammarTreeSitter", package: "Grammar"),
            .product(name: "TestFlows", package: "TestFlows"),
            .product(name: "Position", package: "Position"),
            .product(name: "Primitives", package: "Primitives")
        ]),
        .executableTarget(name: "RootsTests", dependencies: [
            .product(name: "Frame", package: "Frame"),
            .product(name: "Roots", package: "Frame"),
            .product(name: "IO", package: "IO"),
            .product(name: "TestFlows", package: "TestFlows"),
            .product(name: "Writers", package: "Writers")
        ])
    ]
)
