import Foundation

/// Appends confirmed clips to ONE Markdown file (default: Obsidian `Inbox/划词摘录.md`).
/// The file is the user's working inbox: they (or Claude) organize entries and delete
/// processed ones, so the store only ever appends and never rewrites existing content.
/// Each entry carries a hidden `<!-- clip:UUID -->` marker so a retried save is idempotent.
/// Images of a note go into `<file name>-images/` next to the file and are linked relatively.
public struct InboxFileStore {
    public let fileURL: URL
    public init(fileURL: URL) { self.fileURL = fileURL }

    public static func header(title: String) -> String {
        """
        ---
        tags: [inbox, 划词摘录]
        ---
        # \(title)

        > 由 Mac Selection Clipper 自动追加。整理完删除已处理的条目即可，新摘录会继续追加到末尾。

        """
    }
    public static let header = header(title: "划词摘录")
    public var title: String { fileURL.deletingPathExtension().lastPathComponent }

    /// `划词摘录.md` → `划词摘录-images`.
    public static func imagesFolderName(for file: URL) -> String { file.deletingPathExtension().lastPathComponent + "-images" }
    public var imagesDirectory: URL { fileURL.deletingLastPathComponent().appendingPathComponent(Self.imagesFolderName(for: fileURL), isDirectory: true) }

    public static func marker(_ id: UUID) -> String { "<!-- clip:\(id.uuidString) -->" }

    /// Relative Markdown link target; characters that break `![](…)` are percent-encoded
    /// (Obsidian and Typora decode them), everything else, CJK included, stays readable.
    static func linkTarget(_ folder: String, _ name: String) -> String {
        func encode(_ s: String) -> String {
            var out = ""
            for ch in s {
                switch ch {
                case " ": out += "%20"; case "(": out += "%28"; case ")": out += "%29"
                case "<": out += "%3C"; case ">": out += "%3E"; case "%": out += "%25"
                case "#": out += "%23"; case "?": out += "%3F"; case "[": out += "%5B"; case "]": out += "%5D"
                default: out.append(ch)
                }
            }
            return out
        }
        return encode(folder) + "/" + encode(name)
    }

    public func entry(for clip: ClipRecord, timeZone: TimeZone = .current) -> String {
        Self.entry(for: clip, imagesFolder: Self.imagesFolderName(for: fileURL), timeZone: timeZone)
    }
    public static func entry(for clip: ClipRecord, imagesFolder: String = "images", timeZone: TimeZone = .current) -> String {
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
        var source: String, parts = [String]()
        if clip.isNote {
            source = "> 来源：手动记录"
            if let context = clip.context { source += " · 当时在看：\(describe(context.app, context.title, context.url))" }
            if let excerpt = clip.excerpt { source += " · 附摘录：\(describe(excerpt.sourceApp, excerpt.sourceTitle, excerpt.sourceURL))" }
            if !clip.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(quoted(clip.text)) }
            if let images = clip.images, !images.isEmpty {
                parts.append(images.map { "![](\(linkTarget(imagesFolder, $0.name)))" }.joined(separator: "\n\n"))
            }
            if let excerpt = clip.excerpt { parts.append("原文：\n" + quoted(excerpt.text)) }
        } else {
            source = "> 来源：\(describe(clip.sourceApp, clip.sourceTitle, clip.sourceURL))"
            parts.append(quoted(clip.text))
        }
        return """

        ### \(formatter.string(from: clip.capturedAt)) · \(oneLine(clip.sourceApp))
        \(source)

        \(parts.joined(separator: "\n\n"))

        \(marker(clip.id))

        ---

        """
    }

    /// Creates parent folders and the file with its header if it does not exist yet.
    public func ensureFile() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: fileURL.path) {
            try Data(Self.header(title: title).utf8).write(to: fileURL, options: .withoutOverwriting)
        }
    }

    /// Appends without replacing the file (keeps Obsidian's open buffer and any edits
    /// the user made elsewhere in the file). Images are written first, so a link never points
    /// at a missing file; an image already there with the same bytes (a retry) is reused.
    @discardableResult public func append(_ clip: ClipRecord) throws -> URL {
        try ensureFile()
        let existing = try Data(contentsOf: fileURL)
        if existing.range(of: Data(Self.marker(clip.id).utf8)) != nil { return fileURL } // already saved
        if let images = clip.images, !images.isEmpty {
            try FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
            for image in images {
                let url = imagesDirectory.appendingPathComponent(image.name)
                if FileManager.default.fileExists(atPath: url.path) {
                    if (try? Data(contentsOf: url)) == image.data { continue }
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path])
                }
                try image.data.write(to: url, options: .withoutOverwriting)
            }
        }
        var text = entry(for: clip)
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
    /// (`.modified`, images kept too); one already deleted reports `.notFound`. Everything else
    /// in the file is kept. A removed note also takes its own image files with it.
    public func remove(_ clip: ClipRecord, timeZone: TimeZone = .current) throws -> RemoveResult {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .notFound }
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        guard text.contains(Self.marker(clip.id)) else { return .notFound }
        guard let range = text.range(of: entry(for: clip, timeZone: timeZone), options: .backwards) else { return .modified }
        var updated = text; updated.removeSubrange(range)
        try Data(updated.utf8).write(to: fileURL, options: .atomic)
        for image in clip.images ?? [] { try? FileManager.default.removeItem(at: imagesDirectory.appendingPathComponent(image.name)) }
        return .removed
    }
}
