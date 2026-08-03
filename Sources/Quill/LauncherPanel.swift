import AppKit

// MARK: - Launcher 面板与控件
//
// ⚠️ 不变量（2026-07 实验矩阵 + 实测得出，重构不得破坏）：
// 1. 全局热键必须 Carbon RegisterEventHotKey（见 Hotkey.swift LauncherHotkeyCenter）：
//    cooperative activation 只对「用户真实按下本进程注册的系统级热键」授予键盘焦点
//    豁免；event tap 吞键、合成事件、NSApp.activate（新旧 API）、policy 切换、
//    子进程、LS 启动新 app 在真后台下全部被系统拒绝。
// 2. 面板五件套：NSPanel + [.borderless, .nonactivatingPanel] + canBecomeKey=true
//    + canBecomeMain=false + hidesOnDeactivate=false（accessory app 永不 active，
//    panel 默认 true 会被藏掉）。
// 3. 替换 NSControl 的 cell 后必须显式补编辑配置（isEditable/isSelectable 等）：
//    新建 cell 默认不可编辑 → acceptsFirstResponder=false → makeFirstResponder
//    静默失败，症状是「按键到窗即止」。
// 4. show() 保留降级链：nonactivating makeKey（零打扰）→ 未成 key 再 activate +
//    收窗归还 previousApp（菜单路径没有热键豁免）。
// 5. resignKey 收窗；gpg pinentry 期间 suppress；常驻进程绝不 terminate。

final class LauncherPanel: NSPanel {
    // 不变量 2：borderless 默认不可成 key；nonactivating panel 需显式允许接收键盘。
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 窗口层按键拦截（先于 responder chain）：⌥P 之类的 Option 组合键会被
    /// field editor 当作字符输入（⌥P → π），到不了 doCommandBy/keyDown，
    /// 只能在 sendEvent 拦。返回 true 表示已消费。
    var onKeyDown: ((NSEvent) -> Bool)?
    var onKeyUp: ((NSEvent) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKeyDown?(event) == true { return }
        if event.type == .keyUp, onKeyUp?(event) == true { return }
        super.sendEvent(event)
    }
}

final class LauncherSearchFieldCell: NSSearchFieldCell {
    override func searchButtonRect(forBounds rect: NSRect) -> NSRect { .zero }
    override func cancelButtonRect(forBounds rect: NSRect) -> NSRect { .zero }
    override func searchTextRect(forBounds rect: NSRect) -> NSRect { rect }
}

final class LauncherSearchField: NSSearchField {
    var handleKeyDown: ((NSEvent) -> Bool)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        replaceCell()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        replaceCell()
    }

    /// 换成隐藏放大镜/清除钮的自定义 cell（不变量 3：编辑配置必须显式补齐）。
    private func replaceCell() {
        let custom = LauncherSearchFieldCell(textCell: "")
        custom.isEditable = true
        custom.isSelectable = true
        custom.isScrollable = true
        custom.wraps = false
        custom.usesSingleLineMode = true
        custom.isBezeled = false
        custom.drawsBackground = false
        custom.focusRingType = .none
        cell = custom
    }

    override func keyDown(with event: NSEvent) {
        if handleKeyDown?(event) == true {
            return
        }
        super.keyDown(with: event)
    }
}

final class AlfredRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let rect = bounds.insetBy(dx: 8, dy: 3)
        let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
        NSColor(calibratedRed: 0.18, green: 0.45, blue: 0.85, alpha: 0.82).setFill()
        path.fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()
    }
}
