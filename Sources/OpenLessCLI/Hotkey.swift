import ApplicationServices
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

enum HotkeyEvent: Sendable {
    /// 携带按下时刻：daemon 忙（识别/翻译/粘贴）时事件在流里排队，
    /// 消费方据此丢弃排队过久的按下，避免事后补跑幻影录音会话。
    case pressed(at: Date)
    /// released 自带本次会话是否出现过 Shift，消费方无需回读监视器状态。
    case released(shiftSeen: Bool)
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
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            monitor.handle(type: type, event: event)
            return Unmanaged.passUnretained(event)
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

    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return
        }
        guard type == .flagsChanged else { return }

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

        guard keyCode == hotkey.keyCode else { return }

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
    }
}
