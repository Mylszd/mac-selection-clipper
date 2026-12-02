import Foundation

/// The notebooks the user switches between. Each notebook is one Markdown file (plus its
/// `<name>-images/` folder); exactly one is current and receives every save.
/// Removing a notebook from the list never deletes its file.
public struct NotebookList: Equatable {
    public private(set) var paths: [String]
    public private(set) var current: String

    public init(paths: [String], current: String) {
        let current = Self.standardize(current)
        var seen = Set<String>(), list = [String]()
        for path in paths.map(Self.standardize) + [current] where !path.isEmpty && seen.insert(path).inserted { list.append(path) }
        self.paths = list; self.current = current
    }
    public static func standardize(_ path: String) -> String {
        let expanded = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        return expanded.isEmpty ? "" : URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    /// Makes `path` current, adding it to the list if needed.
    public mutating func select(_ path: String) {
        let path = Self.standardize(path)
        guard !path.isEmpty else { return }
        if !paths.contains(path) { paths.append(path) }
        current = path
    }
    /// Takes a notebook off the list (the last one cannot be removed). If it was current,
    /// the first remaining notebook becomes current.
    @discardableResult public mutating func remove(_ path: String) -> Bool {
        let path = Self.standardize(path)
        guard paths.count > 1, let index = paths.firstIndex(of: path) else { return false }
        paths.remove(at: index)
        if current == path { current = paths[0] }
        return true
    }

    /// File name without `.md`; when two notebooks share a name, the folder is added.
    public func displayName(_ path: String) -> String {
        let url = URL(fileURLWithPath: path), name = url.deletingPathExtension().lastPathComponent
        let clash = paths.filter { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent == name }.count > 1
        return clash ? "\(name)（\(url.deletingLastPathComponent().lastPathComponent)）" : name
    }
    public var currentName: String { displayName(current) }

    /// A safe folder/file name from what the user typed, or nil if nothing usable is left.
    public static func sanitizedName(_ raw: String) -> String? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .components(separatedBy: .newlines).joined(separator: " ")
        while name.hasPrefix(".") { name.removeFirst() }
        if name.lowercased().hasSuffix(".md") { name = String(name.dropLast(3)) }
        name = String(name.prefix(80)).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
    /// A new notebook gets its own folder: `<root>/<name>/<name>.md`.
    public static func newNotebookFile(root: URL, name: String) -> URL {
        root.appendingPathComponent(name, isDirectory: true).appendingPathComponent("\(name).md")
    }
}
