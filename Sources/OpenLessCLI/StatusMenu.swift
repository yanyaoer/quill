import AppKit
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
    private let backendMenu = NSMenu()
    private let loginItem = NSMenuItem(title: "登录时启动", action: #selector(toggleLoginItem), keyEquivalent: "")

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
        menu.addItem(.separator())

        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "退出 OpenLess", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        setState(.idle)
    }

    func setState(_ state: State) {
        switch state {
        case .idle:
            setIcon("mic")
            stateLine.title = "空闲 — 长按 \(Settings.hotkey.rawValue) 听写"
        case .recording:
            setIcon("mic.fill")
            stateLine.title = "录音中…"
        case .processing:
            setIcon("waveform")
            stateLine.title = "识别/处理中…"
        case .blocked(let message):
            setIcon("mic.slash")
            stateLine.title = message
        }
    }

    private func setIcon(_ symbolName: String) {
        statusItem.button?.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "OpenLess")
    }

    // 打开菜单时刷新勾选与登录项状态（不做缓存，直读 Settings/SMAppService）。
    func menuNeedsUpdate(_ menu: NSMenu) {
        let currentHotkey = Settings.hotkey.rawValue
        for item in hotkeyMenu.items {
            item.state = (item.representedObject as? String == currentHotkey) ? .on : .off
        }
        let currentBackend = Settings.backendKind.rawValue
        for item in backendMenu.items {
            item.state = (item.representedObject as? String == currentBackend) ? .on : .off
        }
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

    @objc private func pickBackend(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = BackendKind(rawValue: raw) else { return }
        Settings.backendKind = kind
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
