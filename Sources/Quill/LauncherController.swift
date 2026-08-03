import AppKit
import LauncherKit

/// 持有 launcher 面板与 LauncherService，提供 toggle/show/hide。
/// Carbon 热键（Hotkey.swift）与菜单项都走 toggle(_:)：启动器与剪贴板历史
/// 共用同一面板，只是 prepareForShow 的模式不同。不变量清单见 LauncherPanel.swift。
@MainActor
final class LauncherController: NSObject, NSWindowDelegate {
    private let panel: LauncherPanel
    private let controller: LauncherViewController
    private var mode: LauncherMode = .main
    private var suppressHideOnResignKey = false
    /// 唤起前的前台 app：仅激活降级路径需要还前台。
    private var previousApp: NSRunningApplication?

    init(clipboard: ClipboardHistory?) {
        controller = LauncherViewController(service: LauncherService(), clipboard: clipboard)
        panel = LauncherPanel(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 460),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = controller
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false             // 不变量 2：accessory app 永不 active
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        super.init()
        panel.delegate = self
        panel.onKeyDown = { [weak self] event in
            self?.controller.handlePanelChord(event) ?? false
        }
        panel.onKeyUp = { [weak self] event in
            self?.controller.handlePanelKeyUp(event) ?? false
        }
        controller.onDismiss = { [weak self] in
            self?.hide()
        }
        controller.setSuppressHideOnResignKey = { [weak self] suppress in
            self?.suppressHideOnResignKey = suppress
        }
    }

    func toggle(_ mode: LauncherMode = .main) {
        if panel.isVisible {
            if self.mode == mode {
                hide()
            } else {
                // 面板已开时按另一热键：原地切模式，不走收窗/还前台再重开的抖动。
                self.mode = mode
                controller.prepareForShow(mode: mode)
                controller.focusSearchField()
            }
        } else {
            show(mode: mode)
        }
    }

    func show(mode: LauncherMode = .main) {
        self.mode = mode
        previousApp = NSWorkspace.shared.frontmostApplication
        controller.prepareForShow(mode: mode)
        panel.center()
        // Carbon 热键（真实用户按键）触发时，系统授予用户意图豁免：
        // nonactivating panel 直接 makeKey 接管键盘，不激活 app、零打扰。
        panel.makeKeyAndOrderFront(nil)
        controller.focusSearchField()
        // 不变量 4：豁免不适用的路径（如菜单项打开）升级为激活 app 再拿 key。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.panel.isVisible, !self.panel.isKeyWindow else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.panel.makeKeyAndOrderFront(nil)
            self.controller.focusSearchField()
        }
    }

    func hide() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        controller.cancelPendingCommand()
        if NSApp.isActive {
            // 走了激活降级路径：把前台还给唤起前的 app；豁免路径下原 app 一直 active。
            previousApp?.activate()
        }
        previousApp = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !suppressHideOnResignKey else { return }
        hide()
    }
}
