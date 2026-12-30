// swift-tools-version: 6.2

import PackageDescription

/// Applied to every target so the whole package compiles under the same rules.
/// - `ExistentialAny`: existential types must be spelled `any P`.
/// - `InternalImportsByDefault`: an `import` does not leak into the public surface unless marked `public import`.
/// - `MemberImportVisibility`: members from a module are only visible where that module is imported.
let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

/// An app's own settings, as Xcode makes one: every type is main-actor isolated by default, with nothing said of it. `DatabaseUI` has them too.
let appSettings: [SwiftSetting] = swiftSettings + [
    .defaultIsolation(MainActor.self),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

// Apple platforms use the SDK's SQLite3 module, which ships with the OS. Linux uses the system SQLite (libsqlite3-dev)
// through CSQLite. The target is left out of the manifest elsewhere, because Swift Playgrounds cannot build a package
// that contains a system library, even when a platform condition leaves it unused.
#if os(Linux)
let sqlite: [Target.Dependency] = ["CSQLite"]
let systemLibraries: [Target] = [
    .systemLibrary(
        name: "CSQLite",
        pkgConfig: "sqlite3",
        providers: [.apt(["libsqlite3-dev"])]
    ),
]
#else
let sqlite: [Target.Dependency] = []
let systemLibraries: [Target] = []
#endif

// What needs SwiftUI, which Linux does not have, is a library of its own that `Database` knows nothing of.
#if os(Linux)
let interfaceProducts: [Product] = []
let interfaceTargets: [Target] = []
#else
let interfaceProducts: [Product] = [.library(name: "DatabaseUI", targets: ["DatabaseUI"])]
let interfaceTargets: [Target] = [
    // Views are on the main actor, and so is all that is made for them.
    .target(name: "DatabaseUI", dependencies: ["Database"], swiftSettings: appSettings),
    .testTarget(name: "DatabaseUITests", dependencies: ["Database", "DatabaseUI"], swiftSettings: appSettings),
]
#endif

let package = Package(
    name: "swift-sql-database",
    // The 26 releases ship SQLite 3.51, which includes JSONB (3.45+); they also cover Synchronization.Mutex.
    platforms: [.macOS(.v26), .iOS(.v26), .tvOS(.v26), .watchOS(.v26), .visionOS(.v26)],
    products: [
        .library(name: "Database", targets: ["Database"]),
    ] + interfaceProducts,
    dependencies: [
        .package(url: "https://github.com/JonathanStorey/swift-versioning", .upToNextMinor(from: "0.7.2")),
    ],
    targets: [
        .target(
            name: "Database",
            dependencies: [
                .product(name: "Versioning", package: "swift-versioning"),
            ] + sqlite,
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "DatabaseTests",
            dependencies: [
                "Database",
                .product(name: "Versioning", package: "swift-versioning"),
            ] + sqlite,
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "MainActorTests",
            dependencies: ["Database"],
            swiftSettings: appSettings
        ),
    ] + systemLibraries + interfaceTargets,
    swiftLanguageModes: [.v6]
)
