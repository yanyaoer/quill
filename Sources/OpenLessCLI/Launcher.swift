import AppKit

// MARK: - Launcher UI（迁移自 WayLauncher）
// 原版是「热键启动进程、用完 NSApp.terminate」的独立 app；整合进常驻菜单栏 app 后
// 改为 show/hide 模型：全局热键 toggle，执行/ESC/失焦都只收窗口，绝不退进程。
// 关窗时把激活权还给唤起前的 app（accessory app 关掉 key window 焦点会悬空）。

enum LauncherState {
    case main
    case passFields(passName: String, fields: [PassField])
}

final class LauncherWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class LauncherSearchFieldCell: NSSearchFieldCell {
    override func searchButtonRect(forBounds rect: NSRect) -> NSRect { .zero }
    override func cancelButtonRect(forBounds rect: NSRect) -> NSRect { .zero }
    override func searchTextRect(forBounds rect: NSRect) -> NSRect { rect }
}

final class LauncherSearchField: NSSearchField {
    var handleKeyDown: ((NSEvent) -> Bool)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cell = LauncherSearchFieldCell(textCell: "")
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        cell = LauncherSearchFieldCell(textCell: "")
    }

    override func keyDown(with event: NSEvent) {
        if handleKeyDown?(event) == true {
            return
        }
        super.keyDown(with: event)
    }
}

final class AlfredRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let rect = bounds.insetBy(dx: 8, dy: 3)
        let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
        NSColor(calibratedRed: 0.18, green: 0.45, blue: 0.85, alpha: 0.82).setFill()
        path.fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()
    }
}

final class LauncherViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let provider = CandidateProvider()
    private var state: LauncherState = .main
    private var mainItems: [LauncherItem] = []
    private var filteredItems: [LauncherItem] = []
    private var candidateNavigationActive = false
    /// 递增代号让上一次 show 的后台刷新结果不覆盖新一轮（常驻复用，异步回调可能跨 show 到达）。
    private var loadGeneration = 0

    /// 收窗回调（restoreFocus: 是否把激活权还给唤起前的 app），由 LauncherController 注入。
    var onDismiss: ((_ restoreFocus: Bool) -> Void)?
    /// 读 pass 字段时 gpg pinentry 可能弹窗抢 key，暂停「失焦即收窗」。
    var setSuppressHideOnResignKey: ((Bool) -> Void)?

    private let searchContainer = NSView(frame: .zero)
    private let searchField = LauncherSearchField(frame: .zero)
    private let tableView = NSTableView(frame: .zero)
    private let scrollView = NSScrollView(frame: .zero)
    private let statusLabel = NSTextField(labelWithString: "")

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

    /// 每次 show 前重置到主列表并重新加载候选（缓存立即可用，过期时后台刷新）。
    func prepareForShow() {
        state = .main
        searchField.stringValue = ""
        searchField.placeholderString = "Search apps, shortcuts, pass..."
        statusLabel.stringValue = mainItems.isEmpty ? "Loading candidates..." : ""
        applyFilter("")
        loadCandidatesAsync()
    }

    func focusSearchField() {
        view.window?.makeFirstResponder(searchField)
    }

    private func loadCandidatesAsync() {
        loadGeneration += 1
        let generation = loadGeneration
        let provider = provider
        DispatchQueue.global(qos: .userInitiated).async {
            let cachedItems = provider.loadCachedCandidates()
            if !cachedItems.isEmpty {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.mainItems = cachedItems
                    self.statusLabel.stringValue = ""
                    self.applyFilter(self.searchField.stringValue)
                }
            }

            guard provider.shouldRefresh(cachedItems: cachedItems) else { return }
            let refreshedItems = provider.refreshCandidates()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.mainItems = refreshedItems
                self.statusLabel.stringValue = refreshedItems.isEmpty ? "No candidates found" : ""
                self.applyFilter(self.searchField.stringValue)
            }
        }
    }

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
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            activateSelected()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onDismiss?(true)
            return true
        default:
            return false
        }
    }

    private func applyFilter(_ query: String) {
        candidateNavigationActive = false
        switch state {
        case .main:
            filteredItems = filter(items: mainItems, query: query)
        case .passFields(let passName, let fields):
            let items = fields.map { LauncherItem(title: $0.title, subtitle: passName, kind: .pass, value: $0.title) }
            filteredItems = filter(items: items, query: query)
        }
        tableView.reloadData()
        selectFirstRow()
    }

    private func filter(items: [LauncherItem], query: String) -> [LauncherItem] {
        let tokens = query.lowercased().split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return items }
        return items.filter { item in
            tokens.allSatisfy { item.searchText.contains($0) }
        }
    }

    private func selectFirstRow() {
        guard !filteredItems.isEmpty else {
            tableView.deselectAll(nil)
            return
        }
        tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        tableView.scrollRowToVisible(0)
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredItems.count
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        AlfredRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < filteredItems.count else { return nil }
        let item = filteredItems[row]
        let cell = NSTableCellView()
        cell.wantsLayer = true

        let title = NSTextField(labelWithString: item.title)
        title.translatesAutoresizingMaskIntoConstraints = false
        title.font = NSFont.systemFont(ofSize: 17, weight: .medium)
        title.textColor = NSColor(calibratedWhite: 0.96, alpha: 1)
        title.lineBreakMode = .byTruncatingTail

        let subtitle = NSTextField(labelWithString: item.subtitle)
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

    override func keyDown(with event: NSEvent) {
        if handleNavigationKey(event) {
            return
        }
        super.keyDown(with: event)
    }

    private func handleNavigationKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: // Escape
            onDismiss?(true)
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
        default:
            return false
        }
    }

    private func moveSelection(delta: Int) {
        guard !filteredItems.isEmpty else { return }

        let next: Int
        if !candidateNavigationActive {
            // 第一次按方向键视作离开输入框：↓ 落到第一个候选，↑ 落到最后一个。
            next = delta > 0 ? 0 : filteredItems.count - 1
            candidateNavigationActive = true
        } else {
            let current = tableView.selectedRow >= 0 ? tableView.selectedRow : (delta > 0 ? -1 : filteredItems.count)
            next = max(0, min(filteredItems.count - 1, current + delta))
        }

        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
    }

    @objc private func activateSelected() {
        let row = tableView.selectedRow
        guard row >= 0, row < filteredItems.count else { return }
        let item = filteredItems[row]

        switch state {
        case .main:
            activateMainItem(item)
        case .passFields(_, let fields):
            guard let field = fields.first(where: { $0.title == item.title }) else { return }
            copyToClipboard(field.value)
            onDismiss?(true)
        }
    }

    private func activateMainItem(_ item: LauncherItem) {
        switch item.kind {
        case .app:
            AppCatalog.launchApp(named: item.value) { [weak self] success in
                if success {
                    // 新 app 自己激活，不用还焦点。
                    self?.onDismiss?(false)
                } else {
                    self?.showStatus("Unable to open \(item.title)")
                }
            }
        case .special:
            launchChromeDebug()
        case .shortcut:
            ShortcutsModule.runShortcut(named: item.value) { [weak self] success in
                if success {
                    self?.onDismiss?(false)
                } else {
                    self?.showStatus("Unable to run shortcut \(item.title)")
                }
            }
        case .pass:
            showPassFields(for: item.value)
        case .shell:
            runShellCommand(item.value)
        }
    }

    private func launchChromeDebug() {
        let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        guard FileManager.default.isExecutableFile(atPath: chrome) else {
            showStatus("Google Chrome executable not found")
            return
        }
        doAsyncAndDismiss {
            try LauncherShell.run(chrome, ["--remote-debugging-port=9222", "--variations-override-country=us"], wait: false)
        }
    }

    private func runShellCommand(_ command: String) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(home)/bin:\(env["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")"
        doAsyncAndDismiss {
            try LauncherShell.run("/bin/zsh", ["-lc", command], environment: env, wait: false)
        }
    }

    private func doAsyncAndDismiss(_ work: @escaping () throws -> Void) {
        do {
            try work()
            onDismiss?(false)
        } catch {
            showStatus("Failed: \(error.localizedDescription)")
        }
    }

    private func showPassFields(for passName: String) {
        let fields = loadPassFields(passName: passName)
        reactivateLauncherWindow()
        guard let fields, !fields.isEmpty else {
            showStatus("No readable pass fields for \(passName)")
            return
        }
        state = .passFields(passName: passName, fields: fields)
        searchField.stringValue = ""
        searchField.placeholderString = "Choose field for \(passName)"
        statusLabel.stringValue = "Sensitive values are hidden; selecting a field copies it to clipboard."
        applyFilter("")
    }

    private func reactivateLauncherWindow() {
        view.window?.makeKeyAndOrderFront(nil)
        view.window?.makeFirstResponder(searchField)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func loadPassFields(passName: String) -> [PassField]? {
        // gpg pinentry 弹窗会让 launcher 短暂失焦，期间不能触发「失焦收窗」。
        setSuppressHideOnResignKey?(true)
        defer { setSuppressHideOnResignKey?(false) }
        return PasswordStoreModule.fields(for: passName)
    }

    private func copyToClipboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }

    private func showStatus(_ message: String) {
        statusLabel.stringValue = message
    }
}

/// 持有 launcher 窗口，提供 toggle/show/hide。全局热键（Hotkey.swift 吞掉 ⌘Space 后回调）
/// 与菜单项都走 toggle()。
@MainActor
final class LauncherController: NSObject, NSWindowDelegate {
    private let window: LauncherWindow
    private let controller: LauncherViewController
    /// 唤起前的前台 app：收窗时把激活权还回去（accessory app 关 key window 后焦点悬空）。
    private var previousApp: NSRunningApplication?
    private var suppressHideOnResignKey = false

    override init() {
        controller = LauncherViewController()
        window = LauncherWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 460),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        super.init()
        window.delegate = self
        controller.onDismiss = { [weak self] restoreFocus in
            self?.hide(restoreFocus: restoreFocus)
        }
        controller.setSuppressHideOnResignKey = { [weak self] suppress in
            self?.suppressHideOnResignKey = suppress
        }
    }

    func toggle() {
        if window.isVisible {
            hide(restoreFocus: true)
        } else {
            show()
        }
    }

    func show() {
        previousApp = NSWorkspace.shared.frontmostApplication
        controller.prepareForShow()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        controller.focusSearchField()
    }

    func hide(restoreFocus: Bool) {
        guard window.isVisible else { return }
        window.orderOut(nil)
        if restoreFocus {
            previousApp?.activate()
        }
        previousApp = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        // 用户点了别处：直接收窗，不抢回焦点。
        guard !suppressHideOnResignKey else { return }
        hide(restoreFocus: false)
    }
}
