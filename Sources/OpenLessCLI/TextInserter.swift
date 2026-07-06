import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import Foundation
import Speech

// MARK: - Text insertion

struct TextInserter {
    /// TIS（HIToolbox/TSM）与 NSPasteboard 都要求 UI 应用在主线程调用，故整体 @MainActor；
    /// 等待用 Task.sleep 挂起，不阻塞主线程。
    @MainActor
    static func copyAndPaste(_ text: String) async throws {
        let pasteboard = NSPasteboard.general

        // 1. 快照当前剪贴板：NSPasteboardItem 不能跨 pasteboard 复用，逐 type 复制 data 到新 item。
        let saved: [NSPasteboardItem] = (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }

        // 2. 写剪贴板 + 模拟 Cmd+V（内含输入法切换与恢复）。失败不提前 return：
        //    先记下错误，走完下面的剪贴板恢复再抛。
        //    临时写入与恢复写入都打 TransientType 标记：粘贴等待期间（120ms+）主 run loop
        //    仍在跑，剪贴板历史的 0.5s 轮询可能恰好交错执行——无标记会把听写文本/恢复内容
        //    当成用户复制落库（本进程与 Maccy 等第三方管理器都遵守该约定）。
        let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        var failure: Error?
        pasteboard.clearContents()
        pasteboard.setString("", forType: transientType)
        if pasteboard.setString(text, forType: .string) {
            do { try await pasteToFrontmostApp() } catch { failure = error }
        } else {
            failure = RuntimeError("写入剪贴板失败")
        }

        // 3. 恢复用户原本的剪贴板内容
        pasteboard.clearContents()
        if !saved.isEmpty {
            pasteboard.writeObjects(saved)
            pasteboard.setString("", forType: transientType)
        }
        if let failure {
            throw failure
        }
    }

    /// 把当前剪贴板内容模拟 ⌘V 粘贴到前台 app（听写与剪贴板历史共用）。
    /// CJK 输入法（拼音/五笔/日韩）激活时会拦截 Cmd+V，先切到 ASCII 键盘布局，
    /// 等目标 app 消费完剪贴板再恢复原输入源。TIS 任何一步失败都走
    /// 「不切输入法直接粘贴」降级路径，绝不抛错丢字。
    @MainActor
    static func pasteToFrontmostApp() async throws {
        var originalSource: TISInputSource?
        if let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() {
            let asciiCapable: Bool = {
                guard let raw = TISGetInputSourceProperty(current, kTISPropertyInputSourceIsASCIICapable) else { return true }
                return Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue() == kCFBooleanTrue
            }()
            // 非 ASCII 才切到最匹配的 ASCII 键盘布局；仅切换成功才记录原始源用于恢复。
            if !asciiCapable,
               let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
               TISSelectInputSource(ascii) == noErr {
                originalSource = current
                try? await Task.sleep(nanoseconds: 40_000_000)  // 30–50ms 让输入源切换生效再粘贴
            }
        }

        var failure: Error?
        do { try sendCommandV() } catch { failure = error }

        try? await Task.sleep(nanoseconds: 120_000_000)  // 100–150ms 让目标 app 消费完剪贴板再恢复
        if let originalSource {
            _ = TISSelectInputSource(originalSource)  // 仅切换过时才恢复
        }
        if let failure {
            throw failure
        }
    }

    private static func sendCommandV() throws {
        // combinedSessionState + 抑制窗口（Maccy/Clipy 同款）：用户触发 ⇧⌘V 后 Shift 尚未
        // 松开就回车粘贴时，防止物理修饰键与合成事件合并成 ⇧⌘V（目标 app 变成「粘贴并
        // 匹配样式」，甚至重触发本进程热键）。
        guard let source = CGEventSource(stateID: .combinedSessionState) else {
            throw RuntimeError("无法创建 CGEventSource")
        }
        source.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )
        let keyCodeV: CGKeyCode = 9
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: false) else {
            throw RuntimeError("无法创建 Cmd+V 事件")
        }
        // 0x8 = 左 Cmd 的 device 位（Flycut PR#18）：部分 app 校验 device 位才认修饰键。
        let cmdFlags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x8)
        down.flags = cmdFlags
        up.flags = cmdFlags
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }
}

// MARK: - Permissions

enum PermissionHelper {
    static func requestAccessibilityPrompt() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func ensureMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    static func ensureSpeechRecognitionPermission() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status == .authorized)
                }
            }
        @unknown default:
            return false
        }
    }
}
