import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import Darwin
import Foundation
import QuartzCore
import Speech
import Translation

// MARK: - CLI

enum PostExecBackend: Sendable {
    case none
    case command(String)
    case appleTranslate(target: String)
    case gemini(apiKey: String, model: String, prompt: String, thinkingBudget: Int)

    // .none 表示用户主动选择「+Shift 也直接粘原文」，这种返回 nil 是正常行为，不算失败。
    var isNone: Bool { if case .none = self { return true } else { return false } }
}

struct AppConfig: Sendable {
    static let defaultGeminiModel = "gemini-3.5-flash"
    /// Gemini 2.5+ thinkingConfig.thinkingBudget. 0 = minimal (no extended thinking),
    /// -1 = dynamic, positive = token budget. 默认 minimal，给单句翻译场景低延迟。
    static let defaultGeminiThinkingBudget = 0
    static let defaultGeminiPrompt = "Translate the following Chinese to natural native-speaker English. Output ONLY the single translated sentence as plain text. No alternatives, no explanations, no markdown, no quotes, no prefixes.\n\n$1"
    static let defaultTranslateTarget = "en-US"

    var hotkey: ModifierHotkey = .rightCommand
    var localeIdentifier: String = "zh-CN"
    var backend: PostExecBackend = .appleTranslate(target: defaultTranslateTarget)
    var pasteResult: Bool = true
    var verbose: Bool = false
    var onceAudioPath: String?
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
    OpenLess CLI — macOS 后台长按快捷键听写（Apple SpeechAnalyzer）

    用法：
      openless-cli [options]
      openless-cli install [install-options]

    常用：
      openless-cli                       # 默认: +Shift 走 Apple 端侧翻译 (zh→en-US, ~100ms)
      openless-cli --gemini-key sk-...   # +Shift 走 Gemini API，质量优先 (~1-2s)
      openless-cli --post-exec "agy -p '... $1'"  # +Shift 走任意 shell 命令（$1 = 识别文本）
      openless-cli install               # 安装当前二进制和 LaunchAgent plist
      openless-cli --print-only          # 只打印识别文本，不粘贴
      openless-cli --once /path/a.wav    # 只识别一个音频文件后退出（调试用）

    Options:
      --hotkey <name>           right-command | right-option | left-option | right-control | left-control | left-command
      --locale <id>             SpeechAnalyzer locale，也作为翻译源语言，例如 zh-CN、en-US；默认 zh-CN
      --translate-to <lang>     Apple 翻译目标语言，例如 en-US、ja-JP；默认 en-US
      --gemini-key <key>        改用 Gemini API（也可通过 GEMINI_API_KEY 环境变量）
      --gemini-model <id>       Gemini 模型，默认 gemini-3.5-flash
      --gemini-prompt <tpl>     Gemini 提示词模板，$1 替换为识别文本
      --gemini-thinking <lvl>   thinking 预算: minimal(默认) | dynamic | <整数 token>
      --post-exec <cmd>         改用 shell 命令，$1 替换为识别文本
      --no-post-exec            +Shift 也直接粘贴原文，不做翻译/不执行命令
      --print-only              只输出到 stdout，不写剪贴板/不模拟 Cmd+V
      --no-paste                同 --print-only
      --verbose                 输出更详细日志
      --help, -h                显示帮助

      多个 backend 标志同时存在时优先级： --post-exec > --gemini-key > Apple 翻译

    Install options:
      openless-cli install [--hotkey right-command] [--locale zh-CN]
      openless-cli install --binary-path /usr/local/bin/openless-cli
      openless-cli install --plist-path ~/Library/LaunchAgents/com.openless.cli.plist
      openless-cli install --no-load

      install 会把当前正在运行的 openless-cli 安装到 --binary-path 指定路径
      （默认 /usr/local/bin/openless-cli），并写入：
      ~/Library/LaunchAgents/com.openless.cli.plist

      plist 通过 OPENLESS_HOTKEY 环境变量支持自定义触发键，默认 right-command。

    权限：
      1. 第一次运行会请求「麦克风」和「语音识别」权限。
      2. 全局快捷键和自动粘贴需要「辅助功能」权限；如 event tap 创建失败，请到：
         系统设置 → 隐私与安全性 → 辅助功能，把当前终端或 openless-cli 加进去。
    """
}

func parseArguments(_ args: [String]) throws -> AppConfig {
    var config = AppConfig()
    if let envHotkey = ProcessInfo.processInfo.environment["OPENLESS_HOTKEY"], !envHotkey.isEmpty {
        guard let hotkey = ModifierHotkey(rawValue: envHotkey) else {
            throw CLIError.invalidArgument("环境变量 OPENLESS_HOTKEY 不支持：\(envHotkey)")
        }
        config.hotkey = hotkey
    }

    // backend 候选位（按优先级 post-exec > gemini > apple-translate）。
    var translateTarget: String = AppConfig.defaultTranslateTarget
    var explicitNoPostExec = false
    var explicitCommand: String?
    var geminiKey: String? = ProcessInfo.processInfo.environment["GEMINI_API_KEY"]
    var geminiModel: String = AppConfig.defaultGeminiModel
    var geminiPrompt: String = AppConfig.defaultGeminiPrompt
    var geminiThinkingBudget: Int = AppConfig.defaultGeminiThinkingBudget

    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--help", "-h":
            throw CLIError.help
        case "--hotkey":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--hotkey 需要一个值") }
            guard let hotkey = ModifierHotkey(rawValue: args[i]) else {
                throw CLIError.invalidArgument("不支持的 hotkey：\(args[i])")
            }
            config.hotkey = hotkey
        case "--locale":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--locale 需要一个值") }
            config.localeIdentifier = args[i]
        case "--translate-to":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--translate-to 需要一个值") }
            translateTarget = args[i]
        case "--gemini-key":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--gemini-key 需要一个值") }
            geminiKey = args[i]
        case "--gemini-model":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--gemini-model 需要一个值") }
            geminiModel = args[i]
        case "--gemini-prompt":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--gemini-prompt 需要一个值") }
            geminiPrompt = args[i]
        case "--gemini-thinking":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--gemini-thinking 需要一个值") }
            switch args[i] {
            case "minimal", "none", "off", "0":
                geminiThinkingBudget = 0
            case "dynamic", "auto", "-1":
                geminiThinkingBudget = -1
            default:
                guard let n = Int(args[i]), n >= -1 else {
                    throw CLIError.invalidArgument("--gemini-thinking 只接受 minimal/dynamic 或非负整数：\(args[i])")
                }
                geminiThinkingBudget = n
            }
        case "--post-exec":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--post-exec 需要一个值") }
            explicitCommand = args[i]
        case "--no-post-exec":
            explicitNoPostExec = true
        case "--print-only", "--no-paste":
            config.pasteResult = false
        case "--verbose":
            config.verbose = true
        case "--once":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("--once 需要音频文件路径") }
            config.onceAudioPath = args[i]
        default:
            throw CLIError.invalidArgument("未知参数：\(arg)")
        }
        i += 1
    }

    if explicitNoPostExec {
        config.backend = .none
    } else if let cmd = explicitCommand, !cmd.isEmpty {
        config.backend = .command(cmd)
    } else if let key = geminiKey, !key.isEmpty {
        config.backend = .gemini(apiKey: key, model: geminiModel, prompt: geminiPrompt, thinkingBudget: geminiThinkingBudget)
    } else {
        config.backend = .appleTranslate(target: translateTarget)
    }
    return config
}

struct InstallConfig: Sendable {
    var hotkey: ModifierHotkey = .rightCommand
    var localeIdentifier: String = "zh-CN"
    var binaryPath: String = "/usr/local/bin/openless-cli"
    var plistPath: String?
    var loadAfterInstall: Bool = true
}

func parseInstallArguments(_ args: [String]) throws -> InstallConfig {
    var config = InstallConfig()
    var i = 2 // argv[0] = binary, argv[1] = install
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--help", "-h":
            throw CLIError.help
        case "--hotkey":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("install --hotkey 需要一个值") }
            guard let hotkey = ModifierHotkey(rawValue: args[i]) else {
                throw CLIError.invalidArgument("install --hotkey 不支持：\(args[i])")
            }
            config.hotkey = hotkey
        case "--locale":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("install --locale 需要一个值") }
            config.localeIdentifier = args[i]
        case "--binary-path":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("install --binary-path 需要一个绝对路径") }
            guard args[i].hasPrefix("/") else {
                throw CLIError.invalidArgument("install --binary-path 必须是绝对路径：\(args[i])")
            }
            config.binaryPath = args[i]
        case "--plist-path":
            i += 1
            guard i < args.count else { throw CLIError.invalidArgument("install --plist-path 需要一个绝对路径") }
            guard args[i].hasPrefix("/") else {
                throw CLIError.invalidArgument("install --plist-path 必须是绝对路径：\(args[i])")
            }
            config.plistPath = args[i]
        case "--no-load":
            config.loadAfterInstall = false
        default:
            throw CLIError.invalidArgument("install 不支持参数：\(arg)")
        }
        i += 1
    }
    return config
}

// MARK: - Hotkey

enum ModifierHotkey: String, Sendable {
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

    var displayName: String { rawValue }
}

final class HotkeyMonitor {
    private let hotkey: ModifierHotkey
    private let onPressed: @Sendable () -> Void
    private let onReleased: @Sendable () -> Void
    private var isHeld = false
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    // Fn key tracking (keyCode 63)
    static var isFnHeld = false
    // Shift key tracking
    static var isShiftHeld = false
    // 记录本次 session 中是否出现过 Shift（不依赖按键顺序）
    static var sessionShiftSeen = false

    init(
        hotkey: ModifierHotkey,
        onPressed: @escaping @Sendable () -> Void,
        onReleased: @escaping @Sendable () -> Void
    ) {
        self.hotkey = hotkey
        self.onPressed = onPressed
        self.onReleased = onReleased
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

    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return
        }
        guard type == .flagsChanged else { return }

        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))

        // Track Shift state (reliable via flags)
        Self.isShiftHeld = event.flags.contains(.maskShift)

        // 主热键按住期间任何时刻出现过 Shift 都算打过
        if isHeld && Self.isShiftHeld {
            Self.sessionShiftSeen = true
        }

        // Track Fn key (keyCode 63) — toggle on each flagsChanged for keyCode 63
        if keyCode == 63 {
            Self.isFnHeld.toggle()
        }

        guard keyCode == hotkey.keyCode else { return }

        let active = event.flags.contains(hotkey.flag)
        if active && !isHeld {
            isHeld = true
            // 按下时初始化 session shift 状态
            Self.sessionShiftSeen = Self.isShiftHeld
            onPressed()
        } else if !active && isHeld {
            isHeld = false
            onReleased()
        }
    }
}

// MARK: - Streaming recording + ASR

/// 边录边识别：mic tap 回调里 (a) 算实时 RMS 电平 → onLevel，(b) 把 buffer 转成 analyzer
/// 需要的格式后喂给 `SpeechAnalyzer` 的输入流；results task 每来一个 result 就 accept 进
/// `TranscriptAccumulator` 并回调 onPartial。stop() 收尾后返回最终文本 + 录音时长。
///
/// API 参考（macOS 26，已用 developer.apple.com 官方文档核对）：
///  - `SpeechAnalyzer.start(inputSequence:)` 自治模式消费 `AsyncStream<AnalyzerInput>`，立即返回。
///  - `AnalyzerInput(buffer:)` 包一个 `AVAudioPCMBuffer`。
///  - `SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:)` async 无 throws，返回目标格式。
///  - `SpeechTranscriber(locale:transcriptionOptions:reportingOptions:attributeOptions:)`，
///    reportingOptions 传 `.volatileResults` 拿实时未定稿结果。
///  - 收尾用 `finalizeAndFinishThroughEndOfInput()`（无参）。
///  - 实时性：自治模式默认攒到收尾才吐结果；靠独立 flusher 周期 `finalize(through:)` 推动增量
///    处理，volatile 才会边说边出（见 start() 内注释）。
@available(macOS 26.0, *)
final class StreamingDictationSession: @unchecked Sendable {
    private let localeIdentifier: String
    private let engine = AVAudioEngine()
    private let accumulator = TranscriptAccumulator()
    private let startedAt = Date()

    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var analyzerFormat: AVAudioFormat?
    private var resultsTask: Task<Void, Error>?
    private var flusherTask: Task<Void, Never>?
    // 已喂入 analyzer 的累计音频秒数（audio 线程写、flusher 读），驱动周期 finalize(through:)。
    private let fedLock = NSLock()
    private var fedSeconds = 0.0
    private var onLevel: (@Sendable (Float) -> Void)?

    init(localeIdentifier: String) {
        self.localeIdentifier = localeIdentifier
    }

    func start(
        onLevel: @escaping @Sendable (Float) -> Void,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws {
        let requested = Locale(identifier: localeIdentifier)
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) ?? requested
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],
            attributeOptions: []
        )

        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            print("[asr] 正在安装/更新 SpeechAnalyzer 语言资源：\(locale.identifier)")
            try await request.downloadAndInstall()
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        self.analyzer = analyzer
        self.analyzerFormat = analyzerFormat
        self.onLevel = onLevel

        // results task：volatile + 已 final 都进 accumulator，每次回调拼好的全量文本。
        let accumulator = self.accumulator
        resultsTask = Task {
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                await accumulator.accept(range: result.range, text: text, isFinal: result.isFinal)
                onPartial(await accumulator.finalText())
            }
        }

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.inputContinuation = continuation

        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else {
            throw RuntimeError("默认麦克风输入格式无效：sampleRate=\(micFormat.sampleRate), channels=\(micFormat.channelCount)")
        }
        // mic 原生格式（通常 48k float32）不一定匹配 analyzer 要求，差异时建转换器。
        if let analyzerFormat, analyzerFormat != micFormat {
            converter = AVAudioConverter(from: micFormat, to: analyzerFormat)
        }

        input.installTap(onBus: 0, bufferSize: 4096, format: micFormat) { [weak self] buffer, _ in
            self?.handleTap(buffer)
        }
        engine.prepare()

        // 自治模式：start 立即返回，analyzer 在自己的 task 里持续消费 stream。
        try await analyzer.start(inputSequence: stream)
        try engine.start()

        // 关键：仅 start(inputSequence:) 自治消费时，analyzer 不会主动增量推理——volatile 要到
        // finalizeAndFinishThroughEndOfInput() 才整批涌出（实测：录音全程 0 partial）。用一个独立
        // flusher 每 0.6s 调 finalize(through: 已喂时长) 推动增量处理，volatile 就会边说边实时吐。
        // （内联在喂入循环里调 finalize 会自死锁，必须独立 task。）
        flusherTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard let self else { return }
                let secs = self.currentFedSeconds()
                guard secs > 0.1 else { continue }
                try? await analyzer.finalize(through: CMTime(seconds: secs, preferredTimescale: 16000))
            }
        }
    }

    private func currentFedSeconds() -> Double {
        fedLock.lock(); defer { fedLock.unlock() }
        return fedSeconds
    }

    func stop() async throws -> (text: String, duration: TimeInterval) {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        let duration = Date().timeIntervalSince(startedAt)

        // 关键顺序：先 cancel flusher + finish 输入流，然后**立刻** finalizeAndFinishThroughEndOfInput。
        // 不能在此之前 await flusher：stop 时 tap 已移除、无更多音频，flusher 在途的 finalize(through:)
        // 需要 secs 之后的音频才能定稿，会永远挂起；而 finalizeAndFinishThroughEndOfInput 发出
        // end-of-input 信号正好解锁它（analyzer 是 actor，挂起的 finalize 不占执行器）。最后再 drain flusher。
        flusherTask?.cancel()
        inputContinuation?.finish()
        inputContinuation = nil

        if let analyzer {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        }
        await flusherTask?.value
        flusherTask = nil
        if let resultsTask {
            try await resultsTask.value
        }
        return (await accumulator.finalText(), duration)
    }

    func cancel() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        flusherTask?.cancel()
        flusherTask = nil
        inputContinuation?.finish()
        inputContinuation = nil
        resultsTask?.cancel()
        if let analyzer {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private func handleTap(_ buffer: AVAudioPCMBuffer) {
        // (a) 实时电平：在音频线程算 RMS，回调切主队列给 UI 用。
        let level = Self.rmsLevel(buffer)
        if let onLevel {
            DispatchQueue.main.async { onLevel(level) }
        }

        // (b) 喂给 analyzer：必要时先转格式。
        guard let inputContinuation else { return }
        if let converter, let analyzerFormat {
            guard let converted = Self.convert(buffer, with: converter, to: analyzerFormat) else { return }
            inputContinuation.yield(AnalyzerInput(buffer: converted))
        } else {
            inputContinuation.yield(AnalyzerInput(buffer: buffer))
        }

        // (c) 累计已喂入音频时长（重采样不改时长，用原始 buffer 算），供 flusher 周期 finalize。
        let dur = Double(buffer.frameLength) / buffer.format.sampleRate
        fedLock.lock(); fedSeconds += dur; fedLock.unlock()
    }

    /// RMS → dBFS，把 [-60dB, 0dB] 线性映射到 [0,1]（clamp）。空/静音帧给 0。
    static func rmsLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData else { return 0 }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }
        let samples = channelData[0]
        var sum: Float = 0
        for i in 0..<frames {
            let s = samples[i]
            sum += s * s
        }
        let rms = (sum / Float(frames)).squareRoot()
        guard rms > 0 else { return 0 }
        let db = 20 * log10(rms)
        let clamped = min(0, max(-60, db))
        return (clamped + 60) / 60
    }

    /// 单 buffer 格式转换（含采样率重采样）。失败/空帧返回 nil，跳过该帧。
    static func convert(
        _ buffer: AVAudioPCMBuffer,
        with converter: AVAudioConverter,
        to format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if fed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error || out.frameLength == 0 { return nil }
        return out
    }
}

// MARK: - SpeechAnalyzer ASR

actor TranscriptAccumulator {
    // SpeechAnalyzer 会为同一段音频发出多个 final（例如过程中一个 + finalizeAndFinish 一个），
    // 都带同一个 range。只看 isFinal 直接 append 会产生“同句话说两遍”。改为按 range 去重：
    // 同一 range（以起点为 key）只保留最后一个 final，不同 range 仍按时间顺序拼接。
    private struct Segment { let start: Double; let end: Double; var text: String }
    private var finals: [Segment] = []
    private var volatile: String = ""

    func accept(range: CMTimeRange, text: String, isFinal: Bool) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            volatile = ""
            guard !cleaned.isEmpty else { return }
            let s = range.start.seconds
            let dur = range.duration.seconds
            let e = s + (dur.isFinite && dur > 0 ? dur : 0.001)
            // 区间重叠则覆盖：覆盖同一 range 、以及 finalizeAndFinish 能发出的跨多段“汇总 final”。
            // 以旰换旧，避免同一句话被 append 两遍。
            finals.removeAll { $0.start < e && $0.end > s }
            finals.append(Segment(start: s, end: e, text: cleaned))
            finals.sort { $0.start < $1.start }
        } else {
            volatile = cleaned
        }
    }

    func finalText() -> String {
        var parts = finals.map(\.text)
        if !volatile.isEmpty { parts.append(volatile) }
        return Self.smartJoin(parts)
    }

    /// 拼接片段：相邻边界任一侧是 CJK 字符就不加分隔符（中文/日文/韩文连写），否则补空格（英文需要）。
    /// 录音中 flusher 的周期 finalize 会把整句切成多段，朴素空格拼接会让中文出现段间空格。
    static func smartJoin(_ parts: [String]) -> String {
        var out = ""
        for p in parts {
            let piece = p.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            if out.isEmpty { out = piece; continue }
            let sep = (out.last.map(isCJK) ?? false) || (piece.first.map(isCJK) ?? false) ? "" : " "
            out += sep + piece
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isCJK(_ c: Character) -> Bool {
        c.unicodeScalars.contains { s in
            (0x3000...0x303F).contains(s.value) ||   // CJK 标点
            (0x3040...0x30FF).contains(s.value) ||   // 平假名/片假名
            (0x4E00...0x9FFF).contains(s.value) ||   // CJK 统一表意
            (0x3400...0x4DBF).contains(s.value) ||   // 扩展 A
            (0xAC00...0xD7AF).contains(s.value) ||   // 韩文
            (0xFF00...0xFFEF).contains(s.value)      // 全角
        }
    }
}

@available(macOS 26.0, *)
struct AppleSpeechAnalyzerASR {
    let localeIdentifier: String

    func transcribe(file url: URL) async throws -> String {
        let requested = Locale(identifier: localeIdentifier)
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) ?? requested
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)

        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            print("[asr] 正在安装/更新 SpeechAnalyzer 语言资源：\(locale.identifier)")
            try await request.downloadAndInstall()
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let audioFile = try AVAudioFile(forReading: url)
        let accumulator = TranscriptAccumulator()

        let resultsTask = Task {
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                await accumulator.accept(range: result.range, text: text, isFinal: result.isFinal)
            }
        }

        do {
            let lastSample = try await analyzer.analyzeSequence(from: audioFile)
            if let lastSample {
                try await analyzer.finalizeAndFinish(through: lastSample)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            try await resultsTask.value
            return await accumulator.finalText()
        } catch {
            await analyzer.cancelAndFinishNow()
            resultsTask.cancel()
            throw error
        }
    }
}

// MARK: - Text insertion

struct TextInserter {
    static func copyAndPaste(_ text: String) throws {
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
                usleep(40_000)  // 30–50ms 让输入源切换生效再粘贴
            }
        }

        // 7. defer 保证所有返回路径（含 setString 失败抛错）都恢复输入源 + 剪贴板。
        defer {
            usleep(120_000)  // 100–150ms 让目标 app 消费完剪贴板再恢复
            if let originalSource {
                _ = TISSelectInputSource(originalSource)  // 5. 仅切换过时才恢复
            }
            // 6. 恢复用户原本的剪贴板内容
            pasteboard.clearContents()
            if !saved.isEmpty {
                pasteboard.writeObjects(saved)
            }
        }

        // 4. 写剪贴板 + 模拟 Cmd+V
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            throw RuntimeError("写入剪贴板失败")
        }
        try sendCommandV()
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

// MARK: - Post-exec backends

@available(macOS 26.0, *)
enum AppleTranslator {
    static func translate(_ text: String, source: String, target: String) async throws -> String {
        let src = Locale.Language(identifier: source)
        let dst = Locale.Language(identifier: target)
        let availability = LanguageAvailability()
        let status = await availability.status(from: src, to: dst)
        switch status {
        case .installed:
            break
        case .supported:
            throw RuntimeError("Apple 翻译语言包未下载：\(source) → \(target)。请到 系统设置 → 通用 → 语言与地区 → 翻译语言 添加，或改用 --gemini-key / --post-exec。")
        case .unsupported:
            throw RuntimeError("Apple 翻译不支持此语言对：\(source) → \(target)。请用 --translate-to 选其他目标，或改用 --gemini-key / --post-exec。")
        @unknown default:
            throw RuntimeError("Apple 翻译返回未知状态：\(status)")
        }
        let session = TranslationSession(installedSource: src, target: dst)
        let response = try await session.translate(text)
        return response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum GeminiTranslator {
    static func translate(_ text: String, apiKey: String, model: String, prompt: String, thinkingBudget: Int) async throws -> String {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent?key=\(apiKey)") else {
            throw RuntimeError("无法构造 Gemini URL，model=\(model)")
        }
        let promptBody = prompt.replacingOccurrences(of: "$1", with: text)
        let generationConfig: [String: Any] = [
            "temperature": 0.2,
            "maxOutputTokens": 512,
            // 2.5+ thinking models: 0 = minimal, -1 = dynamic, N = token budget.
            "thinkingConfig": ["thinkingBudget": thinkingBudget],
        ]
        let body: [String: Any] = [
            "contents": [["parts": [["text": promptBody]]]],
            "generationConfig": generationConfig,
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.addValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let http = resp as? HTTPURLResponse
        guard http?.statusCode == 200 else {
            let snippet = String(data: data, encoding: .utf8)?.prefix(400) ?? ""
            throw RuntimeError("Gemini HTTP \(http?.statusCode ?? -1): \(snippet)")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]],
              let outText = parts.first?["text"] as? String else {
            throw RuntimeError("Gemini 响应解析失败")
        }
        return outText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Shell runner

func runShell(_ command: String, timeout: TimeInterval = 60) throws -> String {
    let process = Process()
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-l", "-c", command]
    process.standardOutput = outPipe
    process.standardError = errPipe

    // 异步读 pipe，避免子进程输出超过 buffer 造成死锁
    let outBox = DataBox()
    let errBox = DataBox()
    outPipe.fileHandleForReading.readabilityHandler = { handle in
        let chunk = handle.availableData
        if chunk.isEmpty {
            handle.readabilityHandler = nil
        } else {
            outBox.append(chunk)
        }
    }
    errPipe.fileHandleForReading.readabilityHandler = { handle in
        let chunk = handle.availableData
        if chunk.isEmpty {
            handle.readabilityHandler = nil
        } else {
            errBox.append(chunk)
        }
    }

    let started = Date()
    try process.run()
    let pid = process.processIdentifier
    fputs("[shell] start pid=\(pid)\n", stderr)

    // 超时守护
    let timeoutItem = DispatchWorkItem {
        if process.isRunning {
            fputs("[shell] timeout \(timeout)s, terminating pid=\(pid)\n", stderr)
            process.terminate()
        }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

    process.waitUntilExit()
    timeoutItem.cancel()
    let elapsed = Date().timeIntervalSince(started)

    // 清理 handler
    outPipe.fileHandleForReading.readabilityHandler = nil
    errPipe.fileHandleForReading.readabilityHandler = nil

    let outStr = String(data: outBox.data, encoding: .utf8) ?? ""
    let errStr = String(data: errBox.data, encoding: .utf8) ?? ""
    fputs(String(format: "[shell] exit=%d elapsed=%.2fs out=%dB err=%dB\n",
                 Int(process.terminationStatus), elapsed, outBox.data.count, errBox.data.count), stderr)
    if process.terminationStatus != 0, !errStr.isEmpty {
        fputs("[shell] stderr: \(errStr)\n", stderr)
    }
    return outStr.trimmingCharacters(in: .whitespacesAndNewlines)
}

final class DataBox: @unchecked Sendable {
    private var _data = Data()
    private let lock = NSLock()
    var data: Data { lock.lock(); defer { lock.unlock() }; return _data }
    func append(_ chunk: Data) { lock.lock(); _data.append(chunk); lock.unlock() }
}

// MARK: - Permissions

enum PermissionHelper {
    static func requestAccessibilityPrompt() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func ensureMicrophonePermission() async -> Bool {
        if #available(macOS 14.0, *) {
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
        } else {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                return true
            case .denied, .restricted:
                return false
            case .notDetermined:
                return await withCheckedContinuation { continuation in
                    AVCaptureDevice.requestAccess(for: .audio) { granted in
                        continuation.resume(returning: granted)
                    }
                }
            @unknown default:
                return false
            }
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

// MARK: - Capsule UI

/// 无边框、不抢焦点的悬浮胶囊面板。`.nonactivatingPanel` 保证显示不激活 app，
/// 叠 `canBecomeKey/canBecomeMain = false` 双保险——即便 orderFront 也绝不偷 key window，
/// 不会破坏粘贴目标的焦点。
final class CapsulePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 5 根竖条波形：由 B1 的实时 RMS 电平（`updateLevel` 写入 `latestLevel`）驱动。
/// ~60fps 定时器每帧把平滑包络往最新电平推进（attack 快、release 慢），再加 ±4% 抖动重绘。
final class WaveformView: NSView {
    // 中间高两侧低的自然形状
    private let weights: [CGFloat] = [0.5, 0.8, 1.0, 0.75, 0.55]
    private let barWidth: CGFloat = 5
    private let minBarHeight: CGFloat = 4
    private var smoothed: Float = 0
    private var displayTimer: Timer?
    /// onLevel 回调写入的最新电平（0...1），定时器读取。两者都在主线程。
    var latestLevel: Float = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unused") }

    func startAnimating() {
        stopAnimating()
        // 30–60Hz 定时器挂主 run loop common modes，app.run() 下照常 fire，tracking 期间不停。
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }

    func stopAnimating() {
        displayTimer?.invalidate()
        displayTimer = nil
        smoothed = 0
        latestLevel = 0
        needsDisplay = true
    }

    private func tick() {
        let target = latestLevel
        // 上升用 attack 0.4（快跟随），下降用 release 0.15（慢回落）。
        let coeff: Float = target > smoothed ? 0.4 : 0.15
        smoothed += (target - smoothed) * coeff
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let count = weights.count
        let gap = (bounds.width - barWidth * CGFloat(count)) / CGFloat(count - 1)
        let maxHeight = bounds.height
        NSColor.white.setFill()
        for i in 0..<count {
            // 每根条加 ±4% 随机抖动增加有机感
            let jitter = Float(1) + Float.random(in: -0.04...0.04)
            var height = CGFloat(smoothed * Float(weights[i]) * jitter) * maxHeight
            height = max(minBarHeight, min(maxHeight, height))
            let x = CGFloat(i) * (barWidth + gap)
            let y = (bounds.height - height) / 2
            let rect = NSRect(x: x, y: y, width: barWidth, height: height)
            NSBezierPath(roundedRect: rect, xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
        }
    }
}

/// 持有胶囊 panel + 波形 view + 文字 label，提供 show/updateLevel/updateText/hide。
/// 全部 @MainActor —— DictationDaemon 在主线程外通过 `Task { @MainActor in ... }` 调用。
@MainActor
final class CapsuleController {
    private let capsuleHeight: CGFloat = 56
    private let cornerRadius: CGFloat = 28          // = 高度一半，纯胶囊
    private let bottomMargin: CGFloat = 100         // 离屏幕底部约 80–120px
    private let hPadding: CGFloat = 20
    private let spacing: CGFloat = 12
    private let waveformWidth: CGFloat = 44
    private let waveformHeight: CGFloat = 32
    private let minTextWidth: CGFloat = 160
    private let maxTextWidth: CGFloat = 560
    private let labelFont = NSFont.systemFont(ofSize: 15, weight: .medium)

    private let panel: CapsulePanel
    private let effectView: NSVisualEffectView
    private let waveform: WaveformView
    private let label: NSTextField
    private var visible = false

    init() {
        let initialWidth = hPadding + waveformWidth + spacing + minTextWidth + hPadding
        let contentRect = NSRect(x: 0, y: 0, width: initialWidth, height: capsuleHeight)

        panel = CapsulePanel(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false             // accessory app 永远不在前台，否则胶囊会消失
        panel.isMovableByWindowBackground = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = true             // 纯视觉浮层，绝不交互，杜绝抢焦点

        // NSVisualEffectView 作为 contentView：behind-window 模糊由 window server 合成，
        // 仅靠 layer.cornerRadius 裁不掉方角，必须给 maskImage（且必须是 contentView）。
        let effect = NSVisualEffectView(frame: contentRect)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active                       // nonactivating panel 不是 key，强制保持 vibrancy
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        effectView = effect

        let wave = WaveformView(frame: NSRect(
            x: hPadding,
            y: (capsuleHeight - waveformHeight) / 2,
            width: waveformWidth,
            height: waveformHeight
        ))
        wave.autoresizingMask = []                   // 固定在左侧
        waveform = wave

        let labelHeight: CGFloat = 20
        let labelX = hPadding + waveformWidth + spacing
        let textField = NSTextField(labelWithString: "")
        textField.frame = NSRect(
            x: labelX,
            y: (capsuleHeight - labelHeight) / 2,
            width: initialWidth - labelX - hPadding,
            height: labelHeight
        )
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.isEditable = false
        textField.isSelectable = false
        textField.font = labelFont
        textField.textColor = .white
        textField.lineBreakMode = .byTruncatingTail  // 单行省略号截断
        textField.maximumNumberOfLines = 1
        textField.cell?.usesSingleLineMode = true
        textField.autoresizingMask = [.width]        // 宽度随 panel 弹性，左右内边距固定
        label = textField

        effect.maskImage = capsuleMask(radius: cornerRadius)
        effect.addSubview(wave)
        effect.addSubview(textField)
        panel.contentView = effect
    }

    func show() {
        label.stringValue = ""
        waveform.latestLevel = 0
        let width = panelWidth(for: "")
        panel.setFrame(panelFrame(width: width), display: false)
        panel.alphaValue = 0
        panel.orderFront(nil)                         // 不 makeKey / 不 activate，绝不抢焦点
        waveform.startAnimating()
        visible = true

        // 入场弹簧动画 0.35s：scale 0.92→1.0（绕中心）+ alpha 0→1。
        centerLayerAnchor()
        if let layer = effectView.layer {
            let scale = CASpringAnimation(keyPath: "transform.scale")
            scale.mass = 1
            scale.stiffness = 300
            scale.damping = 22
            scale.initialVelocity = 0
            scale.fromValue = 0.92
            scale.toValue = 1.0
            scale.duration = scale.settlingDuration   // 跑完整个弹簧，避免被默认 duration 截断
            scale.fillMode = .backwards
            layer.transform = CATransform3DIdentity
            layer.add(scale, forKey: "in.scale")
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.35
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    func updateLevel(_ level: Float) {
        waveform.latestLevel = level
    }

    func updateText(_ text: String) {
        label.stringValue = text
        guard visible else { return }
        let width = panelWidth(for: text)
        let target = panelFrame(width: width)
        guard abs(target.width - panel.frame.width) >= 1 else { return }
        // 文字宽度平滑过渡 0.25s：动画 panel frame，保持底部居中（label 靠 autoresizing 跟随）。
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(target, display: true)
        }
    }

    func hide() {
        guard visible else { return }
        visible = false
        waveform.stopAnimating()

        // 退场缩放动画 0.22s：scale 1.0→0.92（绕中心）+ alpha→0，完成后 orderOut。
        centerLayerAnchor()
        if let layer = effectView.layer {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1.0
            scale.toValue = 0.92
            scale.duration = 0.22
            scale.timingFunction = CAMediaTimingFunction(name: .easeIn)
            scale.fillMode = .forwards
            scale.isRemovedOnCompletion = false
            layer.add(scale, forKey: "out.scale")
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1
            self.effectView.layer?.removeAnimation(forKey: "out.scale")
            self.effectView.layer?.transform = CATransform3DIdentity
        })
    }

    // MARK: helpers

    private func panelWidth(for text: String) -> CGFloat {
        let measured = (text as NSString).size(withAttributes: [.font: labelFont]).width
        let textWidth = min(maxTextWidth, max(minTextWidth, ceil(measured) + 4))
        return hPadding + waveformWidth + spacing + textWidth + hPadding
    }

    private func panelFrame(width: CGFloat) -> NSRect {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = screen.midX - width / 2
        let y = screen.minY + bottomMargin
        return NSRect(x: x, y: y, width: width, height: capsuleHeight)
    }

    /// 把 contentView 的 layer 锚点设到中心并同步 position，使 scale 动画绕中心缩放。
    /// 仅在入场/退场前一次性设置（此时无并发 layout，AppKit 不会覆盖）。
    private func centerLayerAnchor() {
        guard let layer = effectView.layer else { return }
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.position = CGPoint(x: effectView.bounds.midX, y: effectView.bounds.midY)
    }

    /// 胶囊形遮罩：capInsets + .stretch 让面板变宽时两端圆角不被拉伸。
    private func capsuleMask(radius: CGFloat) -> NSImage {
        let diameter = radius * 2 + 1
        let image = NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

// MARK: - Daemon

@available(macOS 26.0, *)
actor DictationDaemon {
    private let config: AppConfig
    private let capsule: CapsuleController
    private var session: StreamingDictationSession?
    private var processing = false

    init(config: AppConfig, capsule: CapsuleController) {
        self.config = config
        self.capsule = capsule
    }

    func hotkeyPressed() async {
        guard session == nil, !processing else { return }
        let capsule = self.capsule
        // 起 session 即显示胶囊；onLevel/onPartial 回调可能在非主线程，hop 到主线程驱动 UI。
        Task { @MainActor in capsule.show() }
        let onLevel: @Sendable (Float) -> Void = { level in
            Task { @MainActor in capsule.updateLevel(level) }
        }
        let onPartial: @Sendable (String) -> Void = { text in
            Task { @MainActor in capsule.updateText(text) }
        }
        do {
            let session = StreamingDictationSession(localeIdentifier: config.localeIdentifier)
            try await session.start(onLevel: onLevel, onPartial: onPartial)
            self.session = session
            print("[dictation] 开始录音（松开 \(config.hotkey.displayName) 结束）")
        } catch {
            fputs("[dictation] 录音启动失败：\(error)\n", stderr)
            self.session = nil
            Task { @MainActor in capsule.hide() }   // 启动失败也要收起，别留窗
        }
    }

    func hotkeyReleased() async {
        guard let active = session else { return }
        session = nil
        processing = true
        // 在 session 结束时读取是否出现过 Shift，顺序无关
        let shiftMode = HotkeyMonitor.sessionShiftSeen
        let capsule = self.capsule
        // 所有结束路径（成功 / 太短 / 空结果 / 出错）统一收起胶囊。
        defer {
            processing = false
            Task { @MainActor in capsule.hide() }
        }

        let text: String
        let duration: TimeInterval
        do {
            (text, duration) = try await active.stop()
        } catch {
            fputs("[asr] 识别失败：\(error)\n", stderr)
            return
        }

        if duration < 0.15 {
            print("[dictation] 录音太短，已忽略")
            return
        }

        print(String(format: "[dictation] 录音 %.2fs，识别完成（%@）…", duration, config.localeIdentifier))
        do {
            if text.isEmpty {
                print("[asr] 无识别结果")
                return
            }
            print("[asr] \(text)")

            var finalText = text
            if shiftMode {
                if let translated = await runPostExec(backend: config.backend, source: config.localeIdentifier, text: text) {
                    finalText = translated
                }
            }

            if config.pasteResult {
                try TextInserter.copyAndPaste(finalText)
                print("[insert] 已粘贴到当前光标位置")
            }
        } catch {
            fputs("[asr] 识别失败：\(error)\n", stderr)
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
                let output = try runShell(cmd)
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

    private func logElapsed(_ tag: String, started: Date) {
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        fputs("[post-exec:\(tag)] elapsed=\(ms)ms\n", stderr)
    }
}

// MARK: - Runtime

struct RuntimeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: - Install

enum Installer {
    static let label = "com.openless.cli"

    static func run(config: InstallConfig) throws {
        let binaryURL = URL(fileURLWithPath: config.binaryPath)
        let launchAgentURL = try config.plistPath
            .map { URL(fileURLWithPath: $0) }
            ?? launchAgentPlistURL()
        let currentURL = try currentExecutableURL()

        try installBinary(from: currentURL, to: binaryURL)
        try writeLaunchAgentPlist(
            to: launchAgentURL,
            binaryPath: binaryURL.path,
            hotkey: config.hotkey.rawValue,
            localeIdentifier: config.localeIdentifier
        )

        print("已安装二进制：\(binaryURL.path)")
        print("已安装 LaunchAgent plist：\(launchAgentURL.path)")
        print("默认触发键：\(config.hotkey.rawValue)")

        if config.loadAfterInstall {
            try reloadLaunchAgentIfPossible(launchAgentURL)
        } else {
            print("已跳过自动加载；可手动执行：")
            print("launchctl load \(launchAgentURL.path)")
        }
    }

    private static func installBinary(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let destinationDir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        if source.standardizedFileURL.path == destination.standardizedFileURL.path {
            try setExecutablePermissions(destination)
            print("当前二进制已经位于安装路径，跳过移动：\(destination.path)")
            return
        }

        let tmp = destination
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).installing.\(UUID().uuidString)")

        do {
            let data = try Data(contentsOf: source)
            try data.write(to: tmp, options: .atomic)
            try setExecutablePermissions(tmp)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: tmp, to: destination)

            // “移动当前二进制”：安装成功后尽量删除原路径。若原二进制正在被系统/构建工具
            // 持有或权限不允许，安装结果仍然有效，只给出 warning。
            do {
                try fm.removeItem(at: source)
            } catch {
                fputs("警告：安装成功，但删除原二进制失败：\(source.path)：\(error)\n", stderr)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw RuntimeError("""
            安装二进制失败：\(error)

            目标路径：\(destination.path)
            如果是 /usr/local/bin/openless-cli，请用 sudo 运行：
              sudo \(source.path) install
            """)
        }
    }

    private static func setExecutablePermissions(_ url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755)],
            ofItemAtPath: url.path
        )
    }

    private static func writeLaunchAgentPlist(
        to url: URL,
        binaryPath: String,
        hotkey: String,
        localeIdentifier: String
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = launchAgentPlist(
            binaryPath: binaryPath,
            hotkey: hotkey,
            localeIdentifier: localeIdentifier
        )
        try plist.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: url.path)
    }

    private static func launchAgentPlistURL() throws -> URL {
        let home = installUserHomeDirectory()
        guard !home.isEmpty else {
            throw RuntimeError("无法确定用户 HOME，不能写入 ~/Library/LaunchAgents")
        }
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library")
            .appendingPathComponent("LaunchAgents")
            .appendingPathComponent("\(label).plist")
    }

    private static func installUserHomeDirectory() -> String {
        // sudo openless-cli install 时，plist 应写入原登录用户的 ~/Library/LaunchAgents，
        // 而不是 /var/root/Library/LaunchAgents。
        if let sudoUser = ProcessInfo.processInfo.environment["SUDO_USER"],
           !sudoUser.isEmpty,
           sudoUser != "root",
           let home = NSHomeDirectoryForUser(sudoUser) {
            return home
        }
        return NSHomeDirectory()
    }

    private static func currentExecutableURL() throws -> URL {
        if let url = Bundle.main.executableURL {
            return url.standardizedFileURL
        }
        let argv0 = CommandLine.arguments[0]
        let path: String
        if argv0.hasPrefix("/") {
            path = argv0
        } else if argv0.contains("/") {
            path = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(argv0)
                .path
        } else if let resolved = resolveExecutableOnPath(argv0) {
            path = resolved
        } else {
            throw RuntimeError("无法解析当前二进制路径：\(argv0)")
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    private static func resolveExecutableOnPath(_ name: String) -> String? {
        let paths = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":") ?? []
        for dir in paths {
            let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(name).path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func launchAgentPlist(
        binaryPath: String,
        hotkey: String,
        localeIdentifier: String
    ) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key>
          <string>\(xmlEscape(label))</string>

          <key>ProgramArguments</key>
          <array>
            <string>\(xmlEscape(binaryPath))</string>
            <string>--locale</string>
            <string>\(xmlEscape(localeIdentifier))</string>
          </array>

          <key>EnvironmentVariables</key>
          <dict>
            <key>OPENLESS_HOTKEY</key>
            <string>\(xmlEscape(hotkey))</string>
          </dict>

          <key>RunAtLoad</key>
          <true/>
          <key>KeepAlive</key>
          <true/>
          <key>LimitLoadToSessionType</key>
          <string>Aqua</string>
          <key>ProcessType</key>
          <string>Interactive</string>

          <key>StandardOutPath</key>
          <string>/tmp/openless-cli.out.log</string>
          <key>StandardErrorPath</key>
          <string>/tmp/openless-cli.err.log</string>
        </dict>
        </plist>
        """
    }

    private static func xmlEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func reloadLaunchAgentIfPossible(_ plistURL: URL) throws {
        guard geteuid() != 0 else {
            print("检测到当前以 root/sudo 运行；已安装文件，但不自动 load 用户 LaunchAgent。")
            print("请回到普通用户 shell 执行：")
            print("launchctl unload \(plistURL.path) 2>/dev/null || true")
            print("launchctl load \(plistURL.path)")
            return
        }

        _ = runProcess("/bin/launchctl", ["unload", plistURL.path], allowFailure: true)
        let loaded = runProcess("/bin/launchctl", ["load", plistURL.path], allowFailure: true)
        if loaded.exitCode == 0 {
            print("LaunchAgent 已加载：\(label)")
        } else {
            fputs("警告：launchctl load 失败：\(loaded.stderr)\n", stderr)
            print("可稍后手动执行：launchctl load \(plistURL.path)")
        }
    }

    private static func runProcess(
        _ executable: String,
        _ arguments: [String],
        allowFailure: Bool = false
    ) -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            if !allowFailure {
                fputs("运行命令失败：\(executable) \(arguments.joined(separator: " "))：\(error)\n", stderr)
            }
            return (127, "", "\(error)")
        }
        let stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, stdout, stderr)
    }
}

enum RuntimeState {
    static var monitor: HotkeyMonitor?
}

@main
struct OpenLessCLI {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "install" {
            do {
                let installConfig = try parseInstallArguments(CommandLine.arguments)
                try Installer.run(config: installConfig)
            } catch CLIError.help {
                print(CLIError.usage)
                return
            } catch {
                fputs("\(error)\n", stderr)
                Foundation.exit(2)
            }
            return
        }

        let config: AppConfig
        do {
            config = try parseArguments(CommandLine.arguments)
        } catch CLIError.help {
            print(CLIError.usage)
            return
        } catch {
            fputs("\(error)\n", stderr)
            Foundation.exit(2)
        }

        // AppKit 胶囊窗口需要 NSApplication 实例 + 主 run loop 服务。
        // .accessory：无 Dock 图标、不抢前台；app.run() 驱动同一个 main run loop，
        // 既有的 CGEvent.tapCreate（source 挂在 CFRunLoopGetMain）照常被服务。
        // 注意：绝不能再叠 CFRunLoopRun()，否则递归驱动 run loop。
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task {
            await bootstrap(config: config)
        }
        app.run()
    }

    private static func bootstrap(config: AppConfig) async {
        guard #available(macOS 26.0, *) else {
            fputs("OpenLess CLI 的 Apple SpeechAnalyzer 路径需要 macOS 26.0 或更新版本。\n", stderr)
            Foundation.exit(1)
        }

        let speechGranted = await PermissionHelper.ensureSpeechRecognitionPermission()
        guard speechGranted else {
            fputs("未获得语音识别权限。请到 系统设置 → 隐私与安全性 → 语音识别 授权。\n", stderr)
            Foundation.exit(1)
        }

        if let once = config.onceAudioPath {
            // 文件识别调试模式不需要麦克风或辅助功能权限，便于 CI / 本地快速 smoke test。
            do {
                let url = URL(fileURLWithPath: once)
                let text = try await AppleSpeechAnalyzerASR(localeIdentifier: config.localeIdentifier).transcribe(file: url)
                print(text)
                Foundation.exit(0)
            } catch {
                fputs("识别失败：\(error)\n", stderr)
                Foundation.exit(1)
            }
        }

        let micGranted = await PermissionHelper.ensureMicrophonePermission()
        guard micGranted else {
            fputs("未获得麦克风权限。请到 系统设置 → 隐私与安全性 → 麦克风 授权。\n", stderr)
            Foundation.exit(1)
        }

        PermissionHelper.requestAccessibilityPrompt()
        // CapsuleController 是 @MainActor，必须在主线程构造。
        let capsule = await MainActor.run { CapsuleController() }
        let daemon = DictationDaemon(config: config, capsule: capsule)
        let monitor = HotkeyMonitor(
            hotkey: config.hotkey,
            onPressed: { Task { await daemon.hotkeyPressed() } },
            onReleased: { Task { await daemon.hotkeyReleased() } }
        )

        do {
            try monitor.start()
            RuntimeState.monitor = monitor
        } catch {
            fputs("启动全局快捷键失败：\(error)\n", stderr)
            Foundation.exit(1)
        }

        let backendDesc: String = {
            switch config.backend {
            case .none: return "+Shift = 直接粘贴原文"
            case .command: return "+Shift = 自定义 shell 命令"
            case .appleTranslate(let target): return "+Shift = Apple 翻译 → \(target)"
            case .gemini(_, let model, _, let thinkingBudget):
                let thinking = thinkingBudget == 0 ? "minimal" : (thinkingBudget == -1 ? "dynamic" : "\(thinkingBudget) tok")
                return "+Shift = Gemini API (\(model), thinking=\(thinking))"
            }
        }()
        print("OpenLess CLI 已在后台运行。长按 \(config.hotkey.displayName) 录音（\(config.localeIdentifier)），\(backendDesc)。Ctrl+C 退出。")
    }
}
