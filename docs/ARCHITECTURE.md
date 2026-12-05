# Architecture

## Capture pipeline

```
mouse down / drag / up (CGEvent tap, mouse events only)
  -> MouseSelectionGesture: was this a selection (drag or double-click), not a plain click?
  -> resolve the app under the pointer at mouse-up (PID, bundle ID, name)
  -> CapturePolicy: skip own app, ignored apps, Secure Input
  -> 100 ms debounce, then a serial capture queue (a newer gesture cancels older work)
  -> AXSelectionReader
  -> if AX found nothing: ClipboardFallbackReader (per CopyFallbackPolicy)
  -> SelectionState accepts the result only if its sequence number is still the latest
  -> preview in the bottom bar (memory only)
```

The event monitor prefers a passive, listen-only `CGEvent` session tap for mouse down/drag/up and falls back to an `NSEvent` global monitor. Source and privacy checks are resolved at mouse-up, so clicking into another app does not invalidate a legitimate selection.

### Reading the selection with Accessibility

`AXSelectionReader` starts from the focused element and the element under the pointer, then explores a bounded neighbourhood (ancestors up to the window, a few levels of descendants; at most 180 nodes / 600 ms; each AX call has its own timeout). For each candidate it tries, in order:

1. `AXSelectedText`;
2. `AXSelectedTextMarkerRange` + `AXStringForTextMarkerRange` (WebKit / Chromium web content);
3. `AXSelectedTextRange(s)` + `AXStringForRange`, or a slice of `AXValue`.

Before the first read in an app (and whenever an app is activated) it sets `AXManualAccessibility = true` on the application element. That is Electron's documented switch for turning on its accessibility tree, which is off by default; it is set through the public `AXUIElementSetAttributeValue`.

Password fields (`AXSecureTextField`) are never read. More than 100,000 characters is rejected with a message rather than silently truncated.

### Copy fallback

Some apps expose no selected text through AX (WeChat, terminal emulators in some states, custom-drawn views). If AX returns empty / unsupported / timeout for a mouse selection, `CopyFallbackPolicy` decides:

- **menuOnly** (any app, when `copyFallbackAllApps` is on): press the app's own *enabled* Copy menu item via AX.
- **menuOrKey** (apps on the `copyFallbackApps` allowlist): as above, and if no usable Copy item exists, post ⌘C.
- **never**: Finder, Dock, SystemUIServer and similar places where a drag moves files or icons.

`PasteboardArchive` snapshots every item and type on the pasteboard first. If nothing is written within 600 ms there was no selection and the clipboard was never touched. Otherwise the plain text is read and the snapshot restored, guarded by `changeCount`. If another write races with the restore, the newer content wins and the old snapshot stays in memory for manual recovery. Non-text copies (files, images) are restored silently. If the current pasteboard holds concealed, transient or promised types (e.g. a copied password), it cannot be archived safely, so no copy is attempted and the bar reports a clipboard issue instead.

## Saving

Clicking **Save** freezes the current preview (UUID + text + source) into `SaveLedger` and hands it to a serial disk queue. `InboxFileStore` appends one entry to the end of the clip file through a `FileHandle`, never rewriting existing content. The entry ends with `<!-- clip:UUID -->`, which makes retries idempotent. A failed save stays in the ledger with a retry action even after newer selections. Quitting waits for the disk queue and cancels if a save failed.

**Notes.** "记一条灵感" opens a separate, ordinary key window (`NoteWindowController`), because the bar never becomes key and cannot take typing. A note is a `ClipRecord` with `sourceBundleID == "note"` and an optional `ClipExcerpt` (the bar's current selection, if the user ticks it); it goes through the same preview, ledger, append and undo path as a selection, rendered with `· 灵感` in the heading and the excerpt under `原文：`. A note may also carry `ClipContext` (app, window title and URL of the app that was in front when the window opened, read once through `AXSelectionReader.sourceContext` on the capture queue, skipped for ignored apps) and `ClipImage`s. Images come only from the user: ⌘V, drag and drop, or a file picker in the note window (`NoteTextView` intercepts paste/drop; text wins when the pasteboard also has text, except a lone URL). PNG/JPEG/GIF/WebP bytes are kept as is, other formats are converted to PNG. On save, `InboxFileStore.append` writes the images into `<notebook>-images/` next to the file before appending the entry with relative `![](…)` links; a file with the same name and bytes (a retry) is reused, a different one is never overwritten. Undo removes the note's images only when it removes the entry. The draft (text and images) lives in memory only. Since an accessory app has no menu bar, the app installs a hidden main menu with an Edit menu so ⌘C/⌘V/⌘A/⌘Z work in its text fields.

Undo (`InboxFileStore.remove`) re-renders the entry for that clip and deletes it only if that exact text is still in the file (searching from the end); an entry the user has edited is reported as modified and left alone. This is the one place the file is rewritten (atomically). Only the most recent save can be undone.

**Editing earlier records.** `InboxEntry.entries(in:)` reads the records back from the file by their `<!-- clip:UUID -->` markers: a record runs from the last `### ` heading before its marker to the marker, with an optional `> 来源：` line, then the body. Text the user wrote between records belongs to none. `RecordsWindowController` lists them (newest first) and edits the body as raw Markdown. `InboxFileStore.replace` / `delete` re-read the file on the disk queue and apply the change only if exactly one record has that id and its text is still byte-for-byte what was read (`.modified` otherwise, `.notFound` if gone); heading, source line, marker and the rest of the file are kept, and the file is written atomically. Delete also removes the blank line before the record and the `---` rule after it, so deleting an untouched last record restores the file exactly. Images the record linked to are deleted afterwards only if no `.md` file in the notebook's folder still links them. Bodies with a `### ` line or a marker are refused, since they would split the record. After an edit, the bar drops undo for that record (it would no longer match).

**Notebooks.** `NotebookList` (UserDefaults `notebooks`, current = `inboxFilePath`) holds the files the user switches between; the current one receives every save. A new notebook is `<root>/<name>/<name>.md`. Each save freezes its target file when Save is clicked (`saveTargets`), so switching notebooks while a save is pending or failed never redirects it, and undo always goes to the file the entry was written to. Removing a notebook from the list never deletes files.

If the clip file lives inside an Obsidian vault (a parent directory contains `.obsidian`), "Open clip file" uses an `obsidian://` URL; otherwise the file opens in the default app.

## UI

A borderless, non-activating `NSPanel` at the bottom of the screen (58 pt high, width resizable, frame autosaved as `ClipperBar`). It never becomes key, so it does not steal focus from the app you are reading. A horizontal `NSStackView` puts the icon and text in its leading gravity area and the buttons in its trailing area, so the buttons stay on the right edge. The primary button is drawn by hand (`PillButton`) because a stock bezel button renders gray in a window that is never key. Pinned = `.floating` level and visible over full-screen apps; unpinned = `.normal` level.

## References

- Apple: [AXUIElementCopyAttributeValue](https://developer.apple.com/documentation/applicationservices/1462085-axuielementcopyattributevalue), [kAXSelectedTextAttribute](https://developer.apple.com/documentation/applicationservices/kaxselectedtextattribute), [NSEvent global monitors](https://developer.apple.com/documentation/appkit/nsevent/addglobalmonitorforevents(matching:handler:)), [nonactivatingPanel](https://developer.apple.com/documentation/appkit/nswindow/stylemask-swift.struct/nonactivatingpanel)
- Electron: [AXManualAccessibility](https://www.electronjs.org/docs/latest/tutorial/accessibility)
- Prior art studied for usage and permission guidance (no code copied): [Easydict](https://github.com/tisfeng/Easydict) (GPL-3.0)
