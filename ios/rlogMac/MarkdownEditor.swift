import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension EnvironmentValues {
    /// ⌘+ and ⌘− resize the note's text from anywhere in its window, not only while typing in it.
    /// For a note that sits beside something else that would take those keys (Review's map).
    @Entry var noteResizesFromAnywhere = false
    /// A defaults key to keep the note's scroll position under, so it reopens where it was left.
    @Entry var noteScrollKey: String?
}

struct MarkdownEditor: NSViewRepresentable {
    @Binding var text: String
    let textOnly: Bool
    let exitFocus: () -> Void
    let focusRequest: UUID?

    let size: CGFloat
    let typewriter: Bool
    let resize: (Int) -> Void
    /// The note's photos: attachment id to its path under MediaStore.root.
    let photos: [String: String]
    /// Pictures pasted, dropped or picked: the embeds are already in the text under these ids.
    let onPhotos: ([(id: String, photo: IncomingPhoto)]) -> Void
    let handle: EditorHandle
    /// Note names to offer for what's been typed after `[[`.
    var noteNames: (String) -> [String] = { _ in [] }
    /// Opens the note a clicked `[[name]]` points at; false when there is none.
    var openLink: (String) -> Bool = { _ in false }
    /// Whether a `[[name]]` has somewhere to go; those that don't are drawn fainter.
    var linkExists: ((String) -> Bool)?

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = MarkdownTextView(frame: .zero)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.drawsBackground = false
        view.typingAttributes = MarkdownStyle.base(15)
        view.insertionPointColor = NSColor(Theme.teal)
        view.registerForDraggedTypes([.fileURL, .png, .tiff, .string])
        scroll.documentView = view
        view.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let view = scroll.documentView as! MarkdownTextView
        context.coordinator.text = $text
        view.resize = resize
        view.resizesFromAnywhere = context.environment.noteResizesFromAnywhere
        view.scrollKey = context.environment.noteScrollKey
        view.onPhotos = onPhotos
        view.noteNames = noteNames
        view.openLink = openLink
        view.linkExists = linkExists
        handle.insertPhotos = { [weak view] in view?.insert($0) }
        view.cache.paths = photos
        if view.size != size {
            view.size = size
            view.updateInsets()
            view.decorate()
        }
        view.typewriter = typewriter
        view.exitFocus = textOnly ? exitFocus : nil
        let jump = focusRequest != nil && focusRequest != context.coordinator.lastJump
        context.coordinator.lastJump = focusRequest
        if jump || (textOnly && !context.coordinator.wasFocused) {
            DispatchQueue.main.async { [weak view] in
                guard let view, jump || view.exitFocus != nil else { return }
                if jump && view.window?.firstResponder !== view {
                    view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
                }
                view.window?.makeFirstResponder(view)
                view.scrollRangeToVisible(view.selectedRange())
            }
        }
        context.coordinator.wasFocused = textOnly
        if view.string != text && !view.hasMarkedText() {
            let selection = view.selectedRange()
            // The steps recorded so far describe text that is about to be replaced.
            context.coordinator.undo.removeAllActions()
            view.string = text
            if NSMaxRange(selection) <= (text as NSString).length { view.setSelectedRange(selection) }
            view.decorate()
            view.follow()
            view.restoreScroll()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.undo.removeAllActions()
        (scroll.documentView as? MarkdownTextView)?.resizesFromAnywhere = false
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var wasFocused = false
        var lastJump: UUID?
        var text: Binding<String>
        /// This editor's own undo history. The window's would outlive the editor and keep
        /// steps aimed at a text view that's gone, and ⌘Z on one of those crashes.
        let undo = UndoManager()
        init(_ text: Binding<String>) { self.text = text }
        func undoManager(for view: NSTextView) -> UndoManager? { undo }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? MarkdownTextView else { return }
            text.wrappedValue = view.string
            view.decorate()
            view.follow()
            view.updateLinkMenu()
            view.trimCaret()
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? MarkdownTextView else { return }
            view.decorateIfMoved()
            view.follow()
            view.updateLinkMenu()
            view.trimCaret()
        }
    }
}

/// A capture's note or transcript: plain text in the app's own type, where `[[` offers note
/// names and a finished link is green and opens its note, as in a note.
struct LinkedTextEditor: NSViewRepresentable {
    @Binding var text: String
    var noteNames: (String) -> [String]
    var openLink: (String) -> Bool
    var linkExists: (String) -> Bool
    /// The height the whole text needs at this width.
    var onHeight: (CGFloat) -> Void
    var onFocus: (Bool) -> Void

    static let font = NSFont(name: "JetBrains Mono", size: 14) ?? .monospacedSystemFont(ofSize: 14, weight: .regular)
    static let lineSpacing: CGFloat = 4
    /// What one line takes, spacing included.
    static var lineHeight: CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: font)) + lineSpacing }

    static var attributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        return [.font: font, .foregroundColor: NSColor(Theme.fg), .paragraphStyle: paragraph]
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NestedScrollView()
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = MarkdownTextView(frame: .zero)
        view.plain = Self.attributes
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.drawsBackground = false
        view.typingAttributes = Self.attributes
        view.insertionPointColor = NSColor(Theme.teal)
        scroll.documentView = view
        view.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let view = scroll.documentView as! MarkdownTextView
        context.coordinator.text = $text
        view.noteNames = noteNames
        view.openLink = openLink
        view.linkExists = linkExists
        view.onHeight = onHeight
        view.onFocus = onFocus
        if view.string != text && !view.hasMarkedText() {
            context.coordinator.undo.removeAllActions()
            view.string = text
            view.decorate()
        }
    }

    func makeCoordinator() -> MarkdownEditor.Coordinator { .init($text) }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: MarkdownEditor.Coordinator) {
        coordinator.undo.removeAllActions()
    }

    /// With nothing of its own to scroll, lets the list it sits in have the wheel.
    final class NestedScrollView: NSScrollView {
        /// Always a scroll bar that floats over the text. One that takes its own strip (the
        /// system's choice with a mouse attached) narrows the text when it appears, the text
        /// rewraps a line taller, the box grows to fit, the bar goes away, and round it goes.
        override var scrollerStyle: NSScroller.Style {
            get { .overlay }
            set { super.scrollerStyle = .overlay }
        }

        override func scrollWheel(with event: NSEvent) {
            if (documentView?.frame.height ?? 0) <= contentSize.height + 1 {
                nextResponder?.scrollWheel(with: event)
            } else {
                super.scrollWheel(with: event)
            }
        }
    }
}

final class MarkdownTextView: NSTextView {
    var exitFocus: (() -> Void)?

    var resize: ((Int) -> Void)?
    var size: CGFloat = 15
    /// While set, ⌘+ and ⌘− in this window resize this note wherever the focus is.
    var resizesFromAnywhere = false {
        didSet {
            guard resizesFromAnywhere != oldValue else { return }
            if let keys { NSEvent.removeMonitor(keys) }
            keys = !resizesFromAnywhere ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, event.window === window,
                      window.attachedSheet == nil else { return event }
                let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
                guard flags == .command || flags == [.command, .shift] else { return event }
                switch event.charactersIgnoringModifiers {
                case "+", "=": resize?(1); return nil
                case "-": resize?(-1); return nil
                default: return event
                }
            }
        }
    }
    private var keys: Any?
    var onPhotos: ([(id: String, photo: IncomingPhoto)]) -> Void = { _ in }
    /// The clipboard; tests use their own.
    var pasteboard = NSPasteboard.general
    lazy var cache: NotePhotoCache = {
        let cache = NotePhotoCache()
        cache.onLoad = { [weak self] in self?.decorate() }
        return cache
    }()
    private var shown: [MarkdownStyle.Photo] = []
    private var pictures: [NSHostingView<NotePhotoView>] = []
    private var styledParagraph: NSRange?
    private let bullets = BulletGlyphs()
    var typewriter = false {
        didSet {
            if oldValue != typewriter {
                updateInsets()
                if !typewriter { scrollRangeToVisible(selectedRange()) }
            }
        }
    }

    /// Where to keep how far down the note is scrolled; nil to not.
    var scrollKey: String?
    /// False until the kept position is back, so the scroll to the top on opening isn't what's kept.
    private var scrollRestored = false

    /// Once, when the note's text first arrives: back to where it was left.
    func restoreScroll() {
        guard let scrollKey, !scrollRestored, !string.isEmpty else { return }
        let kept = UserDefaults.standard.double(forKey: scrollKey)
        DispatchQueue.main.async { [weak self] in
            guard let self, let layoutManager, let textContainer, let clip = enclosingScrollView?.contentView else { return }
            if kept > 0 {
                layoutManager.ensureLayout(for: textContainer)
                let y = min(kept, max(0, frame.height - clip.bounds.height))
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
                enclosingScrollView?.reflectScrolledClipView(clip)
            }
            scrollRestored = true
        }
    }

    @objc private func scrolled() {
        guard let scrollKey, scrollRestored, let clip = enclosingScrollView?.contentView else { return }
        UserDefaults.standard.set(Double(clip.bounds.minY), forKey: scrollKey)
    }

    /// Set for text that isn't Markdown (a capture's note or transcript): these attributes
    /// throughout, and only its `[[links]]` styled. None of the note editor's Markdown keys, lists or pictures.
    var plain: [NSAttributedString.Key: Any]?
    /// Plain text only: the height of the laid-out text, whenever it changes.
    var onHeight: ((CGFloat) -> Void)?
    var onFocus: ((Bool) -> Void)?
    private var reportedHeight: CGFloat = -1

    private func reportHeight() {
        guard plain != nil, let layoutManager, let textContainer else { return }
        layoutManager.ensureLayout(for: textContainer)
        let height = ceil(layoutManager.usedRect(for: textContainer).height)
        guard height != reportedHeight else { return }
        reportedHeight = height
        DispatchQueue.main.async { [weak self] in self?.onHeight?(height) }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let width = frame.width
        super.setFrameSize(newSize)
        if newSize.width != width { reportHeight() }
    }

    /// Whether each linked name has a note, remembered for a few seconds so typing doesn't ask per keystroke.
    var linkExists: ((String) -> Bool)?
    private var known: [String: Bool] = [:]
    private var knownAt = Date.distantPast

    private func resolves(_ name: String) -> Bool {
        guard let linkExists else { return true }
        if Date().timeIntervalSince(knownAt) > 5 {
            known = [:]
            knownAt = Date()
        }
        let key = name.lowercased()
        if let found = known[key] { return found }
        let found = linkExists(name)
        known[key] = found
        return found
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        if let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                                  name: NSView.boundsDidChangeNotification, object: clip)
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(updateInsets),
                                                  name: NSView.frameDidChangeNotification, object: clip)
        }
    }

    @objc func updateInsets() {
        guard plain == nil, let clip = enclosingScrollView?.contentView else { return }
        // The text keeps to a readable column in the middle of a wide window.
        let side = max(0, (clip.bounds.width - MarkdownStyle.column(size)) / 2)
        let inset = NSSize(width: side.rounded(), height: typewriter ? clip.bounds.height / 2 : 0)
        if textContainerInset != inset {
            textContainerInset = inset
            decorate()
        } else {
            layoutPhotos()
        }
        follow()
    }

    func follow() {
        guard typewriter else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, typewriter, selectedRange().length == 0,
                  let clip = enclosingScrollView?.contentView, let window else { return }
            let rect = firstRect(forCharacterRange: selectedRange(), actualRange: nil)
            guard rect.height > 0 else { return }
            let line = convert(window.convertFromScreen(rect), from: nil)
            clip.scroll(to: NSPoint(x: 0, y: line.midY - clip.bounds.height / 2))
            enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if plain == nil, window?.firstResponder === self, isEditable, !hasMarkedText(), flags.contains(.command) {
            if flags == .command && (event.keyCode == 36 || event.keyCode == 76) {
                let edit = TaskEdit(string, selection: selectedRange())
                insertText(edit.replacement, replacementRange: edit.range)
                setSelectedRange(edit.selection)
                return true
            }
            if flags == .command || flags == [.command, .shift] {
                switch event.charactersIgnoringModifiers {
                case "+", "=": resize?(1); return true
                case "-": resize?(-1); return true
                case "b" where flags == .command, "i" where flags == .command:
                    let edit = EmphasisEdit(string, selection: selectedRange(), bold: event.charactersIgnoringModifiers == "b")
                    insertText(edit.replacement, replacementRange: edit.range)
                    setSelectedRange(edit.selection)
                    return true
                default: break
                }
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    private func perform(_ edit: ListEdit?) -> Bool {
        guard plain == nil, let edit, isEditable, !hasMarkedText() else { return false }
        insertText(edit.replacement, replacementRange: edit.range)
        setSelectedRange(edit.selection)
        return true
    }

    override func insertNewline(_ sender: Any?) {
        if !perform(ListEdit.newline(string, selection: selectedRange())) { super.insertNewline(sender) }
    }

    override func insertTab(_ sender: Any?) {
        if !perform(ListEdit.indent(string, selection: selectedRange(), out: false)) { super.insertTab(sender) }
    }

    override func insertBacktab(_ sender: Any?) {
        if !perform(ListEdit.indent(string, selection: selectedRange(), out: true)) { super.insertBacktab(sender) }
    }

    override func keyDown(with event: NSEvent) {
        if linkMenu != nil, !hasMarkedText() {
            switch event.keyCode {
            case 125: moveChoice(1); return
            case 126: moveChoice(-1); return
            case 36, 76, 48: acceptChoice(choice); return // Return, Enter, Tab
            case 53: // Esc: put it away until another link is started
                dismissed = linkStart
                hideLinkMenu()
                return
            default: break
            }
        }
        if event.keyCode == 53, !hasMarkedText(), let exitFocus {
            exitFocus()
            return
        }
        super.keyDown(with: event)
    }

    private var editing: Bool { isEditable && window?.firstResponder === self }

    /// The paragraph whose Markdown marks are showing, if the editor is in use.
    private var activeParagraph: NSRange? {
        editing ? (string as NSString).paragraphRange(for: selectedRange()) : nil
    }

    private var textWidth: CGFloat {
        max(120, (textContainer?.size.width ?? bounds.width) - 2 * (textContainer?.lineFragmentPadding ?? 5))
    }

    /// Styles the Markdown in place. Attributes only: the text, the clipboard and undo
    /// see plain Markdown.
    func decorate() {
        guard let textStorage, !hasMarkedText() else { return }
        if plain == nil, layoutManager?.delegate == nil { layoutManager?.delegate = bullets }
        styledParagraph = activeParagraph
        if let plain {
            MarkdownStyle.applyLinks(to: textStorage, base: plain, active: styledParagraph, linked: resolves)
            typingAttributes = plain
            reportHeight()
            return
        }
        let width = textWidth
        shown = MarkdownStyle.apply(to: textStorage, size: size, active: styledParagraph, linked: resolves) {
            cache.layout($0, width: width, size: size).height
        }
        typingAttributes = MarkdownStyle.base(size)
        layoutPhotos()
    }

    // MARK: Cursor

    /// Where the cursor belongs, top and height: as tall as the line's text. AppKit's own runs
    /// the whole line slot, which takes in the gap under a line and under a paragraph, so at
    /// the end of a paragraph it stood half again as tall as the letters.
    private var caretSpan: (y: CGFloat, height: CGFloat)? {
        guard let layoutManager, let textStorage else { return nil }
        let source = string as NSString
        let caret = min(selectedRange().location, source.length)
        let fallback = plain?[.font] as? NSFont ?? MarkdownStyle.font(size)
        let last = source.length > 0 ? source.character(at: source.length - 1) : 0
        // An empty text, or the empty line after a final line break.
        if source.length == 0 || (caret == source.length && (last == 10 || last == 13)) {
            let extra = layoutManager.extraLineFragmentRect
            guard extra.height > 0 else { return nil }
            return (extra.minY + textContainerOrigin.y, ceil(layoutManager.defaultLineHeight(for: fallback)))
        }
        let glyph = layoutManager.glyphIndexForCharacter(at: min(caret, source.length - 1))
        var glyphs = NSRange()
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &glyphs)
        var tallest: NSFont?
        textStorage.enumerateAttribute(.font, in: layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)) { value, _, _ in
            // Hidden marks are set in a font too small to see.
            if let font = value as? NSFont, font.pointSize > 1, font.pointSize > (tallest?.pointSize ?? 0) { tallest = font }
        }
        let font = tallest ?? fallback
        let baseline = line.minY + layoutManager.location(forGlyphAt: glyph).y
        return (baseline - font.ascender + textContainerOrigin.y, ceil(layoutManager.defaultLineHeight(for: font)))
    }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        var rect = rect
        if flag, let span = caretSpan, span.height < rect.height {
            rect.origin.y = max(rect.minY, min(span.y, rect.maxY - span.height))
            rect.size.height = span.height
        }
        super.drawInsertionPoint(in: rect, color: color, turnedOn: flag)
    }

    /// The same for the cursor view newer systems use in place of drawing one.
    func trimCaret() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let span = caretSpan else { return }
            for case let indicator as NSTextInsertionIndicator in subviews where indicator.frame.height > span.height + 0.5 {
                var frame = indicator.frame
                frame.origin.y = max(frame.minY, min(span.y, frame.maxY - span.height))
                frame.size.height = span.height
                indicator.frame = frame
            }
        }
    }

    func decorateIfMoved() {
        if activeParagraph != styledParagraph { decorate() }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?(true) }
        trimCaret()
        DispatchQueue.main.async { [weak self] in self?.decorateIfMoved() }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocus?(false) }
        hideLinkMenu()
        DispatchQueue.main.async { [weak self] in self?.decorateIfMoved() }
        return ok
    }

    /// Puts each photo's picture in the space left under its line.
    private func layoutPhotos() {
        guard let layoutManager, let textContainer else { return }
        while pictures.count > shown.count { pictures.removeLast().removeFromSuperview() }
        let origin = textContainerOrigin
        let pad = textContainer.lineFragmentPadding
        for (index, photo) in shown.enumerated() {
            guard NSMaxRange(photo.line) <= (string as NSString).length else { continue }
            let (picture, height) = cache.layout(photo, width: textWidth, size: size)
            let entry = cache.entries[photo.id]
            let view = NotePhotoView(
                image: entry?.image, label: cache.label(for: photo.id), picture: picture, caption: photo.caption, size: size,
                hasLocation: entry?.hasLocation ?? false, keepsLocation: photo.keepsLocation,
                toggleLocation: { [weak self] in self?.toggleLocation(of: photo) },
                width: photo.width, setWidth: { [weak self] in self?.setWidth($0, of: photo) },
                centered: photo.centered, setCentered: { [weak self] in self?.setCentered($0, of: photo) },
                select: { [weak self] in
                    guard let self else { return }
                    window?.makeFirstResponder(self)
                    setSelectedRange(NSRange(location: NSMaxRange(photo.line), length: 0))
                })
            if index == pictures.count {
                let host = NSHostingView(rootView: view)
                addSubview(host)
                pictures.append(host)
            } else {
                pictures[index].rootView = view
            }
            let glyph = layoutManager.glyphIndexForCharacter(at: NSMaxRange(photo.line) - 1)
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            pictures[index].frame = NSRect(x: origin.x + pad, y: origin.y + line.maxY - height + size * 0.5,
                                           width: textWidth, height: height - size * 0.7)
        }
    }

    private func setCentered(_ centered: Bool, of photo: MarkdownStyle.Photo) {
        let source = string as NSString
        guard NSMaxRange(photo.line) <= source.length, let width = photo.width else { return }
        insertText(NoteEmbed.line(source.substring(with: photo.line), width: Int(width), centered: centered), replacementRange: photo.line)
    }

    private func setWidth(_ width: Int?, of photo: MarkdownStyle.Photo) {
        let source = string as NSString
        guard NSMaxRange(photo.line) <= source.length else { return }
        insertText(NoteEmbed.line(source.substring(with: photo.line), width: width), replacementRange: photo.line)
    }

    private func toggleLocation(of photo: MarkdownStyle.Photo) {
        let source = string as NSString
        guard NSMaxRange(photo.line) <= source.length else { return }
        let line = NoteEmbed.line(source.substring(with: photo.line), keepsLocation: !photo.keepsLocation)
        insertText(line, replacementRange: photo.line)
    }

    // MARK: Pictures in

    /// Embeds these pictures at the cursor and hands their files over to be stored.
    func insert(_ photos: [IncomingPhoto]) {
        guard !photos.isEmpty, isEditable else { return }
        let items = photos.map { (id: newID(), photo: $0) }
        insertText(NoteEmbed.insertion(items.map { (id: $0.id, width: $0.photo.width) }, in: string, at: selectedRange()), replacementRange: selectedRange())
        onPhotos(items)
    }

    /// Pictures on a pasteboard: image and video files, or image data such as a screenshot.
    private func pictures(on pb: NSPasteboard) -> [IncomingPhoto] {
        let files = (pb.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: [UTType.image.identifier, UTType.movie.identifier],
        ]) as? [URL]) ?? []
        if !files.isEmpty { return files.compactMap(IncomingPhoto.init(file:)) }
        // A GIF first: beside it the pasteboard often has its first frame as a still.
        for type in [NSPasteboard.PasteboardType(UTType.gif.identifier), .png, .tiff] {
            if let data = pb.data(forType: type), let photo = IncomingPhoto(data) { return [photo] }
        }
        return []
    }

    override func paste(_ sender: Any?) {
        let found = plain == nil ? pictures(on: pasteboard) : []
        if found.isEmpty { super.pasteAsPlainText(sender) } else { insert(found) }
    }

    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }

    /// A plain-text view only enables Paste when there's text to paste.
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if plain == nil, item.action == #selector(paste(_:)) || item.action == #selector(pasteAsPlainText(_:)),
           Dropped.hasImages(on: pasteboard, videos: true) { return isEditable }
        return super.validateUserInterfaceItem(item)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Dropped.hasImages(on: sender.draggingPasteboard, videos: true) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Dropped.hasImages(on: sender.draggingPasteboard, videos: true) ? .copy : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let found = pictures(on: sender.draggingPasteboard)
        guard !found.isEmpty else { return super.performDragOperation(sender) }
        window?.makeFirstResponder(self)
        let index = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
        setSelectedRange(NSRange(location: index, length: 0))
        insert(found)
        return true
    }

    func toggleTask(at index: Int) -> Bool {
        let source = string as NSString
        guard index < source.length else { return false }
        let line = source.paragraphRange(for: NSRange(location: index, length: 0))
        let prefix = source.substring(with: line).prefix(5).lowercased()
        guard (prefix == "- [ ]" || prefix == "- [x]"), (2...4).contains(index - line.location) else { return false }
        insertText(prefix == "- [ ]" ? "x" : " ", replacementRange: NSRange(location: line.location + 3, length: 1))
        return true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let name = wikiLink(at: point), openLink(name) { return }
        if plain != nil || !toggleTask(at: characterIndexForInsertion(at: point)) { super.mouseDown(with: event) }
    }

    // MARK: Links to notes

    var noteNames: (String) -> [String] = { _ in [] }
    var openLink: (String) -> Bool = { _ in false }
    private var linkMenu: NSHostingView<LinkMenu>?
    private var choices: [String] = []
    private var choice = 0
    /// Where the link being typed starts, while its menu is up.
    private var linkStart: Int?
    /// A link whose menu was put away with Esc.
    private var dismissed: Int?

    /// The name of the `[[link]]` drawn under this point, if the point is on its text.
    private func wikiLink(at point: NSPoint) -> String? {
        guard let layoutManager, let textContainer, layoutManager.numberOfGlyphs > 0 else { return nil }
        let inside = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: inside, in: textContainer)
        guard layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
            .contains(inside) else { return nil }
        return MarkdownStyle.wikiLink(in: string, at: layoutManager.characterIndexForGlyph(at: glyph))
    }

    /// Shows note names under a `[[` that's being typed, narrowed by what follows it.
    func updateLinkMenu() {
        let caret = selectedRange()
        guard editing, !hasMarkedText(), caret.length == 0,
              let open = MarkdownStyle.openWikiLink(in: string, caret: caret.location) else {
            dismissed = nil
            return hideLinkMenu()
        }
        guard dismissed != open.location else { return hideLinkMenu() }
        let typed = (string as NSString).substring(with: NSRange(location: open.location + 2, length: open.length - 2))
        let names = noteNames(typed)
        guard !names.isEmpty else { return hideLinkMenu() }
        if names != choices || linkStart != open.location { choice = 0 }
        choices = names
        linkStart = open.location
        showLinkMenu()
    }

    private func showLinkMenu() {
        guard let layoutManager, let textContainer, let linkStart else { return }
        let view = LinkMenu(names: choices, index: choice) { [weak self] in self?.acceptChoice($0) }
        if let linkMenu { linkMenu.rootView = view } else {
            let host = NSHostingView(rootView: view)
            addSubview(host)
            linkMenu = host
        }
        guard let linkMenu else { return }
        let size = linkMenu.fittingSize
        let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: linkStart, length: 2), actualCharacterRange: nil)
        let line = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer).offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        // Under the link; above it when that would run off the bottom of what's showing.
        let below = line.maxY + 4
        let y = below + size.height > visibleRect.maxY && line.minY - size.height - 4 >= visibleRect.minY ? line.minY - size.height - 4 : below
        let x = max(visibleRect.minX + 4, min(line.minX, visibleRect.maxX - size.width - 4))
        linkMenu.frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    private func hideLinkMenu() {
        linkMenu?.removeFromSuperview()
        linkMenu = nil
        choices = []
        linkStart = nil
    }

    private func moveChoice(_ step: Int) {
        guard !choices.isEmpty else { return }
        choice = (choice + step + choices.count) % choices.count
        showLinkMenu()
    }

    /// Finishes the link with the picked name, closing brackets included.
    private func acceptChoice(_ index: Int) {
        guard choices.indices.contains(index),
              let open = MarkdownStyle.openWikiLink(in: string, caret: selectedRange().location) else { return hideLinkMenu() }
        let name = choices[index]
        let source = string as NSString
        var range = open
        // A link that's already closed further along (its name is being changed) is replaced whole.
        let line = source.paragraphRange(for: range)
        let rest = NSRange(location: NSMaxRange(range), length: NSMaxRange(line) - NSMaxRange(range))
        let close = source.range(of: "]]", range: rest)
        if close.location != NSNotFound,
           source.range(of: "[", range: NSRange(location: rest.location, length: close.location - rest.location)).location == NSNotFound {
            range.length = NSMaxRange(close) - range.location
        }
        hideLinkMenu()
        insertText("[[" + name + "]]", replacementRange: range)
    }
}

/// The names offered while a link is typed. The highlighted one goes in on Return or Tab.
struct LinkMenu: View {
    let names: [String]
    let index: Int
    let pick: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(names.enumerated()), id: \.offset) { i, name in
                Text(name).font(Theme.font(13)).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(Theme.fg)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(i == index ? Theme.surface : .clear)
                    .contentShape(Rectangle())
                    .onTapGesture { pick(i) }
            }
        }
        .frame(width: 300)
        .background(Theme.bg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.fg, lineWidth: 1.5))
        .padding(1)
    }
}
