import Foundation

/// A selection attached to a hand-written note ("附上当前摘录").
public struct ClipExcerpt: Codable, Equatable {
    public let sourceApp: String
    public let sourceTitle: String?
    public let sourceURL: String?
    public let text: String
    public init(sourceApp: String, sourceTitle: String? = nil, sourceURL: String? = nil, text: String) {
        self.sourceApp = sourceApp; self.sourceTitle = sourceTitle; self.sourceURL = sourceURL; self.text = text
    }
    public init(_ clip: ClipRecord) {
        self.init(sourceApp: clip.sourceApp, sourceTitle: clip.sourceTitle, sourceURL: clip.sourceURL, text: clip.text)
    }
}

/// What the user was looking at when they wrote a note ("记下当时在看"): the app that was
/// in front, its window title and page/document URL. No text is read from it.
public struct ClipContext: Codable, Equatable {
    public let app: String
    public let title: String?
    public let url: String?
    public init(app: String, title: String? = nil, url: String? = nil) { self.app = app; self.title = title; self.url = url }
}

/// An image pasted or dropped into a note. `name` is the file name it is saved under,
/// in the notebook's images folder; `data` is the exact bytes to write.
public struct ClipImage: Codable, Equatable {
    public let name: String
    public let data: Data
    public init(name: String, data: Data) { self.name = name; self.data = data }
}

public struct ClipRecord: Codable, Equatable, Identifiable {
    /// `sourceBundleID` of a note typed by hand in the app (灵感) rather than selected elsewhere.
    public static let noteBundleID = "note"
    public static let noteSourceApp = "灵感"

    public let id: UUID
    public let createdAt: Date
    public let capturedAt: Date
    public let sourceApp: String
    public let sourceBundleID: String
    public let sourceTitle: String?
    public let sourceURL: String?
    public let text: String
    /// Only for notes: the selection the user chose to keep with the note.
    public let excerpt: ClipExcerpt?
    /// Only for notes: the window the user was looking at.
    public let context: ClipContext?
    /// Only for notes: pasted/dropped images, saved next to the notebook file.
    public let images: [ClipImage]?
    public var isNote: Bool { sourceBundleID == Self.noteBundleID }
    public var imageCount: Int { images?.count ?? 0 }
    /// A note may be images only; a selection always has text.
    public var hasContent: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || imageCount > 0 }
    public init(id: UUID = UUID(), createdAt: Date = Date(), capturedAt: Date = Date(), sourceApp: String, sourceBundleID: String, sourceTitle: String? = nil, sourceURL: String? = nil, text: String, excerpt: ClipExcerpt? = nil, context: ClipContext? = nil, images: [ClipImage]? = nil) {
        self.id = id; self.createdAt = createdAt; self.capturedAt = capturedAt
        self.sourceApp = sourceApp; self.sourceBundleID = sourceBundleID
        self.sourceTitle = sourceTitle; self.sourceURL = sourceURL; self.text = text; self.excerpt = excerpt
        self.context = context; self.images = images
    }
    /// A note typed by hand, optionally carrying the selection it was written about, the window
    /// the user was looking at, and images. Images get unique names like `2026-12-02-153012-ab12-1.png`.
    public static func note(_ text: String, excerpt: ClipExcerpt? = nil, context: ClipContext? = nil, images: [(data: Data, ext: String)] = [], at date: Date = Date()) -> ClipRecord {
        let id = UUID()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let stamp = "\(formatter.string(from: date))-\(id.uuidString.prefix(4).lowercased())"
        let named = images.enumerated().map { ClipImage(name: "\(stamp)-\($0.offset + 1).\($0.element.ext.lowercased())", data: $0.element.data) }
        return ClipRecord(id: id, createdAt: date, capturedAt: date, sourceApp: noteSourceApp, sourceBundleID: noteBundleID, text: text, excerpt: excerpt, context: context, images: named.isEmpty ? nil : named)
    }
}
