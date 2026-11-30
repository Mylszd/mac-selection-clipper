import Foundation

/// Appends confirmed clips to ONE Markdown file (default: Obsidian `Inbox/划词摘录.md`).
/// The file is the user's working inbox: they (or Claude) organize entries and delete
/// processed ones, so the store only ever appends and never rewrites existing content.
/// Each entry carries a hidden `<!-- clip:UUID -->` marker so a retried save is idempotent.
public struct InboxFileStore {
    public let fileURL: URL
    public init(fileURL: URL) { self.fileURL = fileURL }

    public static let header = """
    ---
    tags: [inbox, 划词摘录]
    ---
    # 划词摘录

    > 由 Mac Selection Clipper 自动追加。整理完删除已处理的条目即可，新摘录会继续追加到末尾。

    """

    public static func marker(_ id: UUID) -> String { "<!-- clip:\(id.uuidString) -->" }

    public static func entry(for clip: ClipRecord, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        func oneLine(_ s: String) -> String {
            s.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        }
        func describe(_ app: String, _ title: String?, _ url: String?) -> String {
            var s = oneLine(app)
            if let title = title.map(oneLine), !title.isEmpty, title != oneLine(app) { s += " — \(title)" }
            if let url = url.map(oneLine), !url.isEmpty { s += " · <\(url)>" }
            return s
        }
        // Quote every line so headings / rules / front-matter-like text inside the
        // selection cannot break the inbox structure.
        func quoted(_ text: String) -> String {
            text.trimmingCharacters(in: .newlines)
                .components(separatedBy: "\n")
                .map { $0.isEmpty ? ">" : "> \($0)" }
                .joined(separator: "\n")
        }
        var source: String, body = quoted(clip.text)
        if clip.isNote {
            source = "> 来源：手动记录"
            if let excerpt = clip.excerpt {
                source += " · 附摘录：\(describe(excerpt.sourceApp, excerpt.sourceTitle, excerpt.sourceURL))"
                body += "\n\n原文：\n" + quoted(excerpt.text)
            }
        } else {
            source = "> 来源：\(describe(clip.sourceApp, clip.sourceTitle, clip.sourceURL))"
        }
        return """

        ### \(formatter.string(from: clip.capturedAt)) · \(oneLine(clip.sourceApp))
        \(source)

        \(body)

        \(marker(clip.id))

        ---

        """
    }

    /// Appends without replacing the file (keeps Obsidian's open buffer and any edits
    /// the user made elsewhere in the file). Creates parent folders and a header if needed.
    @discardableResult public func append(_ clip: ClipRecord) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: fileURL.path) {
            try Data(Self.header.utf8).write(to: fileURL, options: .withoutOverwriting)
        }
        let existing = try Data(contentsOf: fileURL)
        if existing.range(of: Data(Self.marker(clip.id).utf8)) != nil { return fileURL } // already saved
        var text = Self.entry(for: clip)
        if let last = existing.last, last != UInt8(ascii: "\n") { text = "\n" + text }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.synchronize()
        return fileURL
    }

    public enum RemoveResult: Equatable { case removed, notFound, modified }

    /// Undo for a save: removes the entry this store appended for `clip`, and only if it is
    /// still byte-for-byte what was written. An entry the user has edited is left alone
    /// (`.modified`); one already deleted reports `.notFound`. Everything else in the file is kept.
    public func remove(_ clip: ClipRecord, timeZone: TimeZone = .current) throws -> RemoveResult {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .notFound }
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        guard text.contains(Self.marker(clip.id)) else { return .notFound }
        guard let range = text.range(of: Self.entry(for: clip, timeZone: timeZone), options: .backwards) else { return .modified }
        var updated = text; updated.removeSubrange(range)
        try Data(updated.utf8).write(to: fileURL, options: .atomic)
        return .removed
    }
}
