import AppKit

/// An agent's answer to a question asked in the lens (`answer_user`): a
/// floating glass panel over the score, the Pondside icon and a title above
/// the answer set as readable prose, and a line to ask a follow-up. ⏎ sends
/// the follow-up (or closes when it is empty), ⎋ closes.
@MainActor
final class AnswerPanel: NSPanel, NSTextFieldDelegate {
    private let followUp = NSTextField()
    private let okButton = NSButton(title: "OK", target: nil, action: nil)
    private let onFollowUp: (String) -> Void
    private static let width: CGFloat = 560
    private static let inset: CGFloat = 28

    init(title: String, markdown: String, onFollowUp: @escaping (String) -> Void) {
        self.onFollowUp = onFollowUp
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 300),
                   styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        appearance = NSAppearance(named: .darkAqua)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        isReleasedWhenClosed = false
        build(title: title, markdown: markdown)
    }

    override var canBecomeKey: Bool { true }

    private func build(title: String, markdown: String) {
        let glass = NSVisualEffectView()
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 16
        glass.layer?.masksToBounds = true
        glass.layer?.borderWidth = 1
        glass.layer?.borderColor = NSColor(white: 1, alpha: 0.08).cgColor
        contentView = glass

        // Header: the icon, the title, and who is speaking.
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        let heading = NSTextField(labelWithString: title.isEmpty ? "Answer" : title)
        heading.font = .systemFont(ofSize: 19, weight: .semibold)
        heading.textColor = NSColor(white: 0.96, alpha: 1)
        heading.lineBreakMode = .byTruncatingTail
        let byline = NSTextField(labelWithString: "Pondside")
        byline.font = .systemFont(ofSize: 12, weight: .medium)
        byline.textColor = Theme.accent
        let titles = NSStackView(views: [heading, byline])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1
        let header = NSStackView(views: [icon, titles])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 12

        let rule = NSBox()
        rule.boxType = .custom
        rule.borderWidth = 0
        rule.fillColor = NSColor(white: 1, alpha: 0.07)

        // The answer: prose that reads like a page, scrolling when long.
        let contentWidth = Self.width - 2 * Self.inset
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: 10))
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.containerSize = NSSize(width: contentWidth, height: .greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.linkTextAttributes = [.foregroundColor: Theme.accent, .cursor: NSCursor.pointingHand]
        let body = AnswerMarkdown.render(markdown)
        text.textStorage?.setAttributedString(body)
        let bodyHeight = ceil(body.boundingRect(with: NSSize(width: contentWidth, height: .greatestFiniteMagnitude),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + 4
        let screenCap = (NSScreen.main?.visibleFrame.height ?? 900) * 0.55
        let shown = min(bodyHeight, screenCap)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: shown))
        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = bodyHeight > shown
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        text.frame = NSRect(x: 0, y: 0, width: contentWidth, height: bodyHeight)
        text.autoresizingMask = []

        // Footer: ask more, or close.
        followUp.placeholderAttributedString = NSAttributedString(string: "Ask a follow-up…", attributes: [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor(white: 0.55, alpha: 1),
        ])
        followUp.font = .systemFont(ofSize: 14)
        followUp.textColor = NSColor(white: 0.94, alpha: 1)
        followUp.isBezeled = false
        followUp.drawsBackground = false
        followUp.focusRingType = .none
        followUp.delegate = self
        // A quiet rounded well around the field.
        let well = NSView()
        well.wantsLayer = true
        well.layer?.cornerRadius = 9
        well.layer?.backgroundColor = NSColor(white: 1, alpha: 0.07).cgColor
        well.layer?.borderWidth = 1
        well.layer?.borderColor = NSColor(white: 1, alpha: 0.10).cgColor
        followUp.translatesAutoresizingMaskIntoConstraints = false
        well.addSubview(followUp)
        NSLayoutConstraint.activate([
            followUp.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 12),
            followUp.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -12),
            followUp.centerYAnchor.constraint(equalTo: well.centerYAnchor),
            well.heightAnchor.constraint(equalToConstant: 34),
        ])
        okButton.bezelStyle = .rounded
        okButton.keyEquivalent = "\r"
        okButton.controlSize = .large
        okButton.target = self
        okButton.action = #selector(okPressed)
        let footer = NSStackView(views: [well, okButton])
        footer.orientation = .horizontal
        footer.spacing = 10
        footer.alignment = .centerY

        for v in [header, rule, scroll, footer] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            glass.addSubview(v)
        }
        let i = Self.inset
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 40),
            icon.heightAnchor.constraint(equalToConstant: 40),
            header.topAnchor.constraint(equalTo: glass.topAnchor, constant: 24),
            header.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: i),
            header.trailingAnchor.constraint(lessThanOrEqualTo: glass.trailingAnchor, constant: -i),
            rule.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16),
            rule.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: i),
            rule.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -i),
            rule.heightAnchor.constraint(equalToConstant: 1),
            scroll.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 18),
            scroll.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: i),
            scroll.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -i),
            scroll.heightAnchor.constraint(equalToConstant: shown),
            footer.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 22),
            footer.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: i),
            footer.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -i),
            footer.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -22),
            okButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 72),
        ])
        setContentSize(NSSize(width: Self.width, height: 24 + 40 + 16 + 1 + 18 + shown + 22 + 34 + 22))
        initialFirstResponder = followUp
    }

    /// Fades in over the upper part of `window`, a little below its top.
    func present(over window: NSWindow) {
        let f = window.frame
        let origin = NSPoint(x: f.midX - frame.width / 2, y: f.maxY - frame.height - min(140, f.height * 0.16))
        setFrameOrigin(NSPoint(x: origin.x, y: origin.y - 8))
        alphaValue = 0
        window.addChildWindow(self, ordered: .above)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(followUp)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
            animator().setFrameOrigin(origin)
        }
    }

    func dismiss() {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.parent?.removeChildWindow(self)
            self.orderOut(nil)
        })
    }

    @objc private func okPressed() {
        let question = followUp.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        dismiss()
        if !question.isEmpty { onFollowUp(question) }
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }

    // The button reads "Ask" while there is a follow-up to send.
    func controlTextDidChange(_ obj: Notification) {
        okButton.title = followUp.stringValue.trimmingCharacters(in: .whitespaces).isEmpty ? "OK" : "Ask"
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { okPressed(); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { dismiss(); return true }
        return false
    }
}

/// The small Markdown an answer uses, set flush right with a ragged left
/// edge (code blocks stay flush left, so indentation reads): ### headings,
/// bulleted and numbered lists, quotes,
/// fenced code, and **bold**, *italic*, `code` and links inline.
@MainActor
enum AnswerMarkdown {
    static let size: CGFloat = 15

    static var bodyFont: NSFont {
        let base = NSFont.systemFont(ofSize: size)
        return base.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: size) } ?? base
    }

    static func render(_ markdown: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var paragraph: [String] = []
        var i = 0
        func flush() {
            guard !paragraph.isEmpty else { return }
            append(inline(paragraph.joined(separator: " ")), style: prose(), to: out)
            paragraph = []
        }
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                flush()
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") { code.append(lines[i]); i += 1 }
                let s = NSAttributedString(string: code.joined(separator: "\n"), attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: size - 2, weight: .regular),
                    .foregroundColor: NSColor(white: 0.86, alpha: 1),
                ])
                append(s, style: codeBlock(), to: out)
            } else if trimmed.isEmpty {
                flush()
            } else if let level = heading(trimmed) {
                flush()
                let text = String(trimmed.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                let s = NSMutableAttributedString(attributedString: inline(text))
                s.addAttributes([.font: NSFont.systemFont(ofSize: level <= 2 ? 16 : 14.5, weight: .semibold),
                                 .foregroundColor: NSColor(white: 0.97, alpha: 1)], range: NSRange(location: 0, length: s.length))
                append(s, style: headingStyle(), to: out)
            } else if let (marker, rest) = listItem(trimmed) {
                flush()
                let s = NSMutableAttributedString(string: marker + "\t", attributes: [
                    .font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: Theme.accent,
                ])
                s.append(inline(rest))
                append(s, style: listStyle(), to: out)
            } else if trimmed.hasPrefix(">") {
                flush()
                let s = NSMutableAttributedString(string: "▎\t", attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: Theme.accent])
                let quote = NSMutableAttributedString(attributedString: inline(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)))
                quote.addAttribute(.foregroundColor, value: NSColor(white: 0.70, alpha: 1), range: NSRange(location: 0, length: quote.length))
                s.append(quote)
                append(s, style: quoteStyle(), to: out)
            } else {
                paragraph.append(trimmed)
            }
            i += 1
        }
        flush()
        // No space after the last block.
        if out.string.hasSuffix("\n") { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
        return out
    }

    private static func heading(_ s: String) -> Int? {
        let hashes = s.prefix { $0 == "#" }.count
        guard (1...4).contains(hashes), s.dropFirst(hashes).first == " " else { return nil }
        return hashes
    }

    private static func listItem(_ s: String) -> (String, String)? {
        if s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("• ") { return ("•", String(s.dropFirst(2))) }
        let digits = s.prefix { $0.isNumber }
        if !digits.isEmpty, s.dropFirst(digits.count).hasPrefix(". ") { return ("\(digits).", String(s.dropFirst(digits.count + 2))) }
        return nil
    }

    private static func append(_ s: NSAttributedString, style: NSParagraphStyle, to out: NSMutableAttributedString) {
        let block = NSMutableAttributedString(attributedString: s)
        block.append(NSAttributedString(string: "\n"))
        block.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: block.length))
        out.append(block)
    }

    /// `**bold**`, `*italic*`, `` `code` `` and links, in the body face.
    static func inline(_ text: String) -> NSAttributedString {
        let font = bodyFont
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 0.90, alpha: 1)]
        guard let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return NSAttributedString(string: text, attributes: base)
        }
        let s = NSMutableAttributedString(attributedString: NSAttributedString(parsed))
        let all = NSRange(location: 0, length: s.length)
        s.addAttributes(base, range: all)
        s.enumerateAttribute(.inlinePresentationIntent, in: all) { value, range, _ in
            guard let raw = (value as? NSNumber)?.uintValue else { return }
            let intent = InlinePresentationIntent(rawValue: raw)
            if intent.contains(.code) {
                s.addAttributes([.font: NSFont.monospacedSystemFont(ofSize: size - 1.5, weight: .regular),
                                 .foregroundColor: Theme.syntaxCommand], range: range)
                return
            }
            var traits: NSFontDescriptor.SymbolicTraits = []
            if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
            if intent.contains(.emphasized) { traits.insert(.italic) }
            guard !traits.isEmpty else { return }
            let d = font.fontDescriptor.withSymbolicTraits(traits)
            s.addAttribute(.font, value: NSFont(descriptor: d, size: size) ?? font, range: range)
            if intent.contains(.stronglyEmphasized) { s.addAttribute(.foregroundColor, value: NSColor(white: 0.98, alpha: 1), range: range) }
        }
        return s
    }

    private static func prose() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.alignment = .right
        p.hyphenationFactor = 0.3
        p.lineHeightMultiple = 1.28
        p.paragraphSpacing = 11
        return p
    }

    private static func headingStyle() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.alignment = .right
        p.paragraphSpacingBefore = 6
        p.paragraphSpacing = 6
        return p
    }

    private static func listStyle() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.alignment = .right
        p.hyphenationFactor = 0.3
        p.lineHeightMultiple = 1.25
        p.tabStops = [NSTextTab(textAlignment: .left, location: 20)]
        p.defaultTabInterval = 20
        p.headIndent = 20
        p.paragraphSpacing = 5
        return p
    }

    private static func quoteStyle() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.alignment = .right
        p.lineHeightMultiple = 1.25
        p.tabStops = [NSTextTab(textAlignment: .left, location: 16)]
        p.headIndent = 16
        p.paragraphSpacing = 10
        p.paragraphSpacingBefore = 4
        return p
    }

    private static func codeBlock() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.firstLineHeadIndent = 14
        p.headIndent = 14
        p.lineHeightMultiple = 1.15
        p.paragraphSpacing = 11
        p.paragraphSpacingBefore = 2
        return p
    }
}
