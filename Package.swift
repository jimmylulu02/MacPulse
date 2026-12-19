// swift-tools-version: 6.0
import PackageDescription

// 正式版按体积优化（-Osize）：程序文件小约 20%，界面和功能不变。调试版和测试不受影响。
// scripts/build_app.sh 默认还会再做链接时优化和去符号，见那里的说明。
let sizeOptimized: [SwiftSetting] = [.swiftLanguageMode(.v5), .unsafeFlags(["-Osize"], .when(configuration: .release))]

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
            swiftSettings: sizeOptimized,
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreServices"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreWLAN"),
            ]
        ),
        // 界面进程的崩溃标记（C，和 agent 共用 Agent/AgentCore.h 里的代码，信号处理函数里只做异步信号安全的事）。
        .target(name: "CrashMarker"),
        // 界面：SwiftUI 应用 + 菜单栏。
        .executableTarget(
            name: "MacPulse",
            dependencies: ["PulseCore", "CrashMarker"],
            swiftSettings: sizeOptimized
        ),
        .testTarget(
            name: "PulseCoreTests",
            dependencies: ["PulseCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // 界面层里不依赖窗口的逻辑（删除目标核对、卸载残留判断等）。
        .testTarget(
            name: "MacPulseTests",
            dependencies: ["MacPulse", "PulseCore", "CrashMarker"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
