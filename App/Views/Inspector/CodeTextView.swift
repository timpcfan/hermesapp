import HermesKit
import HermesMarkdown
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Code in the Inspector (`docs/inspector.md` §4): monospaced, with line numbers and Xcode
/// colours (`syntax.*`), with optional soft word wrap (off by default). A File tab edits it; an
/// artifact's Code view only reads it. Text selection and the system find bar (⌘F) work; the size
/// follows Dynamic Type on iPhone and iPad. Lines changed since opening get a tint.
struct CodeTextView: View {
    @Binding var text: String
    var language: String?
    var isEditable = false
    /// Soft-wrap long lines to the visible width without altering the underlying text.
    var wrapsLines = false
    /// 1-based lines to tint (changed since the file was opened).
    var changedLines: Set<Int> = []
    var onCaretLine: ((Int) -> Void)?

    @AppStorage(PreferenceKey.inspectorCodeSize) private var codeSize = InspectorCodeSize.standard

    var body: some View {
        CodeTextRepresentable(text: $text, language: language, isEditable: isEditable, wrapsLines: wrapsLines, codeSize: codeSize, changedLines: changedLines, onCaretLine: onCaretLine)
            .accessibilityLabel(Text(isEditable ? "Code editor" : "Code"))
    }

    /// Lines in `new` that aren't in `old` (insertions), 1-based.
    static func changedLines(from old: String, to new: String) -> Set<Int> {
        guard old != new else { return [] }
        let a = old.components(separatedBy: "\n"), b = new.components(separatedBy: "\n")
        var lines = Set<Int>()
        for change in b.difference(from: a) {
            if case .insert(let offset, _, _) = change { lines.insert(offset + 1) }
        }
        return lines
    }
}

/// Tints code with `CodeHighlighter`'s tokens, keeping the text (and so the selection) as is.
@MainActor
private enum CodeStyler {
    static let highlightLimit = 300_000

    #if os(macOS)
    typealias PlatformFont = NSFont
    typealias PlatformColor = NSColor
    #else
    typealias PlatformFont = UIFont
    typealias PlatformColor = UIColor
    #endif

    static func font(for size: InspectorCodeSize) -> PlatformFont {
        #if os(macOS)
        .monospacedSystemFont(ofSize: CGFloat(size.pointSize), weight: .regular)
        #else
        _ = size
        return UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
        #endif
    }

    static func lineHeight(for font: PlatformFont) -> CGFloat {
        CGFloat(InspectorCodeLayout.lineHeight(glyphHeight: Double(font.ascender - font.descender + font.leading)))
    }

    static func paragraph(for font: PlatformFont) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        let height = lineHeight(for: font)
        style.minimumLineHeight = height
        style.maximumLineHeight = height
        return style
    }

    static func color(_ kind: CodeHighlighter.Token.Kind) -> PlatformColor {
        let color: Color = switch kind {
        case .plain: Theme.primaryText
        case .keyword: Theme.Syntax.keyword
        case .type: Theme.Syntax.type
        case .string: Theme.Syntax.string
        case .number: Theme.Syntax.number
        case .comment: Theme.Syntax.comment
        case .function: Theme.Syntax.function
        case .property: Theme.Syntax.property
        case .meta: Theme.Syntax.meta
        case .inserted: Theme.Syntax.inserted
        case .deleted: Theme.Syntax.deleted
        }
        return PlatformColor(color)
    }

    static func baseAttributes(for size: InspectorCodeSize) -> [NSAttributedString.Key: Any] {
        let font = font(for: size)
        return [.font: font, .foregroundColor: color(.plain), .paragraphStyle: paragraph(for: font)]
    }

    static func apply(to storage: NSTextStorage, language: String?, size: InspectorCodeSize) {
        let string = storage.string
        storage.beginEditing()
        storage.setAttributes(baseAttributes(for: size), range: NSRange(location: 0, length: storage.length))
        if storage.length <= highlightLimit {
            var location = 0
            for token in CodeHighlighter.tokenize(string, language: language) {
                let length = (token.text as NSString).length
                if token.kind != .plain, location + length <= storage.length {
                    storage.addAttribute(.foregroundColor, value: color(token.kind), range: NSRange(location: location, length: length))
                }
                location += length
            }
        }
        storage.endEditing()
    }

    /// Where each line starts (UTF-16 offsets), for numbering line fragments.
    static func lineStarts(_ string: String) -> [Int] {
        InspectorCodeLayout.lineStarts(in: string)
    }

    /// The 1-based line a character offset is on.
    static func line(at offset: Int, in starts: [Int]) -> Int {
        var low = 0, high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low + 1
    }
}

#if os(macOS)

private struct CodeTextRepresentable: NSViewRepresentable {
    @Binding var text: String
    var language: String?
    var isEditable: Bool
    var wrapsLines: Bool
    var codeSize: InspectorCodeSize
    var changedLines: Set<Int>
    var onCaretLine: ((Int) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = !wrapsLines
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets()
        let textView = CodeNSTextView()
        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.lineFragmentPadding = CGFloat(InspectorCodeLayout.macLineFragmentPadding)
        textView.textContainerInset = NSSize(width: CGFloat(InspectorCodeLayout.macTextContainerInsetWidth), height: 10)
        textView.typingAttributes = CodeStyler.baseAttributes(for: codeSize)
        textView.delegate = context.coordinator
        scroll.documentView = textView
        let ruler = LineNumberRuler(textView: textView)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        context.coordinator.textView = textView
        context.coordinator.ruler = ruler
        context.coordinator.wrapsLines = wrapsLines
        context.coordinator.codeSize = codeSize
        applyWrapping(wrapsLines, to: textView, in: scroll)
        textView.string = text
        CodeStyler.apply(to: textView.textStorage!, language: language, size: codeSize)
        context.coordinator.lineStarts = CodeStyler.lineStarts(text)
        textView.lineStarts = context.coordinator.lineStarts
        ruler.lineStarts = context.coordinator.lineStarts
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        textView.isEditable = isEditable
        textView.isSelectable = true
        var needsRelayout = false
        if context.coordinator.wrapsLines != wrapsLines {
            context.coordinator.wrapsLines = wrapsLines
            applyWrapping(wrapsLines, to: textView, in: scroll)
        }
        let textChanged = textView.string != text
        let sizeChanged = context.coordinator.codeSize != codeSize
        if textChanged {
            let selection = textView.selectedRanges
            textView.string = text
            context.coordinator.codeSize = codeSize
            textView.typingAttributes = CodeStyler.baseAttributes(for: codeSize)
            CodeStyler.apply(to: textView.textStorage!, language: language, size: codeSize)
            context.coordinator.lineStarts = CodeStyler.lineStarts(text)
            textView.lineStarts = context.coordinator.lineStarts
            context.coordinator.ruler?.lineStarts = context.coordinator.lineStarts
            textView.selectedRanges = selection.filter { $0.rangeValue.upperBound <= (text as NSString).length }
            needsRelayout = true
        } else if sizeChanged {
            context.coordinator.codeSize = codeSize
            textView.typingAttributes = CodeStyler.baseAttributes(for: codeSize)
            CodeStyler.apply(to: textView.textStorage!, language: language, size: codeSize)
            needsRelayout = true
        }
        if needsRelayout {
            if let container = textView.textContainer {
                textView.layoutManager?.ensureLayout(for: container)
            }
            textView.sizeToFit()
            textView.needsDisplay = true
        }
        if textView.changedLines != changedLines {
            textView.changedLines = changedLines
            textView.lineStarts = context.coordinator.lineStarts
            textView.needsDisplay = true
        }
        context.coordinator.ruler?.needsDisplay = true
    }

    private func applyWrapping(_ wraps: Bool, to textView: CodeNSTextView, in scroll: NSScrollView) {
        scroll.hasHorizontalScroller = !wraps
        if wraps {
            let contentWidth = max(1, scroll.contentSize.width)
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            textView.textContainer?.widthTracksTextView = true
            textView.frame.size.width = contentWidth
            textView.textContainer?.containerSize = NSSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude)
            let origin = scroll.contentView.bounds.origin
            if origin.x != 0 {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: origin.y))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        } else {
            textView.autoresizingMask = []
            textView.isHorizontallyResizable = true
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        if let container = textView.textContainer {
            textView.layoutManager?.ensureLayout(for: container)
        }
        textView.sizeToFit()
        textView.needsDisplay = true
        scroll.verticalRulerView?.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeTextRepresentable
        weak var textView: CodeNSTextView?
        weak var ruler: LineNumberRuler?
        var wrapsLines = false
        var codeSize = InspectorCodeSize.standard
        var lineStarts: [Int] = [0]
        private var restyle: Task<Void, Never>?

        init(_ parent: CodeTextRepresentable) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            lineStarts = CodeStyler.lineStarts(textView.string)
            ruler?.lineStarts = lineStarts
            textView.lineStarts = lineStarts
            ruler?.needsDisplay = true
            restyle?.cancel()
            restyle = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let textView = self?.textView else { return }
                CodeStyler.apply(to: textView.textStorage!, language: self?.parent.language, size: self?.parent.codeSize ?? .standard)
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            parent.onCaretLine?(CodeStyler.line(at: textView.selectedRange().location, in: lineStarts))
        }
    }
}

/// The text view, tinting changed lines across their full width (including wrapped fragments).
final class CodeNSTextView: NSTextView {
    var changedLines: Set<Int> = []
    var lineStarts: [Int] = [0]

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        if widthChanged {
            enclosingScrollView?.verticalRulerView?.needsDisplay = true
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard !changedLines.isEmpty, let layoutManager, let textContainer else { return }
        NSColor(Theme.successTint).setFill()
        let textLength = (string as NSString).length
        let originY = textContainerOrigin.y
        for line in changedLines where line >= 1 && line - 1 < lineStarts.count {
            let start = lineStarts[line - 1]
            guard start <= textLength else { continue }
            if layoutManager.numberOfGlyphs == 0 || start == textLength {
                let extra = layoutManager.extraLineFragmentRect
                if extra.height > 0 {
                    NSRect(x: rect.minX, y: extra.minY + originY, width: rect.width, height: extra.height).fill()
                }
                continue
            }
            guard let charRange = InspectorCodeLayout.highlightRange(forLine: line, in: string, lineStarts: lineStarts) else { continue }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { continue }
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { fragment, _, _, _, _ in
                let y = fragment.minY + originY
                NSRect(x: rect.minX, y: y, width: rect.width, height: fragment.height).fill()
            }
        }
        _ = textContainer
    }
}

/// Line numbers beside the code.
final class LineNumberRuler: NSRulerView {
    var lineStarts: [Int] = [0] {
        didSet { updateThickness() }
    }

    init(textView: NSTextView) {
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        clipsToBounds = true
        updateThickness()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateThickness() {
        ruleThickness = CGFloat(InspectorCodeLayout.macGutterThickness(lineCount: lineStarts.count))
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView = clientView as? NSTextView, let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        let visible = textView.visibleRect
        let glyphs = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor(Theme.tertiaryText),
        ]
        let origin = textView.textContainerOrigin
        let offset = convert(NSPoint.zero, from: textView).y
        var lastLine = -1
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, range, _ in
            let character = layoutManager.characterIndexForGlyph(at: range.location)
            let line = CodeStyler.line(at: character, in: self.lineStarts)
            guard line != lastLine else { return }
            lastLine = line
            let label = "\(line)" as NSString
            let size = label.size(withAttributes: attributes)
            let y = fragment.minY + origin.y + offset + (fragment.height - size.height) / 2
            label.draw(at: NSPoint(x: self.ruleThickness - size.width - 6, y: y), withAttributes: attributes)
        }
    }
}

#else

private struct CodeTextRepresentable: UIViewRepresentable {
    @Binding var text: String
    var language: String?
    var isEditable: Bool
    var wrapsLines: Bool
    var codeSize: InspectorCodeSize
    var changedLines: Set<Int>
    var onCaretLine: ((Int) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> CodeTextContainerView {
        let view = CodeTextContainerView()
        view.delegate = context.coordinator
        view.wrapsLines = wrapsLines
        view.text = text
        view.language = language
        view.restyle()
        return view
    }

    func updateUIView(_ view: CodeTextContainerView, context: Context) {
        context.coordinator.parent = self
        view.isEditable = isEditable
        if view.wrapsLines != wrapsLines {
            view.wrapsLines = wrapsLines
        }
        if view.text != text {
            let selection = view.selectedRange
            view.text = text
            view.language = language
            view.restyle()
            if selection.upperBound <= (text as NSString).length { view.selectedRange = selection }
        }
        if view.changedLines != changedLines {
            view.changedLines = changedLines
            view.setNeedsLayout()
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CodeTextRepresentable
        private var restyle: Task<Void, Never>?

        init(_ parent: CodeTextRepresentable) {
            self.parent = parent
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            // Focusing an existing caret need not trigger a selection change.
            (textView as? CodeUITextView)?.host?.setNeedsEditorLayout()
        }

        func textViewDidChange(_ textView: UITextView) {
            guard let view = textView as? CodeUITextView else { return }
            parent.text = view.text
            view.lineStarts = CodeStyler.lineStarts(view.text)
            view.setNeedsLayout()
            view.host?.setNeedsEditorLayout()
            restyle?.cancel()
            restyle = Task {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                view.restyle()
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard let view = textView as? CodeUITextView else { return }
            view.selection.update(to: view.selectedRange)
            parent.onCaretLine?(CodeStyler.line(at: view.selection.activeOffset, in: view.lineStarts))
            view.host?.scrollSelectionIntoView()
        }
    }
}

/// A non-scrolling TextKit 1 text view laid out at its full width, hosted by
/// `CodeTextContainerView` so long lines can scroll sideways as well as vertically.
final class CodeUITextView: UITextView {
    // A fixed measurement width can still soft-wrap very long lines.
    static let unwrappedSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    var selection = InspectorCodeLayout.Selection()
    var language: String?
    var changedLines: Set<Int> = []
    var lineStarts: [Int] = [0]
    weak var host: CodeTextContainerView?

    init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CodeUITextView.unwrappedSize)
        container.widthTracksTextView = false
        container.lineFragmentPadding = 4
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        backgroundColor = .clear
        autocorrectionType = .no
        autocapitalizationType = .none
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        spellCheckingType = .no
        keyboardType = .asciiCapable
        isFindInteractionEnabled = true
        isScrollEnabled = false
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        adjustsFontForContentSizeCategory = true
        textContainerInset = UIEdgeInsets(top: 10, left: 38, bottom: 24, right: 12)
        typingAttributes = CodeStyler.baseAttributes(for: .standard)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func restyle() {
        lineStarts = CodeStyler.lineStarts(text)
        CodeStyler.apply(to: textStorage, language: language, size: .standard)
        setNeedsLayout()
        host?.setNeedsLayout()
    }
}

/// The code area: a two-axis scroll view around a full-width, non-scrolling text view. (UITextView's
/// own scroll engine clamps horizontal content width, so long lines never scroll sideways.) The
/// line-number gutter stays pinned to the left and changed lines are tinted over the viewport.
final class CodeTextContainerView: UIView, UIScrollViewDelegate {
    private final class CodeScrollView: UIScrollView {
        override func scrollRectToVisible(_ rect: CGRect, animated: Bool) {
            // After an edit UITextView can request the entire line, undoing the caret scroll.
            var target = rect
            if rect.width > bounds.width {
                target.origin.x = bounds.minX
                target.size.width = bounds.width
            }
            super.scrollRectToVisible(target, animated: animated)
        }
    }

    private let scrollView = CodeScrollView()
    private let textView = CodeUITextView()
    private let gutter = GutterView()
    private let underlay = LineTintView()
    private var gutterWidth: CGFloat = 36
    private var revealAfterLayout = false

    var language: String? {
        get { textView.language }
        set { textView.language = newValue }
    }
    var wrapsLines = false {
        didSet {
            guard wrapsLines != oldValue else { return }
            applyWrapping()
        }
    }
    var changedLines: Set<Int> {
        get { textView.changedLines }
        set {
            textView.changedLines = newValue
            underlay.setNeedsDisplay()
        }
    }
    var lineStarts: [Int] {
        get { textView.lineStarts }
        set {
            textView.lineStarts = newValue
            gutter.setNeedsDisplay()
        }
    }
    var text: String {
        get { textView.text ?? "" }
        set { textView.text = newValue }
    }
    var isEditable: Bool {
        get { textView.isEditable }
        set { textView.isEditable = newValue }
    }
    var selectedRange: NSRange {
        get { textView.selectedRange }
        set { textView.selectedRange = newValue }
    }
    var delegate: (any UITextViewDelegate)? {
        get { textView.delegate }
        set { textView.delegate = newValue }
    }

    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        scrollView.backgroundColor = .clear
        scrollView.alwaysBounceVertical = true
        scrollView.showsVerticalScrollIndicator = true
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.delegate = self
        textView.host = self
        gutter.host = self
        underlay.host = self
        addSubview(underlay)
        addSubview(scrollView)
        addSubview(gutter)
        scrollView.addSubview(textView)
        // Dynamic Type resizes the code; light, dark and Increase Contrast redraw the gutter.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: CodeTextContainerView, _) in view.restyle() }
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: CodeTextContainerView, _) in
            view.textView.restyle()
            view.gutter.setNeedsDisplay()
            view.underlay.setNeedsDisplay()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func restyle() {
        textView.restyle()
    }

    private func applyWrapping() {
        scrollView.showsHorizontalScrollIndicator = !wrapsLines
        if wrapsLines {
            if scrollView.contentOffset.x != 0 { scrollView.contentOffset.x = 0 }
            textView.textContainer.widthTracksTextView = true
            let width = max(1, bounds.width - textView.textContainerInset.left - textView.textContainerInset.right)
            textView.textContainer.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        } else {
            textView.textContainer.widthTracksTextView = false
            textView.textContainer.size = CodeUITextView.unwrappedSize
        }
        textView.layoutManager.ensureLayout(for: textView.textContainer)
        setNeedsEditorLayout()
    }

    func setNeedsEditorLayout() {
        revealAfterLayout = true
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let resized = scrollView.bounds.size != bounds.size
        scrollView.frame = bounds
        underlay.frame = bounds
        layoutText()
        // Reflow moves the caret without changing its UTF-16 offset. Leave readers where they are.
        if (resized || revealAfterLayout), isEditable, textView.isFirstResponder {
            revealSelection()
        }
        revealAfterLayout = false
    }

    private func layoutText() {
        guard bounds.width > 0 else { return }
        let layoutManager = textView.layoutManager
        let container = textView.textContainer
        let digits = max(2, String(max(1, lineStarts.count)).count)
        let width = CGFloat(digits) * 8 + 18
        if width != gutterWidth || textView.textContainerInset.left != width + 4 {
            gutterWidth = width
            textView.textContainerInset = UIEdgeInsets(top: 10, left: width + 4, bottom: 24, right: 12)
        }
        gutter.frame = CGRect(x: 0, y: 0, width: gutterWidth, height: bounds.height)
        let insets = textView.textContainerInset
        var innerWidth: CGFloat
        var innerHeight: CGFloat
        if wrapsLines {
            innerWidth = max(1, bounds.width)
            container.widthTracksTextView = true
            container.size = CGSize(width: max(1, innerWidth - insets.left - insets.right), height: CGFloat.greatestFiniteMagnitude)
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container)
            innerHeight = max(bounds.height, ceil(used.maxY + insets.top + insets.bottom))
        } else {
            container.widthTracksTextView = false
            container.size = CodeUITextView.unwrappedSize
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container)
            let contentWidth = CGFloat(InspectorCodeLayout.codeContentWidth(
                lineWidth: Double(used.maxX),
                viewportWidth: Double(bounds.width),
                leadingInset: Double(insets.left),
                trailingInset: Double(insets.right)
            ))
            innerWidth = max(bounds.width, contentWidth)
            innerHeight = max(bounds.height, ceil(used.maxY + insets.top + insets.bottom))
        }
        if abs(textView.frame.width - innerWidth) > 0.5 || abs(textView.frame.height - innerHeight) > 0.5 {
            textView.frame = CGRect(x: 0, y: 0, width: innerWidth, height: innerHeight)
        }
        if !wrapsLines, container.widthTracksTextView || container.size.width < CodeUITextView.unwrappedSize.width {
            // UITextView may clamp the container to its frame while laying out; unbounded width
            // keeps long lines on one line once the frame is wide enough to hold them.
            container.widthTracksTextView = false
            container.size = CodeUITextView.unwrappedSize
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container)
            innerHeight = max(bounds.height, ceil(used.maxY + insets.top + insets.bottom))
            if abs(textView.frame.height - innerHeight) > 0.5 {
                textView.frame.size.height = innerHeight
            }
        }
        scrollView.contentSize = CGSize(width: innerWidth, height: innerHeight)
        let maxX = max(0, scrollView.contentSize.width - bounds.width)
        let maxY = max(0, scrollView.contentSize.height - bounds.height)
        var offset = scrollView.contentOffset
        offset.x = min(offset.x, maxX)
        offset.y = min(offset.y, maxY)
        if offset != scrollView.contentOffset { scrollView.contentOffset = offset }
        gutter.setNeedsDisplay()
        underlay.setNeedsDisplay()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        gutter.setNeedsDisplay()
        underlay.setNeedsDisplay()
    }

    func scrollSelectionIntoView() {
        // Find can select text while its own search field has focus.
        guard textView.selectedRange.length > 0 || (isEditable && textView.isFirstResponder) else { return }
        layoutIfNeeded()
        revealSelection()
    }

    private func revealSelection() {
        guard let range = textView.selectedTextRange else { return }
        let start = textView.caretRect(for: range.start)
        let end = range.isEmpty ? start : textView.caretRect(for: range.end)
        guard !start.isNull, !end.isNull else { return }
        let rect = textView.selection.revealRect(start: start, end: end, viewport: bounds.size, gutter: gutterWidth)
        scrollView.scrollRectToVisible(rect, animated: false)
    }

    /// Visible line fragments: (rect in this view's visible coordinates, 1-based line).
    func visibleLines(includeContinuations: Bool = false) -> [(rect: CGRect, line: Int)] {
        let layoutManager = textView.layoutManager
        let container = textView.textContainer
        let offset = scrollView.contentOffset
        let visible = CGRect(origin: CGPoint(x: offset.x, y: offset.y - textView.textContainerInset.top), size: bounds.size)
        let glyphs = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        var out: [(CGRect, Int)] = []
        var lastLine = -1
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, range, _ in
            let character = layoutManager.characterIndexForGlyph(at: range.location)
            let line = CodeStyler.line(at: character, in: self.lineStarts)
            if !includeContinuations {
                guard line != lastLine else { return }
                lastLine = line
            }
            out.append((CGRect(x: 0, y: fragment.minY + self.textView.textContainerInset.top - offset.y, width: self.bounds.width, height: fragment.height), line))
        }
        let string = textView.text ?? ""
        if layoutManager.extraLineFragmentRect.height > 0, string.hasSuffix("\n") || string.isEmpty {
            let extra = layoutManager.extraLineFragmentRect
            out.append((CGRect(x: 0, y: extra.minY + textView.textContainerInset.top - offset.y, width: bounds.width, height: extra.height), lineStarts.count))
        }
        return out
    }

    final class GutterView: UIView {
        weak var host: CodeTextContainerView?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            isUserInteractionEnabled = false
            contentMode = .redraw
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func draw(_ rect: CGRect) {
            guard let host else { return }
            UIColor(Theme.canvas).setFill()
            UIRectFill(bounds)
            let font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .monospacedDigitSystemFont(ofSize: 11, weight: .regular))
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor(Theme.tertiaryText)]
            for (rect, line) in host.visibleLines() {
                let label = "\(line)" as NSString
                let size = label.size(withAttributes: attributes)
                label.draw(at: CGPoint(x: bounds.width - size.width - 8, y: rect.minY + (rect.height - size.height) / 2), withAttributes: attributes)
            }
        }
    }

    final class LineTintView: UIView {
        weak var host: CodeTextContainerView?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            isUserInteractionEnabled = false
            contentMode = .redraw
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func draw(_ rect: CGRect) {
            guard let host, !host.changedLines.isEmpty else { return }
            UIColor(Theme.successTint).setFill()
            for (rect, line) in host.visibleLines(includeContinuations: true) where host.changedLines.contains(line) {
                UIRectFill(rect)
            }
        }
    }
}

#endif