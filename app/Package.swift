// swift-tools-version: 5.9
//
// ThermoMonitor shell (spec section 10: "app/ Swift package").
//
// The Zig core is built first by `zig build` into ../zig-out/lib/libcore.a.
// The path to it is derived from this manifest's own location, so the package
// builds regardless of the working directory. Linking is forced (`-force_load`)
// so the archive's symbols are always available even if only some are
// referenced at link time.

import PackageDescription
import Foundation

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let repoDir = packageDir.deletingLastPathComponent()
let coreLibrary = repoDir.appendingPathComponent("zig-out/lib/libcore.a").path

let package = Package(
    name: "ThermoMonitor",
    platforms: [
        // Deployment target, aligned with the Zig core and Info.plist.
        // String form because swift-tools-version 5.9 predates `.v15`.
        .macOS("15.0"),
    ],
    targets: [
        // Import of core.h only; no C code of our own.
        .target(
            name: "CCore",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "ThermoMonitor",
            dependencies: ["CCore"],
            linkerSettings: [
                // D4: system SQLite; IOKit for the SMC, CoreFoundation because
                // the IOKit entry points take CF dictionaries.
                .linkedLibrary("sqlite3"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .unsafeFlags(["-Xlinker", "-force_load", "-Xlinker", coreLibrary]),
            ]
        ),
    ]
)
