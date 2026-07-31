import ApplicationServices
import Carbon.HIToolbox
import QuillCore
import Foundation

// MARK: - Hotkey

enum ModifierHotkey: String, CaseIterable, Sendable {
    case rightOption = "right-option"
    case leftOption = "left-option"
    case rightControl = "right-control"
    case leftControl = "left-control"
    case rightCommand = "right-command"
    case leftCommand = "left-command"

    var keyCode: CGKeyCode {
        switch self {
        case .leftCommand: return 55
        case .rightCommand: return 54
        case .leftOption: return 58
        case .rightOption: return 61
        case .leftControl: return 59
        case .rightControl: return 62
        }
    }

    var flag: CGEventFlags {
        switch self {
        case .leftCommand, .rightCommand: return .maskCommand
        case .leftOption, .rightOption: return .maskAlternate
        case .leftControl, .rightControl: return .maskControl
        }
    }

    /// 本物理键的 device-dependent 位（IOKit NX_DEVICE*KEYMASK）。类掩码（maskCommand 等）
    /// 左右不分：右 Cmd 录音期间按住左 Cmd 再松右 Cmd，类掩码仍置位，释放会被漏掉。
    var deviceFlag: UInt64 {
        switch self {
        case .leftControl: return 0x0000_0001   // NX_DEVICELCTLKEYMASK
        case .rightControl: return 0x0000_2000  // NX_DEVICERCTLKEYMASK
        case .leftCommand: return 0x0000_0008   // NX_DEVICELCMDKEYMASK
        case .rightCommand: return 0x0000_0010  // NX_DEVICERCMDKEYMASK
        case .leftOption: return 0x0000_0020    // NX_DEVICELALTKEYMASK
        case .rightOption: return 0x0000_0040   // NX_DEVICERALTKEYMASK
        }
    }

    /// 同类修饰键左右两个 device 位，用于判断键盘是否上报了左右信息。
    var deviceClassMask: UInt64 {
        switch self {
        case .leftCommand, .rightCommand: return 0x0000_0008 | 0x0000_0010
        case .leftOption, .rightOption: return 0x0000_0020 | 0x0000_0040
        case .leftControl, .rightControl: return 0x0000_0001 | 0x0000_2000
        }
    }
}

/// 启动器全局热键候选项（修饰键 + Space）。默认 ⌘Space。
///
/// 必须走 Carbon RegisterEventHotKey 而非 event tap：cooperative activation 下，
/// 后台 app 的 panel 要接管键盘需要系统认可的「用户意图」——只有用户真实按下
/// 本进程注册的系统级热键才算；tap 吞按键拿不到豁免（实验证实：makeKey 被拒、
/// activate 被忽略、窗口可见但键盘不达）。代价：被 Spotlight/输入法占用的组合
/// 收不到事件，用户需先在 系统设置 → 键盘 → 键盘快捷键 中释放。
enum LauncherHotkey: String, CaseIterable, Sendable {
    case cmdSpace = "cmd-space"
    case optionSpace = "option-space"
    case controlSpace = "control-space"
    case cmdShiftSpace = "cmd-shift-space"
    case disabled = "disabled"

    var menuTitle: String {
        switch self {
        case .cmdSpace: return "⌘ Space"
        case .optionSpace: return "⌥ Space"
        case .controlSpace: return "⌃ Space"
        case .cmdShiftSpace: return "⇧⌘ Space"
        case .disabled: return "停用"
        }
    }

    /// Carbon 注册参数；nil = 停用。keyCode 49 = Space。
    var carbonSpec: (keyCode: UInt32, modifiers: UInt32)? {
        switch self {
        case .cmdSpace: return (49, UInt32(cmdKey))
        case .optionSpace: return (49, UInt32(optionKey))
        case .controlSpace: return (49, UInt32(controlKey))
        case .cmdShiftSpace: return (49, UInt32(cmdKey | shiftKey))
        case .disabled: return nil
        }
    }
}

/// Carbon 系统级热键注册（Alfred/Raycast 同款机制）。回调在主 run loop 触发。
/// 不依赖辅助功能权限，与 event tap 生命周期无关。
/// 管两个热键：启动器（可配组合，id 1）与剪贴板历史（固定 ⇧⌘V，id 2），按 EventHotKeyID 分发。
final class LauncherHotkeyCenter {
    /// 启动器热键命中回调（主线程调用；注入方负责 hop 到 @MainActor）。
    var onFire: (() -> Void)?
    /// 剪贴板历史热键（⇧⌘V）命中回调。
    var onClipboardFire: (() -> Void)?
    private var hotKeyRef: EventHotKeyRef?
    private var clipboardHotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    private static let signature = OSType(0x4F50_4C53)  // "OPLS"
    private static let launcherID: UInt32 = 1
    private static let clipboardID: UInt32 = 2

    init() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userInfo = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userInfo in
            guard let userInfo else { return noErr }
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let center = Unmanaged<LauncherHotkeyCenter>.fromOpaque(userInfo).takeUnretainedValue()
            switch hotKeyID.id {
            case LauncherHotkeyCenter.clipboardID:
                center.onClipboardFire?()
            default:
                center.onFire?()
            }
            return noErr
        }, 1, &eventType, userInfo, &handlerRef)
        register()
    }

    /// 菜单切换启动器热键 / 启停剪贴板历史后调用：按 Settings 现值重注册。
    func reregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let clipboardHotKeyRef {
            UnregisterEventHotKey(clipboardHotKeyRef)
            self.clipboardHotKeyRef = nil
        }
        register()
    }

    private func register() {
        if let spec = Settings.launcherHotkey.carbonSpec {
            hotKeyRef = registerHotKey(spec.keyCode, spec.modifiers,
                                       id: Self.launcherID, label: Settings.launcherHotkey.menuTitle)
        }
        // ⇧⌘V 是全局热键，会盖过各 app 内的「粘贴并匹配样式」；菜单停用剪贴板历史即归还。
        if Settings.clipboardHistoryEnabled {
            clipboardHotKeyRef = registerHotKey(UInt32(kVK_ANSI_V), UInt32(cmdKey | shiftKey),
                                                id: Self.clipboardID, label: "⇧⌘V")
        }
    }

    private func registerHotKey(_ keyCode: UInt32, _ modifiers: UInt32, id: UInt32, label: String) -> EventHotKeyRef? {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode, modifiers,
            EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(), 0, &ref
        )
        guard status == noErr else {
            fputs("[launcher] 热键注册失败（\(label)，OSStatus \(status)）：组合可能已被其他应用占用\n", stderr)
            return nil
        }
        return ref
    }
}

enum HotkeyEvent: Sendable {
    /// 携带按下时刻：daemon 忙（识别/翻译/粘贴）时事件在流里排队，
    /// 消费方据此丢弃排队过久的按下，避免事后补跑幻影录音会话。
    case pressed(at: Date)
    /// released 自带本次会话是否出现过 Shift，消费方无需回读监视器状态。
    case released(shiftSeen: Bool)
    /// 丢弃会话，不识别、不粘贴（录音中按 ESC，或持键中打出组合键）。
    /// 随后的 released 由 daemon 的 session 守卫吞掉。reason 仅用于日志。
    case cancelled(reason: String)
}

/// 按/松事件写入单一 AsyncStream，由 DictationDaemon 内一个 task 顺序消费——
/// 释放永远排在对应按下之后处理，消除「短按产生孤儿录音会话」的重入窗口。
/// 所有可变状态只在主线程访问（event tap source 挂主 run loop，菜单 action 也在主线程）。
final class HotkeyMonitor {
    // 每次 flagsChanged 从 Settings 现读同步（菜单/defaults write 改键即时生效）；
    // 本地留一份只为持键会话的一致性判断。
    private var hotkey: ModifierHotkey {
        didSet {
            // 录音中换键：旧键的释放事件不会再来，主动补一个，避免会话悬挂。
            if isHeld {
                isHeld = false
                continuation.yield(.released(shiftSeen: sessionShiftSeen))
            }
        }
    }

    let events: AsyncStream<HotkeyEvent>
    private let continuation: AsyncStream<HotkeyEvent>.Continuation
    /// ⌘C/⌘X 按下提示（主线程回调；只提示、不吞事件）：剪贴板历史借此把捕获延迟
    /// 从轮询的最差 500ms 压到 ~150ms。注入方负责 hop 到 @MainActor。
    /// 键码是位置码（ANSI 布局的 C/X），Dvorak 等布局命不中也无妨——轮询兜底。
    var onCopyKeystroke: (() -> Void)?
    /// 带外取消通道：stream 消费方在录音启动/处理阶段被 await 占住时 .cancelled
    /// 只会排队，ESC 或持键组合键需经此立即打断当前听写链路。参数为日志用的取消原因。
    var onCancelKeystroke: ((String) -> Void)?
    /// 听写热键是否按住（主线程访问）。默认右 Cmd 与 ⌘Space 组合冲突：
    /// 录音持键中再敲 Space 会命中 Carbon 热键，装配层据此短路启动器。
    var isDictationKeyHeld: Bool { isHeld }
    private var cancellationGate = DictationCancellationGate()
    private var isHeld = false
    private var isShiftHeld = false
    // 记录本次 session 中是否出现过 Shift（不依赖按键顺序）
    private var sessionShiftSeen = false
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    init() {
        self.hotkey = Settings.hotkey
        (events, continuation) = AsyncStream<HotkeyEvent>.makeStream()
    }

    func start() throws {
        let mask = (1 << CGEventType.flagsChanged.rawValue)
                 | (1 << CGEventType.keyDown.rawValue)
                 | (1 << CGEventType.keyUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            // handle 返回 false = 吞掉事件（.defaultTap 回调返回 nil 即删除）。
            return monitor.handle(type: type, event: event) ? Unmanaged.passUnretained(event) : nil
        }

        let userInfo = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: userInfo
        ) else {
            throw RuntimeError("无法创建全局快捷键 event tap。请授予辅助功能权限后重试。")
        }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        guard let runLoopSource else {
            throw RuntimeError("无法创建 event tap run loop source")
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    /// 辅助功能权限运行期被撤销时由监督循环调用；持键中先补发 released 防会话悬挂。
    func stop() {
        if isHeld {
            isHeld = false
            continuation.yield(.released(shiftSeen: sessionShiftSeen))
        }
        cancellationGate.reset()   // tap 拆除后 keyUp 收不到了，别把配对标记带进下次 start
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        runLoopSource = nil
        eventTap = nil
    }

    func setCancelArmed(_ armed: Bool) {
        cancellationGate.setState(armed ? .processing : .idle)
    }

    /// 返回值：true = 事件放行，false = 吞掉（录音或处理阶段的 ESC）。
    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return true
        }

        if type == .keyDown || type == .keyUp {
            let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            // 听写持键中敲下任何普通键 = 用户在打快捷键（⌘C/⌘Tab…）而非听写：
            // 静默丢弃本次会话，事件原样放行让快捷键生效。修饰键只发 flagsChanged，
            // Shift（+听写=翻译）天然豁免；ESC 走下方吞键取消路径。autorepeat 不
            // 豁免（持键前就按住的键继续连发同样不是听写）；无会话时 cancel 为
            // no-op，重复触发无害。
            if type == .keyDown, isHeld, keyCode != 53 {
                continuation.yield(.cancelled(reason: "组合键"))
                onCancelKeystroke?("组合键")
            }
            switch keyCode {
            case 53:
                // ESC 取消录音或仍显示胶囊的处理阶段。录音期间修饰键必然按住；
                // 松开后的 processing 阶段由 daemon 显式 arm，避免平时吞掉前台 app 的 ESC。
                // 另：secure input（密码框）不派发 keyDown 给 tap，ESC 取消在其中失效，无害。
                if type == .keyDown {
                    let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                    switch cancellationGate.handleEscape(.keyDown(isAutorepeat: isAutorepeat), isDictationKeyHeld: isHeld) {
                    case .passThrough:
                        return true
                    case .swallow(let dispatchCancel):
                        if dispatchCancel {
                            continuation.yield(.cancelled(reason: "ESC"))
                            onCancelKeystroke?("ESC")
                        }
                        return false
                    }
                }
                switch cancellationGate.handleEscape(.keyUp, isDictationKeyHeld: isHeld) {
                case .passThrough:
                    return true
                case .swallow:
                    return false
                }
            case 7, 8:
                // X / C：⌘X/⌘C 会写剪贴板，提示历史立即检查（事件原样放行；
                // 自动重复不重复提示，changeCount 守卫让多余检查零成本）。
                if type == .keyDown,
                   event.flags.contains(.maskCommand),
                   event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    onCopyKeystroke?()
                }
                return true
            default:
                return true
            }
        }

        guard type == .flagsChanged else { return true }

        // 同步外部配置变更（菜单 / defaults write）；didSet 处理持键中切换的补发。
        let configured = Settings.hotkey
        if configured != hotkey {
            hotkey = configured
        }

        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))

        // Track Shift state (reliable via flags)
        isShiftHeld = event.flags.contains(.maskShift)

        // 主热键按住期间任何时刻出现过 Shift 都算打过
        if isHeld && isShiftHeld {
            sessionShiftSeen = true
        }

        guard keyCode == hotkey.keyCode else { return true }

        let flags = event.flags
        let active: Bool
        if !flags.contains(hotkey.flag) {
            active = false
        } else if flags.rawValue & hotkey.deviceClassMask != 0 {
            // 键盘上报了左右位：精确判断本物理键（另一侧同类键按住不影响）。
            active = flags.rawValue & hotkey.deviceFlag != 0
        } else {
            // 个别外设不上报 device 位，退回类掩码判断。
            active = true
        }

        if active && !isHeld {
            isHeld = true
            // 按下时初始化 session shift 状态
            sessionShiftSeen = isShiftHeld
            continuation.yield(.pressed(at: Date()))
        } else if !active && isHeld {
            isHeld = false
            continuation.yield(.released(shiftSeen: sessionShiftSeen))
        }
        return true
    }
}
