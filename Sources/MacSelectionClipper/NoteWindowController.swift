import AppKit
import ClipperCore
import UniformTypeIdentifiers

/// Reads images from a pasteboard (screenshot tools that copy to the clipboard, image files
/// dragged from Finder, images copied in a browser). PNG/JPEG/GIF/WebP are kept byte-for-byte;
/// anything else (TIFF, HEIC…) is converted to PNG.
enum NoteImages {
    static let maxBytes = 25 * 1024 * 1024
    static let keptAsIs: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]

    static func imageFiles(_ pb: NSPasteboard) -> [URL] {
        let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
    }
    /// Text wins when the pasteboard also has text (rich text copied from Word/Pages often
    /// carries a picture of itself); image files always count.
    /// A browser's "Copy Image" may add the image's URL as text; a lone URL does not count as text.
    static func textWins(_ pb: NSPasteboard) -> Bool {
        guard let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return false }
        let loneURL = !text.contains(where: \.isWhitespace) && (text.hasPrefix("http://") || text.hasPrefix("https://") || text.hasPrefix("data:image"))
        return !loneURL
    }
    static func has(_ pb: NSPasteboard) -> Bool {
        !imageFiles(pb).isEmpty || (!textWins(pb) && pb.canReadObject(forClasses: [NSImage.self], options: nil))
    }
    static func read(_ pb: NSPasteboard) -> (images: [(data: Data, ext: String)], tooLarge: Int) {
        var images = [(data: Data, ext: String)](), tooLarge = 0
        func add(_ item: (Data, String)?) {
            guard let (data, ext) = item else { return }
            if data.count > maxBytes { tooLarge += 1 } else { images.append((data, ext)) }
        }
        let files = imageFiles(pb)
        if !files.isEmpty {
            for url in files {
                guard let data = try? Data(contentsOf: url) else { continue }
                let ext = url.pathExtension.lowercased()
                add(keptAsIs.contains(ext) ? (data, ext == "jpeg" ? "jpg" : ext) : NSImage(data: data).flatMap(png).map { ($0, "png") })
            }
        } else if !textWins(pb) {
            if let data = pb.data(forType: .png) { add((data, "png")) }
            else if let image = NSImage(pasteboard: pb), let data = png(image) { add((data, "png")) }
        }
        return (images, tooLarge)
    }
    static func png(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

/// Plain-text editor that also takes images: ⌘V or dropping a screenshot / image file adds it
/// to the note instead of inserting a file path.
final class NoteTextView: NSTextView {
    var takeImages: ((NSPasteboard) -> Bool)?
    /// Grey hint shown while the note is empty (public API only; NSTextView has no placeholder).
    var placeholder = "" { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let x = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 5)
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? .systemFont(ofSize: 14), .foregroundColor: NSColor.placeholderTextColor]
        (placeholder as NSString).draw(in: NSRect(x: x, y: textContainerInset.height, width: bounds.width - 2 * x, height: bounds.height), withAttributes: attrs)
    }
    override func didChangeText() { super.didChangeText(); needsDisplay = true }
    override func paste(_ sender: Any?) { if takeImages?(.general) == true { return }; super.paste(sender) }
    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(paste(_:)), NoteImages.has(.general) { return true }
        return super.validateMenuItem(item)
    }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), NoteImages.has(.general) { return true }
        return super.validateUserInterfaceItem(item)
    }
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { super.acceptableDragTypes + [.png, .tiff, .fileURL] }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        NoteImages.has(sender.draggingPasteboard) ? .copy : super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        NoteImages.has(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if takeImages?(sender.draggingPasteboard) == true { return true }
        return super.performDragOperation(sender)
    }
}

/// "记一条灵感": a small window above the bar for typing a note by hand, with pasted
/// screenshots and the notebook it goes to. The bar itself never becomes key (so it does not
/// steal focus from the app being read), which is why typing needs this separate key window.
/// ⌘↩ saves, Esc cancels; an unsaved draft (text and images) is kept in memory until the next open.
final class NoteWindowController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    private weak var owner: AppDelegate?
    let window: NSPanel
    private let textView = NoteTextView()
    private let attach = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let contextBox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let status = NSTextField(labelWithString: "")
    private let thumbs = NSStackView()
    private let notebookPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var saveButton: NSButton!
    static let maxImages = 12
    private var images = [(data: Data, ext: String, thumb: NSImage)]()
    /// The selection offered for "附上当前摘录" when the window opened.
    private var excerptSource: ClipRecord?
    /// What was in front when the window opened, for "记下当时在看".
    private var context: ClipContext?
    /// The app that was frontmost before we took focus; it gets focus back on close.
    private var previousApp: NSRunningApplication?
    private var recordContext: Bool {
        get { UserDefaults.standard.object(forKey: "noteRecordContext") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "noteRecordContext") }
    }

    init(owner: AppDelegate) {
        self.owner = owner
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 310), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "记灵感"; window.isReleasedWhenClosed = false; window.delegate = self
        window.level = .floating; window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false; window.minSize = NSSize(width: 380, height: 250)

        textView.isRichText = false; textView.allowsUndo = true; textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 6, height: 8); textView.delegate = self
        textView.isAutomaticQuoteSubstitutionEnabled = false; textView.isAutomaticDashSubstitutionEnabled = false
        textView.autoresizingMask = [.width]; textView.isVerticallyResizable = true; textView.textContainer?.widthTracksTextView = true
        textView.takeImages = { [weak self] pb in self?.takeImages(from: pb) ?? false }
        textView.placeholder = "写下你的想法…\n\n有截图？在这里按 ⌘V，图片会贴到下面"
        let scroll = NSScrollView(); scroll.documentView = textView; scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder

        thumbs.orientation = .horizontal; thumbs.spacing = 6; thumbs.alignment = .centerY
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor; status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let addImage = NSButton(image: NSImage(systemSymbolName: "photo.badge.plus", accessibilityDescription: "添加图片")!, target: self, action: #selector(chooseImages))
        addImage.isBordered = false; addImage.contentTintColor = .secondaryLabelColor; addImage.toolTip = "选择图片文件…（也可以 ⌘V 贴截图，或把图片拖进来）"
        let imageRow = NSStackView(); imageRow.orientation = .horizontal; imageRow.spacing = 8
        imageRow.setViews([thumbs, status], in: .leading); imageRow.setViews([addImage], in: .trailing)

        for box in [attach, contextBox] { box.lineBreakMode = .byTruncatingTail; box.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        contextBox.target = self; contextBox.action = #selector(contextToggled)

        let into = NSTextField(labelWithString: "存入"); into.textColor = .secondaryLabelColor
        notebookPopup.target = self; notebookPopup.action = #selector(pickNotebook)
        notebookPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancel))
        saveButton = NSButton(title: "保存  ⌘↩", target: self, action: #selector(submit))
        saveButton.keyEquivalent = "\r"; saveButton.keyEquivalentModifierMask = [.command]; saveButton.bezelColor = .controlAccentColor
        let buttons = NSStackView(); buttons.orientation = .horizontal; buttons.spacing = 8
        buttons.setViews([into, notebookPopup], in: .leading); buttons.setViews([cancel, saveButton], in: .trailing)

        let root = NSStackView(views: [scroll, imageRow, contextBox, attach, buttons]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 8
        let content = window.contentView!
        content.addSubview(root); root.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14), root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            root.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor, constant: 4), root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            scroll.widthAnchor.constraint(equalTo: root.widthAnchor), buttons.widthAnchor.constraint(equalTo: root.widthAnchor), imageRow.widthAnchor.constraint(equalTo: root.widthAnchor),
            attach.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor), contextBox.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor),
            notebookPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 70)
        ])
        renderImages()
    }

    /// Opens the window just above (or below) the bar. `excerpt` is the bar's current preview, if any.
    func show(near bar: NSRect, excerpt: ClipRecord?) {
        if !window.isVisible {
            let front = NSWorkspace.shared.frontmostApplication
            previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
            place(near: bar)
            readContext()
        }
        excerptSource = excerpt.flatMap { $0.isNote ? nil : $0 }
        if let clip = excerptSource {
            let flat = clip.text.split(whereSeparator: \.isNewline).joined(separator: " ")
            attach.title = "附上横条上的划词（\(clip.sourceApp)：\(flat.count > 24 ? String(flat.prefix(24)) + "…" : flat)）"
            attach.state = .off; attach.isHidden = false
        } else {
            attach.state = .off; attach.isHidden = true
        }
        refreshNotebooks(); updateSaveEnabled()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil); window.makeFirstResponder(textView)
    }
    private func place(near bar: NSRect) {
        let screen = NSScreen.screens.first { $0.frame.intersects(bar) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { window.center(); return }
        var frame = window.frame
        frame.origin.x = min(max(bar.midX - frame.width / 2, visible.minX + 8), visible.maxX - frame.width - 8)
        frame.origin.y = bar.maxY + 10
        if frame.maxY > visible.maxY { frame.origin.y = bar.minY - frame.height - 10 } // bar near the top: open below it
        frame.origin.y = min(max(frame.origin.y, visible.minY + 8), visible.maxY - frame.height)
        window.setFrame(frame, display: false)
    }

    // MARK: - "记下当时在看"

    private func readContext() {
        context = nil; contextBox.isHidden = true
        guard let app = previousApp, let owner, !owner.capture.ignored.contains(app.bundleIdentifier ?? "") else { return }
        let name = app.localizedName ?? app.bundleIdentifier ?? "前台应用"
        setContext(ClipContext(app: name))
        let pid = app.processIdentifier
        owner.capture.readSourceContext(pid: pid) { [weak self] title, url in
            guard let self, self.previousApp?.processIdentifier == pid else { return }
            self.setContext(ClipContext(app: name, title: title, url: url))
        }
    }
    private func setContext(_ value: ClipContext) {
        context = value
        var label = value.app
        if let title = value.title, !title.isEmpty, title != value.app { label += " — \(title)" }
        if let url = value.url, let host = URL(string: url)?.host { label += " · \(host)" }
        contextBox.title = "记下当时在看：\(label)"
        contextBox.toolTip = [value.title, value.url].compactMap { $0 }.joined(separator: "\n")
        contextBox.state = recordContext ? .on : .off; contextBox.isHidden = false
    }
    @objc private func contextToggled() { recordContext = contextBox.state == .on }

    // MARK: - Images

    private func takeImages(from pb: NSPasteboard) -> Bool {
        guard NoteImages.has(pb) else { return false }
        let (found, tooLarge) = NoteImages.read(pb)
        let room = Self.maxImages - images.count
        for item in found.prefix(max(room, 0)) {
            images.append((item.data, item.ext, NSImage(data: item.data) ?? NSImage()))
        }
        renderImages()
        if tooLarge > 0 { warn("\(tooLarge) 张图片超过 25 MB，没有加入") }
        else if found.count > room { warn("一条最多 \(Self.maxImages) 张图片") }
        else if found.isEmpty { warn("没有读到可用的图片") }
        updateSaveEnabled()
        return true
    }
    @objc private func chooseImages() {
        let picker = NSOpenPanel(); picker.allowsMultipleSelection = true; picker.canChooseDirectories = false
        picker.allowedContentTypes = [.image]; picker.prompt = "添加"
        picker.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let self else { return }
            let pb = NSPasteboard(name: .init("clipper.note.pick")); pb.clearContents(); pb.writeObjects(picker.urls as [NSURL])
            _ = self.takeImages(from: pb); pb.releaseGlobally()
        }
    }
    @objc private func removeImage(_ sender: NSButton) {
        guard images.indices.contains(sender.tag) else { return }
        images.remove(at: sender.tag); renderImages(); updateSaveEnabled()
    }
    private func renderImages() {
        thumbs.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, image) in images.enumerated() {
            let cell = NSView(); cell.translatesAutoresizingMaskIntoConstraints = false
            let view = NSImageView(image: image.thumb); view.imageScaling = .scaleProportionallyUpOrDown
            view.wantsLayer = true; view.layer?.cornerRadius = 4; view.layer?.borderWidth = 0.5; view.layer?.borderColor = NSColor.separatorColor.cgColor
            view.translatesAutoresizingMaskIntoConstraints = false
            let remove = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "移除")!, target: self, action: #selector(removeImage(_:)))
            remove.isBordered = false; remove.tag = index; remove.contentTintColor = .secondaryLabelColor; remove.toolTip = "移除这张图片"
            remove.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view); cell.addSubview(remove)
            NSLayoutConstraint.activate([
                cell.widthAnchor.constraint(equalToConstant: 64), cell.heightAnchor.constraint(equalToConstant: 46),
                view.leadingAnchor.constraint(equalTo: cell.leadingAnchor), view.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                view.topAnchor.constraint(equalTo: cell.topAnchor), view.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
                remove.topAnchor.constraint(equalTo: cell.topAnchor, constant: 1), remove.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -1)
            ])
            thumbs.addArrangedSubview(cell)
        }
        thumbs.isHidden = images.isEmpty
        renderStatus()
    }
    private func renderStatus() {
        status.textColor = .secondaryLabelColor
        if textView.string.count > 100_000 { status.stringValue = "超过 100,000 字，请分几条记"; status.textColor = .systemOrange }
        else { status.stringValue = images.isEmpty ? "⌘V 贴截图 · 也可以把图片拖进来" : "\(images.count) 张图片" }
    }
    private func warn(_ text: String) {
        status.stringValue = text; status.textColor = .systemOrange
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.renderStatus() }
    }

    // MARK: - Notebook

    func refreshNotebooks() {
        guard let owner else { return }
        let menu = NSMenu()
        for path in owner.notebooks.paths {
            let item = NSMenuItem(title: owner.notebooks.displayName(path), action: nil, keyEquivalent: "")
            item.representedObject = path; item.toolTip = (path as NSString).abbreviatingWithTildeInPath
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let create = NSMenuItem(title: "新建笔记本…", action: nil, keyEquivalent: ""); create.tag = 1
        menu.addItem(create)
        notebookPopup.menu = menu
        notebookPopup.selectItem(at: owner.notebooks.paths.firstIndex(of: owner.notebooks.current) ?? 0)
        notebookPopup.toolTip = (owner.notebooks.current as NSString).abbreviatingWithTildeInPath
    }
    @objc private func pickNotebook() {
        guard let owner, let item = notebookPopup.selectedItem else { return }
        if item.tag == 1 { owner.createNotebook() }
        else if let path = item.representedObject as? String, path != owner.notebooks.current { owner.selectNotebook(path) }
        refreshNotebooks()
        window.makeKeyAndOrderFront(nil); window.makeFirstResponder(textView)
    }

    // MARK: - Save / close

    private var trimmed: String { textView.string.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func updateSaveEnabled() { saveButton.isEnabled = (!trimmed.isEmpty || !images.isEmpty) && textView.string.count <= 100_000 }
    func textDidChange(_ notification: Notification) { updateSaveEnabled(); renderStatus() }
    /// Esc in a text view means "complete" / "cancelOperation"; here it closes the window (draft kept).
    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) || selector == #selector(NSTextView.complete(_:)) { cancel(); return true }
        return false
    }

    @objc private func submit() {
        guard saveButton.isEnabled, let owner else { return }
        let excerpt = attach.state == .on && !attach.isHidden ? excerptSource.map(ClipExcerpt.init) : nil
        let seen = contextBox.state == .on && !contextBox.isHidden ? context : nil
        owner.saveNote(ClipRecord.note(trimmed, excerpt: excerpt, context: seen, images: images.map { ($0.data, $0.ext) }))
        textView.string = ""; textView.undoManager?.removeAllActions(); textView.needsDisplay = true
        images.removeAll(); renderImages(); updateSaveEnabled()
        close()
    }
    @objc private func cancel() { close() }
    private func close() { window.orderOut(nil); restoreFocus() }
    func windowShouldClose(_ sender: NSWindow) -> Bool { close(); return false }
    private func restoreFocus() {
        if let app = previousApp, !app.isTerminated { app.activate(options: []) }
        previousApp = nil
    }
}
