import AppKit
import ApplicationServices
import ClipperCore

final class PreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// When not pinned, other windows may cover the bar; a click brings it back to the front
    /// (a non-activating panel is never raised by clicking on its own).
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, level == .normal { orderFrontRegardless() }
        super.sendEvent(event)
    }
}

/// Bottom-of-screen horizontal bar: [app icon] [meta line / one-line preview] ……… [保存][置顶][展开][⋯] (buttons pinned right)
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let capture = SelectionCaptureCoordinator()
    var state = SelectionState()
    var panel: PreviewPanel!
    var statusItem: NSStatusItem!
    // Bar views
    let iconView = NSImageView()
    let metaLabel = NSTextField(labelWithString: "")
    let previewLabel = NSTextField(labelWithString: "")
    let saveButton = PillButton()
    var expandButton: NSButton!
    var moreButton: NSButton!
    var detailScroll: NSScrollView!
    var textView = NSTextView()
    var expanded = false
    var pinButton: NSButton!
    var noteButton: NSButton!
    var noteWindow: NoteWindowController?
    var recordsWindow: RecordsWindowController?
    var pinned: Bool {
        get { UserDefaults.standard.object(forKey: "barPinned") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "barPinned") }
    }
    static let barHeight: CGFloat = 58, detailHeight: CGFloat = 190
    // State
    var saves = SaveLedger()
    var terminating = false
    var pausedBeforeTermination = false
    var saveFailureMessage: String?
    var metaResetWork: DispatchWorkItem?
    let disk = DispatchQueue(label: "clipper.disk", qos: .userInitiated)
    /// The most recent successful save and the file it went to, for "撤销".
    var lastSaved: (clip: ClipRecord, store: InboxFileStore)?
    /// Where each pending/failed save goes, frozen when Save is clicked (switching notebooks
    /// later, or retrying, never redirects it).
    var saveTargets = [UUID: InboxFileStore]()
    var undoing = false
    var historyWindow: HistoryWindowController?
    var settingsWindow: SettingsWindowController?

    /// Apps that may also receive a synthesized ⌘C when no usable Copy menu item is found.
    static let defaultKeyCopyApps = ["com.openai.codex", "com.openai.chat", "com.anthropic.claudefordesktop", "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "md.obsidian", "abnerworks.Typora", "com.tinyspeck.slackmacgap", "com.electron.lark", "com.apple.Terminal", "com.tencent.xinWeChat"]
    var lastTrusted = AXIsProcessTrusted()
    /// The single inbox file every saved clip is appended to.
    /// Default when the user has not chosen a file in Settings (e.g. a note inside an Obsidian vault).
    static var defaultInboxURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacSelectionClipper/划词摘录.md")
    }
    /// Notebooks to switch between; the current one is the inbox every save goes to.
    /// Stored as `notebooks` (list) and `inboxFilePath` (current, absent = default file).
    lazy var notebooks: NotebookList = {
        let custom = UserDefaults.standard.string(forKey: "inboxFilePath") ?? ""
        return NotebookList(paths: UserDefaults.standard.stringArray(forKey: "notebooks") ?? [], current: custom.isEmpty ? Self.defaultInboxURL.path : custom)
    }()
    var inboxURL: URL { URL(fileURLWithPath: notebooks.current) }
    var notebookName: String { notebooks.currentName }
    /// Where 新建笔记本 puts new notebook folders: chosen once, else the folder of the first notebook.
    var notebookRoot: URL {
        get {
            if let custom = UserDefaults.standard.string(forKey: "notebookRoot"), !custom.isEmpty { return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true) }
            return URL(fileURLWithPath: notebooks.paths.first ?? notebooks.current).deletingLastPathComponent()
        }
        set { UserDefaults.standard.set((newValue.path as NSString).abbreviatingWithTildeInPath, forKey: "notebookRoot") }
    }
    var inbox: InboxFileStore { InboxFileStore(fileURL: inboxURL) }
    // Legacy one-file-per-clip store, still used by the (hidden) history window.
    var store: MarkdownFileStore { MarkdownFileStore(root: storageURL) }
    var storageURL: URL {
        if let custom = UserDefaults.standard.string(forKey: "storagePath"), !custom.isEmpty { return URL(fileURLWithPath: custom) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacSelectionClipper/clips")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildPanel(); applyPinned(); buildMenu(); buildMainMenu()
        capture.ignored = Set(UserDefaults.standard.stringArray(forKey: "ignoredApps") ?? ["com.apple.keychainaccess", "com.1password.1password", "com.agilebits.onepassword7"])
        // Default ON for a narrow allowlist of apps whose selections AX often cannot read
        // (Electron/Chromium chat & editors). Turn off in Settings at any time.
        capture.compatibilityEnabled = UserDefaults.standard.object(forKey: "copyFallbackEnabled") as? Bool ?? true
        capture.compatibilityAllApps = UserDefaults.standard.object(forKey: "copyFallbackAllApps") as? Bool ?? true
        capture.compatibilityApps = Set(UserDefaults.standard.stringArray(forKey: "copyFallbackApps") ?? Self.defaultKeyCopyApps)
        capture.clipboard.onRecoveryChanged = { [weak self] exists in
            if exists { self?.showMeta("原剪贴板备份待处理 · 点 ⋯ 处理", tone: .warning, sticky: true) }
        }
        capture.excludedPoint = { point in NSApp.windows.contains { $0.isVisible && $0.frame.contains(point) } }
        capture.onActivity = { [weak self] in self?.renderMeta() }
        capture.onResult = { [weak self] request, result, ms in self?.receive(request, result, ms) }
        capture.onDiagnostic = { message in if UserDefaults.standard.bool(forKey: "diagnostics") { NSLog("mouse %@", message) } }
        capture.start(); panel.orderFrontRegardless(); panel.invalidateShadow()
        renderIdle(); refreshPermissions()
        // Development check of the records window without clicking menus (never passed in normal use).
        if ProcessInfo.processInfo.arguments.contains("--open-records") { DispatchQueue.main.async { self.showRecords() } }
        // Refresh permission status only, never scan foreground text on a timer.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refreshPermissions() }
    }

    // MARK: - Bar UI

    func buildPanel() {
        panel = PreviewPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: Self.barHeight), styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear; panel.isOpaque = false; panel.hasShadow = true
        panel.minSize = NSSize(width: 420, height: Self.barHeight)
        panel.maxSize = NSSize(width: 1600, height: Self.barHeight)
        panel.setFrameAutosaveName("ClipperBar")
        if !panel.setFrameUsingName("ClipperBar"), let screen = NSScreen.main {
            let vf = screen.visibleFrame
            panel.setFrame(NSRect(x: vf.midX - 320, y: vf.minY + 24, width: 640, height: Self.barHeight), display: false)
        }

        let background = BarBackground()
        background.material = .popover; background.blendingMode = .behindWindow; background.state = .active
        // Behind-window materials ignore layer masking, so clip the material with a
        // stretchable rounded mask image; otherwise square corners show behind the bar.
        background.maskImage = Self.roundedMask(radius: 14)
        background.wantsLayer = true; background.layer?.cornerRadius = 14
        background.layer?.borderWidth = 0.5; background.layer?.borderColor = NSColor.separatorColor.cgColor
        panel.contentView = background

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([iconView.widthAnchor.constraint(equalToConstant: 26), iconView.heightAnchor.constraint(equalToConstant: 26)])

        metaLabel.font = .systemFont(ofSize: 11, weight: .medium); metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail; metaLabel.maximumNumberOfLines = 1
        previewLabel.font = .systemFont(ofSize: 13); previewLabel.lineBreakMode = .byTruncatingTail; previewLabel.maximumNumberOfLines = 1
        [metaLabel, previewLabel].forEach { $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal); $0.cell?.truncatesLastVisibleLine = true }
        let texts = NSStackView(views: [metaLabel, previewLabel]); texts.orientation = .vertical; texts.alignment = .leading; texts.spacing = 2
        texts.setContentHuggingPriority(.defaultLow, for: .horizontal)

        saveButton.target = self; saveButton.action = #selector(save)
        saveButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([saveButton.widthAnchor.constraint(equalToConstant: PillButton.size.width), saveButton.heightAnchor.constraint(equalToConstant: PillButton.size.height)])
        expandButton = iconButton("chevron.up", "展开全文", #selector(toggleExpand))
        moreButton = iconButton("ellipsis.circle", "更多", #selector(showMore(_:)))
        pinButton = iconButton("pin.fill", "取消置顶", #selector(togglePin))
        noteButton = iconButton("square.and.pencil", "记灵感 · 贴截图", #selector(showNote))

        texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Icon + text hug the left edge; the buttons sit in the trailing gravity area so they
        // stay pinned to the right edge whatever the preview length or bar width.
        let row = NSStackView(); row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 10
        row.setViews([iconView, texts], in: .leading)
        row.setViews([saveButton, noteButton, pinButton, expandButton, moreButton], in: .trailing)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 10)
        row.setCustomSpacing(4, after: saveButton); row.setCustomSpacing(2, after: noteButton); row.setCustomSpacing(2, after: pinButton); row.setCustomSpacing(2, after: expandButton)

        textView.isEditable = false; textView.isSelectable = true; textView.font = .systemFont(ofSize: 13)
        textView.textContainerInset = NSSize(width: 8, height: 8); textView.drawsBackground = false
        textView.isRichText = false; textView.autoresizingMask = [.width]; textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        detailScroll = NSScrollView(); detailScroll.documentView = textView; detailScroll.hasVerticalScroller = true
        detailScroll.drawsBackground = false; detailScroll.borderType = .noBorder; detailScroll.isHidden = true
        let divider = NSBox(); divider.boxType = .separator; divider.isHidden = true; divider.identifier = .init("divider")

        let root = NSStackView(views: [detailScroll, divider, row]); root.orientation = .vertical; root.spacing = 0
        root.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        background.addSubview(root); root.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: background.leadingAnchor), root.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            root.topAnchor.constraint(equalTo: background.topAnchor), root.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            row.heightAnchor.constraint(equalToConstant: Self.barHeight), row.widthAnchor.constraint(equalTo: root.widthAnchor),
            detailScroll.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -16), divider.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24)
        ])
    }
    static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill(); NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill(); return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
    /// Pinned: floats above every window and joins full-screen spaces. Unpinned: an ordinary
    /// window level, so other windows can cover it; click the bar to raise it again.
    func applyPinned() {
        panel.level = pinned ? .floating : .normal
        panel.isFloatingPanel = pinned
        panel.collectionBehavior = pinned ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.canJoinAllSpaces]
        pinButton.image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: nil)
        pinButton.contentTintColor = pinned ? .controlAccentColor : .secondaryLabelColor
        pinButton.toolTip = pinned ? "已置顶 · 点击取消置顶" : "未置顶 · 点击置顶"
        panel.orderFrontRegardless()
    }
    @objc func togglePin() {
        pinned.toggle(); applyPinned()
        showMeta(pinned ? "已置顶：横条始终在最上层" : "已取消置顶：可被其他窗口遮挡，点横条可调回前面")
    }
    func iconButton(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!, target: self, action: action)
        b.isBordered = false; b.bezelStyle = .regularSquare; b.contentTintColor = .secondaryLabelColor; b.toolTip = tip
        b.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        b.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([b.widthAnchor.constraint(equalToConstant: 26), b.heightAnchor.constraint(equalToConstant: 26)])
        return b
    }
    @objc func toggleExpand() {
        expanded.toggle()
        let divider = (panel.contentView?.subviews.first as? NSStackView)?.arrangedSubviews.first { $0.identifier?.rawValue == "divider" }
        detailScroll.isHidden = !expanded; divider?.isHidden = !expanded
        expandButton.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.up", accessibilityDescription: nil)
        expandButton.toolTip = expanded ? "收起" : "展开全文"
        let height = Self.barHeight + (expanded ? Self.detailHeight : 0)
        var frame = panel.frame
        // Grow upward when the bar sits in the lower half of the screen, downward otherwise.
        let growUp = frame.midY < (panel.screen ?? NSScreen.main!).visibleFrame.midY
        if growUp { frame.size.height = height } else { frame.origin.y += frame.height - height; frame.size.height = height }
        panel.minSize.height = height; panel.maxSize.height = height
        panel.setFrame(frame, display: true, animate: true)
        panel.invalidateShadow()
    }

    enum Tone { case normal, success, warning }
    /// Temporary status in the meta line; reverts to the preview's meta after a few seconds.
    func showMeta(_ text: String, tone: Tone = .normal, sticky: Bool = false) {
        metaResetWork?.cancel()
        metaLabel.stringValue = text
        metaLabel.textColor = tone == .warning ? .systemOrange : tone == .success ? .systemGreen : .secondaryLabelColor
        guard !sticky else { return }
        let work = DispatchWorkItem { [weak self] in self?.renderMeta() }
        metaResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }
    func renderMeta() {
        metaResetWork?.cancel(); metaLabel.textColor = .secondaryLabelColor
        if !AXIsProcessTrusted() { metaLabel.stringValue = "需要辅助功能权限 · 点右侧「授权」"; metaLabel.textColor = .systemOrange; return }
        if capture.clipboard.recovery != nil { metaLabel.stringValue = "原剪贴板备份待处理 · 点 ⋯ 处理"; metaLabel.textColor = .systemOrange; return }
        if let failure = saveFailureMessage { metaLabel.stringValue = failure; metaLabel.textColor = .systemOrange; return }
        if capture.paused { metaLabel.stringValue = "已暂停自动划词"; return }
        guard let clip = state.preview else { metaLabel.stringValue = "划词摘录 · 存入「\(notebookName)」"; return }
        let time = clip.capturedAt.formatted(date: .omitted, time: .shortened)
        var meta = "\(clip.sourceApp) · \(time) · \(clip.text.count) 字"
        if clip.imageCount > 0 { meta += " · \(clip.imageCount) 张图" }
        if notebooks.paths.count > 1 { meta += " → \(notebookName)" }
        metaLabel.stringValue = meta
    }
    func renderIdle() {
        iconView.image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: nil); iconView.contentTintColor = .tertiaryLabelColor
        previewLabel.stringValue = "划选文字会显示在这里 · 截图或想法点右边 ✎ 记下来"; previewLabel.textColor = .tertiaryLabelColor
        previewLabel.toolTip = nil; textView.string = ""
        updateSaveButton(); renderMeta()
    }
    func renderPreview(_ clip: ClipRecord, method: String?) {
        iconView.contentTintColor = nil
        if clip.isNote { iconView.image = NSImage(systemSymbolName: "lightbulb", accessibilityDescription: nil); iconView.contentTintColor = .systemYellow }
        else if let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == clip.sourceBundleID }), let icon = app.icon { iconView.image = icon }
        else { iconView.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil) }
        var flat = clip.text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "  ")
        if clip.imageCount > 0 { flat += (flat.isEmpty ? "" : "  ") + "［图片 ×\(clip.imageCount)］" }
        previewLabel.stringValue = flat; previewLabel.textColor = .labelColor
        previewLabel.toolTip = clip.text.count > 1500 ? String(clip.text.prefix(1500)) + "…" : clip.text
        textView.string = clip.text
        updateSaveButton(); renderMeta()
        if let method, method != "AX" { showMeta("\(clip.sourceApp) · 通过\(method)读取", tone: .normal) }
    }
    func updateSaveButton() {
        if !AXIsProcessTrusted() {
            saveButton.label = "授权"; saveButton.symbol = "lock.open"; saveButton.fill = .systemOrange; saveButton.ink = .white
            saveButton.toolTip = "打开 系统设置 → 辅助功能"
            saveButton.action = #selector(requestPermission); saveButton.isEnabled = true; return
        }
        saveButton.action = #selector(save); saveButton.hoverLabel = nil; saveButton.hoverSymbol = nil
        let savedName = lastSaved.map { notebookName(of: $0.store) } ?? notebookName
        if let clip = state.preview, state.isSaved {
            saveButton.label = "已存"; saveButton.symbol = "checkmark"; saveButton.fill = .systemGreen.withAlphaComponent(0.2); saveButton.ink = .systemGreen
            saveButton.toolTip = "已存入「\(lastSaved?.clip.id == clip.id ? savedName : notebookName)」"; saveButton.isEnabled = true
            if lastSaved?.clip.id == clip.id, !undoing {
                // Hovering the green button offers to take the save back.
                saveButton.action = #selector(undoLastSave); saveButton.hoverLabel = "撤销"; saveButton.hoverSymbol = "arrow.uturn.backward"
                saveButton.toolTip = "已存入「\(savedName)」· 点击撤销（从文件里删掉这条）"
            }
        } else {
            saveButton.label = "保存"; saveButton.symbol = "plus"; saveButton.fill = .controlAccentColor; saveButton.ink = .white
            saveButton.toolTip = "存入「\(notebookName)」"
            saveButton.isEnabled = state.preview != nil && !(state.preview.map { saves.pending[$0.id] != nil } ?? false)
        }
    }

    // MARK: - Menus

    func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "text.badge.plus", accessibilityDescription: "Mac Selection Clipper")
        let menu = NSMenu(); menu.delegate = self
        statusItem.menu = menu
    }
    /// Accessory apps get no menu bar, but key equivalents still route through the main menu:
    /// without an Edit menu, ⌘C/⌘V/⌘A/⌘Z do nothing in the note and settings windows.
    func buildMainMenu() {
        let main = NSMenu(), editItem = NSMenuItem(), edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit; main.addItem(editItem); NSApp.mainMenu = main
    }
    /// Shared by the status-bar menu and the bar's ⋯ button; rebuilt on open so titles reflect state.
    func fillMenu(_ menu: NSMenu, includeQuit: Bool) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, symbol: String? = nil, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: ""); item.target = self
            if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            menu.addItem(item)
        }
        add("记灵感 / 贴截图…", #selector(showNote), symbol: "square.and.pencil")
        add("改 / 删以前的记录…", #selector(showRecords), symbol: "list.bullet.rectangle")
        addNotebookItems(to: menu)
        add("打开「\(notebookName)」", #selector(openInbox), symbol: "book")
        add("复制当前全文", #selector(copyPreview), symbol: "doc.on.doc", enabled: state.preview != nil)
        add("从剪贴板手动粘贴", #selector(manualPaste), symbol: "doc.on.clipboard")
        add("清空预览", #selector(clear), symbol: "xmark.circle", enabled: state.preview != nil)
        menu.addItem(.separator())
        if let (clip, _) = lastSaved {
            let flat = clip.text.split(whereSeparator: \.isNewline).joined(separator: " ")
            add("撤销保存：\(flat.count > 16 ? String(flat.prefix(16)) + "…" : flat)", #selector(undoLastSave), symbol: "arrow.uturn.backward", enabled: !undoing)
        }
        if !saves.failed.isEmpty { add("重试保存失败的 \(saves.failed.count) 条", #selector(retryFailedSaves), symbol: "arrow.clockwise") }
        if capture.clipboard.recovery != nil { add("处理原剪贴板备份…", #selector(handleClipboardRecovery), symbol: "exclamationmark.triangle") }
        add(capture.paused ? "恢复自动划词" : "暂停自动划词", #selector(togglePause), symbol: capture.paused ? "play.circle" : "pause.circle")
        add(pinned ? "取消置顶" : "置顶横条", #selector(togglePin), symbol: pinned ? "pin.slash" : "pin")
        add(panel.isVisible ? "隐藏横条" : "显示横条", #selector(togglePanel), symbol: "rectangle.bottomthird.inset.filled")
        add("测试读取当前选区", #selector(diagnoseSelection), symbol: "stethoscope")
        // add("查看历史", #selector(showHistory))  // 旧版一文件一条的历史；改为单文件 Inbox 后隐藏
        add("设置…", #selector(showSettings), symbol: "gearshape")
        if !AXIsProcessTrusted() { add("开启辅助功能权限…", #selector(requestPermission), symbol: "lock.open") }
        menu.addItem(.separator())
        let info = NSMenuItem(title: "\(capture.monitorStrategy) · 存入 \((inboxURL.path as NSString).abbreviatingWithTildeInPath)", action: nil, keyEquivalent: ""); info.isEnabled = false
        menu.addItem(info)
        if includeQuit { add("退出 Selection Clipper", #selector(quit), symbol: "power") }
    }
    /// "存到笔记本" section: one click switches; the list stays short, so it is inline, not a submenu.
    func addNotebookItems(to menu: NSMenu) {
        menu.addItem(.separator())
        let header = NSMenuItem(title: "存到笔记本", action: nil, keyEquivalent: ""); header.isEnabled = false
        menu.addItem(header)
        for path in notebooks.paths {
            let item = NSMenuItem(title: notebooks.displayName(path), action: #selector(pickNotebook(_:)), keyEquivalent: ""); item.target = self
            item.representedObject = path; item.state = path == notebooks.current ? .on : .off; item.indentationLevel = 1
            item.toolTip = (path as NSString).abbreviatingWithTildeInPath
            menu.addItem(item)
        }
        let create = NSMenuItem(title: "新建笔记本…", action: #selector(createNotebookAction), keyEquivalent: ""); create.target = self; create.indentationLevel = 1
        create.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
        menu.addItem(create)
        let manage = NSMenuItem(title: "管理笔记本", action: nil, keyEquivalent: ""); manage.indentationLevel = 1
        let sub = NSMenu()
        for (title, action) in [("添加已有的 Markdown 文件…", #selector(addExistingNotebook)), ("在访达中显示「\(notebookName)」", #selector(revealNotebook))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; sub.addItem(item)
        }
        let remove = NSMenuItem(title: "从列表移除「\(notebookName)」（不删文件）", action: notebooks.paths.count > 1 ? #selector(removeCurrentNotebook) : nil, keyEquivalent: ""); remove.target = self
        sub.addItem(remove)
        manage.submenu = sub; menu.addItem(manage)
        menu.addItem(.separator())
    }
    func menuNeedsUpdate(_ menu: NSMenu) { fillMenu(menu, includeQuit: true) }
    @objc func showMore(_ sender: NSButton) {
        let menu = NSMenu(); fillMenu(menu, includeQuit: true)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    // MARK: - Capture results

    func refreshPermissions() {
        let trusted = AXIsProcessTrusted()
        // Taps installed before the grant never start delivering events: reinstall on grant.
        if trusted && !lastTrusted && !capture.paused { capture.stop(); capture.start(); showMeta("已获得辅助功能权限，可以开始划词", tone: .success) }
        lastTrusted = trusted
        if trusted != (saveButton.action == #selector(save)) { updateSaveButton(); renderMeta() }
    }
    @objc func requestPermission() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(url) }
    }
    func receive(_ request: CaptureRequest, _ result: AXReadResult, _ ms: Double) {
        if let text = result.selectedText {
            let previousID = state.preview?.id
            let clip = ClipRecord(capturedAt: request.capturedAt, sourceApp: request.appName, sourceBundleID: request.bundleID, sourceTitle: request.sourceTitle, sourceURL: request.sourceURL, text: text)
            state.accept(clip, sequence: state.beginCapture())
            if state.preview?.id != previousID, let preview = state.preview { renderPreview(preview, method: result.method) }
        } else if request.trigger != "鼠标" {
            showMeta(result.label, tone: .warning) // explicit test: always explain
        } else {
            switch result {
            // Ordinary drags (windows, scrollbars, canvases) end here in every app: stay quiet.
            case .empty, .changedApp, .unsupported, .timeout: break
            case .terminalMouseReporting, .clipboardIssue, .denied, .tooLong, .complexSelection: showMeta(result.label, tone: .warning)
            case .secure: showMeta(result.label)
            default: break
            }
        }
        if UserDefaults.standard.bool(forKey: "diagnostics") {
            NSLog("capture bundle=%@ result=%@ latency_ms=%.1f", request.bundleID, result.label, ms)
        }
    }
    @objc func diagnoseSelection() { showMeta("正在读取前台应用的选区…"); capture.diagnoseCurrentSelection() }
    @objc func handleClipboardRecovery() {
        let alert = NSAlert(); alert.messageText = "如何处理原剪贴板备份？"
        alert.informativeText = "恢复会替换你当前的剪贴板内容；放弃备份会保留当前内容。备份只在内存中，退出后不保留。"
        alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "恢复原剪贴板"); alert.addButton(withTitle: "放弃备份")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertSecondButtonReturn: showMeta(capture.clipboard.restoreByUser() ? "原剪贴板已恢复" : "恢复失败，备份仍在内存中", tone: .warning)
        case .alertThirdButtonReturn: capture.clipboard.discardRecoveryByUser(); renderMeta()
        default: break
        }
    }

    // MARK: - Save

    @objc func save() {
        guard let clip = state.preview, !state.isSaved else { return }
        persist(clip)
    }
    /// Takes back the most recent successful save (even if a newer selection is showing).
    @objc func undoLastSave() {
        guard let (clip, store) = lastSaved, !undoing else { return }
        undoing = true; updateSaveButton(); showMeta("正在撤销…", sticky: true)
        disk.async { [weak self] in
            let result = Result { try store.remove(clip) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.undoing = false
                switch result {
                case .success(.removed), .success(.notFound):
                    if self.lastSaved?.clip.id == clip.id { self.lastSaved = nil }
                    self.state.markUnsaved(clip.id); self.updateSaveButton()
                    if case .success(.removed) = result { self.showMeta("已撤销：从「\(self.notebookName(of: store))」删掉了这条", tone: .success) }
                    else { self.showMeta("文件里已经没有这条了", tone: .normal) }
                case .success(.modified):
                    self.updateSaveButton(); self.showMeta("这条在文件里已被改动，没有删除，请手动处理", tone: .warning)
                case .failure(let error):
                    self.updateSaveButton(); self.showMeta("撤销失败（\(error.localizedDescription)）", tone: .warning)
                }
            }
        }
    }
    @objc func showNote() {
        if noteWindow == nil { noteWindow = NoteWindowController(owner: self) }
        noteWindow?.show(near: panel.frame, excerpt: state.preview)
    }
    @objc func showRecords() {
        if recordsWindow == nil { recordsWindow = RecordsWindowController(owner: self) }
        recordsWindow?.show(near: panel.frame)
    }
    /// After a record was rewritten or deleted in the records window: an undo of it would no longer
    /// match, and a deleted one shown on the bar can be saved again.
    func recordEdited(_ id: UUID, deleted: Bool) {
        if lastSaved?.clip.id == id { lastSaved = nil }
        if deleted, state.preview?.id == id { state.markUnsaved(id) }
        updateSaveButton(); renderMeta()
    }
    /// A typed note is saved like a selection: it becomes the bar's preview (so 已存 → 撤销 works) and is appended.
    func saveNote(_ clip: ClipRecord) {
        capture.invalidate(); state.setManualPreview(clip); renderPreview(clip, method: nil)
        persist(clip)
    }
    @objc func retryFailedSaves() {
        for clip in Array(saves.failed.values) { persist(clip) }
    }
    func persist(_ clip: ClipRecord) {
        guard !terminating, saves.begin(clip) else { return }
        if state.preview?.id == clip.id { saveButton.isEnabled = false; showMeta("正在保存…", sticky: true) }
        let target = saveTargets[clip.id] ?? inbox
        saveTargets[clip.id] = target
        disk.async { [weak self] in
            let result = Result { try target.append(clip) }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success: self.saves.finish(clip.id, succeeded: true)
                case .failure: self.saves.finish(clip.id, succeeded: false)
                }
                if case .failure(let error) = result { self.saveFailureMessage = "\(self.saves.failed.count) 条保存失败（\(error.localizedDescription)）· 点 ⋯ 重试" }
                else if self.saves.failed.isEmpty { self.saveFailureMessage = nil }
                if case .success = result { self.lastSaved = (clip, target); self.saveTargets[clip.id] = nil }
                if self.state.preview?.id == clip.id, case .success = result { self.state.markSaved(clip.id) }
                self.updateSaveButton()
                if case .success = result { self.showMeta("✓ 已存入「\(self.notebookName(of: target))」", tone: .success) } else { self.renderMeta() }
            }
        }
    }

    // MARK: - Actions

    @objc func clear() { capture.invalidate(); state.clear(); renderIdle() }
    @objc func copyPreview() {
        guard let text = state.preview?.text else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        showMeta("已复制全文", tone: .success)
    }
    @objc func togglePause() {
        capture.paused.toggle(); state.setPaused(capture.paused)
        statusItem.button?.image = NSImage(systemSymbolName: capture.paused ? "pause.circle" : "text.badge.plus", accessibilityDescription: "Selection Clipper")
        panel.alphaValue = capture.paused ? 0.6 : 1
        renderMeta()
    }
    @objc func togglePanel() { if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() } }
    @objc func manualPaste() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { showMeta("剪贴板没有纯文本", tone: .warning); return }
        guard text.count <= 100_000 else { showMeta("文本超过 100,000 字符，请分段粘贴", tone: .warning); return }
        capture.invalidate()
        let clip = ClipRecord(sourceApp: "手动粘贴", sourceBundleID: "manual", text: text)
        state.setManualPreview(clip); renderPreview(clip, method: nil)
    }
    @objc func openInbox() { openNotebookFile(inbox) }
    func openNotebookFile(_ store: InboxFileStore) {
        let url = store.fileURL
        do { try store.ensureFile() } catch { showMeta("无法创建摘录文件：\(error.localizedDescription)", tone: .warning); return }
        var components = URLComponents(); components.scheme = "obsidian"; components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: url.path)]
        if let obsidian = components.url, NSWorkspace.shared.urlForApplication(toOpen: obsidian) != nil, Self.isInsideObsidianVault(url) {
            NSWorkspace.shared.open(obsidian)
        } else {
            NSWorkspace.shared.open(url)
        }
    }
    /// True when some parent folder contains `.obsidian` (the vault marker).
    static func isInsideObsidianVault(_ file: URL) -> Bool {
        var dir = file.deletingLastPathComponent()
        while dir.path != "/" {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".obsidian").path) { return true }
            dir = dir.deletingLastPathComponent()
        }
        return false
    }
    // MARK: - Notebooks

    func saveNotebooks() {
        UserDefaults.standard.set(notebooks.paths.map { ($0 as NSString).abbreviatingWithTildeInPath }, forKey: "notebooks")
        if notebooks.current == NotebookList.standardize(Self.defaultInboxURL.path) { UserDefaults.standard.removeObject(forKey: "inboxFilePath") }
        else { UserDefaults.standard.set((notebooks.current as NSString).abbreviatingWithTildeInPath, forKey: "inboxFilePath") }
    }
    func notebooksChanged(_ message: String?) {
        saveNotebooks(); updateSaveButton(); renderMeta()
        noteWindow?.refreshNotebooks(); settingsWindow?.notebookChanged()
        if let message { showMeta(message, tone: .success) }
    }
    /// Switches the notebook every later save goes to (adds it to the list if new).
    func selectNotebook(_ path: String) {
        notebooks.select(path); notebooksChanged("之后的摘录存入「\(notebookName)」")
    }
    func notebookName(of store: InboxFileStore) -> String {
        let path = NotebookList.standardize(store.fileURL.path)
        return notebooks.paths.contains(path) ? notebooks.displayName(path) : store.title
    }
    @objc func pickNotebook(_ sender: NSMenuItem) { if let path = sender.representedObject as? String { selectNotebook(path) } }
    @objc func createNotebookAction() { createNotebook() }
    /// Asks for a name, creates `<root>/<name>/<name>.md` and switches to it.
    @discardableResult func createNotebook() -> Bool {
        let picker = NotebookLocationPicker(root: notebookRoot)
        let alert = NSAlert(); alert.messageText = "新建笔记本"
        alert.informativeText = "会新建一个同名文件夹，里面是这个笔记本的 Markdown 文件，截图存在它旁边的「名称-images」文件夹。之后的摘录和灵感都存到这里，随时可以切回来。"
        alert.accessoryView = picker.view
        alert.addButton(withTitle: "新建并切换"); alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = picker.name
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        guard let name = NotebookList.sanitizedName(picker.name.stringValue) else { showMeta("笔记本名称不能为空", tone: .warning); return false }
        notebookRoot = picker.root
        let file = NotebookList.newNotebookFile(root: picker.root, name: name)
        let existed = FileManager.default.fileExists(atPath: file.path)
        do { try InboxFileStore(fileURL: file).ensureFile() } catch { showMeta("无法新建笔记本：\(error.localizedDescription)", tone: .warning); return false }
        notebooks.select(file.path)
        notebooksChanged(existed ? "「\(notebookName)」已存在，已切换过去" : "已新建并切换到「\(notebookName)」")
        return true
    }
    @objc func addExistingNotebook() {
        let picker = NSOpenPanel(); picker.canChooseFiles = true; picker.canChooseDirectories = false; picker.allowsMultipleSelection = false
        picker.allowedContentTypes = [.init(filenameExtension: "md")!]; picker.prompt = "加入并切换"
        picker.directoryURL = notebookRoot
        NSApp.activate(ignoringOtherApps: true)
        guard picker.runModal() == .OK, let url = picker.url else { return }
        selectNotebook(url.path)
    }
    @objc func revealNotebook() {
        if FileManager.default.fileExists(atPath: inboxURL.path) { NSWorkspace.shared.activateFileViewerSelecting([inboxURL]) }
        else { NSWorkspace.shared.open(inboxURL.deletingLastPathComponent()) }
    }
    @objc func removeCurrentNotebook() {
        let name = notebookName, path = notebooks.current
        let alert = NSAlert(); alert.messageText = "从列表移除「\(name)」？"
        alert.informativeText = "只是不再出现在切换列表里，文件和图片都保留在原处，之后可以用「添加已有的 Markdown 文件」加回来。"
        alert.addButton(withTitle: "移除"); alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, notebooks.remove(path) else { return }
        notebooksChanged("已移除「\(name)」，现在存入「\(notebookName)」")
    }

    @objc func showHistory() { if historyWindow == nil { historyWindow = HistoryWindowController(owner: self) }; historyWindow?.show() }
    @objc func showSettings() { if settingsWindow == nil { settingsWindow = SettingsWindowController(owner: self) }; settingsWindow?.show() }
    @objc func openFolder() { openInbox() }
    @objc func quit() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        if capture.clipboard.isBusy { showMeta("正在完成剪贴板保护，请稍后退出。", tone: .warning); return .terminateCancel }
        if capture.clipboard.recovery != nil { handleClipboardRecovery(); if capture.clipboard.recovery != nil { return .terminateCancel } }
        if !saves.pending.isEmpty {
            terminating = true; pausedBeforeTermination = capture.paused; capture.paused = true
            showMeta("正在完成已确认的保存，再退出…", sticky: true)
            disk.async { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { sender.reply(toApplicationShouldTerminate: true); return }
                    let success = self.saves.failed.isEmpty
                    if !success {
                        self.terminating = false; self.capture.paused = self.pausedBeforeTermination
                        self.panel.orderFrontRegardless(); self.showMeta("保存失败，已取消退出；请重试或再次退出选择放弃。", tone: .warning, sticky: true)
                    }
                    sender.reply(toApplicationShouldTerminate: success)
                }
            }
            return .terminateLater
        }
        if !saves.failed.isEmpty {
            let alert = NSAlert(); alert.messageText = "仍有 \(saves.failed.count) 条保存失败的摘录"
            alert.informativeText = "失败摘录只保留在内存中。退出会丢弃它们；可取消后重试保存。"
            alert.addButton(withTitle: "取消并重试"); alert.addButton(withTitle: "放弃失败摘录并退出")
            NSApp.activate(ignoringOtherApps: true)
            return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
        }
        return .terminateNow
    }
}

/// Name field + "位置…" for the 新建笔记本 alert.
final class NotebookLocationPicker: NSObject {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 58))
    let name = NSTextField(frame: NSRect(x: 0, y: 32, width: 320, height: 24))
    private let location = NSTextField(labelWithString: "")
    private(set) var root: URL
    init(root: URL) {
        self.root = root
        super.init()
        name.placeholderString = "名称，比如：视频学习"
        location.frame = NSRect(x: 0, y: 4, width: 252, height: 18); location.font = .systemFont(ofSize: 11)
        location.textColor = .secondaryLabelColor; location.lineBreakMode = .byTruncatingMiddle
        let choose = NSButton(title: "位置…", target: self, action: #selector(chooseRoot)); choose.controlSize = .small
        choose.frame = NSRect(x: 256, y: 0, width: 64, height: 24)
        [name, location, choose].forEach(view.addSubview)
        renderLocation()
    }
    private func renderLocation() {
        location.stringValue = "建在：\((root.path as NSString).abbreviatingWithTildeInPath)/"
        location.toolTip = root.path
    }
    @objc private func chooseRoot() {
        let picker = NSOpenPanel(); picker.canChooseDirectories = true; picker.canChooseFiles = false; picker.canCreateDirectories = true
        picker.directoryURL = root; picker.prompt = "建在这里"; picker.message = "新笔记本的文件夹会建在这个位置下面"
        if picker.runModal() == .OK, let url = picker.url { root = url; renderLocation() }
    }
}
