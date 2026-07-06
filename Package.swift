// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OpenLessCLI",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "openless-cli", targets: ["OpenLessCLI"]),
    ],
    targets: [
        // launcher 核心（候选/索引/匹配/执行）：无窗口/视图/事件依赖，可单测、可被 CLI 复用。
        .target(name: "LauncherKit"),
        // 剪贴板历史存储（SQLite）：纯 Foundation，可单测；轮询/粘贴等 AppKit 装配在 CLI 层。
        .target(name: "ClipboardKit"),
        .executableTarget(
            name: "OpenLessCLI",
            dependencies: ["LauncherKit", "ClipboardKit"],
            linkerSettings: [
                // 让命令行二进制也带隐私权限说明；macOS TCC 在请求麦克风/语音识别时会读取它。
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Info.plist",
                ], .when(platforms: [.macOS]))
            ]
        ),
        .testTarget(name: "LauncherKitTests", dependencies: ["LauncherKit"]),
        .testTarget(name: "ClipboardKitTests", dependencies: ["ClipboardKit"]),
    ]
)
