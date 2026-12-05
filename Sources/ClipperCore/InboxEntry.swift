import Foundation

/// One saved record as it now stands in a notebook file, read back so it can be edited or deleted
/// later ("最近记录"). Found by its hidden `<!-- clip:UUID -->` marker, so records the user edited
/// in Obsidian, or saved in an earlier run, are listed too.
///
/// Layout of a record: `### <heading>` line, optional `> 来源：…` line, the body, the marker.
/// Only the body (and nothing outside the record) is ever rewritten.
public struct InboxEntry: Equatable {
    public let id: UUID
    /// Heading text without `### `, e.g. `2026-12-05 11:05 · 灵感`.
    public let heading: String
    /// The `> 来源：…` line, when the record starts with one.
    public let source: String?
    /// The editable part, between the source line and the marker.
    public let body: String
    /// Exact text from `### ` through the marker, as read; an edit is applied only if this is still in the file.
    public let raw: String
    /// File names (in the notebook's images folder) this record links to.
    public let imageNames: [String]
    let range: Range<String.Index>

    /// First readable line of the body, for lists.
    public var preview: String {
        for line in body.components(separatedBy: "\n") {
            var s = line.trimmingCharacters(in: .whitespaces)
            while s.hasPrefix(">") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces) }
            if s.isEmpty || s == "原文：" || s.hasPrefix("![") { continue }
            return s
        }
        return imageNames.isEmpty ? "（空）" : "［图片］"
    }

    /// The record with a new body; heading, source line and marker stay as they were.
    public func rebuilt(body newBody: String) -> String {
        "### \(heading)\n" + (source.map { $0 + "\n\n" } ?? "") + newBody.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + InboxFileStore.marker(id)
    }

    /// Why `newBody` cannot be saved, or nil if it can. Lines that look like a record heading
    /// or a marker would split the record when the file is read again.
    public static func problem(withBody newBody: String) -> String? {
        if newBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "内容是空的；要删掉这条请点「删除」" }
        for line in newBody.components(separatedBy: "\n") {
            if line.hasPrefix("### ") { return "正文里不能有以「### 」开头的行（会被当成新的一条）" }
            if line.contains("<!-- clip:") { return "正文里不能有「<!-- clip:」标记" }
        }
        return nil
    }

    /// Every record in `text`, in file order. Text the user wrote between records belongs to none.
    public static func entries(in text: String, imagesFolder: String) -> [InboxEntry] {
        var result = [InboxEntry]()
        var segmentStart = text.startIndex
        while let open = text.range(of: "<!-- clip:", range: segmentStart..<text.endIndex) {
            guard let close = text.range(of: " -->", range: open.upperBound..<text.endIndex) else { break }
            let previousEnd = segmentStart
            segmentStart = close.upperBound
            guard let id = UUID(uuidString: String(text[open.upperBound..<close.lowerBound])),
                  open.lowerBound == text.startIndex || text[text.index(before: open.lowerBound)] == "\n" else { continue }
            // The record's heading is the last `### ` line before its marker.
            let segment = text[previousEnd..<open.lowerBound]
            let headingStart: String.Index
            if let r = segment.range(of: "\n### ", options: .backwards) { headingStart = text.index(after: r.lowerBound) }
            else if segment.hasPrefix("### "), previousEnd == text.startIndex || text[text.index(before: previousEnd)] == "\n" { headingStart = previousEnd }
            else { continue }
            guard let lineEnd = text[headingStart..<open.lowerBound].firstIndex(of: "\n") else { continue }
            let heading = String(text[text.index(headingStart, offsetBy: 4)..<lineEnd]).trimmingCharacters(in: .whitespaces)
            var rest = String(text[text.index(after: lineEnd)..<open.lowerBound]).trimmingCharacters(in: .newlines)
            var source: String?
            if rest.hasPrefix("> 来源：") {
                let end = rest.firstIndex(of: "\n") ?? rest.endIndex
                source = String(rest[..<end])
                rest = String(rest[end...]).trimmingCharacters(in: .newlines)
            }
            let body = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            let range = headingStart..<close.upperBound
            result.append(InboxEntry(id: id, heading: heading, source: source, body: body, raw: String(text[range]),
                                     imageNames: imageNames(in: body, folder: imagesFolder), range: range))
        }
        return result
    }

    /// Names of images linked as `![…](<folder>/<name>)`, percent-decoded.
    static func imageNames(in text: String, folder: String) -> [String] {
        var names = [String]()
        var search = text.startIndex
        while let open = text.range(of: "](", range: search..<text.endIndex) {
            search = open.upperBound
            guard let close = text[open.upperBound...].firstIndex(of: ")") else { break }
            let target = String(text[open.upperBound..<close])
            let decoded = target.removingPercentEncoding ?? target
            guard decoded.hasPrefix(folder + "/") else { continue }
            let name = String(decoded.dropFirst(folder.count + 1))
            if !name.isEmpty, !name.contains("/"), !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// What to cut when deleting: the record plus the blank line before it and the `---` rule after it,
    /// mirroring how `InboxFileStore.append` wrote it.
    func removalRange(in text: String) -> Range<String.Index> {
        var start = range.lowerBound
        if start > text.startIndex {
            let before = text.index(before: start)
            if text[before] == "\n", before > text.startIndex, text[text.index(before: before)] == "\n" { start = before }
        }
        var end = range.upperBound
        var probe = end, newlines = 0
        while probe < text.endIndex, text[probe] == "\n" { probe = text.index(after: probe); newlines += 1 }
        if newlines > 0, text[probe...].hasPrefix("---") {
            probe = text.index(probe, offsetBy: 3)
            var after = 0
            while probe < text.endIndex, text[probe] == "\n", after < 2 { probe = text.index(after: probe); after += 1 }
            if probe == text.endIndex || after > 0 { end = probe }
        }
        return start..<end
    }
}

extension InboxFileStore {
    public enum EditResult: Equatable { case done, notFound, modified }

    /// All records in the file, in file order (none if the file does not exist yet).
    public func readEntries() throws -> [InboxEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return InboxEntry.entries(in: try String(contentsOf: fileURL, encoding: .utf8), imagesFolder: Self.imagesFolderName(for: fileURL))
    }

    /// Replaces the body of `entry`, but only if the record is still exactly as it was read
    /// (`.modified` otherwise; `.notFound` if it is gone). Images no longer linked anywhere are deleted.
    public func replace(_ entry: InboxEntry, body: String) throws -> EditResult {
        try edit(entry) { text, current in
            text.replaceSubrange(current.range, with: current.rebuilt(body: body))
        }
    }

    /// Deletes `entry` from the file under the same rule, together with its images that nothing else links to.
    public func delete(_ entry: InboxEntry) throws -> EditResult {
        try edit(entry) { text, current in
            text.removeSubrange(current.removalRange(in: text))
        }
    }

    private func edit(_ entry: InboxEntry, _ change: (inout String, InboxEntry) -> Void) throws -> EditResult {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .notFound }
        var text = try String(contentsOf: fileURL, encoding: .utf8)
        let found = InboxEntry.entries(in: text, imagesFolder: Self.imagesFolderName(for: fileURL)).filter { $0.id == entry.id }
        guard let current = found.last else { return .notFound }
        guard found.count == 1, current.raw == entry.raw else { return .modified }
        change(&text, current)
        try Data(text.utf8).write(to: fileURL, options: .atomic)
        removeUnlinkedImages(current.imageNames)
        return .done
    }

    /// Deletes those of `names` that no Markdown file in the notebook's folder links to any more.
    func removeUnlinkedImages(_ names: [String]) {
        guard !names.isEmpty else { return }
        let folder = fileURL.deletingLastPathComponent()
        let texts = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "md" }
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        let imagesFolder = Self.imagesFolderName(for: fileURL)
        for name in names {
            let encoded = String(Self.linkTarget(imagesFolder, name).dropFirst(Self.linkTarget(imagesFolder, "").count))
            if texts.contains(where: { $0.contains(name) || $0.contains(encoded) }) { continue }
            try? FileManager.default.removeItem(at: imagesDirectory.appendingPathComponent(name))
        }
    }
}
