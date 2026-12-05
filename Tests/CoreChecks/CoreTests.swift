import Foundation
import ClipperCore

final class CoreTests {
    func testLatestWinsAndPauseDiscardsPendingCapture() {
        var state = SelectionState()
        let old = state.beginCapture(), new = state.beginCapture()
        state.accept(record("old"), sequence: old)
        XCTAssertNil(state.preview)
        state.accept(record("new"), sequence: new)
        XCTAssertEqual(state.preview?.text, "new")
        let pending = state.beginCapture()
        state.setPaused(true)
        state.accept(record("late"), sequence: pending)
        XCTAssertEqual(state.preview?.text, "new")
    }
    func testEmptyRetainsPreviewAndSaveAcknowledgesOnlyFrozenID() {
        var state = SelectionState()
        state.accept(record("first"), sequence: state.beginCapture())
        let frozen = state.preview!
        state.accept(record("   \n"), sequence: state.beginCapture())
        XCTAssertEqual(state.preview?.id, frozen.id)
        state.accept(record("second"), sequence: state.beginCapture())
        state.markSaved(frozen.id)
        XCTAssertFalse(state.isSaved)
        state.markSaved(state.preview!.id)
        XCTAssertTrue(state.isSaved)
    }
    func testRoundTripEscapingUnicodeAndIdempotentSave() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MarkdownFileStore(root: root)
        let clip = ClipRecord(sourceApp: "Chrome: \"test\"\n你好", sourceBundleID: "com.test", sourceTitle: "a\\b", text: "中文 👨‍👩‍👧‍👦\n# Heading\n---\n```\n\n")
        let url = try store.save(clip)
        try XCTAssertEqual(try store.save(clip), url)
        let restored = try XCTUnwrap(store.load().records.first)
        XCTAssertEqual(restored.id, clip.id)
        XCTAssertEqual(restored.text, clip.text)
        XCTAssertEqual(restored.sourceApp, clip.sourceApp)
        XCTAssertEqual(restored.sourceTitle, clip.sourceTitle)
        XCTAssertEqual(restored.createdAt.timeIntervalSince1970, clip.createdAt.timeIntervalSince1970, accuracy: 0.001)
        let raw = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(raw.contains("source_app: \"Chrome: \\\"test\\\"\\n你好\""))
        XCTAssertTrue(raw.hasSuffix(clip.text))
    }
    func testWriteFailureThrowsAndDoesNotProduceRecord() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("block directory".utf8).write(to: root)
        XCTAssertThrowsError(try MarkdownFileStore(root: root).save(record("keep for retry")))
    }
    func testLongTextAndDistinctUUIDsDoNotCollide() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MarkdownFileStore(root: root)
        let a = record(String(repeating: "你好🙂\n", count: 25000)), b = record("b")
        try XCTAssertNotEqual(try store.save(a), try store.save(b))
        try XCTAssertEqual(try store.load().records.count, 2)
        try XCTAssertTrue(try store.load().records.contains { $0.id == a.id && $0.text == a.text })
    }
    func testPrivacyExcludesOwnIgnoredAndSecureContexts() {
        XCTAssertFalse(CapturePolicy.allows(bundleID: "self", ownBundleID: "self", ignored: [], secure: false))
        XCTAssertFalse(CapturePolicy.allows(bundleID: "secret", ownBundleID: "self", ignored: ["secret"], secure: false))
        XCTAssertFalse(CapturePolicy.allows(bundleID: "chrome", ownBundleID: "self", ignored: [], secure: true))
        XCTAssertTrue(CapturePolicy.allows(bundleID: "chrome", ownBundleID: "self", ignored: [], secure: false))
    }
    private func record(_ text: String) -> ClipRecord { ClipRecord(sourceApp: "Test", sourceBundleID: "com.test", text: text) }
}

extension CoreTests {
    func testClearInvalidatesPendingAndResumeDoesNotResurrectOldResult() {
        var state = SelectionState()
        let pending = state.beginCapture()
        state.clear()
        state.accept(record("must not return"), sequence: pending)
        XCTAssertNil(state.preview)
        let old = state.beginCapture()
        state.setPaused(true); state.setPaused(false)
        state.accept(record("stale before pause"), sequence: old)
        XCTAssertNil(state.preview)
        state.accept(record("fresh"), sequence: state.beginCapture())
        XCTAssertEqual(state.preview?.text, "fresh")
    }
    func testCorruptFileIsReportedWithoutHidingValidRecord() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MarkdownFileStore(root: root)
        _ = try store.save(record("valid"))
        try Data("---\nid: invalid\n---\n\nbroken".utf8).write(to: root.appendingPathComponent("broken.md"))
        let result = try store.load()
        XCTAssertEqual(result.records.count, 1)
        XCTAssertEqual(result.records.first?.text, "valid")
        XCTAssertEqual(result.unreadableFiles, 1)
    }
    func testConflictingContentCannotOverwriteSavedFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MarkdownFileStore(root: root), a = record("original")
        let b = ClipRecord(id: a.id, createdAt: a.createdAt, capturedAt: a.capturedAt, sourceApp: a.sourceApp, sourceBundleID: a.sourceBundleID, text: "changed")
        try store.save(a)
        XCTAssertThrowsError(try store.save(b))
        try XCTAssertEqual(try store.load().records.first?.text, "original")
    }
    func testNullMetadataAndTextBoundariesArePreserved() throws {
        for body in ["\nleading\n\ntrailing\n", "---\nkey: value\n", "🙂中文\u{2028}line", "<script>alert(1)</script>"] {
            let original = record(body)
            let parsed = try MarkdownFileStore.parse(MarkdownFileStore.markdown(original))
            XCTAssertEqual(parsed.text, body)
            XCTAssertNil(parsed.sourceURL)
            XCTAssertNil(parsed.sourceTitle)
        }
    }
}

extension CoreTests {
    func testExplicitManualPasteWorksWhileAutomaticCaptureIsPaused() {
        var state = SelectionState(); state.setPaused(true)
        state.setManualPreview(record("manual"))
        XCTAssertEqual(state.preview?.text, "manual")
        XCTAssertTrue(state.paused)
        state.accept(record("automatic"), sequence: state.beginCapture())
        XCTAssertEqual(state.preview?.text, "manual")
    }
}

extension CoreTests {
    func testFailedFrozenSaveSurvivesNewSelectionAndCanRetry() {
        let a = record("A"), b = record("B")
        var state = SelectionState(), ledger = SaveLedger()
        state.setManualPreview(a)
        XCTAssertTrue(ledger.begin(a)); XCTAssertFalse(ledger.begin(a))
        state.setManualPreview(b)
        ledger.finish(a.id, succeeded: false)
        XCTAssertEqual(ledger.failed[a.id]?.text, "A")
        XCTAssertEqual(state.preview?.text, "B")
        XCTAssertTrue(ledger.pending.isEmpty)
        XCTAssertTrue(ledger.begin(a)); ledger.finish(a.id, succeeded: true)
        XCTAssertTrue(ledger.failed.isEmpty)
    }
    func testHistoryKeepsPhysicalURLsAfterRenameAndDuplicateMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MarkdownFileStore(root: root), clip = record("renamed")
        let original = try store.save(clip), renamed = root.appendingPathComponent("renamed.md")
        try FileManager.default.moveItem(at: original, to: renamed)
        let copied = root.appendingPathComponent("copied.md")
        try FileManager.default.copyItem(at: renamed, to: copied)
        let history = try store.load()
        XCTAssertEqual(Set(history.entries.map { $0.url.resolvingSymlinksInPath() }), Set([renamed.resolvingSymlinksInPath(), copied.resolvingSymlinksInPath()]))
        XCTAssertEqual(history.records.count, 2)
    }
    func testMouseGestureAcceptsActivationDragAndRejectsOrdinaryClick() {
        var gesture = MouseSelectionGesture()
        gesture.down(x: 10, y: 10); gesture.move()
        XCTAssertTrue(gesture.finish(x: 100, y: 10, clicks: 1, shift: false))
        gesture.down(x: 10, y: 10)
        XCTAssertFalse(gesture.finish(x: 10, y: 10, clicks: 1, shift: false))
        gesture.down(x: 10, y: 10)
        XCTAssertTrue(gesture.finish(x: 10, y: 10, clicks: 2, shift: false))
        gesture.down(x: 10, y: 10); gesture.clear()
        XCTAssertFalse(gesture.finish(x: 100, y: 10, clicks: 1, shift: false))
    }
}

extension CoreTests {
    func testDuplicatePreviewAndManualPasteDoNotSuppressLaterAutomaticSelection() {
        var state = SelectionState()
        let a = record("A")
        state.accept(a, sequence: state.beginCapture())
        state.accept(record("A"), sequence: state.beginCapture())
        XCTAssertEqual(state.preview?.id, a.id)
        state.markSaved(a.id)
        state.accept(record("A"), sequence: state.beginCapture())
        XCTAssertFalse(state.isSaved)
        XCTAssertNotEqual(state.preview?.id, a.id)
        state.setManualPreview(record("B"))
        state.accept(record("A"), sequence: state.beginCapture())
        XCTAssertEqual(state.preview?.text, "A")
    }
}

extension CoreTests {
    func testPublicAXUTF16RangesPreserveUnicodeAndRejectInvalidBounds() {
        XCTAssertEqual(SelectionTextRange.extract(from: "A🙂中文B", ranges: [NSRange(location: 1, length: 4)]), "🙂中文")
        XCTAssertEqual(SelectionTextRange.extract(from: "first / second", ranges: [NSRange(location: 0, length: 5), NSRange(location: 8, length: 6)]), "first\nsecond")
        XCTAssertNil(SelectionTextRange.extract(from: "abc", ranges: [NSRange(location: 9, length: 1)]))
        XCTAssertNil(SelectionTextRange.extract(from: "abc", ranges: [NSRange(location: 1, length: Int.max)]))
        XCTAssertNil(SelectionTextRange.extract(from: "🙂", ranges: [NSRange(location: 1, length: 1)]))
        XCTAssertNil(SelectionTextRange.extract(from: "abc", ranges: [NSRange(location: 1, length: 0)]))
    }
}

extension CoreTests {
    func testInboxEntryQuotesBodyAndCarriesSource() {
        let clip = ClipRecord(capturedAt: Date(timeIntervalSince1970: 0), sourceApp: "Google Chrome", sourceBundleID: "com.google.Chrome", sourceTitle: "标题\n两行", sourceURL: "https://example.com/a", text: "# 不是标题\n\n---\n中文 👋")
        let entry = InboxFileStore.entry(for: clip, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(entry.contains("### 1970-01-01 00:00 · Google Chrome"))
        XCTAssertTrue(entry.contains("> 来源：Google Chrome — 标题 两行 · <https://example.com/a>"))
        XCTAssertTrue(entry.contains("> # 不是标题\n>\n> ---\n> 中文 👋"))
        XCTAssertTrue(entry.contains(InboxFileStore.marker(clip.id)))
        XCTAssertFalse(entry.contains("\n# 不是标题"))
    }
    func testInboxAppendCreatesHeaderKeepsUserEditsAndIsIdempotent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = InboxFileStore(fileURL: dir.appendingPathComponent("Inbox/划词摘录.md"))
        let a = record("第一条"), b = record("第二条")
        try store.append(a)
        var text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix(InboxFileStore.header))
        // User organizes: deletes everything after the header and adds a note without trailing newline.
        try (InboxFileStore.header + "我的整理笔记").write(to: store.fileURL, atomically: true, encoding: .utf8)
        try store.append(b); try store.append(b)
        text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertTrue(text.contains("我的整理笔记\n"))
        XCTAssertFalse(text.contains("> 第一条"))
        XCTAssertEqual(text.components(separatedBy: InboxFileStore.marker(b.id)).count, 2)
    }

    func testInboxRemoveUndoesOnlyTheUntouchedEntry() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = InboxFileStore(fileURL: dir.appendingPathComponent("划词摘录.md"))
        let a = record("第一条"), b = record("第二条"), c = record("第三条")
        try store.append(a); try store.append(b); try store.append(c)
        try XCTAssertEqual(try store.remove(b), .removed)
        var text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix(InboxFileStore.header))
        XCTAssertTrue(text.contains("> 第一条")); XCTAssertTrue(text.contains("> 第三条"))
        XCTAssertFalse(text.contains("> 第二条")); XCTAssertFalse(text.contains(InboxFileStore.marker(b.id)))
        try XCTAssertEqual(try store.remove(b), .notFound)
        // An entry the user edited is never deleted.
        try text.replacingOccurrences(of: "> 第三条", with: "> 第三条（我的批注）").write(to: store.fileURL, atomically: true, encoding: .utf8)
        try XCTAssertEqual(try store.remove(c), .modified)
        text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertTrue(text.contains("我的批注")); XCTAssertTrue(text.contains("> 第一条"))
    }
    func testNoteEntryWithAndWithoutExcerptAndUndo() throws {
        let utc = TimeZone(identifier: "UTC")!
        let date = Date(timeIntervalSince1970: 0)
        let plain = ClipRecord.note("一个想法\n### 不是标题", at: date)
        XCTAssertTrue(plain.isNote)
        let entry = InboxFileStore.entry(for: plain, timeZone: utc)
        XCTAssertTrue(entry.contains("### 1970-01-01 00:00 · 灵感\n> 来源：手动记录\n\n> 一个想法\n> ### 不是标题\n"))
        XCTAssertFalse(entry.contains("原文："))
        let excerpt = ClipExcerpt(sourceApp: "Google Chrome", sourceTitle: "Page", sourceURL: "https://example.com", text: "原句")
        let withQuote = ClipRecord.note("读后感", excerpt: excerpt, at: date)
        let quoted = InboxFileStore.entry(for: withQuote, timeZone: utc)
        XCTAssertTrue(quoted.contains("> 来源：手动记录 · 附摘录：Google Chrome — Page · <https://example.com>\n\n> 读后感\n\n原文：\n> 原句\n"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = InboxFileStore(fileURL: dir.appendingPathComponent("划词摘录.md"))
        try store.append(withQuote); try store.append(withQuote)
        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: InboxFileStore.marker(withQuote.id)).count, 2)
        try XCTAssertEqual(try store.remove(withQuote), .removed)
        let after = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(after.contains("读后感")); XCTAssertTrue(after.hasPrefix(InboxFileStore.header))
    }

    func testNoteWithImagesAndContextWritesFilesAndUndoRemovesThem() throws {
        let utc = TimeZone(identifier: "UTC")!
        let date = Date(timeIntervalSince1970: 0)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]), jpg = Data([0xFF, 0xD8, 9])
        let context = ClipContext(app: "Google Chrome", title: "某视频", url: "https://example.com/v")
        let note = ClipRecord.note("这里讲得好", context: context, images: [(png, "PNG"), (jpg, "jpg")], at: date)
        XCTAssertEqual(note.imageCount, 2)
        XCTAssertTrue(note.images![0].name.hasPrefix("1970-01-01-")); XCTAssertTrue(note.images![0].name.hasSuffix("-1.png"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = InboxFileStore(fileURL: dir.appendingPathComponent("视频 学习/视频 学习.md"))
        XCTAssertEqual(store.imagesDirectory.lastPathComponent, "视频 学习-images")
        let entry = store.entry(for: note, timeZone: utc)
        XCTAssertTrue(entry.contains("> 来源：手动记录 · 当时在看：Google Chrome — 某视频 · <https://example.com/v>\n\n> 这里讲得好\n\n![](视频%20学习-images/\(note.images![0].name))\n\n![](视频%20学习-images/\(note.images![1].name))\n"))
        try store.append(note); try store.append(note)
        let first = store.imagesDirectory.appendingPathComponent(note.images![0].name)
        try XCTAssertEqual(try Data(contentsOf: first), png)
        var text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix(InboxFileStore.header(title: "视频 学习")))
        XCTAssertEqual(text.components(separatedBy: InboxFileStore.marker(note.id)).count, 2)
        try XCTAssertEqual(try store.remove(note), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("这里讲得好"))
        // Images only, no text: still a valid note and preview.
        let picture = ClipRecord.note("  ", images: [(png, "png")], at: date)
        XCTAssertTrue(picture.hasContent)
        let pictureEntry = InboxFileStore.entry(for: picture, imagesFolder: "x-images", timeZone: utc)
        XCTAssertTrue(pictureEntry.contains("> 来源：手动记录\n\n![](x-images/"))
        var state = SelectionState(); state.setManualPreview(picture)
        XCTAssertEqual(state.preview?.id, picture.id)
        // A different file already sitting under the same name is never overwritten.
        let clash = ClipRecord.note("b", images: [(Data([7]), "png")], at: date)
        try FileManager.default.createDirectory(at: store.imagesDirectory, withIntermediateDirectories: true)
        try Data([8]).write(to: store.imagesDirectory.appendingPathComponent(clash.images![0].name))
        XCTAssertThrowsError(try store.append(clash))
        try XCTAssertEqual(try Data(contentsOf: store.imagesDirectory.appendingPathComponent(clash.images![0].name)), Data([8]))
    }
    func testNotebookListSelectRemoveAndNames() {
        var list = NotebookList(paths: ["/a/划词摘录.md", "/a/划词摘录.md", "/a/b/../视频.md"], current: "/a/划词摘录.md")
        XCTAssertEqual(list.paths, ["/a/划词摘录.md", "/a/视频.md"])
        list.select("/x/视频.md")
        XCTAssertEqual(list.current, "/x/视频.md"); XCTAssertEqual(list.paths.count, 3)
        XCTAssertEqual(list.displayName("/x/视频.md"), "视频（x）"); XCTAssertEqual(list.displayName("/a/划词摘录.md"), "划词摘录")
        XCTAssertTrue(list.remove("/x/视频.md")); XCTAssertEqual(list.current, "/a/划词摘录.md")
        XCTAssertTrue(list.remove("/a/视频.md")); XCTAssertFalse(list.remove("/a/划词摘录.md"))
        XCTAssertEqual(NotebookList.sanitizedName("  ../读书:笔记/a.md "), "-读书-笔记-a")
        XCTAssertNil(NotebookList.sanitizedName(" ... "))
        XCTAssertEqual(NotebookList.newNotebookFile(root: URL(fileURLWithPath: "/r"), name: "视频").path, "/r/视频/视频.md")
    }
    func testInboxEntriesEditAndDeleteKeepTheRestOfTheFile() throws {
        let utc = TimeZone(identifier: "UTC")!
        let date = Date(timeIntervalSince1970: 0)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = InboxFileStore(fileURL: dir.appendingPathComponent("读书/读书.md"))
        let a = ClipRecord(capturedAt: date, sourceApp: "Safari", sourceBundleID: "com.apple.Safari", text: "第一段\n第二段")
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1])
        let b = ClipRecord.note("想法", images: [(png, "png")], at: date)
        let c = ClipRecord.note("第三条", at: date)
        try store.append(a); try store.append(b)
        // The user writes between records; that text belongs to no record and must survive.
        let handle = try FileHandle(forWritingTo: store.fileURL); try handle.seekToEnd(); try handle.write(contentsOf: Data("\n我自己的整理\n".utf8)); try handle.close()
        try store.append(c)
        var entries = try store.readEntries()
        XCTAssertEqual(entries.map(\.id), [a.id, b.id, c.id])
        XCTAssertEqual(entries[0].source, "> 来源：Safari")
        XCTAssertEqual(entries[0].body, "> 第一段\n> 第二段")
        XCTAssertEqual(entries[0].preview, "第一段")
        XCTAssertEqual(entries[1].imageNames, [b.images![0].name])
        XCTAssertTrue(entries[1].heading.hasSuffix("· 灵感"))
        _ = utc
        // Edit: only the body of that record changes.
        let before = try String(contentsOf: store.fileURL, encoding: .utf8)
        try XCTAssertEqual(try store.replace(entries[0], body: "> 改过的\n\n补一句"), .done)
        var text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertEqual(text, before.replacingOccurrences(of: "> 第一段\n> 第二段", with: "> 改过的\n\n补一句"))
        // A stale copy (read before the edit) is refused.
        try XCTAssertEqual(try store.replace(entries[0], body: "旧"), .modified)
        try XCTAssertEqual(try store.delete(entries[0]), .modified)
        entries = try store.readEntries()
        XCTAssertEqual(entries[0].body, "> 改过的\n\n补一句")
        // Removing the image line from a note deletes the now-unlinked image file.
        let image = store.imagesDirectory.appendingPathComponent(b.images![0].name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))
        try XCTAssertEqual(try store.replace(entries[1], body: "> 想法（无图）"), .done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: image.path))
        // Delete: the record, its blank line and rule go; the user's text and other records stay.
        entries = try store.readEntries()
        try XCTAssertEqual(try store.delete(entries[1]), .done)
        text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("想法（无图）")); XCTAssertTrue(text.contains("我自己的整理")); XCTAssertTrue(text.contains("第三条"))
        XCTAssertFalse(text.contains("---\n\n---"))
        try XCTAssertEqual(try store.delete(entries[1]), .notFound)
        try XCTAssertEqual(try store.readEntries().map(\.id), [a.id, c.id])
        // Deleting the untouched last record restores the file exactly as before it was appended.
        let c2 = ClipRecord.note("再一条", at: date)
        let beforeAppend = try String(contentsOf: store.fileURL, encoding: .utf8)
        try store.append(c2)
        try XCTAssertEqual(try store.delete(try store.readEntries().last!), .done)
        try XCTAssertEqual(try String(contentsOf: store.fileURL, encoding: .utf8), beforeAppend)
        // Bodies that would split a record are refused.
        XCTAssertNil(InboxEntry.problem(withBody: "> ok"))
        XCTAssertTrue(InboxEntry.problem(withBody: "### 新标题") != nil)
        XCTAssertTrue(InboxEntry.problem(withBody: "  \n ") != nil)
    }
}
