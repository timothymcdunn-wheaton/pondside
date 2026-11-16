import AppKit

/// A small mark beside lines selected in the SuperCollider editor, another
/// way to the patch agent: visible beside the code, gone with the selection.
/// Clicked, it opens into a growing request about those lines
/// (↩ sends, ⎋ closes and returns to the code).
@MainActor
final class SCSelectionAsk: NSView, NSTextFieldDelegate {
    static let chipSize = NSSize(width: 28, height: 24)
    static let cardSize = NSSize(width: 400, height: 58)

    /// The request, when ↩ is pressed.
    var onSubmit: ((String) -> Void)?
    /// ⎋, or the field gave up the keyboard empty: back to the code.
    var onClose: (() -> Void)?
    /// Called when it opens, so the owner can place the card.
    var onExpand: (() -> Void)?
    /// Typing or resizing should reveal the request in the editor.
    var onTyping: (() -> Void)?
    private(set) var expanded = false
    private var inputHeight: CGFloat = 24

    private let glass = GlassView(cornerRadius: 16, dimOpacity: 0.8)
    private let icon = NSImageView()
    private let field = NSTextField()
    private let caption = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?
    private var collapsedToolTip = "Ask the patch agent about these lines"

    /// Reuse the same request card in the LilyPond source editor.
    func configureForScore() {
        collapsedToolTip = "Ask the score agent about this LilyPond code"
        field.placeholderString = "Ask about this LilyPond code… e.g. explain this syntax, fix this error"
        icon.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Ask the score agent")
        setAccessibilityLabel("Ask the score agent about the selected LilyPond code")
        toolTip = collapsedToolTip
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.borderWidth = 1
        appearance = NSAppearance(named: .darkAqua)
        glass.frame = bounds
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)
        AgentDialogStyle.well(field)
        field.isBezeled = false
        field.drawsBackground = false
        field.textColor = Theme.text
        icon.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Ask the patch agent")
        icon.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        icon.contentTintColor = Theme.accent
        field.font = Theme.bodyFont
        field.placeholderString = "Ask the patch agent about these lines… e.g. slower attack, add a filter sweep"
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.maximumNumberOfLines = 4
        field.delegate = self
        field.focusRingType = .none
        caption.font = Theme.secondaryFont
        caption.textColor = Theme.glassSecondaryText
        caption.lineBreakMode = .byTruncatingMiddle
        for v in [icon, field, caption] as [NSView] { addSubview(v) }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Ask the patch agent about the selected lines")
        toolTip = collapsedToolTip
        collapse()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The line under the field: the lines, who answers, the keys.
    var captionText: String {
        get { caption.stringValue }
        set { caption.stringValue = newValue }
    }

    func collapse() {
        expanded = false
        glass.isHidden = true
        inputHeight = 24
        field.stringValue = ""
        field.isHidden = true
        caption.isHidden = true
        icon.isHidden = false
        setFrameSize(Self.chipSize)
        layer?.cornerRadius = Self.chipSize.height / 2
        layer?.backgroundColor = Theme.chrome.cgColor
        layer?.borderColor = Theme.accent.withAlphaComponent(0.65).cgColor
        alphaValue = 0.9
        toolTip = collapsedToolTip
        needsLayout = true
    }

    func expand() {
        guard !expanded else { return }
        expanded = true
        glass.isHidden = false
        icon.isHidden = true
        field.isHidden = false
        caption.isHidden = false
        setFrameSize(Self.cardSize)
        layer?.cornerRadius = 16
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.borderColor = Theme.accent.withAlphaComponent(0.35).cgColor
        alphaValue = 1
        toolTip = nil
        needsLayout = true
        onExpand?()
        window?.makeFirstResponder(field)
    }

    override func layout() {
        super.layout()
        let b = bounds
        let s = icon.intrinsicContentSize
        icon.frame = NSRect(x: (b.width - s.width) / 2, y: (b.height - s.height) / 2, width: s.width, height: s.height)
        field.frame = NSRect(x: 8, y: 7, width: b.width - 16, height: inputHeight)
        caption.frame = NSRect(x: 11, y: 11 + inputHeight, width: b.width - 22, height: 16)
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) {
        guard !expanded else { return }
        animator().alphaValue = 1
    }

    override func mouseExited(with event: NSEvent) {
        guard !expanded else { return }
        animator().alphaValue = 0.9
    }

    override func mouseDown(with event: NSEvent) {
        if !expanded { expand() }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: expanded ? .arrow : .pointingHand)
    }

    override func accessibilityPerformPress() -> Bool {
        expand()
        return true
    }

    func controlTextDidChange(_ notification: Notification) {
        guard expanded else { return }
        let text = field.currentEditor()?.string ?? field.stringValue
        let font = field.font ?? Theme.bodyFont
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let measured = (text + " ").boundingRect(
            with: NSSize(width: max(1, bounds.width - 24), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font, .paragraphStyle: paragraph]).height
        inputHeight = max(24, min(ceil(measured), lineHeight * 4) + 6)
        setFrameSize(NSSize(width: bounds.width, height: inputHeight + 34))
        needsLayout = true
        layoutSubtreeIfNeeded()
        onTyping?()
    }

    // MARK: Keys

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return true }
            collapse()
            onSubmit?(text)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            collapse()
            onClose?()
            return true
        default:
            return false
        }
    }
}
