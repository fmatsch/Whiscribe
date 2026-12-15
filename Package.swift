// swift-tools-version:6.0
import PackageDescription

// whisper.cpp wird über Homebrew bereitgestellt (`brew install whisper-cpp`).
// build.sh kopiert die Bibliotheken anschließend in das App-Bundle.
let brew = "/opt/homebrew/opt"

let package = Package(
    name: "Whiscribe",
    platforms: [.macOS("26.0")],
    targets: [
        .systemLibrary(name: "CWhisper", path: "Sources/CWhisper"),
        .executableTarget(
            name: "Whiscribe",
            dependencies: ["CWhisper"],
            path: "Sources/Whiscribe",
            swiftSettings: [
                .unsafeFlags([
                    "-Xcc", "-I\(brew)/whisper.cpp/include",
                    "-Xcc", "-I\(brew)/ggml/include",
                ]),
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-L\(brew)/whisper.cpp/lib",
                    "-L\(brew)/ggml/lib",
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                ]),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
