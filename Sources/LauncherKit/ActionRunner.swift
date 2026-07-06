import AppKit

/// 候选执行路由。用到 AppKit 的非窗口 API（NSWorkspace/NSPasteboard），不触碰任何视图/事件。
enum ActionRunner {
    static func perform(_ candidate: Candidate) async -> ActionOutcome {
        switch candidate.kind {
        case .app:
            return await openApp(named: candidate.value, title: candidate.title)
        case .special:
            return await runBlocking { launchChromeDebug() }
        case .shortcut:
            let name = candidate.value
            let ok = await runBlocking { ShortcutsSource.runShortcut(named: name) }
            return ok ? .dismiss : .failure("Unable to run shortcut \(candidate.title)")
        case .pass:
            let entry = candidate.value
            let fields = await runBlocking { PassSource.fields(for: entry) }
            guard let fields, !fields.isEmpty else {
                return .failure("No readable pass fields for \(entry)")
            }
            return .passFields(passName: entry, fields: fields)
        case .shell:
            return await runBlocking { runShellCommand(candidate.value) }
        }
    }

    /// pass 字段选择：值进剪贴板。
    static func copyToClipboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }

    private static func openApp(named appNameOrBundle: String, title: String) async -> ActionOutcome {
        guard let url = AppSource.appURL(named: appNameOrBundle) else {
            return .failure("Unable to open \(title)")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
                continuation.resume(returning: error == nil ? .dismiss : .failure("Unable to open \(title)"))
            }
        }
    }

    private static func launchChromeDebug() -> ActionOutcome {
        let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        guard FileManager.default.isExecutableFile(atPath: chrome) else {
            return .failure("Google Chrome executable not found")
        }
        do {
            try ProcessRunner.run(chrome, ["--remote-debugging-port=9222", "--variations-override-country=us"], wait: false)
            return .dismiss
        } catch {
            return .failure("Failed: \(error.localizedDescription)")
        }
    }

    private static func runShellCommand(_ command: String) -> ActionOutcome {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(home)/bin:\(env["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")"
        do {
            try ProcessRunner.run("/bin/zsh", ["-lc", command], environment: env, wait: false)
            return .dismiss
        } catch {
            return .failure("Failed: \(error.localizedDescription)")
        }
    }
}
