// swift-tools-version: 6.2
import PackageDescription

// Minimal driver: streams WAV files through FluidAudio's live diarization path and writes RTTM.
let package = Package(
    name: "fluidaudio-runner",
    platforms: [.macOS("14.4")],
    dependencies: [.package(path: "../vendor/FluidAudio", traits: ["Diarizer"])],
    targets: [
        .executableTarget(
            name: "runner",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
