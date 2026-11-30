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
    public var isNote: Bool { sourceBundleID == Self.noteBundleID }
    public init(id: UUID = UUID(), createdAt: Date = Date(), capturedAt: Date = Date(), sourceApp: String, sourceBundleID: String, sourceTitle: String? = nil, sourceURL: String? = nil, text: String, excerpt: ClipExcerpt? = nil) {
        self.id = id; self.createdAt = createdAt; self.capturedAt = capturedAt
        self.sourceApp = sourceApp; self.sourceBundleID = sourceBundleID
        self.sourceTitle = sourceTitle; self.sourceURL = sourceURL; self.text = text; self.excerpt = excerpt
    }
    /// A note typed by hand, optionally carrying the selection it was written about.
    public static func note(_ text: String, excerpt: ClipExcerpt? = nil, at date: Date = Date()) -> ClipRecord {
        ClipRecord(createdAt: date, capturedAt: date, sourceApp: noteSourceApp, sourceBundleID: noteBundleID, text: text, excerpt: excerpt)
    }
}
