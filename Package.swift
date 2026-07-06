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
        .executableTarget(
            name: "OpenLessCLI",
            dependencies: ["LauncherKit"],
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
    ]
)
