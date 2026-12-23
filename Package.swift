// swift-tools-version: 6.2
import PackageDescription

/// Automerge ships its Rust core prebuilt for Apple platforms only. On Linux,
/// tools/automerge-linux/setup.sh builds the same library into .deps/.
#if os(Linux)
let automergeLinker: [LinkerSetting] = [.unsafeFlags(["-L\(Context.packageDirectory)/.deps", "-luniffi_automerge"])]
#else
let automergeLinker: [LinkerSetting] = []
#endif

let package = Package(
    name: "SyncKit",
    // CryptoKit has ML-DSA and X-Wing from iOS 26 and macOS 26.
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "SyncKit", targets: ["SyncKit"]),
        // The screens that every app shows for sync.
        .library(name: "SyncKitUI", targets: ["SyncKitUI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.4.0"),
        .package(url: "https://github.com/automerge/automerge-swift.git", exact: "0.7.2"),
        .package(url: "https://github.com/sqlcipher/SQLCipher.swift.git", from: "4.22.0"),
    ],
    targets: [
        .target(
            name: "SyncKit",
            dependencies: [
                "CZlib",
                .target(name: "CSQLCipher", condition: .when(platforms: [.linux])),
                .product(name: "SQLCipher", package: "SQLCipher.swift", condition: .when(platforms: [.iOS, .macOS])),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Automerge", package: "automerge-swift"),
            ],
            linkerSettings: automergeLinker
        ),
        .target(name: "SyncKitUI", dependencies: ["SyncKit"]),
        // zlib, which compresses what SyncKit seals: the system's on Apple
        // platforms, Ubuntu's zlib1g-dev on Linux.
        .systemLibrary(name: "CZlib", providers: [.apt(["zlib1g-dev"])]),
        // SQLCipher, the encrypted SQLite that holds each device's own copy:
        // its own package on Apple platforms, Ubuntu's libsqlcipher-dev on
        // Linux.
        .systemLibrary(name: "CSQLCipher", providers: [.apt(["libsqlcipher-dev"])]),
        .testTarget(name: "SyncKitTests", dependencies: ["SyncKit"]),
        .testTarget(name: "SyncKitUITests", dependencies: ["SyncKitUI", "SyncKit", .product(name: "Automerge", package: "automerge-swift")]),
    ]
)
