// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "sdr-player",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "sdr-player", targets: ["SDRPlayer"]),
        .executable(name: "sdr-selftest", targets: ["SDRSelfTest"]),
    ],
    targets: [
        // librtlsdr (Homebrew) C API, located via pkg-config.
        .systemLibrary(
            name: "CRtlSdr",
            path: "Sources/CRtlSdr",
            pkgConfig: "librtlsdr",
            providers: [.brew(["librtlsdr"])]
        ),
        // Device access + DSP. No UI dependencies.
        .target(name: "SDRCore", dependencies: ["CRtlSdr"]),
        // SwiftUI + Metal desktop app.
        .executableTarget(name: "SDRPlayer", dependencies: ["SDRCore"]),
        // DSP self-test (Command Line Tools ship without XCTest, so tests run as an executable).
        .executableTarget(name: "SDRSelfTest", dependencies: ["SDRCore"]),
    ],
    swiftLanguageModes: [.v5]
)
