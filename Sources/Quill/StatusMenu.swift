import AppKit
import BatteryKit
import ServiceManagement

// MARK: - Status menu

/// 菜单栏常驻项：状态行 + 触发键/Backend 切换 + Gemini Key + 登录时启动 + 退出。
/// 配置直接写 Settings（UserDefaults/Keychain），下一次录音即生效，无观察者管线。
@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    enum State {
        case idle
        case recording
        case processing
        case blocked(String)
    }

    private let statusItem: NSStatusItem
    private let stateLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let hotkeyMenu = NSMenu()
    private let languageMenu = NSMenu()
    private let backendMenu = NSMenu()
    private let launcherHotkeyMenu = NSMenu()
    private let batteryMenu = NSMenu()
    private let batteryStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let batteryHelperItem = NSMenuItem(
        title: "安装/更新静默后台服务…",
        action: #selector(installBatteryHelperAction),
        keyEquivalent: ""
    )
    private let batteryController = BatteryChargeController()
    private var batteryTask: Task<Void, Never>?
    private var batteryTimer: Timer?
    private var lastPrivilegeFailTime: Date?
    private let privilegePromptCooldown: TimeInterval = 600
    private let loginItem = NSMenuItem(title: "登录时启动", action: #selector(toggleLoginItem), keyEquivalent: "")
    private let clipboardToggleItem = NSMenuItem(title: "启用剪贴板历史（⇧⌘V）", action: #selector(toggleClipboardHistory), keyEquivalent: "")
    private let llmToggleItem = NSMenuItem(title: "启用（识别后保守纠错）", action: #selector(toggleLLMRefine), keyEquivalent: "")
    private let llmSettings = LLMSettingsWindowController()
    /// 「打开启动器」菜单项动作，由 App 装配时注入（LauncherController.toggle）。
    var openLauncher: (() -> Void)?
    /// 「打开剪贴板历史」菜单项动作（LauncherController.toggle(.clipboard)）。
    var openClipboardHistory: (() -> Void)?
    /// 启动器热键变更通知（LauncherHotkeyCenter.reregister——Carbon 注册须显式刷新）。
    var launcherHotkeyChanged: (() -> Void)?
    /// 剪贴板历史启停通知（ClipboardHistory.syncEnabled + 热键重注册）。
    var clipboardHistoryChanged: (() -> Void)?

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        setIcon("mic")
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false

        stateLine.isEnabled = false
        menu.addItem(stateLine)
        menu.addItem(.separator())

        let hotkeyItem = NSMenuItem(title: "触发键", action: nil, keyEquivalent: "")
        for hk in ModifierHotkey.allCases {
            let item = NSMenuItem(title: hk.rawValue, action: #selector(pickHotkey(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = hk.rawValue
            hotkeyMenu.addItem(item)
        }
        hotkeyItem.submenu = hotkeyMenu
        menu.addItem(hotkeyItem)

        let languageItem = NSMenuItem(title: "识别语言", action: nil, keyEquivalent: "")
        for lang in DictationLanguage.allCases {
            let item = NSMenuItem(title: lang.menuTitle, action: #selector(pickLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = lang.rawValue
            languageMenu.addItem(item)
        }
        languageItem.submenu = languageMenu
        menu.addItem(languageItem)

        let backendItem = NSMenuItem(title: "+Shift 处理", action: nil, keyEquivalent: "")
        for kind in BackendKind.allCases {
            let item = NSMenuItem(title: kind.menuTitle, action: #selector(pickBackend(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = kind.rawValue
            backendMenu.addItem(item)
        }
        backendItem.submenu = backendMenu
        menu.addItem(backendItem)

        let keyItem = NSMenuItem(title: "设置 Gemini API Key…", action: #selector(promptGeminiKey), keyEquivalent: "")
        keyItem.target = self
        menu.addItem(keyItem)

        let llmItem = NSMenuItem(title: "LLM Refinement", action: nil, keyEquivalent: "")
        let llmMenu = NSMenu()
        llmToggleItem.target = self
        llmMenu.addItem(llmToggleItem)
        let llmSettingsItem = NSMenuItem(title: "设置…", action: #selector(openLLMSettings), keyEquivalent: "")
        llmSettingsItem.target = self
        llmMenu.addItem(llmSettingsItem)
        llmItem.submenu = llmMenu
        menu.addItem(llmItem)

        let batteryItem = NSMenuItem(title: "充电管理", action: nil, keyEquivalent: "")
        batteryStatusItem.isEnabled = false
        batteryMenu.addItem(batteryStatusItem)
        batteryHelperItem.target = self
        batteryMenu.addItem(batteryHelperItem)
        batteryMenu.addItem(.separator())
        for mode in ChargeManagementMode.allCases {
            let item = NSMenuItem(title: mode.menuTitle, action: #selector(pickBatteryChargeMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            batteryMenu.addItem(item)
        }
        batteryItem.submenu = batteryMenu
        menu.addItem(batteryItem)
        menu.addItem(.separator())

        let launcherItem = NSMenuItem(title: "打开启动器", action: #selector(openLauncherAction), keyEquivalent: "")
        launcherItem.target = self
        menu.addItem(launcherItem)

        let launcherHotkeyItem = NSMenuItem(title: "启动器快捷键", action: nil, keyEquivalent: "")
        for hk in LauncherHotkey.allCases {
            let item = NSMenuItem(title: hk.menuTitle, action: #selector(pickLauncherHotkey(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = hk.rawValue
            launcherHotkeyMenu.addItem(item)
        }
        launcherHotkeyItem.submenu = launcherHotkeyMenu
        menu.addItem(launcherHotkeyItem)
        menu.addItem(.separator())

        let clipboardOpenItem = NSMenuItem(title: "打开剪贴板历史", action: #selector(openClipboardHistoryAction), keyEquivalent: "")
        clipboardOpenItem.target = self
        menu.addItem(clipboardOpenItem)
        clipboardToggleItem.target = self
        menu.addItem(clipboardToggleItem)
        menu.addItem(.separator())

        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "退出 Quill", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        setState(.idle)
        syncBatteryChargeManagement(showErrors: false, restoreWhenOff: false)
    }

    func setState(_ state: State) {
        switch state {
        case .idle:
            setIcon("mic")
            stateLine.title = "空闲 — 长按 \(Settings.hotkey.rawValue) 听写"
        case .recording:
            setIcon("mic.fill")
            stateLine.title = "录音中…（ESC 取消）"
        case .processing:
            setIcon("waveform")
            stateLine.title = "识别/处理中…"
        case .blocked(let message):
            setIcon("mic.slash")
            stateLine.title = message
        }
    }

    private func setIcon(_ symbolName: String) {
        statusItem.button?.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Quill")
    }

    // 打开菜单时刷新勾选与登录项状态（不做缓存，直读 Settings/SMAppService）。
    func menuNeedsUpdate(_ menu: NSMenu) {
        let currentHotkey = Settings.hotkey.rawValue
        for item in hotkeyMenu.items {
            item.state = (item.representedObject as? String == currentHotkey) ? .on : .off
        }
        // 用户 defaults write 了表外 locale 时无勾选，可接受（直读哲学，不做归一化）。
        let currentLocale = Settings.locale
        for item in languageMenu.items {
            item.state = (item.representedObject as? String == currentLocale) ? .on : .off
        }
        let currentBackend = Settings.backendKind.rawValue
        for item in backendMenu.items {
            item.state = (item.representedObject as? String == currentBackend) ? .on : .off
        }
        let currentLauncherHotkey = Settings.launcherHotkey.rawValue
        for item in launcherHotkeyMenu.items {
            item.state = (item.representedObject as? String == currentLauncherHotkey) ? .on : .off
        }
        clipboardToggleItem.state = Settings.clipboardHistoryEnabled ? .on : .off
        llmToggleItem.state = Settings.llmRefineEnabled ? .on : .off
        updateBatteryMenuState()
        if isAppBundle {
            loginItem.isEnabled = true
            switch SMAppService.mainApp.status {
            case .enabled:
                loginItem.state = .on
                loginItem.title = "登录时启动"
            case .requiresApproval:
                // 已注册但用户在系统设置撤销了同意：显示半选，点击引导去批准而不是重复 register。
                loginItem.state = .mixed
                loginItem.title = "登录时启动（待系统设置批准）"
            default:
                loginItem.state = .off
                loginItem.title = "登录时启动"
            }
        } else {
            // SMAppService.mainApp 只对 .app bundle 生效；裸二进制调试时置灰。
            loginItem.isEnabled = false
            loginItem.state = .off
        }
    }

    @objc private func pickHotkey(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let hotkey = ModifierHotkey(rawValue: raw) else { return }
        // HotkeyMonitor 每次 flagsChanged 从 Settings 现读，写完即生效。
        Settings.hotkey = hotkey
        setState(.idle)
    }

    @objc private func openLauncherAction() {
        openLauncher?()
    }

    @objc private func openClipboardHistoryAction() {
        openClipboardHistory?()
    }

    @objc private func toggleClipboardHistory() {
        Settings.clipboardHistoryEnabled.toggle()
        clipboardHistoryChanged?()
    }

    // Daemon 每次识别现读 Settings.resolvedLLMRefiner()，开关/配置改完即生效，无需通知。
    @objc private func toggleLLMRefine() {
        Settings.llmRefineEnabled.toggle()
    }

    @objc private func openLLMSettings() {
        llmSettings.show()
    }

    @objc private func pickLauncherHotkey(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let hotkey = LauncherHotkey(rawValue: raw) else { return }
        Settings.launcherHotkey = hotkey
        launcherHotkeyChanged?()
    }

    @objc private func pickLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        // DictationDaemon 每次录音现读 Settings.locale，写完即生效。
        Settings.locale = raw
        preinstallSpeechAssets(localeIdentifier: raw)
    }

    @objc private func pickBackend(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = BackendKind(rawValue: raw) else { return }
        Settings.backendKind = kind
    }

    @objc private func pickBatteryChargeMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = ChargeManagementMode(rawValue: raw) else { return }
        ensureBatteryHelper { [weak self] in
            guard let self else { return }
            if mode == .custom {
                promptBatteryCustomRange()
                return
            }
            do {
                _ = try ChargeManagementSelection(mode: mode, customRange: Settings.batteryChargeCustomRange)
                Settings.batteryChargeMode = mode
                syncBatteryChargeManagement(showErrors: true, restoreWhenOff: mode == .off)
            } catch {
                showBatteryError(error)
            }
        }
    }

    @objc private func installBatteryHelperAction() {
        ensureBatteryHelper(forceInstall: true) {}
    }

    private func ensureBatteryHelper(
        forceInstall: Bool = false,
        then action: @escaping @MainActor () -> Void
    ) {
        Task { @MainActor in
            if !forceInstall, await BatteryHelperInstaller.isAvailable() {
                action()
                return
            }

            let alert = NSAlert()
            alert.messageText = "启用静默电池调整"
            alert.informativeText = "Quill 需要一次性安装受限的后台电池服务。安装时会要求管理员密码；之后每分钟的电池检查和 SMC 调整都在后台静默完成。"
            alert.addButton(withTitle: forceInstall ? "安装/更新" : "安装")
            alert.addButton(withTitle: "取消")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }

            do {
                batteryStatusItem.title = "当前：正在安装后台服务…"
                try await BatteryHelperInstaller.install()
                lastPrivilegeFailTime = nil
                action()
                updateBatteryMenuState()
            } catch {
                showBatteryError(error)
                updateBatteryMenuState()
            }
        }
    }

    private func promptBatteryCustomRange() {
        let alert = NSAlert()
        alert.messageText = "自定义充电范围"
        alert.informativeText = "后台电池服务会读写 AppleSMC 充电控制 key；范围下限必须小于上限，且均在 10–100%。"
        let lowerField = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
        lowerField.stringValue = String(Settings.batteryChargeLowerLimit)
        let upperField = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
        upperField.stringValue = String(Settings.batteryChargeUpperLimit)
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "下限 %"), lowerField],
            [NSTextField(labelWithString: "上限 %"), upperField],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        alert.accessoryView = grid
        alert.window.initialFirstResponder = lowerField
        alert.addButton(withTitle: "应用")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let lower = Int(lowerField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              let upper = Int(upperField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            showBatteryError(BatteryChargeError.invalidRange("上下限必须是整数百分比"))
            return
        }
        do {
            let range = try ChargeRange(lower: lower, upper: upper)
            _ = try ChargeManagementSelection(mode: .custom, customRange: range)
            Settings.batteryChargeLowerLimit = range.lower
            Settings.batteryChargeUpperLimit = range.upper
            Settings.batteryChargeMode = .custom
            syncBatteryChargeManagement(showErrors: true, restoreWhenOff: false)
        } catch {
            showBatteryError(error)
        }
    }

    private func syncBatteryChargeManagement(showErrors: Bool, restoreWhenOff: Bool) {
        if showErrors { lastPrivilegeFailTime = nil }
        batteryTimer?.invalidate()
        batteryTimer = nil
        guard let selection = try? Settings.batteryChargeSelection() else {
            updateBatteryMenuState()
            return
        }
        updateBatteryMenuState()
        if selection.mode == .off {
            if restoreWhenOff {
                runBatteryMaintenance(selection, showErrors: showErrors)
            }
            return
        }
        runBatteryMaintenance(selection, showErrors: showErrors)
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickBatteryChargeManagement() }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        batteryTimer = timer
    }

    private func tickBatteryChargeManagement() {
        if let lastFail = lastPrivilegeFailTime, Date().timeIntervalSince(lastFail) < privilegePromptCooldown {
            return
        }
        guard let selection = try? Settings.batteryChargeSelection() else {
            updateBatteryMenuState()
            return
        }
        if selection.mode == .off {
            batteryTimer?.invalidate()
            batteryTimer = nil
        }
        runBatteryMaintenance(selection, showErrors: false)
    }

    private func runBatteryMaintenance(_ selection: ChargeManagementSelection, showErrors: Bool) {
        guard batteryTask == nil else { return }
        batteryStatusItem.title = "当前：检查中（\(selection.statusTitle)）…"
        batteryTask = Task { [weak self] in
            guard let self else { return }
            defer { batteryTask = nil }
            do {
                let output = try await batteryController.maintain(selection)
                fputs("[battery] \(output)\n", stderr)
                guard !Task.isCancelled else { return }
                batteryStatusItem.title = "当前：\(output)"
            } catch {
                guard !Task.isCancelled else { return }
                if let chargeError = error as? BatteryChargeError {
                    switch chargeError {
                    case .privilegedHelperUnavailable,
                         .privilegedHelperSigningUnavailable,
                         .privilegedHelperFailed:
                        lastPrivilegeFailTime = Date()
                    default:
                        break
                    }
                }
                if showErrors {
                    showBatteryError(error)
                } else {
                    fputs("[battery] \(error)\n", stderr)
                }
                updateBatteryMenuState()
            }
        }
    }

    private func updateBatteryMenuState() {
        let currentMode = Settings.batteryChargeMode
        let currentRaw = currentMode.rawValue
        let customTitle: String
        if let range = Settings.batteryChargeCustomRange {
            customTitle = "自定义范围…（\(range.lower)–\(range.upper)%）"
        } else {
            customTitle = ChargeManagementMode.custom.menuTitle
        }
        for item in batteryMenu.items {
            guard let raw = item.representedObject as? String,
                  let mode = ChargeManagementMode(rawValue: raw) else { continue }
            item.state = (raw == currentRaw) ? .on : .off
            if mode == .custom {
                item.title = customTitle
            }
        }
        if let selection = try? Settings.batteryChargeSelection() {
            batteryStatusItem.title = "当前：\(selection.statusTitle)"
        } else {
            batteryStatusItem.title = "当前：自定义范围无效"
        }
    }

    private func showBatteryError(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "充电管理失败"
        alert.informativeText = "\(error)"
        alert.runModal()
    }

    @objc private func promptGeminiKey() {
        let alert = NSAlert()
        alert.messageText = "设置 Gemini API Key"
        alert.informativeText = "保存到 Keychain（留空则删除）。选中 Gemini backend 后 +Shift 生效。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = KeychainStore.readGeminiKey() ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)  // accessory app 弹 modal 需先激活
        if alert.runModal() == .alertFirstButtonReturn {
            KeychainStore.writeGeminiKey(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled:
                try service.unregister()
            case .requiresApproval:
                // 已注册、等系统设置批准：再 register 会抛 already registered，正确动作是带用户去批准。
                SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "登录项设置失败"
            alert.informativeText = "\(error.localizedDescription)\n可到 系统设置 → 通用 → 登录项 手动管理。"
            alert.runModal()
        }
    }

    private var isAppBundle: Bool {
        Bundle.main.bundlePath.hasSuffix(".app")
    }
}
