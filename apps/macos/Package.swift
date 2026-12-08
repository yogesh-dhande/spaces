// swift-tools-version: 6.2
import Foundation
import PackageDescription

let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let ghosttyVTIncludeDirectory = "\(packageDirectory)/.local/ghosttyvt/include"
let ghosttyVTIOSLinkDirectory = "\(packageDirectory)/.local/ghosttyvt/ios-link"

#if os(Linux)
let systemLibraryTargets: [Target] = [
    .systemLibrary(name: "CSQLite3", pkgConfig: "sqlite3"),
    .systemLibrary(name: "OpenSSL", pkgConfig: "openssl"),
    .systemLibrary(name: "CZlib", pkgConfig: "zlib"),
]
let ghosttyKitSupportTargets: [Target] = []
let macTestSupportTargets: [Target] = []
let ghosttyKitTargetDependencies: [Target.Dependency] = []
let mobileGhosttyTargets: [Target] = []
let mobileGhosttyProducts: [Product] = []
let spacesDatabaseExtraDependencies: [Target.Dependency] = [.target(name: "CSQLite3")]
let spacesTerminalCoreExtraDependencies: [Target.Dependency] = [.target(name: "OpenSSL"), .target(name: "CZlib")]
let spacesTerminalCoreExtraLinkerSettings: [LinkerSetting] = [.linkedLibrary("ssl"), .linkedLibrary("crypto"), .linkedLibrary("z")]
let workspaceCoreExtraDependencies: [Target.Dependency] = [.target(name: "CSQLite3")]
let spacesDeviceAPIExtraDependencies: [Target.Dependency] = [.target(name: "OpenSSL")]
// The Linux package graph is exactly what the daemon artifact ships (spacesd + spaces CLI and
// their libraries) plus the two daemon-side test targets. AppKit/SwiftUI client targets are not
// declared at all: `swift test` builds every declared target, so a declared-but-unbuildable
// client target would break the Linux test lane even though no test depends on it.
let terminalUITargets: [Target] = []
let macAppTargets: [Target] = []
let macExecutableTargets: [Target] = []
let macOnlyProducts: [Product] = []
#else
let systemLibraryTargets: [Target] = []
let ghosttyKitSupportTargets: [Target] = [
    .binaryTarget(
        name: "GhosttyKit",
        path: ".local/ghosttykit/GhosttyKit.xcframework"
    )
]
let ghosttyKitTargetDependencies: [Target.Dependency] = [
    .target(name: "GhosttyKit", condition: .when(platforms: [.macOS]))
]
// Shared support code for the mac-only test targets below. A plain target (not a test target) so
// XCTest/swift-testing helpers can `import spacestestsupport` without pulling `@testable` access
// into shared code; only public API of its dependencies may be used here.
let macTestSupportTargets: [Target] = [
    // Installs a signal handler that prints the crash reason and stack of a dying test process.
    .target(name: "spacestestcrashreport"),
    .target(
        name: "spacestestsupport",
        dependencies: ["workspacecore", "spacesterminalcore", "spacesdevicecore"]
    )
]
let mobileGhosttyTargets: [Target] = [
    .target(
        name: "spacesterminalmobileghostty",
        dependencies: ["spacesterminalcore", "GhosttyKit"],
        linkerSettings: [.linkedLibrary("c++", .when(platforms: [.iOS, .macOS]))]
    )
]
let mobileGhosttyProducts: [Product] = [
    .library(name: "spacesterminalmobileghostty", targets: ["spacesterminalmobileghostty"])
]
let spacesDatabaseExtraDependencies: [Target.Dependency] = []
let spacesTerminalCoreExtraDependencies: [Target.Dependency] = []
let spacesTerminalCoreExtraLinkerSettings: [LinkerSetting] = []
let workspaceCoreExtraDependencies: [Target.Dependency] = []
let spacesDeviceAPIExtraDependencies: [Target.Dependency] = []
let terminalUITargets: [Target] = [
    .target(
        name: "spacesterminalui",
        dependencies: ["spacesterminalcore", "spacesterminalghostty"]
    )
]
let macAppTargets: [Target] = [
    .target(
        name: "spacesui",
        dependencies: [
            "workspacecore",
            "systembridge",
            "spacesdeviceapi",
            "spacesdevicecore",
            "spacesclientcore",
            "spacesterminalcore",
            "spacesterminalui",
            .product(name: "Sparkle", package: "Sparkle"),
        ],
        // The code pane's web app (CodePaneWeb), built with `npm run build` into this directory
        // and checked in; Swift builds never need node. See CodePaneWeb/README.md.
        resources: [.copy("Resources/CodePane")]
    )
]
let macExecutableTargets: [Target] = [
    .executableTarget(
        name: "spacese2e",
        dependencies: [
            "workspacecore",
            "systembridge",
            "spacesclientcore",
            "spacesdeviceapi",
            "spacesdevicecore",
            .product(name: "ArgumentParser", package: "swift-argument-parser")
        ],
        path: "Sources/spacese2e"
    ),
    .executableTarget(
        name: "SpacesApp",
        dependencies: ["spacesui", "spacesterminalcore"],
        path: "Sources/SpacesApp",
        exclude: ["Info.plist"],
        resources: [.copy("AppIcon.icns")],
        linkerSettings: [
            .unsafeFlags([
                "-Xlinker", "-sectcreate",
                "-Xlinker", "__TEXT",
                "-Xlinker", "__info_plist",
                "-Xlinker", "Sources/SpacesApp/Info.plist",
                "-Xlinker", "-rpath",
                "-Xlinker", "@executable_path/../Frameworks"
            ])
        ]
    ),
]
let macOnlyProducts: [Product] = [
    .library(name: "spacesterminalui", targets: ["spacesterminalui"]),
    .library(name: "spacesui", targets: ["spacesui"]),
    .executable(name: "spacese2e", targets: ["spacese2e"]),
    .executable(name: "SpacesApp", targets: ["SpacesApp"])
]
#endif

let supportTargets: [Target] = ghosttyKitSupportTargets + macTestSupportTargets + [
    // Only iOS links libghostty-vt: macOS and Linux dlopen the shared library at runtime and bind
    // through dlsym, while iOS has no bundle to dlopen from and this shim names the library's
    // functions directly (see SPACES_GHOSTTY_VT_STATIC_LINK in ghosttyvtshim.c). Neither the app
    // project's link settings nor a package dependency can put the archive on the link that
    // resolves those references: with testability on (Debug and test builds) Xcode links this
    // target as its own dynamic framework. So the shim's own object asks for the archive, through
    // a `#pragma comment(lib, ...)` that clang turns into an LC_LINKER_OPTION, which is why the
    // target compiles with `-fms-extensions`. `-L` names the directory holding the device and
    // simulator archives under the two names that pragma emits; setup_ghostty.sh creates it.
    .target(
        name: "ghosttyvtshim",
        cSettings: [
            .unsafeFlags(["-I", ghosttyVTIncludeDirectory, "-fms-extensions"])
        ],
        linkerSettings: [
            .unsafeFlags(["-L", ghosttyVTIOSLinkDirectory], .when(platforms: [.iOS]))
        ]
    ),
    .target(
        name: "spacesdatabase",
        dependencies: spacesDatabaseExtraDependencies,
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    // Decompression-only zstd for reading Codex's `.jsonl.zst` rollouts. macOS ships no libzstd and
    // Linux hosts cannot be assumed to have one, so the source is vendored for both. The assembly
    // Huffman decoder is not vendored, hence ZSTD_DISABLE_ASM.
    .target(
        name: "CZstd",
        exclude: ["LICENSE"],
        publicHeadersPath: "include",
        cSettings: [.define("ZSTD_DISABLE_ASM")]
    ),
    .target(name: "systembridge"),
    .target(name: "spacesruntimecore"),
    .target(name: "spacesptyshim"),
]

let baseTerminalTargets: [Target] = [
    .target(
        name: "spacesterminalcore",
        dependencies: [
            "spacesdatabase",
            "ghosttyvtshim",
        ] + spacesTerminalCoreExtraDependencies,
        linkerSettings: spacesTerminalCoreExtraLinkerSettings
    ),
    .target(name: "spacesdevicecore", dependencies: ["spacesterminalcore"]),
    .target(
        name: "spacesdeviceapi",
        dependencies: ["spacesdevicecore", "workspacecore", "spacesterminalcore", "spacesruntimecore", "spacessessionindex"]
            + spacesDeviceAPIExtraDependencies
    ),
    .target(
        name: "spacesclientcore",
        dependencies: [
            "spacesdatabase",
            "spacesterminalcore",
            "spacesdevicecore",
            "spacesdeviceapi",
            "systembridge",
        ]
    ),
    .target(
        name: "spacesterminalghostty",
        dependencies: [
            "spacesterminalcore",
            "spacesdevicecore",
            "ghosttyvtshim",
            "spacesptyshim",
        ] + ghosttyKitTargetDependencies,
        linkerSettings: [.linkedLibrary("c++", .when(platforms: [.macOS])), .linkedLibrary("util", .when(platforms: [.linux]))]
    ),
]
let terminalTargets: [Target] = baseTerminalTargets + terminalUITargets + mobileGhosttyTargets

let appTargets: [Target] = [
    .target(
        name: "workspacecore",
        dependencies: [
            "spacesdatabase",
            "systembridge",
            "spacesterminalcore",
            "spacesdevicecore",
            "spacessessionindex",
        ] + workspaceCoreExtraDependencies + [
            .product(name: "Yams", package: "Yams"),
        ],
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .target(
        name: "spacessessionindex",
        dependencies: [
            "spacesterminalcore",
            "CZstd",
            .product(name: "Yams", package: "Yams"),
        ] + workspaceCoreExtraDependencies,
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .target(
        name: "spacescli",
        dependencies: [
            "workspacecore",
            "spacesterminalcore",
            "spacesterminalghostty",
            "systembridge",
            "spacesclientcore",
            "spacesdeviceapi",
            "spacesdevicecore",
            .product(name: "ArgumentParser", package: "swift-argument-parser")
        ]
    ),
] + macAppTargets

let executableTargets: [Target] = [
    .executableTarget(
        name: "spacesd",
        dependencies: [
            "workspacecore",
            "spacesterminalcore",
            "spacesterminalghostty",
            "spacesdevicecore",
            "spacesruntimecore",
            "spacesdeviceapi",
            "spacesclientcore",
            "spacessessionindex",
        ],
        path: "Sources/spacesd"
    ),
    .executableTarget(name: "spaces", dependencies: ["spacescli"], path: "Sources/spaces"),
    // Performance regression benchmark for the session index; not part of verify.sh.
    .executableTarget(
        name: "spacessessionsearchbench",
        dependencies: ["spacessessionindex", "spacesterminalcore"] + workspaceCoreExtraDependencies
    ),
] + macExecutableTargets

// On Linux only the daemon-side test targets exist: the others exercise AppKit/SwiftUI/Carbon
// client code that does not build there. This is what lets the Docker lane run the
// `#if os(Linux)` suites (headless terminal core, handoff, resize) with `swift test`.
#if os(Linux)
    let testTargets: [Target] = [
        // This directory compiles whole on Linux (its macOS-only suites carry their own `#if os(macOS)`),
        // so a Linux suite added here needs only the run_linux_tests.sh per-suite filter entry.
        .testTarget(name: "spacesterminalcoreTests", dependencies: ["spacesterminalcore", "ghosttyvtshim"]),
        // The ghostty test directory mixes macOS-only suites (AppKit/GhosttyKit imports) with the
        // Linux headless suites, so the Linux target compiles an explicit whitelist. A new Linux
        // suite must be added here AND to run_linux_tests.sh's per-suite filter loop.
        .testTarget(
            name: "spacesterminalghosttyTests",
            dependencies: ["spacesterminalghostty", "ghosttyvtshim"],
            sources: [
                "TranscriptReplayVT.swift",
                "GhosttyLinuxHeadlessHangDiagnostics.swift",
                "GhosttyLinuxHeadlessKeyEncodingTests.swift",
                "GhosttyLinuxHeadlessMouseEncodingTests.swift",
                "GhosttyLinuxHeadlessSessionAttachmentAuthorityTests.swift",
                "GhosttyLinuxHeadlessSessionBellTests.swift",
                "GhosttyLinuxHeadlessSessionClipboardTests.swift",
                "GhosttyLinuxHeadlessSessionGraphemeTests.swift",
                "GhosttyLinuxHeadlessSessionHandoffTests.swift",
                "GhosttyLinuxHeadlessSessionMetadataTests.swift",
                "GhosttyLinuxHeadlessSessionQueryResponseTests.swift",
                "GhosttyLinuxHeadlessSessionResizeTests.swift",
                "GhosttyRemoteSessionStateStreamServerSigpipeTests.swift",
                "HostManagedPTYEscalationLinuxTests.swift",
                "IsolatedLoginProfile.swift",
                "GhosttyLinuxHeadlessSessionTranscriptStampTests.swift",
                "GhosttyLinuxHeadlessSessionTranscriptTrimTests.swift",
                "GhosttyLinuxHeadlessSpawnStressTests.swift",
                "GhosttyLinuxHeadlessSubmitOrderingTests.swift",
            ]
        ),
        // spacesdeviceapiTests mixes suites that need Network/Security (Apple-only) or Darwin-only APIs
        // with plain Foundation ones, so the Linux target compiles an explicit whitelist, same pattern as
        // spacesterminalghosttyTests above. A new Linux suite must be added here AND to
        // run_linux_tests.sh's per-suite filter loop.
        .testTarget(
            name: "spacesdeviceapiTests",
            dependencies: ["spacesdeviceapi", "spacesdevicecore", "spacesterminalcore", "workspacecore", "spacesruntimecore"],
            sources: [
                "DeviceOverviewStreamServerSigpipeTests.swift",
                "WorkspaceFileWriteModePreservationTests.swift",
                "SpacesDeviceWorkspaceGitHashingKnownAnswerTests.swift",
                "SpacesDeviceWorkspaceWatchLinuxTests.swift",
                "SpacesDevicePushNotifierTests.swift",
                "SpacesDevicePushTestSupport.swift",
                "SpacesDeviceListeningPortResolverTests.swift",
                "ServiceTunnelProtocolTests.swift",
                "LinuxServiceTunnelPreparationTests.swift",
            ]
        ),
        // spacesdevicecoreTests holds Foundation-only suites alongside client-facing ones, so the Linux target
        // compiles only the alert-derivation suites the daemon-side push notifier depends on.
        .testTarget(
            name: "spacesdevicecoreTests", dependencies: ["spacesdevicecore", "spacesterminalcore"],
            sources: ["SpacesDeviceAlertsTests.swift", "SpacesDevicePushRelayDeviceIDTests.swift", "SpacesDevicePortRowTests.swift"]
        ),
        // workspacecoreTests otherwise pulls in AppKit-only test support (TestSupport.swift), so the
        // Linux target compiles only the one file that needs none of it.
        .testTarget(
            name: "workspacecoreTests", dependencies: ["workspacecore"],
            sources: ["FileSystemWatcherLinuxInotifyTests.swift", "FileSystemWatcherInotifyRoutingTests.swift"]
        ),
        .testTarget(
            // The opencode suite builds its fixture database with the SQLite C API directly.
            name: "spacessessionindexTests", dependencies: ["spacessessionindex", "spacesterminalcore"] + workspaceCoreExtraDependencies,
            exclude: ["Fixtures"]
        ),
    ]
#else
    let testTargets: [Target] = [
        // spacesdatabase and spacesclientcore are here for the QA profile seed suite, which builds both
        // fixture databases through the product's own types so it tests against the real schema.
        .testTarget(name: "spacesterminalcoreTests", dependencies: ["spacesterminalcore", "ghosttyvtshim", "spacesdatabase", "spacesclientcore"]),
        .testTarget(name: "spacesterminalghosttyTests", dependencies: ["spacesterminalghostty", "ghosttyvtshim"]),
        // One dependency on spacestestcrashreport covers the whole `swift test` process: SwiftPM links
        // every test target into one test bundle, and the XCTest and Swift Testing runners both load it.
        .testTarget(name: "spacesruntimecoreTests", dependencies: ["spacesruntimecore", "spacestestcrashreport"]),
        .testTarget(name: "spacesdTests", dependencies: ["spacesd", "spacesterminalcore"]),
        .testTarget(name: "spacesterminaluiTests", dependencies: ["spacesterminalui"]),
        .testTarget(
            name: "workspacecoreTests",
            dependencies: ["workspacecore", "spacesdatabase", "systembridge", "spacesterminalcore", "spacesdevicecore", "spacestestsupport"]
        ),
        .testTarget(
            name: "spacessessionindexTests", dependencies: ["spacessessionindex", "spacesterminalcore"],
            exclude: ["Fixtures"]
        ),
        .testTarget(name: "spacesclientcoreTests", dependencies: ["spacesclientcore"]),
        .testTarget(
            name: "spacesdeviceapiTests",
            dependencies: ["spacesdeviceapi", "spacesdevicecore", "spacesterminalcore", "spacestestsupport", "spacessessionindex"]),
        .testTarget(name: "spacesdevicecoreTests", dependencies: ["spacesdevicecore", "spacesterminalcore"]),
        .testTarget(name: "spacesuiTests", dependencies: ["spacesui", "spacesclientcore", "spacesdevicecore", "spacestestsupport"]),
        .testTarget(
            name: "spacescliTests",
            dependencies: [
                "spacescli",
                "spacesclientcore",
                "spacesdeviceapi",
                "spacestestsupport",
                "workspacecore",
                .product(name: "ArgumentParser", package: "swift-argument-parser")
            ]
        )
    ]
#endif

let packageTargets: [Target] = systemLibraryTargets + supportTargets + terminalTargets + appTargets + executableTargets + testTargets

let package = Package(
    name: "spaces",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(name: "systembridge", targets: ["systembridge"]),
        .library(name: "spacesdatabase", targets: ["spacesdatabase"]),
        .library(name: "spacesterminalcore", targets: ["spacesterminalcore"]),
        .library(name: "spacesterminalghostty", targets: ["spacesterminalghostty"]),
        .library(name: "spacesdevicecore", targets: ["spacesdevicecore"]),
        .library(name: "spacesdeviceapi", targets: ["spacesdeviceapi"]),
        .library(name: "spacesclientcore", targets: ["spacesclientcore"]),
        .library(name: "spacesruntimecore", targets: ["spacesruntimecore"]),
        .library(name: "workspacecore", targets: ["workspacecore"]),
        .library(name: "spacessessionindex", targets: ["spacessessionindex"]),
        .library(name: "spacescli", targets: ["spacescli"]),
        .executable(name: "spacesd", targets: ["spacesd"]),
        .executable(name: "spaces", targets: ["spaces"]),
        .executable(name: "spacessessionsearchbench", targets: ["spacessessionsearchbench"])
    ] + macOnlyProducts + mobileGhosttyProducts,
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.2.2"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.1")
    ],
    targets: packageTargets
)
