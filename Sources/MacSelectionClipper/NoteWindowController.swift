import AppKit
import ClipperCore

/// "记一条灵感": a small window above the bar for typing a note by hand.
/// The bar itself never becomes key (so it does not steal focus from the app being read),
/// which is why typing needs this separate, ordinary key window.
/// ⌘↩ saves, Esc cancels; an unsaved draft is kept in memory until the next open.
final class NoteWindowController: NSObject, NSWindowDelegate, NSTextViewDelegate {
    private weak var owner: AppDelegate?
    let window: NSPanel
    private let textView = NSTextView()
    private let attach = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let hint = NSTextField(labelWithString: "")
    private var saveButton: NSButton!
    /// The selection offered for "附上当前摘录" when the window opened.
    private var excerptSource: ClipRecord?
    /// The app that was frontmost before we took focus; it gets focus back on close.
    private var previousApp: NSRunningApplication?

    init(owner: AppDelegate) {
        self.owner = owner
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 230), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "记一条灵感"; window.isReleasedWhenClosed = false; window.delegate = self
        window.level = .floating; window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false; window.minSize = NSSize(width: 340, height: 170)

        textView.isRichText = false; textView.allowsUndo = true; textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 6, height: 8); textView.delegate = self
        textView.isAutomaticQuoteSubstitutionEnabled = false; textView.isAutomaticDashSubstitutionEnabled = false
        textView.autoresizingMask = [.width]; textView.isVerticallyResizable = true; textView.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView(); scroll.documentView = textView; scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder

        attach.lineBreakMode = .byTruncatingTail; attach.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hint.font = .systemFont(ofSize: 11); hint.textColor = .secondaryLabelColor
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal); hint.lineBreakMode = .byTruncatingTail
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancel))
        saveButton = NSButton(title: "保存  ⌘↩", target: self, action: #selector(submit))
        saveButton.keyEquivalent = "\r"; saveButton.keyEquivalentModifierMask = [.command]; saveButton.bezelColor = .controlAccentColor
        let buttons = NSStackView(); buttons.orientation = .horizontal; buttons.spacing = 8
        buttons.setViews([hint], in: .leading); buttons.setViews([cancel, saveButton], in: .trailing)

        let root = NSStackView(views: [scroll, attach, buttons]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 8
        let content = window.contentView!
        content.addSubview(root); root.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14), root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            root.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor, constant: 4), root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            scroll.widthAnchor.constraint(equalTo: root.widthAnchor), buttons.widthAnchor.constraint(equalTo: root.widthAnchor),
            attach.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 70)
        ])
    }

    /// Opens the window just above (or below) the bar. `excerpt` is the bar's current preview, if any.
    func show(near bar: NSRect, excerpt: ClipRecord?) {
        if !window.isVisible {
            let front = NSWorkspace.shared.frontmostApplication
            previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
            place(near: bar)
        }
        excerptSource = excerpt.flatMap { $0.isNote ? nil : $0 }
        if let clip = excerptSource {
            let flat = clip.text.split(whereSeparator: \.isNewline).joined(separator: " ")
            attach.title = "附上当前摘录（\(clip.sourceApp)：\(flat.count > 24 ? String(flat.prefix(24)) + "…" : flat)）"
            attach.state = .off; attach.isHidden = false
        } else {
            attach.state = .off; attach.isHidden = true
        }
        hint.stringValue = "存入 \(owner?.inboxURL.lastPathComponent ?? "")"
        updateSaveEnabled()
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

    private var trimmed: String { textView.string.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func updateSaveEnabled() { saveButton.isEnabled = !trimmed.isEmpty && textView.string.count <= 100_000 }
    func textDidChange(_ notification: Notification) {
        updateSaveEnabled()
        hint.stringValue = textView.string.count > 100_000 ? "超过 100,000 字，请分几条记" : "存入 \(owner?.inboxURL.lastPathComponent ?? "")"
        hint.textColor = textView.string.count > 100_000 ? .systemOrange : .secondaryLabelColor
    }
    /// Esc in a text view means "complete" / "cancelOperation"; here it closes the window (draft kept).
    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) || selector == #selector(NSTextView.complete(_:)) { cancel(); return true }
        return false
    }

    @objc private func submit() {
        guard saveButton.isEnabled, let owner else { return }
        let excerpt = attach.state == .on && !attach.isHidden ? excerptSource.map(ClipExcerpt.init) : nil
        owner.saveNote(ClipRecord.note(trimmed, excerpt: excerpt))
        textView.string = ""; textView.undoManager?.removeAllActions()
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
