import Foundation
import QuillCore

@MainActor
enum BiliPlayback {
    static func handle(_ bridgeURL: URL) {
        guard let target = BiliURL.target(fromBridgeURL: bridgeURL) else {
            fputs("[bili] 忽略无效的播放请求。\n", stderr)
            return
        }

        guard let executableURL = executableURL() else {
            fputs("[bili] 找不到可执行的 bili。\n", stderr)
            return
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = [target.absoluteString]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            fputs("[bili] 启动失败：\(error)\n", stderr)
        }
    }

    private static func executableURL() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent("mi/dotfiles/macos/bin/bili"),
            URL(fileURLWithPath: "/opt/homebrew/bin/bili"),
            URL(fileURLWithPath: "/usr/local/bin/bili"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
