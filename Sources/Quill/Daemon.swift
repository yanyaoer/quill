import AppKit
import Foundation

// MARK: - Daemon

enum DaemonState: Sendable {
    case idle
    case recording
    case processing
}

actor DictationDaemon {
    private let capsule: CapsuleController
    private let localeOverride: String?
    private let onState: @Sendable (DaemonState) -> Void
    private var session: StreamingDictationSession?
    private var startingSession: StreamingDictationSession?
    private var processingSession: StreamingDictationSession?

    init(
        capsule: CapsuleController,
        localeOverride: String?,
        onState: @escaping @Sendable (DaemonState) -> Void
    ) {
        self.capsule = capsule
        self.localeOverride = localeOverride
        self.onState = onState
    }

    private var locale: String { localeOverride ?? Settings.locale }

    /// 单 task 顺序消费按/松事件：released 永远排在对应 pressed 完成之后处理，
    /// 消除 actor 重入导致的孤儿录音会话（短按时 start 未返回、release 落空）。
    func run(events: AsyncStream<HotkeyEvent>) async {
        for await event in events {
            switch event {
            case .pressed(let at):
                // 上一句还在识别/翻译/粘贴时的按下会在流里排队；处理到手已过 0.5s 的
                // 视为过期误触直接丢弃（对齐旧版 processing 期间丢按键的语义），
                // 不事后补开麦克风；其配对的 released 会被 finishSession 的 session 守卫吞掉。
                guard Date().timeIntervalSince(at) < 0.5 else { continue }
                await startSession()
            case .released(let shiftSeen):
                await finishSession(shiftSeen: shiftSeen)
            case .cancelled:
                cancelCurrent()
            }
        }
    }

    private func startSession() async {
        guard startingSession == nil, session == nil, processingSession == nil else { return }
        let capsule = self.capsule
        // session.start 可能要等系统语音资源/音频栈；只有真实开始录音后才显示胶囊，
        // 避免启动阶段卡住时留下一个 ESC 也取消不了的假录音浮窗。
        let onLevel: @Sendable (Float) -> Void = { level in
            Task { @MainActor in capsule.updateLevel(level) }
        }
        let onPartial: @Sendable (String) -> Void = { text in
            Task { @MainActor in capsule.updateText(text) }
        }
        let session = StreamingDictationSession(localeIdentifier: locale)
        startingSession = session
        do {
            try await withTimeout(seconds: 8, "录音启动超时") {
                try await session.start(onLevel: onLevel, onPartial: onPartial)
            }
            guard startingSession === session else {
                session.cancel()
                return
            }
            startingSession = nil
            self.session = session
            onState(.recording)
            Task { @MainActor in capsule.show() }
            print("[dictation] 开始录音（松开 \(Settings.hotkey.rawValue) 结束）")
        } catch {
            if startingSession === session {
                startingSession = nil
            }
            session.cancel()
            fputs("[dictation] 录音启动失败：\(error)\n", stderr)
            self.session = nil
            onState(.idle)
            Task { @MainActor in capsule.hide() }   // 启动失败也要收起，别留窗
        }
    }

    /// ESC 取消：录音中直接丢弃会话；松开后仍在 ASR/纠错/backend/paste 的处理阶段，
    /// 也立即收起胶囊并阻止后续粘贴。session.cancel() 会打断 SpeechAnalyzer。
    func cancelCurrent() {
        if let active = startingSession {
            startingSession = nil
            active.cancel()
            print("[dictation] 已取消录音启动（ESC）")
            onState(.idle)
            let capsule = self.capsule
            Task { @MainActor in capsule.hide() }
            return
        }
        if let active = session {
            session = nil
            active.cancel()
            print("[dictation] 已取消录音（ESC）")
            onState(.idle)
            let capsule = self.capsule
            Task { @MainActor in capsule.hide() }
            return
        }
        guard let active = processingSession else { return }
        processingSession = nil
        active.cancel()
        print("[dictation] 已取消处理（ESC）")
        onState(.idle)
        let capsule = self.capsule
        Task { @MainActor in capsule.hide() }
    }

    private func finishSession(shiftSeen: Bool) async {
        guard let active = session else { return }
        session = nil
        processingSession = active
        onState(.processing)
        let capsule = self.capsule
        // 所有结束路径（成功 / 太短 / 空结果 / 出错）统一收起胶囊。
        // ESC 取消会先清掉 processingSession 并自行收起，避免旧 finishSession
        // 在用户立刻重开录音时误隐藏新会话。
        defer {
            if processingSession === active {
                processingSession = nil
                onState(.idle)
                Task { @MainActor in capsule.hide() }
            }
        }

        let text: String
        let duration: TimeInterval
        do {
            (text, duration) = try await withTimeout(seconds: 20, "识别收尾超时") {
                try await active.stop()
            }
        } catch {
            fputs("[asr] 识别失败：\(error)\n", stderr)
            return
        }

        guard processingSession === active else { return }
        if duration < 0.15 {
            print("[dictation] 录音太短，已忽略")
            return
        }

        print(String(format: "[dictation] 录音 %.2fs，识别完成（%@）…", duration, locale))
        if text.isEmpty {
            print("[asr] 无识别结果")
            return
        }
        print("[asr] \(text)")

        var finalText = text
        // LLM 保守纠错先于 +Shift backend：翻译/自定义命令吃到的是纠错后的文本。
        // 失败/超时一律回退原文，纠错永远不能弄丢一次听写。
        if let llm = Settings.resolvedLLMRefiner() {
            Task { @MainActor in capsule.updateText("Refining…") }
            let started = Date()
            do {
                let refined = try await LLMRefiner.refine(text, baseURL: llm.baseURL, apiKey: llm.apiKey, model: llm.model)
                if !refined.isEmpty {
                    if refined != finalText { print("[refine] \(refined)") }
                    finalText = refined
                }
                logElapsed("llm-refine:\(llm.model)", started: started)
            } catch {
                fputs("[refine] 失败：\(error)，使用原始识别结果\n", stderr)
            }
            guard processingSession === active else { return }
        }
        if shiftSeen {
            if let translated = await runPostExec(backend: Settings.resolvedBackend(), source: locale, text: finalText) {
                finalText = translated
            }
        }
        guard processingSession === active else { return }

        do {
            try await TextInserter.copyAndPaste(finalText)
            print("[insert] 已粘贴到当前光标位置")
        } catch {
            fputs("[insert] 粘贴失败：\(error)\n", stderr)
        }
    }

    private func runPostExec(backend: PostExecBackend, source: String, text: String) async -> String? {
        let started = Date()
        do {
            switch backend {
            case .none:
                return nil
            case .command(let template):
                let escaped = text.replacingOccurrences(of: "'", with: "'\\''")
                let cmd = template.replacingOccurrences(of: "$1", with: escaped)
                print("[post-exec:command] 执行：\(cmd)")
                let output = try await runShell(cmd)
                if output.isEmpty {
                    fputs("[post-exec:command] 输出为空，使用原始识别结果\n", stderr)
                    return nil
                }
                logElapsed("command", started: started)
                return output
            case .appleTranslate(let target):
                let translated = try await AppleTranslator.translate(text, source: source, target: target)
                if translated.isEmpty { return nil }
                logElapsed("apple-translate", started: started)
                print("[post-exec:apple] \(translated)")
                return translated
            case .gemini(let apiKey, let model, let prompt, let thinkingBudget):
                let translated = try await GeminiTranslator.translate(text, apiKey: apiKey, model: model, prompt: prompt, thinkingBudget: thinkingBudget)
                if translated.isEmpty { return nil }
                logElapsed("gemini:\(model)", started: started)
                print("[post-exec:gemini] \(translated)")
                return translated
            }
        } catch {
            fputs("[post-exec] 失败：\(error)，使用原始识别结果\n", stderr)
            return nil
        }
    }

    private func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        _ message: String,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let nanoseconds = UInt64(seconds * 1_000_000_000)
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: nanoseconds)
                throw RuntimeError(message)
            }
            guard let value = try await group.next() else { throw RuntimeError(message) }
            group.cancelAll()
            return value
        }
    }

    private func logElapsed(_ tag: String, started: Date) {
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        fputs("[post-exec:\(tag)] elapsed=\(ms)ms\n", stderr)
    }
}
