// swift-tools-version:5.9
import PackageDescription

// DootFFI: prebuilt Rust static library (module `doot_ffiFFI`) from scripts/build-xcframework.sh.
// DootCore: the UniFFI-generated Swift wrapper (copied into Sources/DootCore by the same script).
// Both are git-ignored; run the script before opening or building the app.
let package = Package(
    name: "DootCore",
    platforms: [.macOS("14.2")],
    products: [.library(name: "DootCore", targets: ["DootCore"])],
    targets: [
        .binaryTarget(name: "DootFFI", path: "Artifacts/DootFFI.xcframework"),
        .target(
            name: "DootCore",
            dependencies: ["DootFFI"],
            // Native libs needed by the static Rust archive (ONNX Runtime, TLS, etc.).
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Foundation"),
                .linkedLibrary("c++"),
                .linkedLibrary("iconv"),
            ]
        ),
    ]
)
