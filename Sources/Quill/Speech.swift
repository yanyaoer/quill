import AVFoundation
import Foundation
import Speech

// MARK: - Streaming recording + ASR

/// locale 解析 + 语言资源安装：流式/文件两条识别管线共用。
func makeTranscriber(
    localeIdentifier: String,
    _ build: (Locale) -> SpeechTranscriber
) async throws -> SpeechTranscriber {
    let requested = Locale(identifier: localeIdentifier)
    let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) ?? requested
    let transcriber = build(locale)
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
        print("[asr] 正在安装/更新 SpeechAnalyzer 语言资源：\(locale.identifier)")
        try await request.downloadAndInstall()
    }
    return transcriber
}

/// 菜单切换语言后后台预下载语言资源，避免下一次录音开头卡在首次下载上。
/// 失败只记日志——录音路径的 makeTranscriber 仍会兜底重试。
func preinstallSpeechAssets(localeIdentifier: String) {
    Task.detached {
        do {
            _ = try await makeTranscriber(localeIdentifier: localeIdentifier) {
                SpeechTranscriber(locale: $0, preset: .transcription)
            }
            print("[asr] 语言资源就绪：\(localeIdentifier)")
        } catch {
            fputs("[asr] 语言资源预下载失败：\(error)\n", stderr)
        }
    }
}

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
final class StreamingDictationSession: @unchecked Sendable {
    private let localeIdentifier: String
    private let engine = AVAudioEngine()
    private let accumulator = TranscriptAccumulator()
    private let startedAt = Date()

    private var analyzer: SpeechAnalyzer?
    private var resultsTask: Task<Void, Error>?
    private var flusherTask: Task<Void, Never>?
    // stateLock 保护音频 tap 线程与 actor 线程（start/stop/cancel）之间的共享字段：
    // handleTap 读 inputContinuation/converter/analyzerFormat/onLevel，stop/cancel 置空
    // inputContinuation；removeTap 不保证无在途 tap 回调，无锁读写是数据竞争。
    // fedSeconds 同锁（audio 线程写、flusher 读），驱动周期 finalize(through:)。
    private let stateLock = NSLock()
    private let lifecycleLock = NSLock()
    private var inputClosed = false
    private var inputTapInstalled = false
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var analyzerFormat: AVAudioFormat?
    private var fedSeconds = 0.0
    private var onLevel: (@Sendable (Float) -> Void)?

    /// 同步 scoped 锁：临界区内无挂起点，async 上下文经此调用（直接 lock/unlock
    /// 在 async 函数里是 Swift 6 错误）。
    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private func withLifecycleLock<T>(_ body: () -> T) -> T {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return body()
    }

    init(localeIdentifier: String) {
        self.localeIdentifier = localeIdentifier
    }

    func start(
        onLevel: @escaping @Sendable (Float) -> Void,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws {
        let transcriber = try await makeTranscriber(localeIdentifier: localeIdentifier) { locale in
            SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults],
                attributeOptions: []
            )
        }
        try Task.checkCancellation()

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        self.analyzer = analyzer
        // tap 安装前无回调，但赋值统一走 stateLock，零成本消除对时序的依赖。
        withStateLock {
            self.analyzerFormat = analyzerFormat
            self.onLevel = onLevel
        }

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
        withStateLock { self.inputContinuation = continuation }

        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else {
            throw RuntimeError("默认麦克风输入格式无效：sampleRate=\(micFormat.sampleRate), channels=\(micFormat.channelCount)")
        }
        // mic 原生格式（通常 48k float32）不一定匹配 analyzer 要求，差异时建转换器。
        if let analyzerFormat, analyzerFormat != micFormat {
            let built = AVAudioConverter(from: micFormat, to: analyzerFormat)
            withStateLock { converter = built }
        }
        try Task.checkCancellation()
        let closed = withLifecycleLock { () -> Bool in
            if inputClosed { return true }
            input.installTap(onBus: 0, bufferSize: 4096, format: micFormat) { [weak self] buffer, _ in
                self?.handleTap(buffer)
            }
            inputTapInstalled = true
            return false
        }
        if closed {
            throw CancellationError()
        }
        engine.prepare()

        // 自治模式：start 立即返回，analyzer 在自己的 task 里持续消费 stream。
        try await analyzer.start(inputSequence: stream)
        try Task.checkCancellation()

        let closedBeforeEngine = withLifecycleLock { inputClosed }
        if closedBeforeEngine {
            throw CancellationError()
        }
        try engine.start()

        if withLifecycleLock({ inputClosed }) {
            engine.stop()
            throw CancellationError()
        }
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
        stateLock.lock(); defer { stateLock.unlock() }
        return fedSeconds
    }

    private func closeInput() {
        let shouldRemoveTap = withLifecycleLock { () -> Bool? in
            guard !inputClosed else { return nil }
            inputClosed = true
            let installed = inputTapInstalled
            inputTapInstalled = false
            return installed
        }
        guard let shouldRemoveTap else { return }

        if shouldRemoveTap {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.stop()
        flusherTask?.cancel()
        stateLock.lock()
        let continuation = inputContinuation
        inputContinuation = nil
        stateLock.unlock()
        continuation?.finish()
    }

    func stop() async throws -> (text: String, duration: TimeInterval) {
        let duration = Date().timeIntervalSince(startedAt)

        // 关键顺序：先 cancel flusher + finish 输入流，然后**立刻** finalizeAndFinishThroughEndOfInput。
        // 不能在此之前 await flusher：stop 时 tap 已移除、无更多音频，flusher 在途的 finalize(through:)
        // 需要 secs 之后的音频才能定稿，会永远挂起；而 finalizeAndFinishThroughEndOfInput 发出
        // end-of-input 信号正好解锁它（analyzer 是 actor，挂起的 finalize 不占执行器）。最后再 drain flusher。
        closeInput()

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
        closeInput()
        resultsTask?.cancel()
        if let analyzer {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private func handleTap(_ buffer: AVAudioPCMBuffer) {
        // 锁内取跨线程字段快照，锁外使用（continuation 自身线程安全；converter 仅本线程用）。
        stateLock.lock()
        let onLevel = self.onLevel
        let continuation = self.inputContinuation
        let converter = self.converter
        let analyzerFormat = self.analyzerFormat
        stateLock.unlock()

        // (a) 实时电平：在音频线程算 RMS，回调切主队列给 UI 用。
        let level = Self.rmsLevel(buffer)
        if let onLevel {
            DispatchQueue.main.async { onLevel(level) }
        }

        // (b) 喂给 analyzer：必要时先转格式。
        guard let continuation else { return }
        if let converter, let analyzerFormat {
            guard let converted = Self.convert(buffer, with: converter, to: analyzerFormat) else { return }
            continuation.yield(AnalyzerInput(buffer: converted))
        } else {
            continuation.yield(AnalyzerInput(buffer: buffer))
        }

        // (c) 累计已喂入音频时长（重采样不改时长，用原始 buffer 算），供 flusher 周期 finalize。
        let dur = Double(buffer.frameLength) / buffer.format.sampleRate
        stateLock.lock(); fedSeconds += dur; stateLock.unlock()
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

struct AppleSpeechAnalyzerASR {
    let localeIdentifier: String

    func transcribe(file url: URL) async throws -> String {
        let transcriber = try await makeTranscriber(localeIdentifier: localeIdentifier) { locale in
            SpeechTranscriber(locale: locale, preset: .transcription)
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
