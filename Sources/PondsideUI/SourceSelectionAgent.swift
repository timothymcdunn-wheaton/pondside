import AppKit

/// Selection request card for the TextKit 2 LilyPond editor. Geometry uses
/// NSTextInputClient so showing it never switches the editor to TextKit 1.
@MainActor
final class SourceSelectionAgent: NSObject {
    var onSubmit: ((String, [NSRange], String) -> Void)?
    var agentCaption: () -> String = { "the score agent" }
    private weak var view: NSTextView?
    private let card = SCSelectionAsk()
    private var task: Task<Void, Never>?
    private var ranges: [NSRange] = []
    private var snapshot = ""

    override init() {
        super.init()
        card.configureForScore()
        card.isHidden = true
        card.onExpand = { [weak self] in self?.placeAndReveal() }
        card.onTyping = { [weak self] in self?.placeAndReveal() }
        card.onClose = { [weak self] in
            guard let self else { return }
            self.place()
            self.view?.window?.makeFirstResponder(self.view)
        }
        card.onSubmit = { [weak self] request in
            guard let self, let view = self.view, view.string == self.snapshot,
                  view.selectedRanges.map(\.rangeValue) == self.ranges else { self?.hide(); return }
            let ranges = self.ranges, text = self.snapshot
            self.hide()
            view.window?.makeFirstResponder(view)
            self.onSubmit?(request, ranges, text)
        }
    }

    func bind(to view: NSTextView) {
        hide()
        NotificationCenter.default.removeObserver(self)
        card.removeFromSuperview()
        self.view = view
        view.addSubview(card)
        view.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(place), name: NSView.frameDidChangeNotification, object: view)
        if let clip = view.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(place), name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    func selectionChanged() {
        guard let view else { return }
        let selected = view.selectedRanges.map(\.rangeValue)
        if card.expanded, selected == ranges, snapshot == view.string { return }
        hide()
        let ns = view.string as NSString
        guard selected.contains(where: {
            $0.location != NSNotFound && $0.length > 0 && $0.location <= ns.length
                && $0.length <= ns.length - $0.location
                && ns.substring(with: $0).contains { !$0.isWhitespace }
        }) else { return }
        task = Task { [weak self, weak view] in
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled, let self, let view,
                  view.selectedRanges.map(\.rangeValue) == selected else { return }
            if NSEvent.pressedMouseButtons != 0 { self.selectionChanged(); return }
            self.ranges = selected
            self.snapshot = view.string
            self.card.captionText = "LilyPond selection · \(self.agentCaption()) · ↩ go  ⎋ close"
            self.card.isHidden = false
            self.place()
        }
    }

    func hide() {
        task?.cancel()
        task = nil
        let hadFocus = (view?.window?.firstResponder as? NSView)?.isDescendant(of: card) == true
        card.collapse()
        card.isHidden = true
        ranges = []
        snapshot = ""
        if hadFocus { view?.window?.makeFirstResponder(view) }
    }

    @objc private func place() {
        guard !card.isHidden, let view, let window = view.window,
              let range = ranges.filter({ $0.length > 0 }).max(by: { NSMaxRange($0) < NSMaxRange($1) }) else { return }
        guard view.string == snapshot else { hide(); return }
        var end = NSMaxRange(range)
        let ns = snapshot as NSString
        while end > range.location + 1, ns.character(at: end - 1) == 10 { end -= 1 }
        var actual = NSRange()
        let screen = view.firstRect(forCharacterRange: NSRange(location: end - 1, length: 1), actualRange: &actual)
        let last = view.convert(window.convertFromScreen(screen), from: nil)
        let visible = view.visibleRect
        let size = card.expanded ? card.frame.size : SCSelectionAsk.chipSize
        var frame = NSRect(origin: .zero, size: size)
        frame.origin.x = max(visible.minX + 4, min(last.maxX + 10, visible.maxX - size.width - 6))
        frame.origin.y = last.midY - size.height / 2
        if card.expanded {
            frame.origin.y = last.maxY + 4
            if frame.maxY > view.bounds.maxY - 4 {
                frame.origin.y = max(view.bounds.minY + 4, last.minY - size.height - 4)
            }
        }
        card.frame = frame.integral
        window.invalidateCursorRects(for: card)
    }

    private func placeAndReveal() {
        place()
        view?.scrollToVisible(card.frame.insetBy(dx: -4, dy: -4))
    }
}
