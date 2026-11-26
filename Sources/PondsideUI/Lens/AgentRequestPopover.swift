import AppKit

/// The lens's request line: a popover beside the selection with a scrolling text area to
/// describe a change ("grainy swell"), which the agent carries
/// out in the background. For a graphic it is the lens (⌘L); for notes ⇥
/// switches to it from the lens and back. Opened explicitly, so its field
/// takes the keyboard; ↩ sends, ⎋ closes and returns focus to the score.
@MainActor
final class AgentRequestPopover: NSObject, NSPopoverDelegate, NSTextViewDelegate {
    private var popover: NSPopover?
    private let field = NSTextView()
    private let inputScroll = NSScrollView()
    private let inputWell = NSView()
    private let prompt = NSTextField(labelWithString: "")
    private let caption = NSTextField(labelWithString: "")
    private weak var returnFocus: NSResponder?

    /// Called with the request when ↩ is pressed.
    var onSubmit: ((String) -> Void)?
    /// The field's prompt; nil for the score's.
    var placeholder: String?
    /// What it shows below the field: the selection, and a few examples.
    var detail = ""

    /// Which agent the line talks to (graphics or patch), and which other
    /// lenses ⇥ and the bar can switch to.
    var mode: LensMode = .graphics
    var available: Set<LensMode> = []
    var unavailable: [LensMode: String] = [:]
    /// The bar was clicked, or ⇥ pressed: open that lens instead.
    var onSwitch: ((LensMode) -> Void)?
    private let modes = LensModeBar()
    private let detailLabel = NSTextField(wrappingLabelWithString: "")

    var isOpen: Bool { popover?.isShown == true }

    /// `title`: what is selected ("\startGrains · bar 4"); `agent`: who
    /// will do it, or nil when no agent is set up (the field is disabled
    /// and the caption says where to choose one). The same size as the
    /// Notation Lens, so ⇥ between them doesn't resize anything.
    func present(title: String, agent: String?, anchor: NSRect, in view: NSView) {
        popover?.close()
        let size = LensMode.size(for: LensAnchor(rect: anchor, view: view))
        let card = GlassView(cornerRadius: 16, dimOpacity: 0.8)
        card.translatesAutoresizingMaskIntoConstraints = false
        card.setAccessibilityElement(true)
        card.setAccessibilityRole(.group)
        card.setAccessibilityLabel("Describe a change to \(title)")

        prompt.stringValue = placeholder ?? "Describe what you want… e.g. grainy swell"
        prompt.font = Theme.bodyFont
        prompt.textColor = Theme.glassSecondaryText
        prompt.isHidden = false
        prompt.translatesAutoresizingMaskIntoConstraints = false
        field.font = Theme.bodyFont
        field.string = ""
        field.delegate = self
        field.isEditable = agent != nil
        field.isSelectable = agent != nil
        field.focusRingType = .none
        field.setAccessibilityLabel("Describe a change to \(title)")
        // This input sits on dark chrome regardless of the host appearance.
        // Set both the view and typing attributes: NSTextView otherwise
        // falls back to black when the field is emptied or reopened.
        field.drawsBackground = false
        field.backgroundColor = Theme.editorBackground
        field.textColor = Theme.text
        field.insertionPointColor = Theme.accent
        field.isRichText = false
        field.allowsUndo = true
        field.minSize = .zero
        field.maxSize = NSSize(width: size.width - 20, height: .greatestFiniteMagnitude)
        field.isVerticallyResizable = true
        field.isHorizontallyResizable = false
        field.autoresizingMask = [.width]
        field.textContainerInset = NSSize(width: 6, height: 6)
        field.textContainer?.widthTracksTextView = true
        field.textContainer?.heightTracksTextView = false
        field.textContainer?.lineBreakMode = .byWordWrapping
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        field.defaultParagraphStyle = paragraph
        field.typingAttributes = [.font: Theme.bodyFont, .foregroundColor: Theme.text, .paragraphStyle: paragraph]
        field.frame = NSRect(x: 0, y: 0, width: size.width - 20, height: 0)
        inputScroll.drawsBackground = false
        AgentDialogStyle.well(inputWell)
        inputWell.translatesAutoresizingMaskIntoConstraints = false
        if inputScroll.superview !== inputWell {
            inputWell.addSubview(inputScroll)
            NSLayoutConstraint.activate([
                inputScroll.topAnchor.constraint(equalTo: inputWell.topAnchor, constant: 1),
                inputScroll.bottomAnchor.constraint(equalTo: inputWell.bottomAnchor, constant: -1),
                inputScroll.leadingAnchor.constraint(equalTo: inputWell.leadingAnchor, constant: 1),
                inputScroll.trailingAnchor.constraint(equalTo: inputWell.trailingAnchor, constant: -1),
            ])
        }
        inputScroll.documentView = field
        inputScroll.hasVerticalScroller = true
        inputScroll.hasHorizontalScroller = false
        inputScroll.autohidesScrollers = true
        inputScroll.borderType = .noBorder
        inputScroll.translatesAutoresizingMaskIntoConstraints = false
        caption.font = Theme.secondaryFont
        caption.textColor = Theme.glassSecondaryText
        caption.lineBreakMode = .byTruncatingMiddle
        captionAgent = agent
        setCaption(title: title)
        caption.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.font = Theme.secondaryFont
        detailLabel.textColor = Theme.glassSecondaryText
        detailLabel.stringValue = detail
        detailLabel.maximumNumberOfLines = 5
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        modes.configure(current: mode, available: available, unavailable: unavailable)
        modes.onSelect = { [weak self] m in
            guard let self, m != self.mode else { return }
            self.close()
            self.onSwitch?(m)
        }
        modes.translatesAutoresizingMaskIntoConstraints = false
        for v in [modes, inputWell, prompt, caption, detailLabel] as [NSView] { card.addSubview(v) }
        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: size.width),
            card.heightAnchor.constraint(equalToConstant: size.height),
            modes.topAnchor.constraint(equalTo: card.topAnchor, constant: 6),
            modes.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 8),
            inputWell.topAnchor.constraint(equalTo: card.topAnchor, constant: LensMode.barHeight + 8),
            inputWell.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            inputWell.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            inputWell.heightAnchor.constraint(equalToConstant:
                ceil(field.layoutManager!.defaultLineHeight(for: Theme.bodyFont)) * 4 + 16),
            prompt.topAnchor.constraint(equalTo: inputWell.topAnchor, constant: 8),
            prompt.leadingAnchor.constraint(equalTo: inputWell.leadingAnchor, constant: 13),
            prompt.trailingAnchor.constraint(lessThanOrEqualTo: inputWell.trailingAnchor, constant: -8),
            detailLabel.topAnchor.constraint(equalTo: inputWell.bottomAnchor, constant: 10),
            detailLabel.leadingAnchor.constraint(equalTo: inputWell.leadingAnchor, constant: 2),
            detailLabel.trailingAnchor.constraint(equalTo: inputWell.trailingAnchor),
            detailLabel.bottomAnchor.constraint(lessThanOrEqualTo: caption.topAnchor, constant: -6),
            caption.leadingAnchor.constraint(equalTo: inputWell.leadingAnchor, constant: 2),
            caption.trailingAnchor.constraint(equalTo: inputWell.trailingAnchor),
            caption.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
        ])
        let controller = NSViewController()
        controller.view = card
        controller.preferredContentSize = size
        let p = NSPopover()
        p.contentViewController = controller
        p.contentSize = size
        p.behavior = .transient
        p.animates = false
        p.appearance = NSAppearance(named: .darkAqua)
        p.delegate = self
        returnFocus = view.window?.firstResponder
        p.show(relativeTo: anchor, of: view, preferredEdge: view.isFlipped ? .minY : .maxY)
        popover = p
        // Auto Layout determines the clip width only once the popover is shown.
        // Match it before typing so TextKit wraps within the visible input.
        card.layoutSubtreeIfNeeded()
        field.setFrameSize(NSSize(width: inputScroll.contentSize.width,
                                  height: max(field.frame.height, inputScroll.contentSize.height)))
        if agent != nil { p.contentViewController?.view.window?.makeFirstResponder(field) }
    }

    /// Background preparation may refine the scope text without resetting
    /// the request field or moving keyboard focus.
    func updateDetail(_ value: String) {
        detail = value
        detailLabel.stringValue = value
    }

    /// The title can also arrive from that background work (the cue at
    /// the point), without touching the field.
    func updateTitle(_ title: String) {
        guard isOpen else { return }
        setCaption(title: title)
        field.setAccessibilityLabel("Describe a change to \(title)")
    }

    private var captionAgent: String?

    private func setCaption(title: String) {
        let tab = mode.next(among: available).map { "  ⇥ \($0.title.lowercased())" } ?? ""
        caption.stringValue = captionAgent.map { "\(title)    \($0) · ↩ go\(tab)  ⎋ close" }
            ?? "\(title)    No agent is set up: choose one in Settings (⌘,)"
    }

    func close() {
        popover?.close()
    }


    func popoverDidClose(_ notification: Notification) {
        popover = nil
        if let view = returnFocus as? NSView { view.window?.makeFirstResponder(view) }
    }

    func textDidChange(_ notification: Notification) {
        prompt.isHidden = !field.string.isEmpty
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let text = field.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return true }
            close()
            onSubmit?(text)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            close()
            return true
        case #selector(NSResponder.insertTab(_:)):
            guard let next = mode.next(among: available) else { return true }
            close()
            onSwitch?(next)
            return true
        default:
            return false
        }
    }
}
