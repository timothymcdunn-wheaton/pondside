import AppKit
import PondsideCore
import PondsideEngrave

/// The SuperCollider editor: a plain-text code view with sclang's keys
/// (⌘↩ evaluate, ⇧↩ evaluate line, ⌘D help), colouring from `SCLexer`,
/// auto-indent, bracket matching, and completion from the interpreter's
/// own class library.
@MainActor
final class SCCodeView: SourceTextView {
    var onEvaluate: ((String, NSRange) -> Void)?
    var onHelp: ((SCCompletion.HelpTopic) -> Void)?
    /// The signature of the call around the caret, or nil.
    var onSignature: ((String?) -> Void)?
    var library: () -> SCClassLibrary = { SCClassLibrary() }

    var signatureScoreURL: URL?
    var signatureFileURL: URL?
    private let signatureWorker = SCSignatureWorker()
    private var signatureTask: Task<Void, Never>?
    private var signatureRevision = 0

    private let popup = SCCompletionPopup()
    private var completion: SCCompletion.Result?

    /// A request for the patch agent about the selected lines (the chip
    /// beside them): the request and the selection it was asked about.
    var onAsk: ((String, NSRange) -> Void)?
    /// Who answers, for the chip's caption ("patch agent (Claude Code)").
    var askAgent: () -> String = { "the patch agent" }
    private let ask = SCSelectionAsk()
    private var askRange: NSRange?
    private var askTask: Task<Void, Never>?

    static func make() -> SCCodeView {
        // TextKit 1: colouring and flashes use temporary attributes.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        let v = SCCodeView(frame: .zero, textContainer: container)
        v.configure()
        return v
    }

    private func configure() {
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        textContainerInset = NSSize(width: 14, height: 12)
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        font = Theme.monoFont
        textColor = Theme.text
        backgroundColor = Theme.editorBackground
        drawsBackground = true
        insertionPointColor = Theme.accent
        selectedTextAttributes = [.backgroundColor: Theme.accent.withAlphaComponent(0.28)]
        typingAttributes = [.font: Theme.monoFont, .foregroundColor: Theme.text]
        let tab = (" " as NSString).size(withAttributes: [.font: Theme.monoFont]).width * 4
        let paragraph = NSMutableParagraphStyle()
        paragraph.defaultTabInterval = tab
        paragraph.tabStops = []
        defaultParagraphStyle = paragraph
        typingAttributes[.paragraphStyle] = paragraph
        popup.onAccept = { [weak self] item in self?.accept(item) }
        ask.isHidden = true
        addSubview(ask)
        ask.onExpand = { [weak self] in
            self?.placeAsk()
            self?.revealAsk()
        }
        ask.onTyping = { [weak self] in
            self?.placeAsk()
            self?.revealAsk()
        }
        ask.onClose = { [weak self] in
            guard let self else { return }
            self.placeAsk()
            self.window?.makeFirstResponder(self)
        }
        ask.onSubmit = { [weak self] text in
            guard let self, let r = self.askRange else { return }
            self.hideAsk()
            self.window?.makeFirstResponder(self)
            self.onAsk?(text, r)
        }
    }

    func load(_ text: String) {
        signatureTask?.cancel()
        signatureRevision += 1
        onSignature?(nil)
        string = text
        textStorage?.setAttributes([.font: Theme.monoFont, .foregroundColor: Theme.text,
                                    .paragraphStyle: defaultParagraphStyle ?? NSParagraphStyle.default],
                                   range: NSRange(location: 0, length: (text as NSString).length))
        setSelectedRange(NSRange(location: 0, length: 0))
        recolor()
    }

    // MARK: Colour

    func recolor() {
        guard let lm = layoutManager else { return }
        let all = NSRange(location: 0, length: (string as NSString).length)
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
        for t in SCLexer.tokenize(string) {
            let color: NSColor
            switch t.kind {
            case .comment: color = Theme.syntaxComment
            case .string, .character: color = Theme.syntaxString
            case .symbol: color = Theme.syntaxScheme
            case .number, .builtin: color = Theme.syntaxNumber
            case .className: color = Theme.syntaxCommand
            case .keyword, .primitive: color = Theme.syntaxScheme
            case .environment: color = Theme.warning
            case .openParen, .closeParen, .openBracket, .closeBracket, .openBrace, .closeBrace, .punctuation:
                color = Theme.syntaxPunctuation
            case .identifier, .whitespace: continue
            }
            lm.addTemporaryAttribute(.foregroundColor, value: color,
                                     forCharacterRange: NSRange(location: t.range.lowerBound, length: t.range.count))
        }
    }

    /// Lights up the code just sent, briefly, as the SuperCollider IDE does.
    func flash(_ range: NSRange) {
        guard let lm = layoutManager else { return }
        lm.addTemporaryAttribute(.backgroundColor, value: Theme.accent.withAlphaComponent(0.35), forCharacterRange: range)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
            self?.showMatchingBracket()
        }
    }

    private var bracketMarks: [NSRange] = []

    /// Outlines the bracket matching the one beside the caret.
    func showMatchingBracket() {
        guard let lm = layoutManager else { return }
        for r in bracketMarks where NSMaxRange(r) <= (string as NSString).length {
            lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: r)
        }
        bracketMarks = []
        let sel = selectedRange()
        guard sel.length == 0 else { return }
        let ns = string as NSString
        for offset in [sel.location - 1, sel.location] where offset >= 0 && offset < ns.length {
            let c = ns.character(at: offset)
            guard "()[]{}".utf16.contains(c), let match = SCRegion.matchingBracket(in: string, at: offset) else { continue }
            bracketMarks = [NSRange(location: offset, length: 1), NSRange(location: match, length: 1)]
            for r in bracketMarks {
                lm.addTemporaryAttribute(.backgroundColor, value: NSColor(white: 1, alpha: 0.14), forCharacterRange: r)
            }
            return
        }
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if popup.isVisible {
            switch event.specialKey {
            case .upArrow?: popup.move(-1); return
            case .downArrow?: popup.move(1); return
            case .pageUp?: popup.move(-8); return
            case .pageDown?: popup.move(8); return
            case .carriageReturn?, .enter?, .tab?:
                if flags.isEmpty, let item = popup.selected { accept(item); return }
            default:
                if event.keyCode == 53 { hideCompletion(); return }
            }
        }
        if event.keyCode == 36 || event.keyCode == 76 { // return
            if flags == .shift { evaluate(line: true); return }
            if flags == .command { evaluate(line: false); return }
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags == .command, event.keyCode == 36 || event.keyCode == 76 { evaluate(line: false); return true }
        if flags == .command, event.charactersIgnoringModifiers == "d" { lookUpHelp(); return true }
        // ⌘/ comments here, as in the SuperCollider IDE (not "What Can I Do Here?").
        if flags == .command, event.charactersIgnoringModifiers == "/" { toggleComment(); return true }
        return super.performKeyEquivalent(with: event)
    }

    /// ⌘↩ sends the selection or the block around the caret; ⇧↩ the line.
    func evaluate(line: Bool) {
        hideCompletion()
        let sel = selectedRange()
        let r: Range<Int> = line && sel.length == 0
            ? SCRegion.line(in: string, caret: sel.location)
            : SCRegion.evaluationRange(in: string, selection: sel.location..<NSMaxRange(sel))
        let range = NSRange(location: r.lowerBound, length: r.count)
        let code = (string as NSString).substring(with: range)
        guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        flash(range)
        onEvaluate?(code, range)
    }

    func lookUpHelp() {
        hideCompletion()
        let sel = selectedRange()
        guard let topic = SCCompletion.helpTopic(string, caret: sel.location + (sel.length > 0 ? 1 : 0), library: library()) else {
            NSSound.beep()
            return
        }
        onHelp?(topic)
    }

    /// ⌃I: the selected lines (all, with no selection) indented by their
    /// brackets, as one undoable change; the caret stays on its line.
    func reindent() {
        let ns = string as NSString
        let sel = selectedRange()
        var lines: ClosedRange<Int>?
        if sel.length > 0 {
            func line(_ at: Int) -> Int { ns.substring(to: min(at, ns.length)).reduce(0) { $1 == "\n" ? $0 + 1 : $0 } }
            let end = sel.location + sel.length
            // A selection ending at a line's start doesn't take that line.
            let last = end > sel.location && end <= ns.length && ns.character(at: end - 1) == 0x0A ? line(end) - 1 : line(end)
            lines = line(sel.location)...max(line(sel.location), last)
        }
        let new = SCIndent.reindent(string, lines: lines)
        guard new != string, let r = TextDiff.minimalReplacement(from: string, to: new) else { return }
        let range = NSRange(location: r.location, length: r.length)
        // Keep the caret's line and its place after the indent.
        let caretLine = ns.lineRange(for: NSRange(location: sel.location, length: 0))
        let head = ns.substring(with: NSRange(location: caretLine.location, length: sel.location - caretLine.location))
        let column = head.drop { $0 == " " || $0 == "\t" }.utf16.count
        let lineNumber = ns.substring(to: caretLine.location).reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
        guard shouldChangeText(in: range, replacementString: r.replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: r.replacement)
        didChangeText()
        undoManager?.setActionName("Re-Indent")
        let after = string as NSString
        var start = 0
        for _ in 0..<lineNumber { start = NSMaxRange(after.lineRange(for: NSRange(location: start, length: 0))) }
        let indent = after.substring(from: start).prefix { $0 == " " || $0 == "\t" }.utf16.count
        let caret = min(start + indent + column, after.length)
        setSelectedRange(sel.length > 0 ? NSRange(location: start, length: 0) : NSRange(location: caret, length: 0))
    }

    /// ⌘/: the selected lines (the caret's with no selection) commented out
    /// with `//`, or back in when all already are, as one undoable change;
    /// the toggled lines stay selected.
    func toggleComment() {
        hideCompletion()
        let ns = string as NSString
        let sel = selectedRange()
        func line(_ at: Int) -> Int { ns.substring(to: min(at, ns.length)).reduce(0) { $1 == "\n" ? $0 + 1 : $0 } }
        let end = sel.location + sel.length
        // A selection ending at a line's start doesn't take that line.
        let last = sel.length > 0 && end <= ns.length && ns.character(at: end - 1) == 0x0A ? line(end) - 1 : line(end)
        let first = line(sel.location)
        let new = SCComment.toggle(string, lines: first...max(first, last))
        guard new != string, let r = TextDiff.minimalReplacement(from: string, to: new) else { return }
        let range = NSRange(location: r.location, length: r.length)
        guard shouldChangeText(in: range, replacementString: r.replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: r.replacement)
        didChangeText()
        undoManager?.setActionName("Toggle Comment")
        let after = string as NSString
        var start = 0
        for _ in 0..<first { start = NSMaxRange(after.lineRange(for: NSRange(location: start, length: 0))) }
        var stop = start
        for _ in first...max(first, last) { stop = NSMaxRange(after.lineRange(for: NSRange(location: stop, length: 0))) }
        if sel.length > 0 {
            setSelectedRange(NSRange(location: start, length: stop - start))
        } else {
            // Keep the caret on its line, shifted with the text after it.
            let delta = after.length - ns.length
            setSelectedRange(NSRange(location: max(start, min(sel.location + delta, stop)), length: 0))
        }
    }

    /// Return keeps the line's indent, and one more after an open bracket.
    override func insertNewline(_ sender: Any?) {
        let ns = string as NSString
        let caret = selectedRange().location
        let line = ns.lineRange(for: NSRange(location: caret, length: 0))
        let head = ns.substring(with: NSRange(location: line.location, length: caret - line.location))
        var indent = String(head.prefix { $0 == " " || $0 == "\t" })
        let unit = indent.hasPrefix(" ") ? "    " : "\t"
        if let last = head.trimmingCharacters(in: .whitespaces).last, "([{".contains(last) { indent += unit }
        super.insertNewline(sender)
        insertText(indent, replacementRange: selectedRange())
    }

    /// A closing bracket typed on an empty line steps back one indent.
    override func insertText(_ string: Any, replacementRange: NSRange) {
        if let s = string as? String, s.count == 1, ")]}".contains(s), replacementRange.location == NSNotFound {
            let ns = self.string as NSString
            let caret = selectedRange().location
            let line = ns.lineRange(for: NSRange(location: caret, length: 0))
            let head = ns.substring(with: NSRange(location: line.location, length: caret - line.location))
            if !head.isEmpty, head.allSatisfy({ $0 == " " || $0 == "\t" }) {
                let drop = head.hasSuffix("\t") ? 1 : min(4, head.count)
                super.insertText(s, replacementRange: NSRange(location: caret - drop, length: drop))
                return
            }
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    // MARK: Completion

    /// ⎋ (and F5) ask for completion explicitly.
    override func complete(_ sender: Any?) {
        updateCompletion(explicit: true)
    }

    /// Called after every user edit.
    func textChanged(typed: String?) {
        hideAsk()
        recolor()
        if let typed, let c = typed.unicodeScalars.last,
           CharacterSet.alphanumerics.contains(c) || c == "." || c == "~" || c == "_" {
            updateCompletion(explicit: false)
        } else {
            hideCompletion()
        }
        updateSignature()
    }

    func selectionChanged() {
        scheduleAsk()
        showMatchingBracket()
        updateSignature()
        // Typing moves the caret one past the old prefix (and then
        // recomputes); anything else means the caret left the word.
        if popup.isVisible, let c = completion {
            let sel = selectedRange()
            if sel.length > 0 || sel.location < c.replacing.lowerBound || sel.location > c.replacing.upperBound + 1 {
                hideCompletion()
            }
        }
    }

    private func updateSignature() {
        signatureTask?.cancel()
        signatureRevision += 1
        let revision = signatureRevision
        let text = string
        let caret = selectedRange().location
        let lib = library()
        let score = signatureScoreURL
        let file = signatureFileURL
        let worker = signatureWorker
        signatureTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            let display = await worker.signature(text: text, caret: caret, library: lib, score: score, file: file)
            guard !Task.isCancelled, let self, self.signatureRevision == revision else { return }
            self.onSignature?(display)
        }
    }

    private func updateCompletion(explicit: Bool) {
        let lib = library()
        guard let result = SCCompletion.complete(string, caret: selectedRange().location, library: lib, explicit: explicit),
              !result.items.isEmpty else {
            hideCompletion()
            if explicit { NSSound.beep() }
            return
        }
        completion = result
        let anchor = NSRange(location: result.replacing.lowerBound, length: 0)
        var actual = NSRange()
        let rect = firstRect(forCharacterRange: anchor, actualRange: &actual)
        popup.show(result.items, below: rect, parent: window)
    }

    func hideCompletion() {
        completion = nil
        popup.hide()
    }

    private func accept(_ item: SCCompletion.Item) {
        guard let c = completion else { return }
        hideCompletion()
        let range = NSRange(location: c.replacing.lowerBound, length: c.replacing.count)
        guard shouldChangeText(in: range, replacementString: item.label) else { return }
        super.insertText(item.label, replacementRange: range)
        updateSignature()
    }

    // MARK: The selection's chip

    /// Any selection containing code, including part of a single line.
    /// A caret or whitespace-only selection never shows the chip.
    static func asksAbout(_ text: String, _ range: NSRange) -> Bool {
        let ns = text as NSString
        guard range.length > 0, NSMaxRange(range) <= ns.length else { return false }
        let s = ns.substring(with: range)
        return s.contains { !$0.isWhitespace }
    }

    /// The chip appears once the selection settles (the mouse is up), so a
    /// drag doesn't drag it along.
    private func scheduleAsk() {
        let sel = selectedRange()
        if ask.expanded, sel == askRange { return }
        askTask?.cancel()
        hideAsk()
        guard onAsk != nil, Self.asksAbout(string, sel) else { return }
        askTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled, let self, self.selectedRange() == sel else { return }
            if NSEvent.pressedMouseButtons != 0 { self.scheduleAsk(); return }
            self.showAsk(for: sel)
        }
    }

    private func showAsk(for range: NSRange) {
        askRange = range
        ask.collapse()
        let lines = Self.lines(of: range, in: string)
        ask.captionText = (lines.lowerBound == lines.upperBound ? "Line \(lines.lowerBound)" : "Lines \(lines.lowerBound)–\(lines.upperBound)")
            + " · \(askAgent()) · ↩ go  ⎋ close"
        placeAsk()
        ask.alphaValue = 0
        ask.isHidden = false
        ask.animator().alphaValue = 0.9
    }

    func hideAsk() {
        askTask?.cancel()
        askTask = nil
        guard !ask.isHidden || ask.expanded else { return }
        let hadFocus = window?.firstResponder is NSText && (window?.firstResponder as? NSView)?.isDescendant(of: ask) == true
        ask.collapse()
        ask.isHidden = true
        askRange = nil
        if hadFocus { window?.makeFirstResponder(self) }
    }

    /// 1-based first and last line of `range`; a trailing newline (a
    /// triple-clicked line) doesn't count the line after it.
    static func lines(of range: NSRange, in text: String) -> ClosedRange<Int> {
        let ns = text as NSString
        var end = NSMaxRange(range)
        while end > range.location + 1, ns.character(at: end - 1) == 10 { end -= 1 }
        func line(_ at: Int) -> Int {
            var n = 1, i = 0
            while i < at { if ns.character(at: i) == 10 { n += 1 }; i += 1 }
            return n
        }
        let first = line(range.location)
        return first...max(first, line(max(range.location, end - 1)))
    }

    /// Collapsed: just after the last selected line. Open: under it, or
    /// above its last line when the document ends below it.
    private func placeAsk() {
        guard let r = askRange, let lm = layoutManager else { return }
        let ns = string as NSString
        guard NSMaxRange(r) <= ns.length else { hideAsk(); return }
        var end = NSMaxRange(r)
        while end > r.location + 1, ns.character(at: end - 1) == 10 { end -= 1 }
        let o = textContainerOrigin
        func rect(_ char: Int) -> NSRect {
            lm.lineFragmentUsedRect(forGlyphAt: lm.glyphIndexForCharacter(at: char), effectiveRange: nil).offsetBy(dx: o.x, dy: o.y)
        }
        let last = rect(max(r.location, end - 1))
        let visible = visibleRect
        var f = NSRect(origin: .zero, size: ask.expanded ? ask.frame.size : SCSelectionAsk.chipSize)
        if ask.expanded {
            f.origin.x = max(visible.minX + 8, min(last.minX, visible.maxX - f.width - 8))
            f.origin.y = last.maxY + 4
            if f.maxY > bounds.maxY - 4 {
                f.origin.y = max(bounds.minY + 4, last.minY - f.height - 4)
            }
        } else {
            f.origin.x = max(visible.minX + 4, min(last.maxX + 10, visible.maxX - f.width - 6))
            f.origin.y = last.midY - f.height / 2
        }
        ask.frame = f.integral
        window?.invalidateCursorRects(for: ask)
    }

    /// Only opening and typing bring the card back; manual scrolling stays free.
    private func revealAsk() {
        guard ask.expanded, !ask.isHidden else { return }
        scrollToVisible(ask.frame.insetBy(dx: -4, dy: -4))
    }

    override func resignFirstResponder() -> Bool {
        hideCompletion()
        return super.resignFirstResponder()
    }
}

/// The list of completions under the caret: a borderless child window, so
/// the text view keeps the keyboard while ↑↓ ↩ ⇥ ⎋ steer the list.
@MainActor
final class SCCompletionPopup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var onAccept: ((SCCompletion.Item) -> Void)?
    private var items: [SCCompletion.Item] = []
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private lazy var panel: NSPanel = {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 200),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isFloatingPanel = true
        p.hasShadow = true
        p.backgroundColor = Theme.chrome
        p.appearance = NSAppearance(named: .darkAqua)
        let column = NSTableColumn(identifier: .init("item"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 20
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.backgroundColor = Theme.chrome
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = Theme.separator.cgColor
        p.contentView = scroll
        return p
    }()

    var isVisible: Bool { panel.isVisible }
    var selected: SCCompletion.Item? { items.indices.contains(table.selectedRow) ? items[table.selectedRow] : nil }

    func show(_ items: [SCCompletion.Item], below rect: NSRect, parent: NSWindow?) {
        self.items = items
        _ = panel
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        table.scrollRowToVisible(0)
        let height = CGFloat(min(items.count, 9)) * table.rowHeight + 2
        let frame = NSRect(x: rect.minX - 6, y: rect.minY - height - 2, width: 460, height: height)
        panel.setFrame(frame, display: true)
        if panel.parent == nil, let parent { parent.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    func hide() {
        guard panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    func move(_ step: Int) {
        guard !items.isEmpty else { return }
        let row = min(max(table.selectedRow + step, 0), items.count - 1)
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    @objc private func doubleClicked() { if let s = selected { onAccept?(s) } }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let field = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField) ?? {
            let f = NSTextField(labelWithString: "")
            f.identifier = id
            f.lineBreakMode = .byTruncatingTail
            return f
        }()
        let item = items[row]
        let s = NSMutableAttributedString(string: " " + item.label, attributes: [
            .font: Theme.monoFont, .foregroundColor: Self.color(item.kind),
        ])
        if !item.detail.isEmpty {
            s.append(NSAttributedString(string: "  " + item.detail, attributes: [
                .font: Theme.secondaryFont, .foregroundColor: Theme.secondaryText,
            ]))
        }
        field.attributedStringValue = s
        return field
    }

    static func color(_ kind: SCCompletion.Kind) -> NSColor {
        switch kind {
        case .className: return Theme.syntaxCommand
        case .method: return Theme.text
        case .variable: return Theme.text
        case .keyword: return Theme.syntaxScheme
        case .environment: return Theme.warning
        }
    }
}
