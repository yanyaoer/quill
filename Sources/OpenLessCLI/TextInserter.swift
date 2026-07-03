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

        // 2. 检测当前输入源是否 ASCII capable；CJK 输入法（拼音/五笔/日韩）激活时为 false，会拦截 Cmd+V。
        //    TIS 任何一步失败都走「不切输入法直接粘贴」降级路径，绝不抛错丢字。
        var originalSource: TISInputSource?
        if let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() {
            let asciiCapable: Bool = {
                guard let raw = TISGetInputSourceProperty(current, kTISPropertyInputSourceIsASCIICapable) else { return true }
                return Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue() == kCFBooleanTrue
            }()
            // 3. 非 ASCII 才切到最匹配的 ASCII 键盘布局；仅切换成功才记录原始源用于恢复。
            if !asciiCapable,
               let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
               TISSelectInputSource(ascii) == noErr {
                originalSource = current
                try? await Task.sleep(nanoseconds: 40_000_000)  // 30–50ms 让输入源切换生效再粘贴
            }
        }

        // 4. 写剪贴板 + 模拟 Cmd+V。失败不提前 return：先记下错误，
        //    走完下面的恢复流程（输入源 + 剪贴板）再抛。
        var failure: Error?
        pasteboard.clearContents()
        if pasteboard.setString(text, forType: .string) {
            do { try sendCommandV() } catch { failure = error }
        } else {
            failure = RuntimeError("写入剪贴板失败")
        }

        try? await Task.sleep(nanoseconds: 120_000_000)  // 100–150ms 让目标 app 消费完剪贴板再恢复
        if let originalSource {
            _ = TISSelectInputSource(originalSource)  // 5. 仅切换过时才恢复
        }
        // 6. 恢复用户原本的剪贴板内容
        pasteboard.clearContents()
        if !saved.isEmpty {
            pasteboard.writeObjects(saved)
        }
        if let failure {
            throw failure
        }
    }

    private static func sendCommandV() throws {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw RuntimeError("无法创建 CGEventSource")
        }
        let keyCodeV: CGKeyCode = 9
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCodeV, keyDown: false) else {
            throw RuntimeError("无法创建 Cmd+V 事件")
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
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
