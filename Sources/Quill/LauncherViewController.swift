import AppKit
import ClipboardKit
import LauncherKit

/// 面板的两种形态：启动器（⌘Space）与剪贴板历史（⇧⌘V），共用窗口/搜索框/列表与键盘路由。
enum LauncherMode {
    case main
    case clipboard
}

/// 搜索框 + 候选列表 + 键盘路由。数据/匹配/执行全部委托 LauncherKit：
/// 键入过滤走 Matcher.rank（纯函数，主线程同步）；执行走 service.perform（async），
/// 按 ActionOutcome 驱动界面（收窗 / 进入 pass 字段选择 / 显示错误）。
/// 剪贴板模式数据来自 ClipboardHistory：预览文本内存过滤（保持新→旧序，不走 frecency
/// 排序——剪贴板要的是时序），Enter 收窗后写回剪贴板并粘贴。
final class LauncherViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private enum UIState {
        case main
        case passFields(passName: String, fields: [PassField])
        case clipboard
    }

    private let service: LauncherService
    private let clipboard: ClipboardHistory?
    private var uiState: UIState = .main
    private var snapshot = LauncherService.Snapshot.empty
    private var filteredItems: [Candidate] = []
    private var allClipboardItems: [ClipboardItemSummary] = []
    private var clipboardRows: [ClipboardItemSummary] = []
    private var refreshTask: Task<Void, Never>?
    private var commandTask: Task<Void, Never>?
    private var activeCommandQuery: String?
    private var commandOutput: LauncherCommandOutput?
    private var commandStatus = ""
    private var commandGeneration = 0
    /// 每次 prepareForShow 递增；execute 的异步结果凭它丢弃过期 UI 回写
    /// （如 pass 解密期间用户已切到剪贴板模式或重开面板）。
    private var showGeneration = 0
    /// ⌥⌘⌫ 清空的两段确认标记；键入/重开面板即取消。
    private var pendingClearUnpinned = false
    /// Ctrl+J/Ctrl+M 会被 Cocoa 映射为 insertNewline。必须等对应 keyUp 仍由面板
    /// 消费后再收窗，否则 tmux extended-keys 会在终端留下 `[27;5;106~` 一类残片。
    private var pendingActivationKeyCode: UInt16?

    /// 收窗回调，由 LauncherController 注入。
    var onDismiss: (() -> Void)?
    /// 读 pass 字段时 gpg pinentry 可能弹窗抢 key，暂停「失焦即收窗」（不变量 5）。
    var setSuppressHideOnResignKey: ((Bool) -> Void)?

    private let searchContainer = NSView(frame: .zero)
    private let shadowLabel = NSTextField(labelWithString: "")
    private let searchField = LauncherSearchField(frame: .zero)
    private let tableView = NSTableView(frame: .zero)
    private let scrollView = NSScrollView(frame: .zero)
    private let statusLabel = NSTextField(labelWithString: "")

    init(service: LauncherService, clipboard: ClipboardHistory?) {
        self.service = service
        self.clipboard = clipboard
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) unused") }

    override func loadView() {
        view = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 720, height: 460))
        if let visual = view as? NSVisualEffectView {
            visual.material = .hudWindow
            visual.blendingMode = .behindWindow
            visual.state = .active
        }
        view.wantsLayer = true
        view.layer?.cornerRadius = 18
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = NSColor(calibratedWhite: 0.055, alpha: 0.78).cgColor
        setupViews()
    }

    // MARK: 数据

    /// 每次 show 前重置到目标模式并加载数据：主列表候选缓存立即可用、过期时后台刷新；
    /// 剪贴板模式同步读最近条目（本地 SQLite，小查询）。
    /// actor 顺序性保证快照不串号（旧实现的手写 loadGeneration 已删）。
    func prepareForShow(mode: LauncherMode = .main) {
        // 连开快关/切模式时旧加载任务先取消，避免其迟到的快照/状态文本覆盖新一轮界面。
        refreshTask?.cancel()
        resetCommand()
        pendingActivationKeyCode = nil
        showGeneration += 1
        searchField.stringValue = ""

        switch mode {
        case .clipboard:
            uiState = .clipboard
            pendingClearUnpinned = false
            searchField.placeholderString = "Search clipboard history..."
            allClipboardItems = clipboard?.summaries() ?? []
            statusLabel.stringValue = allClipboardItems.isEmpty
                ? "剪贴板历史为空"
                : "点击/回车粘贴 · ⌘1-9 直选 · ⌥P 置顶 · ⌥⌫ 删除 · ⌥⌘⌫ 清空"
            applyFilter("")
            return
        case .main:
            break
        }

        uiState = .main
        searchField.placeholderString = "Search apps, shortcuts, pass..."
        statusLabel.stringValue = snapshot.candidates.isEmpty ? "Loading candidates..." : ""
        applyFilter("")
        refreshTask = Task { [weak self] in
            guard let self else { return }
            let snapshot = await self.service.cachedSnapshot()
            guard !Task.isCancelled else { return }
            self.snapshot = snapshot
            self.statusLabel.stringValue = ""
            self.applyFilter(self.searchField.stringValue)
            if let fresh = await self.service.refreshIfStale() {
                guard !Task.isCancelled else { return }
                self.snapshot = fresh
                self.statusLabel.stringValue = fresh.candidates.isEmpty ? "No candidates found" : ""
                self.applyFilter(self.searchField.stringValue)
            }
        }
    }

    func focusSearchField() {
        let ok = view.window?.makeFirstResponder(searchField) ?? false
        if !ok {
            // 不变量 3 的告警：cell 编辑配置被破坏时这里最先报警。
            fputs("[launcher] makeFirstResponder(searchField) 失败——搜索框将无法输入\n", stderr)
        }
    }

    func cancelPendingCommand() {
        pendingActivationKeyCode = nil
        resetCommand()
    }

    private func applyFilter(_ query: String) {
        switch uiState {
        case .main:
            if let command = LauncherCommand.parse(query) {
                filteredItems = []
                updateCommand(command, rawQuery: query)
            } else {
                let hadCommand = activeCommandQuery != nil
                resetCommand()
                if hadCommand { statusLabel.stringValue = "" }
                filteredItems = Matcher.rank(snapshot.candidates, query: query, frecency: snapshot.frecency)
            }
        case .passFields(let passName, let fields):
            resetCommand()
            let items = fields.map {
                Candidate(kind: .pass, title: $0.title, subtitle: passName, value: $0.title, source: "pass-field", sourceID: $0.title)
            }
            filteredItems = Matcher.rank(items, query: query)
        case .clipboard:
            resetCommand()
            pendingClearUnpinned = false   // 任何键入/重载都取消清空确认
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            clipboardRows = trimmed.isEmpty
                ? allClipboardItems
                : allClipboardItems.filter { $0.preview.localizedCaseInsensitiveContains(trimmed) }
        }
        tableView.reloadData()
        selectFirstRow()
    }

    private func updateCommand(_ command: LauncherCommand, rawQuery: String) {
        if activeCommandQuery == rawQuery {
            statusLabel.stringValue = commandStatus
            return
        }

        commandTask?.cancel()
        commandGeneration += 1
        let generation = commandGeneration
        activeCommandQuery = rawQuery
        commandOutput = nil
        updateShadow(query: rawQuery, output: nil)

        switch command {
        case .calculate(let expression) where expression.isEmpty:
            setCommandStatus("用法：calc 1+2 · calc 100 USD to CNY")
            return
        case .translate(let text) where text.isEmpty:
            setCommandStatus("用法：translate what you want to do（英译中）")
            return
        default:
            break
        }

        if let output = LauncherCommandService.immediateOutput(for: command) {
            applyCommandOutput(output, query: rawQuery, generation: generation)
            return
        }

        let debounce: UInt64
        switch command {
        case .calculate:
            setCommandStatus("正在计算…")
            debounce = 120_000_000
        case .translate:
            setCommandStatus("正在翻译…")
            debounce = 350_000_000
        }

        commandTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: debounce)
                guard !Task.isCancelled, let self else { return }
                let output = try await self.service.resolve(command)
                guard !Task.isCancelled else { return }
                self.applyCommandOutput(output, query: rawQuery, generation: generation)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.commandGeneration == generation else { return }
                self.commandOutput = nil
                self.updateShadow(query: rawQuery, output: nil)
                self.setCommandStatus(error.localizedDescription)
            }
        }
    }

    private func applyCommandOutput(_ output: LauncherCommandOutput, query: String, generation: Int) {
        guard commandGeneration == generation, activeCommandQuery == query else { return }
        commandOutput = output
        updateShadow(query: query, output: output)
        setCommandStatus("↵ 复制结果")
    }

    private func setCommandStatus(_ status: String) {
        commandStatus = status
        statusLabel.stringValue = status
    }

    private func resetCommand() {
        commandTask?.cancel()
        commandTask = nil
        commandGeneration += 1
        activeCommandQuery = nil
        commandOutput = nil
        commandStatus = ""
        updateShadow(query: "", output: nil)
    }

    private func updateShadow(query: String, output: LauncherCommandOutput?) {
        guard let output else {
            shadowLabel.attributedStringValue = NSAttributedString(string: "")
            shadowLabel.isHidden = true
            return
        }
        let display = output.display
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        let font = NSFont.systemFont(ofSize: 26, weight: .regular)
        let text = NSMutableAttributedString(
            string: query,
            attributes: [.font: font, .foregroundColor: NSColor.clear]
        )
        text.append(NSAttributedString(
            string: " =\(display)",
            attributes: [
                .font: font,
                .foregroundColor: NSColor(calibratedWhite: 0.58, alpha: 1)
            ]
        ))
        shadowLabel.attributedStringValue = text
        shadowLabel.isHidden = false
    }

    /// 当前模式下的列表行数（clipboard 模式不复用 filteredItems，避免把历史塞进 Candidate 模型）。
    private var rowCount: Int {
        if case .clipboard = uiState { return clipboardRows.count }
        return filteredItems.count
    }

    // MARK: 执行

    @objc private func activateSelected() {
        if case .main = uiState,
           activeCommandQuery == searchField.stringValue,
           let commandOutput {
            service.copyCommandOutput(commandOutput)
            onDismiss?()
            return
        }

        let row = tableView.selectedRow
        guard row >= 0, row < rowCount else { return }

        switch uiState {
        case .main:
            execute(filteredItems[row])
        case .passFields(_, let fields):
            let item = filteredItems[row]
            guard let field = fields.first(where: { $0.title == item.title }) else { return }
            _ = service.performPassField(field)
            onDismiss?()
        case .clipboard:
            pasteRow(row)
        }
    }

    private func execute(_ candidate: Candidate) {
        let suppress = candidate.kind == .pass
        let generation = showGeneration
        if suppress {
            setSuppressHideOnResignKey?(true)
            statusLabel.stringValue = "Reading pass entry…"
        }
        Task { [weak self] in
            guard let self else { return }
            await self.service.recordUse(candidate)
            let outcome = await self.service.perform(candidate)
            if suppress { self.setSuppressHideOnResignKey?(false) }
            // 执行期间界面已被重开/切模式（如 gpg 解密时按了 ⇧⌘V）：丢弃过期结果，
            // 不再回写 uiState/状态文本，也不替用户收窗。
            guard self.showGeneration == generation else { return }
            self.handle(outcome)
        }
    }

    private func handle(_ outcome: ActionOutcome) {
        switch outcome {
        case .dismiss:
            onDismiss?()
        case .passFields(let passName, let fields):
            // pinentry 可能抢过 key，取回（nonactivating panel 无需 activate）。
            view.window?.makeKeyAndOrderFront(nil)
            view.window?.makeFirstResponder(searchField)
            uiState = .passFields(passName: passName, fields: fields)
            searchField.stringValue = ""
            searchField.placeholderString = "Choose field for \(passName)"
            statusLabel.stringValue = "Sensitive values are hidden; selecting a field copies it to clipboard."
            applyFilter("")
        case .failure(let message):
            statusLabel.stringValue = message
        }
    }

    // MARK: 视图搭建

    private func setupViews() {
        searchContainer.translatesAutoresizingMaskIntoConstraints = false
        searchContainer.wantsLayer = true
        searchContainer.layer?.cornerRadius = 14
        searchContainer.layer?.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 0.72).cgColor
        searchContainer.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.18).cgColor
        searchContainer.layer?.borderWidth = 1

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = "Search apps, shortcuts, pass..."
        searchField.font = NSFont.systemFont(ofSize: 26, weight: .regular)
        searchField.textColor = NSColor(calibratedWhite: 0.96, alpha: 1)
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))
        searchField.sendsSearchStringImmediately = true
        searchField.focusRingType = .none
        searchField.isBordered = false
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.cell?.sendsActionOnEndEditing = false
        searchField.handleKeyDown = { [weak self] event in
            self?.handleNavigationKey(event) ?? false
        }

        shadowLabel.translatesAutoresizingMaskIntoConstraints = false
        shadowLabel.font = NSFont.systemFont(ofSize: 26, weight: .regular)
        shadowLabel.lineBreakMode = .byClipping
        shadowLabel.isHidden = true

        searchContainer.addSubview(shadowLabel)
        searchContainer.addSubview(searchField)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.title = "Candidates"
        column.width = 680
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 52
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        // 单击（action）与双击（doubleAction）并存：AppKit 单击即发 action，不等双击判定。
        // 剪贴板模式单击即粘贴（Maccy 点击条目同款）；启动器模式仍需双击执行。
        tableView.action = #selector(tableClicked)
        tableView.doubleAction = #selector(activateSelected)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.intercellSpacing = NSSize(width: 0, height: 4)
        tableView.enclosingScrollView?.drawsBackground = false

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.textColor = NSColor(calibratedWhite: 0.72, alpha: 1)
        statusLabel.font = NSFont.systemFont(ofSize: 12)
        statusLabel.lineBreakMode = .byTruncatingTail

        view.addSubview(searchContainer)
        view.addSubview(scrollView)
        view.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            searchContainer.topAnchor.constraint(equalTo: view.topAnchor, constant: 22),
            searchContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22),
            searchContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -22),
            searchContainer.heightAnchor.constraint(equalToConstant: 64),

            searchField.leadingAnchor.constraint(equalTo: searchContainer.leadingAnchor, constant: 18),
            searchField.trailingAnchor.constraint(equalTo: searchContainer.trailingAnchor, constant: -18),
            searchField.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),
            searchField.heightAnchor.constraint(equalToConstant: 44),

            shadowLabel.leadingAnchor.constraint(equalTo: searchField.leadingAnchor),
            shadowLabel.trailingAnchor.constraint(equalTo: searchField.trailingAnchor),
            shadowLabel.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            shadowLabel.heightAnchor.constraint(equalTo: searchField.heightAnchor),

            scrollView.topAnchor.constraint(equalTo: searchContainer.bottomAnchor, constant: 14),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            scrollView.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -8),

            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            statusLabel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
            statusLabel.heightAnchor.constraint(equalToConstant: 18)
        ])
    }

    // MARK: 键盘

    @objc private func searchChanged(_ sender: NSSearchField) {
        applyFilter(sender.stringValue)
    }

    func controlTextDidChange(_ obj: Notification) {
        applyFilter(searchField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // NSSearchField 编辑期间走共享 field editor，方向键/回车/ESC 到不了
        // LauncherSearchField.keyDown，在这里拦截并路由到候选列表行为。
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(delta: 1)
            return true
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(delta: -1)
            return true
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)):
            moveSelection(delta: pageStep, wraps: false)
            return true
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)):
            moveSelection(delta: -pageStep, wraps: false)
            return true
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            activateSelected()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onDismiss?()
            return true
        default:
            return false
        }
    }

    override func keyDown(with event: NSEvent) {
        if handleNavigationKey(event) {
            return
        }
        super.keyDown(with: event)
    }

    /// 窗口 sendEvent 层的组合键（LauncherPanel.onKeyDown 注入），仅剪贴板模式生效。
    /// Option 组合键会被 field editor 当字符/编辑命令吃掉，必须在这里拦：
    /// ⌥P 置顶（Maccy 同款）、⌥⌫ 删除、⌥⌘⌫ 清空未置顶（两次确认）、⌘1–9 直选粘贴。
    func handlePanelChord(_ event: NSEvent) -> Bool {
        guard case .clipboard = uiState else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased()

        // Cocoa 把 Ctrl+J/Ctrl+M 映射为 insertNewline。这里先于 field editor 消费
        // keyDown，并保持面板打开到匹配的 keyUp；否则终端恢复焦点后，tmux
        // extended-keys 可能把按键打印成 `[27;5;106~` / `[27;5;109~`。
        if flags.contains(.control),
           !flags.contains(.command), !flags.contains(.option), !flags.contains(.shift),
           event.keyCode == 38 || event.keyCode == 46 {   // J / M
            pendingActivationKeyCode = event.keyCode
            return true
        }

        if event.keyCode == 51, flags.contains(.option) {   // 51 = Delete(⌫)
            if flags.contains(.command) {
                clearUnpinnedRequested()
            } else {
                deleteSelected()
            }
            return true
        }
        if chars == "p", flags.contains(.option), !flags.contains(.command) {
            togglePinSelected()
            return true
        }
        if flags.contains(.command), !flags.contains(.option),
           let chars, chars.count == 1, let digit = Int(chars), (1...9).contains(digit) {
            pasteRow(digit - 1)
            return true
        }
        return false
    }

    /// Ctrl+J/Ctrl+M 选择时延迟到 keyUp：消费完整按键对，再执行原动作。
    func handlePanelKeyUp(_ event: NSEvent) -> Bool {
        guard event.keyCode == pendingActivationKeyCode else { return false }
        pendingActivationKeyCode = nil
        activateSelected()
        return true
    }

    /// 重载剪贴板数据并尽量恢复选中：优先按 id 追踪（置顶/取消会挪位置），
    /// 其次按行号钳位（删除后选中停在原位，下一条顶上来）。
    private func reloadClipboard(selectID: Int64? = nil, fallbackRow: Int? = nil) {
        guard let clipboard else { return }
        allClipboardItems = clipboard.summaries()
        applyFilter(searchField.stringValue)
        var target: Int?
        if let selectID {
            target = clipboardRows.firstIndex { $0.id == selectID }
        }
        if target == nil, let fallbackRow, !clipboardRows.isEmpty {
            target = min(fallbackRow, clipboardRows.count - 1)
        }
        if let target {
            tableView.selectRowIndexes(IndexSet(integer: target), byExtendingSelection: false)
            tableView.scrollRowToVisible(target)
        }
    }

    private func togglePinSelected() {
        let row = tableView.selectedRow
        guard row >= 0, row < clipboardRows.count, let clipboard else { return }
        let item = clipboardRows[row]
        guard let pinned = clipboard.togglePin(id: item.id) else { return }
        reloadClipboard(selectID: item.id)
        statusLabel.stringValue = pinned ? "已置顶（不占容量配额、不过期）" : "已取消置顶"
    }

    private func deleteSelected() {
        let row = tableView.selectedRow
        guard row >= 0, row < clipboardRows.count, let clipboard else { return }
        clipboard.deleteItem(id: clipboardRows[row].id)
        reloadClipboard(fallbackRow: row)
        statusLabel.stringValue = clipboardRows.isEmpty ? "剪贴板历史为空" : "已删除"
    }

    private func clearUnpinnedRequested() {
        guard let clipboard else { return }
        guard pendingClearUnpinned else {
            pendingClearUnpinned = true
            statusLabel.stringValue = "再按一次 ⌥⌘⌫ 清空未置顶历史（置顶保留）"
            return
        }
        pendingClearUnpinned = false
        clipboard.clearUnpinned()
        reloadClipboard()
        statusLabel.stringValue = clipboardRows.isEmpty ? "已清空" : "已清空未置顶历史"
    }

    /// 表格单击：剪贴板模式下选中即自动粘贴；启动器模式单击只选中（双击才执行）。
    @objc private func tableClicked() {
        guard case .clipboard = uiState else { return }
        let row = tableView.clickedRow
        guard row >= 0 else { return }
        pasteRow(row)
    }

    private func pasteRow(_ index: Int) {
        guard index >= 0, index < clipboardRows.count else { return }
        let id = clipboardRows[index].id
        // 先收窗（豁免路径下前台 app 一直持有焦点；降级路径 hide() 归还前台），再粘贴。
        onDismiss?()
        Task { [clipboard] in await clipboard?.paste(id: id) }
    }

    private func handleNavigationKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: // Escape
            onDismiss?()
            return true
        case 36, 76: // Return / Enter
            activateSelected()
            return true
        case 125: // Down
            moveSelection(delta: 1)
            return true
        case 126: // Up
            moveSelection(delta: -1)
            return true
        case 121: // Page Down
            moveSelection(delta: pageStep, wraps: false)
            return true
        case 116: // Page Up
            moveSelection(delta: -pageStep, wraps: false)
            return true
        default:
            return false
        }
    }

    /// 单步（↑/↓，wraps=true）越界回绕：到底部 ↓ 回第一行、顶部 ↑ 落最后一行——
    /// 也因此不再需要「首次 ↑ 跳最后」的特殊态。翻页（PageUp/Down）钳位到边界。
    private func moveSelection(delta: Int, wraps: Bool = true) {
        guard rowCount > 0 else { return }

        let current = tableView.selectedRow >= 0 ? tableView.selectedRow : (delta > 0 ? -1 : rowCount)
        let next: Int
        if wraps {
            next = (current + delta + rowCount) % rowCount
        } else {
            next = max(0, min(rowCount - 1, current + delta))
        }

        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
    }

    /// 一页 ≈ 可视行数 - 1（留一行重叠保持上下文）。
    private var pageStep: Int {
        let rowHeight = tableView.rowHeight + tableView.intercellSpacing.height
        return max(1, Int(scrollView.contentView.bounds.height / rowHeight) - 1)
    }

    private func selectFirstRow() {
        guard rowCount > 0 else {
            tableView.deselectAll(nil)
            return
        }
        tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        tableView.scrollRowToVisible(0)
    }

    // MARK: 列表

    func numberOfRows(in tableView: NSTableView) -> Int {
        rowCount
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        AlfredRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rowCount else { return nil }
        if case .clipboard = uiState {
            let item = clipboardRows[row]
            let hint = row < 9 ? "⌘\(row + 1) · " : ""
            return makeCell(title: (item.pinned ? "📌 " : "") + item.preview,
                            subtitle: hint + Self.clipboardSubtitle(item))
        }
        let item = filteredItems[row]
        return makeCell(title: item.title, subtitle: item.subtitle)
    }

    private func makeCell(title titleText: String, subtitle subtitleText: String) -> NSView {
        let cell = NSTableCellView()
        cell.wantsLayer = true

        let title = NSTextField(labelWithString: titleText)
        title.translatesAutoresizingMaskIntoConstraints = false
        title.font = NSFont.systemFont(ofSize: 17, weight: .medium)
        title.textColor = NSColor(calibratedWhite: 0.96, alpha: 1)
        title.lineBreakMode = .byTruncatingTail

        let subtitle = NSTextField(labelWithString: subtitleText)
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        subtitle.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        subtitle.textColor = NSColor(calibratedWhite: 0.68, alpha: 1)
        subtitle.lineBreakMode = .byTruncatingTail

        cell.addSubview(title)
        cell.addSubview(subtitle)

        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 28),
            title.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -18),
            title.topAnchor.constraint(equalTo: cell.topAnchor, constant: 7),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            subtitle.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 3)
        ])
        return cell
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private static func clipboardSubtitle(_ item: ClipboardItemSummary) -> String {
        let kindLabel: String
        switch item.kind {
        case .text: kindLabel = "文本"
        case .image: kindLabel = "图片"
        case .file: kindLabel = "文件"
        }
        var parts = [relativeFormatter.localizedString(for: item.lastCopiedAt, relativeTo: Date()), kindLabel]
        if item.copyCount > 1 {
            parts.append("×\(item.copyCount)")
        }
        return parts.joined(separator: " · ")
    }
}
