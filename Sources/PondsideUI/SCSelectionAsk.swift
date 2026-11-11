import AppKit

/// A small mark beside lines selected in the SuperCollider editor, another
/// way to the patch agent: faint until hovered, gone with the selection.
/// Clicked, it opens into one line for a request about those lines
/// (↩ sends, ⎋ closes and returns to the code).
@MainActor
final class SCSelectionAsk: NSView, NSTextFieldDelegate {
    static let chipSize = NSSize(width: 24, height: 20)
    static let cardSize = NSSize(width: 400, height: 58)

    /// The request, when ↩ is pressed.
    var onSubmit: ((String) -> Void)?
    /// ⎋, or the field gave up the keyboard empty: back to the code.
    var onClose: (() -> Void)?
    /// Called when it opens, so the owner can place the card.
    var onExpand: (() -> Void)?
    private(set) var expanded = false

    private let icon = NSImageView()
    private let field = NSTextField()
    private let caption = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.borderWidth = 1
        icon.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Ask the patch agent")
        icon.symbolConfiguration = .init(pointSize: 10, weight: .medium)
        icon.contentTintColor = Theme.accent
        field.font = Theme.bodyFont
        field.placeholderString = "Ask the patch agent about these lines… e.g. slower attack, add a filter sweep"
        field.delegate = self
        field.focusRingType = .none
        field.bezelStyle = .roundedBezel
        caption.font = Theme.secondaryFont
        caption.textColor = Theme.glassSecondaryText
        caption.lineBreakMode = .byTruncatingMiddle
        for v in [icon, field, caption] as [NSView] { addSubview(v) }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Ask the patch agent about the selected lines")
        toolTip = "Ask the patch agent about these lines"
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
        field.stringValue = ""
        field.isHidden = true
        caption.isHidden = true
        icon.isHidden = false
        setFrameSize(Self.chipSize)
        layer?.cornerRadius = Self.chipSize.height / 2
        layer?.backgroundColor = Theme.chrome.withAlphaComponent(0.85).cgColor
        layer?.borderColor = Theme.separator.cgColor
        alphaValue = 0.45
        toolTip = "Ask the patch agent about these lines"
        needsLayout = true
    }

    func expand() {
        guard !expanded else { return }
        expanded = true
        icon.isHidden = true
        field.isHidden = false
        caption.isHidden = false
        setFrameSize(Self.cardSize)
        layer?.cornerRadius = 8
        layer?.backgroundColor = Theme.chrome.withAlphaComponent(0.96).cgColor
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
        field.frame = NSRect(x: 8, y: 7, width: b.width - 16, height: 24)
        caption.frame = NSRect(x: 11, y: 35, width: b.width - 22, height: 16)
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
        animator().alphaValue = 0.45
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
