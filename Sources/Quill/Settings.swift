import Foundation
import BatteryKit
import Darwin
import Security

// MARK: - Settings

enum BackendKind: String, CaseIterable {
    case appleTranslate = "apple"
    case gemini = "gemini"
    case command = "command"
    case none = "none"

    var menuTitle: String {
        switch self {
        case .appleTranslate: return "Apple 翻译（端侧）"
        case .gemini: return "Gemini API"
        case .command: return "自定义 shell 命令"
        case .none: return "不处理（直接粘贴原文）"
        }
    }
}

/// 识别语言菜单候选项。rawValue 即写入 Settings.locale 的 locale 标识，
/// 由 SpeechTranscriber.supportedLocale(equivalentTo:) 归一化到实际支持的变体。
enum DictationLanguage: String, CaseIterable {
    case english = "en-US"
    case simplifiedChinese = "zh-CN"
    case traditionalChinese = "zh-TW"
    case japanese = "ja-JP"
    case korean = "ko-KR"

    var menuTitle: String {
        switch self {
        case .english: return "英语"
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁体中文"
        case .japanese: return "日语"
        case .korean: return "韩语"
        }
    }
}

/// 全部配置直读直写 UserDefaults（域 = com.yanyao.quill；裸二进制靠 -sectcreate
/// 嵌入的 Info.plist 提供同一 bundle id，与 .app 形态共享一份配置）。
/// 无缓存、无观察者：菜单改完下一次录音即生效。Gemini API key 走 Keychain。
enum Settings {
    static let defaultGeminiModel = "gemini-3.5-flash"
    static let defaultGeminiPrompt = "Translate the following Chinese to natural native-speaker English. Output ONLY the single translated sentence as plain text. No alternatives, no explanations, no markdown, no quotes, no prefixes.\n\n$1"

    private static var d: UserDefaults { .standard }

    static var hotkey: ModifierHotkey {
        get { d.string(forKey: "hotkey").flatMap(ModifierHotkey.init(rawValue:)) ?? .rightCommand }
        set { d.set(newValue.rawValue, forKey: "hotkey") }
    }

    static var locale: String {
        get { d.string(forKey: "locale") ?? "zh-CN" }
        set { d.set(newValue, forKey: "locale") }
    }

    static var launcherHotkey: LauncherHotkey {
        get { d.string(forKey: "launcherHotkey").flatMap(LauncherHotkey.init(rawValue:)) ?? .cmdSpace }
        set { d.set(newValue.rawValue, forKey: "launcherHotkey") }
    }

    static var backendKind: BackendKind {
        get { d.string(forKey: "backend").flatMap(BackendKind.init(rawValue:)) ?? .appleTranslate }
        set { d.set(newValue.rawValue, forKey: "backend") }
    }

    static var translateTarget: String {
        get { d.string(forKey: "translateTarget") ?? "en-US" }
        set { d.set(newValue, forKey: "translateTarget") }
    }

    static var geminiModel: String {
        get { d.string(forKey: "geminiModel") ?? defaultGeminiModel }
        set { d.set(newValue, forKey: "geminiModel") }
    }

    static var geminiPrompt: String {
        get { d.string(forKey: "geminiPrompt") ?? defaultGeminiPrompt }
        set { d.set(newValue, forKey: "geminiPrompt") }
    }

    /// Gemini thinkingConfig.thinkingBudget：0 = minimal，-1 = dynamic，正数 = token 预算。
    static var geminiThinking: Int {
        get { d.object(forKey: "geminiThinking") as? Int ?? 0 }
        set { d.set(newValue, forKey: "geminiThinking") }
    }

    static var postExecCommand: String {
        get { d.string(forKey: "postExecCommand") ?? "" }
        set { d.set(newValue, forKey: "postExecCommand") }
    }

    // MARK: LLM 纠错（识别后处理）

    /// 识别后用 OpenAI 兼容 API 保守纠错（谐音错字、被音译成中文的英文术语），
    /// 中英混杂场景收益最大。默认关闭。
    static var llmRefineEnabled: Bool {
        get { d.object(forKey: "llmRefine") as? Bool ?? false }
        set { d.set(newValue, forKey: "llmRefine") }
    }

    static var llmBaseURL: String {
        get { d.string(forKey: "llmBaseURL") ?? "https://api.openai.com/v1" }
        set { d.set(newValue, forKey: "llmBaseURL") }
    }

    static var llmModel: String {
        get { d.string(forKey: "llmModel") ?? "gpt-4o-mini" }
        set { d.set(newValue, forKey: "llmModel") }
    }

    /// 启用且 Base URL/Model 就绪才返回配置；API key 允许为空
    /// （ollama/llama.cpp 等本地 OpenAI 兼容服务无需鉴权）。
    static func resolvedLLMRefiner() -> (baseURL: String, apiKey: String, model: String)? {
        guard llmRefineEnabled else { return nil }
        let base = llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !model.isEmpty else {
            fputs("[settings] llmRefine 已启用但 Base URL/Model 为空（菜单栏 → LLM Refinement → 设置…），跳过纠错\n", stderr)
            return nil
        }
        return (base, resolveAPIKey(KeychainStore.readLLMKey() ?? ""), model)
    }

    /// API key 间接引用：值以 $ 开头（如 $OPENAI_API_KEY）时按环境变量名解析，
    /// Keychain 里只存引用、真实 key 留在 shell 环境里，可随处轮换。
    /// 解析顺序：进程环境（终端调试直接可见）→ 登录 shell 查询（.app/登录项只有
    /// launchd 环境，shell rc 的 export 不在其中）并缓存。两处都没有则返回空并留日志。
    static func resolveAPIKey(_ raw: String) -> String {
        guard raw.hasPrefix("$"), raw.count > 1 else { return raw }
        let name = String(raw.dropFirst())
        if let value = ProcessInfo.processInfo.environment[name], !value.isEmpty {
            return value
        }
        let value = EnvKeyCache.shared.value(for: name) ?? ""
        if value.isEmpty {
            fputs("[settings] API key 引用 \(raw) 解析为空（进程环境与登录 shell 均无此变量）\n", stderr)
        }
        return value
    }

    // MARK: 剪贴板历史

    /// 停用即注销 ⇧⌘V 全局热键（把「粘贴并匹配样式」还给各 app）并停止捕获；已存历史保留。
    static var clipboardHistoryEnabled: Bool {
        get { d.object(forKey: "clipboardHistory") as? Bool ?? true }
        set { d.set(newValue, forKey: "clipboardHistory") }
    }

    /// 历史条数上限，超出按 last_copied_at 修剪（defaults write 可调，无菜单项）。
    static var clipboardMaxItems: Int {
        max(1, d.object(forKey: "clipboardMaxItems") as? Int ?? 500)
    }

    /// 非文本（图片/文件）保留天数：blob 是库体积大头，默认 7 天后清除；文本不受限。
    static var clipboardNonTextTTLDays: Double {
        max(0, d.object(forKey: "clipboardNonTextTTLDays") as? Double ?? 7)
    }

    // MARK: 充电管理

    static var batteryChargeMode: ChargeManagementMode {
        get { d.string(forKey: "batteryChargeMode").flatMap(ChargeManagementMode.init(rawValue:)) ?? .off }
        set { d.set(newValue.rawValue, forKey: "batteryChargeMode") }
    }

    static var batteryChargeLowerLimit: Int {
        get { d.object(forKey: "batteryChargeLowerLimit") as? Int ?? 70 }
        set { d.set(newValue, forKey: "batteryChargeLowerLimit") }
    }

    static var batteryChargeUpperLimit: Int {
        get { d.object(forKey: "batteryChargeUpperLimit") as? Int ?? 80 }
        set { d.set(newValue, forKey: "batteryChargeUpperLimit") }
    }

    static var batteryChargeCustomRange: ChargeRange? {
        try? ChargeRange(lower: batteryChargeLowerLimit, upper: batteryChargeUpperLimit)
    }

    static func batteryChargeSelection(mode: ChargeManagementMode? = nil) throws -> ChargeManagementSelection {
        let selectedMode = mode ?? batteryChargeMode
        return try ChargeManagementSelection(mode: selectedMode, customRange: batteryChargeCustomRange)
    }

    /// 把散键组装成 backend；配置不完整时降级为 .none 并留日志（+Shift 粘原文，不算失败）。
    static func resolvedBackend() -> PostExecBackend {
        switch backendKind {
        case .none:
            return .none
        case .command:
            let cmd = postExecCommand
            guard !cmd.isEmpty else {
                fputs("[settings] backend=command 但 postExecCommand 为空，+Shift 将直接粘贴原文\n", stderr)
                return .none
            }
            return .command(cmd)
        case .gemini:
            let key = resolveAPIKey(KeychainStore.readGeminiKey() ?? "")
            guard !key.isEmpty else {
                fputs("[settings] backend=gemini 但 Keychain 中没有 API key（菜单栏 → 设置 Gemini API Key…），+Shift 将直接粘贴原文\n", stderr)
                return .none
            }
            return .gemini(apiKey: key, model: geminiModel, prompt: geminiPrompt, thinkingBudget: geminiThinking)
        case .appleTranslate:
            return .appleTranslate(target: translateTarget)
        }
    }
}

// MARK: - 环境变量查询缓存

/// 登录 shell 环境变量查询（Settings.resolveAPIKey 的兜底），结果按变量名缓存——
/// GUI 进程的环境在生命周期内不变，查一次即可；改了 shell 环境需重启应用生效。
private final class EnvKeyCache: @unchecked Sendable {
    static let shared = EnvKeyCache()
    private static let loginShell: String = {
        if let account = getpwuid(getuid()), let rawShell = account.pointee.pw_shell {
            let shell = String(cString: rawShell)
            if shell.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: shell) {
                return shell
            }
        }
        if let shell = ProcessInfo.processInfo.environment["SHELL"],
           shell.hasPrefix("/"),
           FileManager.default.isExecutableFile(atPath: shell) {
            return shell
        }
        return "/bin/zsh"
    }()

    private var cache: [String: String] = [:]
    private let lock = NSLock()

    func value(for name: String) -> String? {
        lock.lock()
        if let hit = cache[name] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        // 变量名白名单校验（字母/数字/下划线）：拼进 shell 命令，杜绝注入面。
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return nil }
        let value = queryLoginShell(name)
        lock.lock()
        cache[name] = value
        lock.unlock()
        return value
    }

    private func queryLoginShell(_ name: String) -> String {
        let process = Process()
        let pipe = Pipe()
        // 账户记录才是 login shell 的权威来源；Finder/终端启动时继承的 $SHELL
        // 可能不同。-l -c 与 printf 语法在 fish/zsh/bash 下均成立。
        process.executableURL = URL(fileURLWithPath: Self.loginShell)
        process.arguments = ["-l", "-c", "printf %s \"$\(name)\""]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return ""
        }
        // rc 文件卡死不能拖垮听写链路：3s 放弃并终止。
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            process.terminate()
            return ""
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - Keychain

enum KeychainStore {
    private static let service = "com.yanyao.quill"

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func read(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            // 常见于 ad-hoc 重签后 ACL 失配（errSecAuthFailed）：key 其实还在，
            // 别与「没有 key」混为一谈。用稳定证书签名（CODESIGN_ID）或重新设置 key 可解。
            fputs("[keychain] 读取 \(account) 失败：OSStatus \(status)\n", stderr)
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// 空值 = 删除。
    static func write(_ value: String, account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard !value.isEmpty else { return }
        var attrs = baseQuery(account: account)
        attrs[kSecValueData as String] = Data(value.utf8)
        let status = SecItemAdd(attrs as CFDictionary, nil)
        if status != errSecSuccess {
            fputs("[keychain] 写入 \(account) 失败：OSStatus \(status)\n", stderr)
        }
    }

    static func readGeminiKey() -> String? { read(account: "gemini-api-key") }
    static func writeGeminiKey(_ value: String) { write(value, account: "gemini-api-key") }
    static func readLLMKey() -> String? { read(account: "llm-api-key") }
    static func writeLLMKey(_ value: String) { write(value, account: "llm-api-key") }
}
