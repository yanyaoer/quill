import AppKit

/// LLM 纠错设置窗口：API Base URL / API Key / Model 三个输入框 + Test / Save。
/// accessory app 没有主窗口，展示前须 activate 才能成 key；窗口复用不销毁
/// （isReleasedWhenClosed=false），每次打开重新预填现值。
@MainActor
final class LLMSettingsWindowController: NSObject {
    private var window: NSWindow?
    private let baseURLField = NSTextField(string: "")
    // NSSecureTextField 支持全选删除后保存——空值即从 Keychain 删除（见 saveTapped）。
    private let apiKeyField = NSSecureTextField(string: "")
    private let modelField = NSTextField(string: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let testButton = NSButton(title: "Test", target: nil, action: nil)
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)
    private var testTask: Task<Void, Never>?

    func show() {
        if window == nil {
            buildWindow()
        }
        baseURLField.stringValue = Settings.llmBaseURL
        apiKeyField.stringValue = KeychainStore.readLLMKey() ?? ""
        modelField.stringValue = Settings.llmModel
        statusLabel.stringValue = ""
        testButton.isEnabled = true
        NSApp.activate(ignoringOtherApps: true)   // accessory app 弹窗需先激活
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(baseURLField)
    }

    @objc private func testTapped() {
        // 用输入框现值测试（未保存的也能测），避免「先保存才能验证」的绕路。
        let base = baseURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !model.isEmpty else {
            statusLabel.stringValue = "✗ Base URL 与 Model 不能为空"
            return
        }
        testButton.isEnabled = false
        statusLabel.stringValue = "测试中…"
        testTask?.cancel()
        testTask = Task { [weak self] in
            // $VAR 解析可能触发一次登录 shell 查询（数百 ms），放后台线程别卡 UI。
            let resolvedKey = await Task.detached { Settings.resolveAPIKey(key) }.value
            if key.hasPrefix("$"), resolvedKey.isEmpty {
                self?.statusLabel.stringValue = "✗ 环境变量 \(key.dropFirst()) 不可见或为空（.app 只见 launchd 环境 + 登录 shell）"
                self?.testButton.isEnabled = true
                return
            }
            let started = Date()
            do {
                try await LLMRefiner.ping(baseURL: base, apiKey: resolvedKey, model: model)
                guard !Task.isCancelled else { return }
                self?.statusLabel.stringValue = String(format: "✓ 连接成功（%.0fms）", Date().timeIntervalSince(started) * 1000)
            } catch {
                guard !Task.isCancelled else { return }
                self?.statusLabel.stringValue = "✗ \(error)"
            }
            self?.testButton.isEnabled = true
        }
    }

    @objc private func saveTapped() {
        Settings.llmBaseURL = baseURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        Settings.llmModel = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // 空 key = 从 Keychain 删除（本地推理服务无需鉴权，留空合法）。
        KeychainStore.writeLLMKey(apiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        window?.close()
    }

    private func buildWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "LLM Refinement 设置"
        window.isReleasedWhenClosed = false

        baseURLField.placeholderString = "https://api.openai.com/v1"
        apiKeyField.placeholderString = "sk-… 或 $OPENAI_API_KEY（引用环境变量）；留空 = 无鉴权/删除"
        modelField.placeholderString = "gpt-4o-mini"

        let grid = NSGridView(views: [
            [makeLabel("API Base URL"), baseURLField],
            [makeLabel("API Key"), apiKeyField],
            [makeLabel("Model"), modelField],
        ])
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = 10
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        for field in [baseURLField, apiKeyField, modelField] {
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true
        }

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.maximumNumberOfLines = 2
        statusLabel.cell?.truncatesLastVisibleLine = true

        testButton.target = self
        testButton.action = #selector(testTapped)
        testButton.bezelStyle = .rounded
        saveButton.target = self
        saveButton.action = #selector(saveTapped)
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"   // 回车 = Save

        let buttons = NSStackView(views: [testButton, NSView(), saveButton])
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.orientation = .horizontal
        buttons.distribution = .fill

        let content = NSView()
        content.addSubview(grid)
        content.addSubview(statusLabel)
        content.addSubview(buttons)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),

            statusLabel.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 12),
            statusLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            statusLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),

            buttons.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 14),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])
        window.contentView = content
        window.setContentSize(content.fittingSize)   // 高度由约束推导，别与固定 contentRect 打架
        self.window = window
    }

    private func makeLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 13)
        return label
    }
}
