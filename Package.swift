// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OpenLessCLI",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "openless-cli", targets: ["OpenLessCLI"]),
    ],
    targets: [
        .executableTarget(
            name: "OpenLessCLI",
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
    ]
)
