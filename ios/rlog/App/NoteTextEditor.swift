import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct NoteTextEditor: UIViewRepresentable {
    @Binding var text: String
    let size: CGFloat
    let typewriter: Bool
    let resize: (Int) -> Void
    /// The note's photos: attachment id to its path under MediaStore.root.
    var photos: [String: String] = [:]
    /// Pictures pasted or picked: the embeds are already in the text under these ids.
    var onPhotos: ([(id: String, photo: IncomingPhoto)]) -> Void = { _ in }
    var handle = EditorHandle()
    /// Put the cursor in the text, once.
    var focus = false

    func makeUIView(context: Context) -> WritingView {
        let view = WritingView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.tintColor = UIColor(Theme.teal)
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.smartQuotesType = .no
        view.smartDashesType = .no
        return view
    }

    func updateUIView(_ view: WritingView, context: Context) {
        context.coordinator.text = $text
        view.resize = resize
        view.onPhotos = onPhotos
        handle.insertPhotos = { [weak view] in view?.insert($0) }
        view.cache.paths = photos
        if focus, !context.coordinator.focused {
            context.coordinator.focused = true
            // After the push onto the screen, or the keyboard has no window to come up in.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak view] in
                if view?.window != nil { view?.becomeFirstResponder() }
            }
        }
        if view.size != size {
            view.size = size
            view.setNeedsLayout()
            view.decorate()
        }
        if view.text != text && view.markedTextRange == nil {
            let selection = view.selectedRange
            view.text = text
            if NSMaxRange(selection) <= text.utf16.count { view.selectedRange = selection }
            view.decorate()
        }
        if view.typewriter != typewriter {
            view.typewriter = typewriter
            view.setNeedsLayout()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        var focused = false
        init(text: Binding<String>) { self.text = text }
        func textViewDidChange(_ view: UITextView) {
            text.wrappedValue = view.text
            (view as? WritingView)?.decorate()
            (view as? WritingView)?.follow()
        }
        func textViewDidChangeSelection(_ view: UITextView) {
            (view as? WritingView)?.decorateIfMoved()
            (view as? WritingView)?.follow()
        }
        func textView(_ view: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard text == "\n", view.markedTextRange == nil, let view = view as? WritingView,
                  let edit = ListEdit.newline(view.text, selection: range) else { return true }
            view.perform(edit)
            return false
        }
        func textViewDidBeginEditing(_ view: UITextView) { (view as? WritingView)?.decorateIfMoved() }
        func textViewDidEndEditing(_ view: UITextView) { (view as? WritingView)?.decorateIfMoved() }
    }
}

/// The note editor on iPhone and iPad: plain Markdown, styled in place (MarkdownStyle).
final class WritingView: UITextView {
    var resize: ((Int) -> Void)?
    var typewriter = false
    var size: CGFloat = 16
    var onPhotos: ([(id: String, photo: IncomingPhoto)]) -> Void = { _ in }
    /// The clipboard; tests use their own.
    var pasteboard = UIPasteboard.general
    lazy var cache: NotePhotoCache = {
        let cache = NotePhotoCache()
        cache.onLoad = { [weak self] in self?.decorate() }
        return cache
    }()
    private var shown: [MarkdownStyle.Photo] = []
    private var pictures: [UIHostingController<NotePhotoView>] = []
    private var styledParagraph: NSRange?
    private var lastSize = CGSize.zero
    private var lastColumn: CGFloat = 0

    // The older text system: the picture placement below reads line positions from it.
    private let storage = NSTextStorage()
    private let bullets = BulletGlyphs()

    init() {
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        super.init(frame: .zero, textContainer: container)
        typingAttributes = MarkdownStyle.base(size)
        manager.delegate = bullets
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The cursor is as tall as the text on its line. Left alone it also covers the gap
    /// between wrapped lines, so it's taller on every line of a paragraph but the last.
    override func caretRect(for position: UITextPosition) -> CGRect {
        var rect = super.caretRect(for: position)
        let index = offset(from: beginningOfDocument, to: position)
        guard storage.length > 0, layoutManager.extraLineFragmentRect.isEmpty || index < storage.length else { return rect }
        let glyph = layoutManager.glyphIndexForCharacter(at: min(index, storage.length - 1))
        var glyphs = NSRange()
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &glyphs)
        let characters = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var font = MarkdownStyle.font(size)
        var tallest: CGFloat = 0
        var at = characters.location
        while at < NSMaxRange(characters) {
            var run = NSRange()
            if let here = storage.attribute(.font, at: at, effectiveRange: &run) as? UIFont, here.pointSize > tallest {
                font = here
                tallest = here.pointSize
            }
            at = max(NSMaxRange(run), at + 1)
        }
        let baseline = line.minY + layoutManager.location(forGlyphAt: glyphs.location).y + textContainerInset.top
        rect.origin.y = baseline - font.ascender
        rect.size.height = font.ascender - font.descender
        return rect
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = typewriter ? bounds.height / 2 : 0
        // The text keeps to a readable column in the middle of a wide screen.
        let side = max(0, (bounds.width - MarkdownStyle.column(size)) / 2).rounded()
        if textContainerInset.left != side {
            textContainerInset = UIEdgeInsets(top: 8, left: side, bottom: 8, right: side)
            decorate()
        }
        if lastSize != bounds.size || contentInset.top != inset {
            let widthChanged = lastSize.width != bounds.width
            lastSize = bounds.size
            contentInset = UIEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
            if widthChanged { decorate() }
            if typewriter { follow() }
            else if isFirstResponder { scrollRangeToVisible(selectedRange) }
        }
    }

    func follow() {
        guard typewriter else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, typewriter, !isDragging, let range = selectedTextRange, range.isEmpty else { return }
            let y = caretRect(for: range.end).midY - bounds.height / 2
            if abs(contentOffset.y - y) > 0.5 { setContentOffset(CGPoint(x: 0, y: y), animated: false) }
        }
    }

    // MARK: Styling

    private var activeParagraph: NSRange? {
        isFirstResponder && isEditable ? (text as NSString).paragraphRange(for: selectedRange) : nil
    }

    private var textWidth: CGFloat {
        max(120, bounds.width - textContainerInset.left - textContainerInset.right - 2 * textContainer.lineFragmentPadding)
    }

    /// Styles the Markdown in place. Attributes only: the text stays plain Markdown.
    func decorate() {
        guard markedTextRange == nil else { return }
        styledParagraph = activeParagraph
        let width = textWidth
        shown = MarkdownStyle.apply(to: storage, size: size, active: styledParagraph) {
            cache.layout($0, width: width, size: size).height
        }
        typingAttributes = MarkdownStyle.base(size)
        layoutPhotos()
    }

    func decorateIfMoved() {
        if activeParagraph != styledParagraph { decorate() }
    }

    /// Puts each photo's picture in the space left under its line.
    private func layoutPhotos() {
        while pictures.count > shown.count { pictures.removeLast().view.removeFromSuperview() }
        // The whole text laid out first. A text view lays out only what's near the screen,
        // and until then a line's place is a guess that leaves out the room under each
        // picture above it: pictures put by the guess sit over the text before them.
        if !shown.isEmpty { layoutManager.ensureLayout(for: textContainer) }
        let pad = textContainer.lineFragmentPadding
        for (index, photo) in shown.enumerated() {
            guard NSMaxRange(photo.line) <= storage.length else { continue }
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
                    becomeFirstResponder()
                    selectedRange = NSRange(location: NSMaxRange(photo.line), length: 0)
                })
            if index == pictures.count {
                let host = UIHostingController(rootView: view)
                host.view.backgroundColor = .clear
                host.safeAreaRegions = []
                addSubview(host.view)
                pictures.append(host)
            } else {
                pictures[index].rootView = view
            }
            let glyph = layoutManager.glyphIndexForCharacter(at: NSMaxRange(photo.line) - 1)
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            pictures[index].view.frame = CGRect(x: textContainerInset.left + pad, y: textContainerInset.top + line.maxY - height + size * 0.5,
                                                width: textWidth, height: height - size * 0.7)
        }
    }

    private func replace(_ range: NSRange, with string: String) {
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length),
              let target = textRange(from: start, to: end) else { return }
        replace(target, withText: string)
    }

    func perform(_ edit: ListEdit) {
        replace(edit.range, with: edit.replacement)
        selectedRange = edit.selection
    }

    private func setCentered(_ centered: Bool, of photo: MarkdownStyle.Photo) {
        guard NSMaxRange(photo.line) <= storage.length, let width = photo.width else { return }
        replace(photo.line, with: NoteEmbed.line((text as NSString).substring(with: photo.line), width: Int(width), centered: centered))
    }

    private func setWidth(_ width: Int?, of photo: MarkdownStyle.Photo) {
        guard NSMaxRange(photo.line) <= storage.length else { return }
        replace(photo.line, with: NoteEmbed.line((text as NSString).substring(with: photo.line), width: width))
    }

    private func toggleLocation(of photo: MarkdownStyle.Photo) {
        guard NSMaxRange(photo.line) <= storage.length else { return }
        replace(photo.line, with: NoteEmbed.line((text as NSString).substring(with: photo.line), keepsLocation: !photo.keepsLocation))
    }

    // MARK: Pictures in

    /// Embeds these pictures at the cursor and hands their files over to be stored.
    func insert(_ photos: [IncomingPhoto]) {
        guard !photos.isEmpty, isEditable, markedTextRange == nil else { return }
        let items = photos.map { (id: newID(), photo: $0) }
        let at = selectedRange
        replace(at, with: NoteEmbed.insertion(items.map { (id: $0.id, width: $0.photo.width) }, in: text, at: at))
        onPhotos(items)
    }

    private func pictures(on pb: UIPasteboard) -> [IncomingPhoto] {
        guard pb.hasImages else { return [] }
        var found: [IncomingPhoto] = []
        for index in 0..<pb.numberOfItems {
            let set = IndexSet(integer: index)
            // The file as it is where there is one, so a JPEG keeps what it says about itself.
            // A GIF first: beside it the pasteboard often has its first frame as a still.
            let data = [UTType.gif, .jpeg, .heic, .png].lazy
                .compactMap { pb.data(forPasteboardType: $0.identifier, inItemSet: set)?.first }.first
            if let data, let photo = IncomingPhoto(data) { found.append(photo) }
        }
        if found.isEmpty, let jpeg = pb.image?.jpegData(compressionQuality: 0.9), let photo = IncomingPhoto(jpeg) {
            found.append(photo)
        }
        return found
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), pasteboard.hasImages { return isEditable }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let found = pictures(on: pasteboard)
        if found.isEmpty { super.paste(sender) } else { insert(found) }
    }

    // MARK: Keys

    override var keyCommands: [UIKeyCommand]? {
        var commands = ["\r", "=", "+", "-", "b", "i"].map {
            UIKeyCommand(input: $0, modifierFlags: .command, action: #selector(command(_:)))
        }
        for key in ["+", "="] {
            commands.append(UIKeyCommand(input: key, modifierFlags: [.command, .shift], action: #selector(command(_:))))
        }
        commands.append(UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(tab(_:))))
        commands.append(UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(tab(_:))))
        for command in commands { command.wantsPriorityOverSystemBehavior = true }
        return commands + (super.keyCommands ?? [])
    }

    @objc private func tab(_ sender: UIKeyCommand) {
        guard markedTextRange == nil else { return }
        if let edit = ListEdit.indent(text, selection: selectedRange, out: sender.modifierFlags.contains(.shift)) {
            perform(edit)
        } else if !sender.modifierFlags.contains(.shift) {
            insertText("\t")
        }
    }

    @objc private func command(_ sender: UIKeyCommand) {
        guard let input = sender.input else { return }
        guard ["\r", "b", "i"].contains(input) else { resize?(input == "-" ? -1 : 1); return }
        guard markedTextRange == nil else { return }
        if input == "\r" {
            let edit = TaskEdit(text, selection: selectedRange)
            replace(edit.range, with: edit.replacement)
            selectedRange = edit.selection
        } else {
            let edit = EmphasisEdit(text, selection: selectedRange, bold: input == "b")
            replace(edit.range, with: edit.replacement)
            selectedRange = edit.selection
        }
    }
}
