import Foundation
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

/// 全部配置直读直写 UserDefaults（域 = com.openless.cli；裸二进制靠 -sectcreate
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
            guard let key = KeychainStore.readGeminiKey(), !key.isEmpty else {
                fputs("[settings] backend=gemini 但 Keychain 中没有 API key（菜单栏 → 设置 Gemini API Key…），+Shift 将直接粘贴原文\n", stderr)
                return .none
            }
            return .gemini(apiKey: key, model: geminiModel, prompt: geminiPrompt, thinkingBudget: geminiThinking)
        case .appleTranslate:
            return .appleTranslate(target: translateTarget)
        }
    }
}

// MARK: - Keychain

enum KeychainStore {
    private static let service = "com.openless.cli"
    private static let account = "gemini-api-key"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func readGeminiKey() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            // 常见于 ad-hoc 重签后 ACL 失配（errSecAuthFailed）：key 其实还在，
            // 别与「没有 key」混为一谈。用稳定证书签名（CODESIGN_ID）或重新设置 key 可解。
            fputs("[keychain] 读取 Gemini key 失败：OSStatus \(status)\n", stderr)
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// 空值 = 删除。
    static func writeGeminiKey(_ value: String) {
        SecItemDelete(baseQuery as CFDictionary)
        guard !value.isEmpty else { return }
        var attrs = baseQuery
        attrs[kSecValueData as String] = Data(value.utf8)
        let status = SecItemAdd(attrs as CFDictionary, nil)
        if status != errSecSuccess {
            fputs("[keychain] 写入 Gemini key 失败：OSStatus \(status)\n", stderr)
        }
    }
}
