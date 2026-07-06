import Foundation

/// 快捷指令：/usr/bin/shortcuts CLI 优先，Shortcuts Events AppleScript 兜底
/// （需要 NSAppleEventsUsageDescription + 自动化授权）。运行入口也在此文件，
/// 列举与执行共享领域知识；ActionRunner 只做路由。
struct ShortcutsSource: CandidateSource {
    let id = "shortcut"

    func fetch() async -> [Candidate] {
        await runBlocking {
            Self.listShortcutNames().map { name in
                Candidate(
                    kind: .shortcut,
                    title: name,
                    subtitle: "Shortcut",
                    value: name,
                    source: id,
                    sourceID: name
                )
            }
        }
    }

    static func listShortcutNames() -> [String] {
        if ProcessRunner.commandExists("/usr/bin/shortcuts"),
           let result = try? ProcessRunner.run("/usr/bin/shortcuts", ["list"]),
           result.status == 0 {
            let names = result.stdout.split(whereSeparator: \.isNewline).map(String.init)
            if !names.isEmpty {
                return names
            }
        }
        return appleScriptListShortcutNames()
    }

    /// 阻塞式运行（调用方经 runBlocking 包装）。返回是否成功发起。
    static func runShortcut(named name: String) -> Bool {
        if ProcessRunner.commandExists("/usr/bin/shortcuts"),
           launchAndProbe("/usr/bin/shortcuts", ["run", name]) {
            return true
        }
        let script = """
        tell application "Shortcuts Events"
            run shortcut named "\(appleScriptEscaped(name))"
        end tell
        """
        return executeAppleScript(script) != nil
    }

    private static func launchAndProbe(_ executable: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return false
        }

        Thread.sleep(forTimeInterval: 0.15)
        if process.isRunning {
            return true
        }
        return process.terminationStatus == 0
    }

    private static func appleScriptListShortcutNames() -> [String] {
        let script = """
        tell application "Shortcuts Events"
            get name of every shortcut
        end tell
        """
        guard let descriptor = executeAppleScript(script) else { return [] }
        if descriptor.numberOfItems > 0 {
            return (1...descriptor.numberOfItems).compactMap { descriptor.atIndex($0)?.stringValue }
        }
        return descriptor.stringValue?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []
    }

    private static func executeAppleScript(_ source: String) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        let script = NSAppleScript(source: source)
        let descriptor = script?.executeAndReturnError(&error)
        return error == nil ? descriptor : nil
    }

    private static func appleScriptEscaped(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
