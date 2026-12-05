import AppKit
import ClipperCore

/// Two-line row: heading (time · app · images) and the first line of the record.
private final class RecordCell: NSTableCellView {
    let title = NSTextField(labelWithString: ""), subtitle = NSTextField(labelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 11); title.textColor = .secondaryLabelColor
        subtitle.font = .systemFont(ofSize: 13)
        for label in [title, subtitle] {
            label.lineBreakMode = .byTruncatingTail; label.translatesAutoresizingMaskIntoConstraints = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal); addSubview(label)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: topAnchor, constant: 4), title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), title.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2), subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor), subtitle.trailingAnchor.constraint(equalTo: title.trailingAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// "改 / 删以前的记录": lists the records of a notebook (newest first, read from the file itself) and
/// lets the user rewrite or delete one. A change is written only if that record is still exactly as
/// it was read; nothing else in the file is touched. File work runs on the app's disk queue.
final class RecordsWindowController: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate {
    private weak var owner: AppDelegate?
    let window: NSPanel
    private let table = NSTableView()
    private let notebookPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let countLabel = NSTextField(labelWithString: "")
    private let headingLabel = NSTextField(labelWithString: "")
    private let sourceLabel = NSTextField(wrappingLabelWithString: "")
    private let textView = NSTextView()
    private let status = NSTextField(labelWithString: "")
    private var saveButton: NSButton!, deleteButton: NSButton!, revertButton: NSButton!
    private var store: InboxFileStore?
    private var entries = [InboxEntry]()   // newest first
    private var selected: InboxEntry?
    private var previousApp: NSRunningApplication?
    private var dirty: Bool { selected.map { textView.string != $0.body } ?? false }

    init(owner: AppDelegate) {
        self.owner = owner
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 460), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "以前的记录"; window.isReleasedWhenClosed = false; window.delegate = self
        window.level = .floating; window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false; window.minSize = NSSize(width: 560, height: 320)
        window.setFrameAutosaveName("ClipperRecords")

        // Top: which notebook, how many records, reload.
        let from = NSTextField(labelWithString: "笔记本"); from.textColor = .secondaryLabelColor
        notebookPopup.target = self; notebookPopup.action = #selector(pickNotebook)
        countLabel.textColor = .secondaryLabelColor; countLabel.font = .systemFont(ofSize: 11)
        let reload = NSButton(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "重新读取")!, target: self, action: #selector(reloadAction))
        reload.isBordered = false; reload.toolTip = "重新读取文件（在别处改过之后）"
        let open = NSButton(title: "打开笔记本", target: self, action: #selector(openNotebook))
        let top = NSStackView(); top.orientation = .horizontal; top.spacing = 8
        top.setViews([from, notebookPopup, countLabel], in: .leading); top.setViews([reload, open], in: .trailing)

        // Left: the list.
        let column = NSTableColumn(identifier: .init("record")); column.resizingMask = .autoresizingMask
        table.addTableColumn(column); table.headerView = nil; table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle; table.rowHeight = 42
        table.dataSource = self; table.delegate = self; table.style = .inset; table.allowsEmptySelection = true
        let listScroll = NSScrollView(); listScroll.documentView = table; listScroll.hasVerticalScroller = true; listScroll.autohidesScrollers = true; listScroll.borderType = .bezelBorder

        // Right: the record.
        headingLabel.font = .systemFont(ofSize: 12, weight: .medium); headingLabel.lineBreakMode = .byTruncatingTail
        sourceLabel.font = .systemFont(ofSize: 11); sourceLabel.textColor = .secondaryLabelColor; sourceLabel.maximumNumberOfLines = 2
        for label in [headingLabel, sourceLabel] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        textView.isRichText = false; textView.allowsUndo = true; textView.font = .systemFont(ofSize: 13)
        textView.textContainerInset = NSSize(width: 6, height: 8); textView.delegate = self
        textView.isAutomaticQuoteSubstitutionEnabled = false; textView.isAutomaticDashSubstitutionEnabled = false
        textView.autoresizingMask = [.width]; textView.isVerticallyResizable = true; textView.textContainer?.widthTracksTextView = true
        let textScroll = NSScrollView(); textScroll.documentView = textView; textScroll.hasVerticalScroller = true; textScroll.borderType = .bezelBorder
        let hint = NSTextField(wrappingLabelWithString: "这里是文件里的原样 Markdown，直接改即可；删掉「![](…)」那一行就是去掉这张图。")
        hint.font = .systemFont(ofSize: 11); hint.textColor = .tertiaryLabelColor
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor; status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        deleteButton = NSButton(title: "删除这条…", target: self, action: #selector(deleteEntry))
        revertButton = NSButton(title: "还原", target: self, action: #selector(revert))
        saveButton = NSButton(title: "保存修改  ⌘S", target: self, action: #selector(saveEntry))
        saveButton.keyEquivalent = "s"; saveButton.keyEquivalentModifierMask = [.command]; saveButton.bezelColor = .controlAccentColor
        let buttons = NSStackView(); buttons.orientation = .horizontal; buttons.spacing = 8
        buttons.setViews([deleteButton, status], in: .leading); buttons.setViews([revertButton, saveButton], in: .trailing)

        let editor = NSStackView(views: [headingLabel, sourceLabel, textScroll, hint, buttons]); editor.orientation = .vertical; editor.alignment = .leading; editor.spacing = 6
        let split = NSStackView(views: [listScroll, editor]); split.orientation = .horizontal; split.alignment = .top; split.spacing = 12; split.distribution = .fill
        listScroll.setContentHuggingPriority(.required, for: .horizontal); editor.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let root = NSStackView(views: [top, split]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 8
        let content = window.contentView!
        content.addSubview(root); root.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14), root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            root.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor, constant: 4), root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            top.widthAnchor.constraint(equalTo: root.widthAnchor), split.widthAnchor.constraint(equalTo: root.widthAnchor),
            listScroll.widthAnchor.constraint(equalToConstant: 250), listScroll.heightAnchor.constraint(equalTo: split.heightAnchor),
            editor.heightAnchor.constraint(equalTo: split.heightAnchor), editor.trailingAnchor.constraint(equalTo: split.trailingAnchor),
            textScroll.widthAnchor.constraint(equalTo: editor.widthAnchor), buttons.widthAnchor.constraint(equalTo: editor.widthAnchor),
            headingLabel.widthAnchor.constraint(lessThanOrEqualTo: editor.widthAnchor), sourceLabel.widthAnchor.constraint(equalTo: editor.widthAnchor),
            hint.widthAnchor.constraint(equalTo: editor.widthAnchor),
            notebookPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 240),
            textScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120)
        ])
    }

    /// Opens on the current notebook, newest record selected.
    func show(near bar: NSRect) {
        if !window.isVisible {
            let front = NSWorkspace.shared.frontmostApplication
            previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
            if let owner { store = owner.inbox }
            if !window.setFrameUsingName("ClipperRecords") { place(near: bar) }
            selected = nil
        }
        refreshNotebooks(); reload(keep: selected?.id)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    private func place(near bar: NSRect) {
        let screen = NSScreen.screens.first { $0.frame.intersects(bar) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { window.center(); return }
        var frame = window.frame
        frame.origin.x = min(max(bar.midX - frame.width / 2, visible.minX + 8), visible.maxX - frame.width - 8)
        frame.origin.y = min(max(bar.maxY + 10, visible.minY + 8), visible.maxY - frame.height)
        window.setFrame(frame, display: false)
    }

    // MARK: - Notebook

    func refreshNotebooks() {
        guard let owner else { return }
        let menu = NSMenu()
        for path in owner.notebooks.paths {
            let item = NSMenuItem(title: owner.notebooks.displayName(path), action: nil, keyEquivalent: "")
            item.representedObject = path; item.toolTip = (path as NSString).abbreviatingWithTildeInPath; menu.addItem(item)
        }
        notebookPopup.menu = menu
        let path = store.map { NotebookList.standardize($0.fileURL.path) } ?? owner.notebooks.current
        if let index = owner.notebooks.paths.firstIndex(of: path) { notebookPopup.selectItem(at: index) }
    }
    @objc private func pickNotebook() {
        guard let path = notebookPopup.selectedItem?.representedObject as? String else { return }
        guard store.map({ NotebookList.standardize($0.fileURL.path) }) != path else { return }
        guard confirmDiscard() else { refreshNotebooks(); return }
        store = InboxFileStore(fileURL: URL(fileURLWithPath: path)); selected = nil
        reload(keep: nil)
    }
    @objc private func openNotebook() { if let store { owner?.openNotebookFile(store) } }

    // MARK: - Loading

    @objc private func reloadAction() { if confirmDiscard() { reload(keep: selected?.id) } }
    /// Reads the file again and reselects `keep` (or the newest record).
    private func reload(keep: UUID?) {
        guard let owner, let store else { return }
        let result = owner.disk.sync { Result { try store.readEntries() } }
        switch result {
        case .success(let list): entries = list.reversed()
        case .failure(let error): entries = []; setStatus("读取失败：\(error.localizedDescription)", warning: true)
        }
        countLabel.stringValue = entries.isEmpty ? "还没有记录" : "\(entries.count) 条"
        table.reloadData()
        let row = keep.flatMap { id in entries.firstIndex { $0.id == id } } ?? (entries.isEmpty ? nil : 0)
        selected = nil
        if let row { table.selectRowIndexes([row], byExtendingSelection: false); table.scrollRowToVisible(row) }
        showSelected(row.map { entries[$0] })
    }
    private func showSelected(_ entry: InboxEntry?) {
        selected = entry
        headingLabel.stringValue = entry.map { $0.heading + ($0.imageNames.isEmpty ? "" : " · \($0.imageNames.count) 张图") } ?? "选一条记录"
        sourceLabel.stringValue = entry?.source.map { String($0.dropFirst(2)) } ?? ""
        sourceLabel.isHidden = entry?.source == nil
        textView.string = entry?.body ?? ""; textView.isEditable = entry != nil
        textView.undoManager?.removeAllActions()
        updateButtons()
    }
    private func updateButtons() {
        saveButton.isEnabled = dirty; revertButton.isEnabled = dirty; deleteButton.isEnabled = selected != nil
    }
    private func setStatus(_ text: String, warning: Bool = false) {
        status.stringValue = text; status.textColor = warning ? .systemOrange : .secondaryLabelColor
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: .init("cell"), owner: nil) as? RecordCell) ?? {
            let c = RecordCell(); c.identifier = .init("cell"); return c
        }()
        let entry = entries[row]
        cell.title.stringValue = entry.heading + (entry.imageNames.isEmpty ? "" : " · \(entry.imageNames.count) 张图")
        cell.subtitle.stringValue = entry.preview
        return cell
    }
    func selectionShouldChange(in tableView: NSTableView) -> Bool { confirmDiscard() }
    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        let entry = entries.indices.contains(row) ? entries[row] : nil
        if entry?.id != selected?.id { setStatus(""); showSelected(entry) }
    }

    // MARK: - Edit / delete

    func textDidChange(_ notification: Notification) { updateButtons() }
    @objc private func revert() { if let selected { textView.string = selected.body; updateButtons() } }

    @objc private func saveEntry() { _ = saveSelected() }
    /// Returns false when nothing was written (the user must decide again).
    private func saveSelected() -> Bool {
        guard let owner, let store, let entry = selected, dirty else { return true }
        if let problem = InboxEntry.problem(withBody: textView.string) { setStatus(problem, warning: true); return false }
        let body = textView.string
        let result = owner.disk.sync { Result { try store.replace(entry, body: body) } }
        return finish(result, entry: entry, deleted: false)
    }
    @objc private func deleteEntry() {
        guard let owner, let store, let entry = selected else { return }
        let alert = NSAlert(); alert.messageText = "删除这条记录？"
        var info = "会从「\(owner.notebookName(of: store))」里删掉「\(entry.preview.prefix(30))」，文件里的其他内容不动。"
        if !entry.imageNames.isEmpty { info += "它的 \(entry.imageNames.count) 张图片也会删掉（别的笔记还在用的图片会保留）。" }
        alert.informativeText = info
        alert.addButton(withTitle: "删除"); alert.addButton(withTitle: "取消")
        alert.buttons[0].hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let result = owner.disk.sync { Result { try store.delete(entry) } }
        _ = finish(result, entry: entry, deleted: true)
    }
    private func finish(_ result: Result<InboxFileStore.EditResult, Error>, entry: InboxEntry, deleted: Bool) -> Bool {
        switch result {
        case .success(.done):
            owner?.recordEdited(entry.id, deleted: deleted)
            let index = entries.firstIndex { $0.id == entry.id } ?? 0
            selected = nil
            if deleted {
                let next = entries.indices.contains(index + 1) ? entries[index + 1].id : (index > 0 ? entries[index - 1].id : nil)
                reload(keep: next); setStatus("已删除 ✓")
            } else { reload(keep: entry.id); setStatus("已保存修改 ✓") }
            return true
        case .success(.modified):
            selected = nil; reload(keep: entry.id); setStatus("这条已在别处改过，已重新读取，请再改一次", warning: true)
        case .success(.notFound):
            selected = nil; reload(keep: nil); setStatus("文件里已经没有这条了", warning: true)
        case .failure(let error):
            setStatus("没有写入：\(error.localizedDescription)", warning: true)
        }
        return false
    }

    /// Asks what to do with unsaved changes. True means the caller may go on.
    private func confirmDiscard() -> Bool {
        guard dirty else { return true }
        let alert = NSAlert(); alert.messageText = "这条改了还没保存"
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "不保存"); alert.addButton(withTitle: "取消")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return saveSelected()
        case .alertSecondButtonReturn: if let selected { textView.string = selected.body }; updateButtons(); return true
        default: return false
        }
    }

    // MARK: - Window

    /// Picks up changes made elsewhere (e.g. in Obsidian) when the user comes back, unless they are mid-edit.
    func windowDidBecomeKey(_ notification: Notification) { if !dirty, store != nil { reload(keep: selected?.id) } }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard confirmDiscard() else { return false }
        window.orderOut(nil)
        if let app = previousApp, !app.isTerminated { app.activate(options: []) }
        previousApp = nil
        return false
    }
    /// Esc closes, like the note window.
    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) { _ = windowShouldClose(window); return true }
        return false
    }
}
