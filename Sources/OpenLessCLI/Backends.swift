import Foundation
import Translation

// MARK: - Post-exec backends

enum PostExecBackend: Sendable {
    case none
    case command(String)
    case appleTranslate(target: String)
    case gemini(apiKey: String, model: String, prompt: String, thinkingBudget: Int)
}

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
            throw RuntimeError("Apple 翻译语言包未下载：\(source) → \(target)。请到 系统设置 → 通用 → 语言与地区 → 翻译语言 添加，或在菜单栏「+Shift 处理」切换其他 backend。")
        case .unsupported:
            throw RuntimeError("Apple 翻译不支持此语言对：\(source) → \(target)。可用 defaults write com.openless.cli translateTarget <lang> 换目标语言，或在菜单栏「+Shift 处理」切换其他 backend。")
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
        // key 走请求头而非 URL query：URL 会随错误信息进日志，header 不会。
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else {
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
        req.addValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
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

/// async：不阻塞调用方 actor；等待都发生在 GCD 线程上。
func runShell(_ command: String, timeout: TimeInterval = 60) async throws -> String {
    let process = Process()
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-l", "-c", command]
    process.standardOutput = outPipe
    process.standardError = errPipe

    // 异步读 pipe，避免子进程输出超过 buffer 造成死锁；EOF 时 leave，
    // 收尾等 group 保证「进程退出但尾部数据仍在内核 pipe 缓冲」时不丢字节。
    let outBox = DataBox()
    let errBox = DataBox()
    let eofGroup = DispatchGroup()
    eofGroup.enter()
    eofGroup.enter()
    outPipe.fileHandleForReading.readabilityHandler = { handle in
        let chunk = handle.availableData
        if chunk.isEmpty {
            handle.readabilityHandler = nil
            eofGroup.leave()
        } else {
            outBox.append(chunk)
        }
    }
    errPipe.fileHandleForReading.readabilityHandler = { handle in
        let chunk = handle.availableData
        if chunk.isEmpty {
            handle.readabilityHandler = nil
            eofGroup.leave()
        } else {
            errBox.append(chunk)
        }
    }

    let started = Date()
    try process.run()
    let pid = process.processIdentifier
    fputs("[shell] start pid=\(pid)\n", stderr)

    // 超时守护：先 SIGTERM；2s 后仍在跑则 SIGKILL 兜底——
    // 忽略 SIGTERM 的子进程不能把 waitUntilExit 拖成永久挂起。
    let timeoutItem = DispatchWorkItem {
        guard process.isRunning else { return }
        fputs("[shell] timeout \(timeout)s, terminating pid=\(pid)\n", stderr)
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if process.isRunning {
                fputs("[shell] SIGTERM ignored, killing pid=\(pid)\n", stderr)
                kill(pid, SIGKILL)
            }
        }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

    // waitUntilExit 放 GCD 线程，避免阻塞 Swift 协作池/调用方 actor。
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async {
            process.waitUntilExit()
            cont.resume()
        }
    }
    timeoutItem.cancel()
    let elapsed = Date().timeIntervalSince(started)

    // 等两根 pipe 读到 EOF 再收数据；上限 2s——若命令把 stdout 传给常驻孙进程，EOF 可能永不到来。
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async {
            _ = eofGroup.wait(timeout: .now() + 2)
            cont.resume()
        }
    }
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
