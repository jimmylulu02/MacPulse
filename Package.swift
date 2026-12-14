// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacPulse",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "MacPulse", targets: ["MacPulse"]),
    ],
    targets: [
        // 后端：系统状态检测、扫描、清理。与界面无关。
        .target(
            name: "PulseCore",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreServices"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreWLAN"),
            ]
        ),
        // 界面：SwiftUI 应用 + 菜单栏。
        .executableTarget(
            name: "MacPulse",
            dependencies: ["PulseCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PulseCoreTests",
            dependencies: ["PulseCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // 界面层里不依赖窗口的逻辑（删除目标核对、卸载残留判断等）。
        .testTarget(
            name: "MacPulseTests",
            dependencies: ["MacPulse", "PulseCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
