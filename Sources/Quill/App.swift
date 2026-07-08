import AppKit
import BatteryKit
import ApplicationServices
import Foundation
import LauncherKit

// MARK: - CLI（仅调试入口；常规配置见 Settings + 菜单栏）

struct CLIOptions {
    var onceAudioPath: String?
    var localeOverride: String?
    var dumpCandidates = false
    var batterySetCharging: Bool?
    var batterySetAdapter: Bool?
    var batteryMaintainSelection: ChargeManagementSelection?
    var batteryStatus = false
    var batterySetChargingAndAdapter: (charging: Bool, adapter: Bool)?
}

enum CLIError: Error, CustomStringConvertible {
    case help
    case invalidArgument(String)

    var description: String {
        switch self {
        case .help:
            return Self.usage
        case .invalidArgument(let message):
            return "参数错误：\(message)\n\n\(Self.usage)"
        }
    }

    static let usage = """
    Quill — macOS 菜单栏长按快捷键听写（Apple SpeechAnalyzer）

    用法：
      quill [--locale <id>] [--once /path/audio.wav]

    Options:
      --once <path>       识别一个音频文件后退出（调试 / 预热权限与语言资源）
      --locale <id>       本次运行的识别语言覆盖，例如 zh-CN、en-US
      --dump-candidates   打印启动器候选索引后退出（调试）
      --help, -h          显示帮助

    配置持久化在 UserDefaults（菜单栏或 defaults write 均可改）：
      defaults write com.yanyao.quill hotkey right-command   # 触发键
      defaults write com.yanyao.quill launcherHotkey cmd-space  # 启动器热键（cmd|option|control|cmd-shift + -space，disabled 停用）
      defaults write com.yanyao.quill locale zh-CN           # 识别语言（兼源语言；菜单栏「识别语言」可切换）
      defaults write com.yanyao.quill backend apple          # +Shift: apple|gemini|command|none
      defaults write com.yanyao.quill translateTarget en-US  # Apple 翻译目标语言
      defaults write com.yanyao.quill geminiModel \(Settings.defaultGeminiModel)
      defaults write com.yanyao.quill geminiThinking -int 0  # 0=minimal, -1=dynamic, N=token 预算
      defaults write com.yanyao.quill geminiPrompt '... $1 ...'
      defaults write com.yanyao.quill postExecCommand '... $1 ...'
      defaults write com.yanyao.quill clipboardHistory -bool false  # 停用剪贴板历史（⇧⌘V）
      defaults write com.yanyao.quill clipboardMaxItems -int 500    # 历史条数上限
      defaults write com.yanyao.quill clipboardNonTextTTLDays -int 7  # 图片/文件保留天数
      defaults write com.yanyao.quill batteryChargeMode range70To80  # off|hold80|range70To80|custom
      defaults write com.yanyao.quill batteryChargeLowerLimit -int 70
      defaults write com.yanyao.quill batteryChargeUpperLimit -int 80
      defaults write com.yanyao.quill llmRefine -bool true          # LLM 识别纠错（OpenAI 兼容）
      defaults write com.yanyao.quill llmBaseURL https://api.openai.com/v1
      defaults write com.yanyao.quill llmModel gpt-4o-mini
      Gemini API key 存 Keychain：菜单栏 → 设置 Gemini API Key…
      LLM API key 存 Keychain：菜单栏 → LLM Refinement → 设置…

    权限：
      麦克风、语音识别、辅助功能。缺哪项菜单栏状态行会提示，授权后自动就绪。
    """
}

func parseArguments(_ args: [String]) throws -> CLIOptions {
    var options = CLIOptions()
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--help", "-h":
            throw CLIError.help
        case "--locale":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--locale 需要一个值") }
            options.localeOverride = args[i]
        case "--once":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--once 需要音频文件路径") }
            options.onceAudioPath = args[i]
        case "--dump-candidates":
            options.dumpCandidates = true
        case "--battery-set-charging":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--battery-set-charging 需要 on 或 off") }
            switch args[i] {
            case "on": options.batterySetCharging = true
            case "off": options.batterySetCharging = false
            default: throw CLIError.invalidArgument("--battery-set-charging 只接受 on 或 off")
            }
        case "--battery-set-adapter":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--battery-set-adapter 需要 on 或 off") }
            switch args[i] {
            case "on": options.batterySetAdapter = true
            case "off": options.batterySetAdapter = false
            default: throw CLIError.invalidArgument("--battery-set-adapter 只接受 on 或 off")
            }
        case "--battery-set-charging-and-adapter":
            i += 2
            guard i < args.count else { throw CLIError.invalidArgument("--battery-set-charging-and-adapter 需要 charging(on/off) 和 adapter(on/off)") }
            let c, a: Bool
            switch args[i - 1] {
            case "on": c = true
            case "off": c = false
            default: throw CLIError.invalidArgument("--battery-set-charging-and-adapter charging 只接受 on 或 off")
            }
            switch args[i] {
            case "on": a = true
            case "off": a = false
            default: throw CLIError.invalidArgument("--battery-set-charging-and-adapter adapter 只接受 on 或 off")
            }
            options.batterySetChargingAndAdapter = (c, a)
        case "--battery-maintain":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--battery-maintain 需要一个模式") }
            guard let mode = ChargeManagementMode(rawValue: args[i]) else {
                throw CLIError.invalidArgument("--battery-maintain 模式只接受 off|hold80|range70To80|custom")
            }
            let customRange: ChargeRange?
            if mode == .custom {
                guard i + 2 < args.count,
                      let lower = Int(args[i + 1]),
                      let upper = Int(args[i + 2]) else {
                    throw CLIError.invalidArgument("--battery-maintain custom 需要 lower upper 两个整数")
                }
                customRange = try ChargeRange(lower: lower, upper: upper)
                i += 2
            } else {
                customRange = nil
            }
            options.batteryMaintainSelection = try ChargeManagementSelection(mode: mode, customRange: customRange)
        case "--battery-status":
            options.batteryStatus = true
        default:
            throw CLIError.invalidArgument("未知参数：\(args[i])")
        }
        i += 1
    }
    return options
}

// MARK: - Runtime

struct RuntimeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: - App

@main
struct QuillApp {
    static func main() {
        let options: CLIOptions
        do {
            options = try parseArguments(CommandLine.arguments)
        } catch CLIError.help {
            print(CLIError.usage)
            return
        } catch {
            fputs("\(error)\n", stderr)
            Foundation.exit(2)
        }

        // 内部入口：由菜单栏通过 osascript 以管理员权限重入，直接写 AppleSMC 充电开关后退出。
        if let enabled = options.batterySetCharging {
            do {
                try SMCBatteryDriver().setCharging(enabled: enabled)
                return
            } catch {
                fputs("写入 SMC 失败：\(error)\n", stderr)
                Foundation.exit(1)
            }
        }

        // 内部入口：由菜单栏通过 osascript 以管理员权限重入，直接写 AppleSMC 电源输入开关后退出。
        if let enabled = options.batterySetAdapter {
            do {
                try SMCBatteryDriver().setAdapter(enabled: enabled)
                return
            } catch {
                fputs("写入 SMC 失败：\(error)\n", stderr)
                Foundation.exit(1)
            }
        }

        // 内部入口：由菜单栏通过 osascript 以管理员权限重入，直接同时写 AppleSMC 充电开关和电源输入开关后退出。
        if let states = options.batterySetChargingAndAdapter {
            do {
                let driver = SMCBatteryDriver()
                if states.adapter {
                    try driver.setAdapter(enabled: true)
                    try driver.setCharging(enabled: states.charging)
                } else {
                    try driver.setCharging(enabled: states.charging)
                    try driver.setAdapter(enabled: false)
                }
                return
            } catch {
                fputs("写入 SMC 失败：\(error)\n", stderr)
                Foundation.exit(1)
            }
        }

        // 内部入口：由菜单栏通过 osascript 以管理员权限重入，一次完成 SMC 读取、策略判断和写入。
        if let selection = options.batteryMaintainSelection {
            let semaphore = DispatchSemaphore(value: 0)
            var result: Result<String, Error>?
            Task.detached {
                do {
                    let output = try await BatteryChargeController(allowPrivilegedHelper: false).maintain(selection)
                    result = .success(output)
                } catch {
                    result = .failure(error)
                }
                semaphore.signal()
            }
            semaphore.wait()
            switch result {
            case .success(let output):
                print(output)
                return
            case .failure(let error):
                fputs("维护充电状态失败：\(error)\n", stderr)
                Foundation.exit(1)
            case .none:
                fputs("维护充电状态失败：内部任务未返回\n", stderr)
                Foundation.exit(1)
            }
        }

        // 内部/诊断入口：只读 AppleSMC，不改变充电状态。
        if options.batteryStatus {
            do {
                let snapshot = try SMCBatteryDriver().snapshot()
                let adapter = snapshot.isAdapterEnabled.map(String.init(describing:)) ?? "unknown"
                print("batteryPercent=\(snapshot.percent) chargingEnabled=\(snapshot.isChargingEnabled) adapterEnabled=\(adapter)")
                return
            } catch {
                fputs("读取 SMC 失败：\(error)\n", stderr)
                Foundation.exit(1)
            }
        }

        // --dump-candidates：打印启动器候选索引后退出，不需要 NSApplication。
        // main() 是同步入口，用信号量等 actor 任务完成。
        if options.dumpCandidates {
            let semaphore = DispatchSemaphore(value: 0)
            Task.detached {
                let service = LauncherService()
                var snapshot = await service.cachedSnapshot()
                if let fresh = await service.refreshIfStale() {
                    snapshot = fresh
                }
                for item in snapshot.candidates {
                    print("\(item.subtitle)\t\(item.title)")
                }
                semaphore.signal()
            }
            semaphore.wait()
            return
        }

        // 菜单栏/胶囊窗口需要 NSApplication + 主 run loop 服务。
        // .accessory：无 Dock 图标（.app 形态由 LSUIElement 静态声明，裸二进制靠这里）；
        // CGEvent.tapCreate 的 source 挂在 CFRunLoopGetMain，由 app.run() 一并驱动。
        let app = NSApplication.shared
        let delegate = AppDelegate(options: options)
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        // ⌘V/⌘C/⌘X/⌘A/⌘Z 靠主菜单 Edit 的 key equivalent 沿 responder chain 分发，
        // 没有 mainMenu 就没有分发目的地（症状：launcher 搜索框、Gemini key 弹窗
        // 均无法粘贴）。accessory app 的主菜单不显示，但快捷键分发照常工作。
        app.mainMenu = makeHiddenMainMenu()
        app.run()
    }

    private static func makeHiddenMainMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let main = NSMenu()
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let options: CLIOptions
    /// delegate 在 main() 早期创建，≈进程启动时刻；用于启动耗时日志（回归可量化）。
    private let launchedAt = Date()
    private var statusMenu: StatusMenuController?
    private var capsule: CapsuleController?
    private var daemon: DictationDaemon?
    private var monitor: HotkeyMonitor?
    private var launcher: LauncherController?
    private var launcherHotkeys: LauncherHotkeyCenter?
    private var clipboard: ClipboardHistory?

    init(options: CLIOptions) {
        self.options = options
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            await bootstrap()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 尽力而为恢复充电与电源输入，避免异常退出后一直卡在放电状态。
        // 不提权（此时弹 osascript 会卡主线程且体验糟糕），能写 SMC 就写。
        let driver = SMCBatteryDriver()
        try? driver.setCharging(enabled: true)
        try? driver.setAdapter(enabled: true)
    }

    @MainActor
    private func bootstrap() async {
        // --once：文件识别调试模式，不需要菜单栏/麦克风/辅助功能，保持 exit 语义方便脚本化。
        if let once = options.onceAudioPath {
            guard await PermissionHelper.ensureSpeechRecognitionPermission() else {
                fputs("未获得语音识别权限。请到 系统设置 → 隐私与安全性 → 语音识别 授权。\n", stderr)
                Foundation.exit(1)
            }
            do {
                let locale = options.localeOverride ?? Settings.locale
                let text = try await AppleSpeechAnalyzerASR(localeIdentifier: locale).transcribe(file: URL(fileURLWithPath: once))
                print(text)
                Foundation.exit(0)
            } catch {
                fputs("识别失败：\(error)\n", stderr)
                Foundation.exit(1)
            }
        }

        let menu = StatusMenuController()
        statusMenu = menu

        // —— 第一阶段：无权限依赖的组件先就绪 ——
        // 启动器/剪贴板/Carbon 热键不需要任何 TCC 权限，绝不能排在权限等待之后：
        // 登录启动时 tccd/音频子系统冷启动可达数百 ms，权限瞬时 false 还会睡 3s
        // 重试，⌘Space/⇧⌘V 的可用时刻会被无关的权限门拖住。
        let capsule = CapsuleController()
        self.capsule = capsule
        let monitor = HotkeyMonitor()
        self.monitor = monitor

        // 剪贴板历史：0.5s 轮询捕获进 SQLite，⇧⌘V 面板与启动器共用（LauncherMode.clipboard）。
        // event tap 的 ⌘C/⌘X 提示把捕获延迟压到 ~150ms（tap 未运行/非键盘复制由轮询兜底）。
        let clipboard = ClipboardHistory()
        self.clipboard = clipboard
        monitor.onCopyKeystroke = {
            Task { @MainActor in clipboard.checkSoon() }
        }

        // 启动器：Carbon 系统级热键（默认 ⌘Space，需未被 Spotlight/输入法占用）与菜单项都走 toggle。
        let launcher = LauncherController(clipboard: clipboard)
        self.launcher = launcher
        let launcherHotkeys = LauncherHotkeyCenter()
        self.launcherHotkeys = launcherHotkeys
        launcherHotkeys.onFire = { [weak monitor] in
            // 录音持键中（默认右 Cmd）敲 Space 也会命中 ⌘Space：录音优先，忽略启动器。
            guard monitor?.isDictationKeyHeld != true else { return }
            Task { @MainActor in launcher.toggle() }
        }
        launcherHotkeys.onClipboardFire = { [weak monitor] in
            // ⇧⌘V 含 Cmd：右 Cmd 听写持键中命中同样短路（与 ⌘Space 同理）。
            guard monitor?.isDictationKeyHeld != true else { return }
            Task { @MainActor in launcher.toggle(.clipboard) }
        }
        menu.openLauncher = { launcher.toggle() }
        menu.openClipboardHistory = { launcher.toggle(.clipboard) }
        menu.launcherHotkeyChanged = { launcherHotkeys.reregister() }
        menu.clipboardHistoryChanged = {
            clipboard.syncEnabled()
            launcherHotkeys.reregister()
        }
        fputs(String(format: "[startup] 启动器/剪贴板/热键就绪（%.0fms）\n",
                     Date().timeIntervalSince(launchedAt) * 1000), stderr)

        let daemon = DictationDaemon(
            capsule: capsule,
            localeOverride: options.localeOverride,
            onState: { [weak menu, weak monitor] state in
                Task { @MainActor in
                    switch state {
                    case .idle:
                        monitor?.setCancelArmed(false)
                        menu?.setState(.idle)
                    case .recording:
                        monitor?.setCancelArmed(true)
                        menu?.setState(.recording)
                    case .processing:
                        monitor?.setCancelArmed(true)
                        menu?.setState(.processing)
                    }
                }
            }
        )
        self.daemon = daemon
        monitor.onCancelKeystroke = { [weak daemon] in
            guard let daemon else { return }
            Task { await daemon.cancelCurrent() }
        }

        Task { await daemon.run(events: monitor.events) }

        // —— 第二阶段：听写权限门（只 gate 录音链路，上面的功能已可用）——
        // 权限缺失不 exit：登录项没有 launchd KeepAlive 的拉起语义，
        // 改为菜单栏提示 + 轮询，用户到系统设置授权后自动就绪。
        while !(await PermissionHelper.ensureSpeechRecognitionPermission()) {
            menu.setState(.blocked("缺语音识别权限 — 系统设置 → 隐私与安全性"))
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        while !(await PermissionHelper.ensureMicrophonePermission()) {
            menu.setState(.blocked("缺麦克风权限 — 系统设置 → 隐私与安全性"))
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }

        // 辅助功能监督循环：启动期等待授权；运行期被撤销时停掉 event tap 进 blocked，
        // 重新授权后自动重建 tap 恢复（登录项没有 launchd 拉起语义，全靠进程内自愈）。
        PermissionHelper.requestAccessibilityPrompt()
        var tapRunning = false
        while true {
            let trusted = AXIsProcessTrusted()
            if trusted && !tapRunning {
                do {
                    try monitor.start()
                    tapRunning = true
                    menu.setState(.idle)
                    print(String(format: "Quill 已就绪（%.0fms）。长按 \(Settings.hotkey.rawValue) 录音（\(options.localeOverride ?? Settings.locale)），+Shift 走 \(Settings.backendKind.menuTitle)，启动器热键 \(Settings.launcherHotkey.menuTitle)，剪贴板历史 \(Settings.clipboardHistoryEnabled ? "⇧⌘V" : "已停用")。",
                                 Date().timeIntervalSince(launchedAt) * 1000))
                } catch {
                    menu.setState(.blocked("缺辅助功能权限 — 系统设置 → 辅助功能"))
                }
            } else if !trusted {
                if tapRunning {
                    monitor.stop()
                    tapRunning = false
                }
                menu.setState(.blocked("缺辅助功能权限 — 系统设置 → 辅助功能"))
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }
}
