import AppKit

/// Shared chrome for agent conversations, whether presented as a sheet or a panel.
@MainActor
enum AgentDialogStyle {
    static func configure(_ panel: NSPanel) {
        panel.styleMask.insert(.fullSizeContentView)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(kind)?.isHidden = true
        }
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
    }

    static func header(_ title: String) -> NSView {
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        let heading = NSTextField(wrappingLabelWithString: title)
        heading.preferredMaxLayoutWidth = 452
        heading.font = .systemFont(ofSize: 19, weight: .semibold)
        heading.textColor = NSColor(white: 0.96, alpha: 1)
        let byline = NSTextField(labelWithString: "Pondside")
        byline.font = .systemFont(ofSize: 12, weight: .medium)
        byline.textColor = Theme.accent
        let titles = NSStackView(views: [heading, byline])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1
        let row = NSStackView(views: [icon, titles])
        row.spacing = 12
        row.alignment = .centerY
        icon.widthAnchor.constraint(equalToConstant: 40).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 40).isActive = true
        return row
    }

    static func well(_ view: NSView) {
        view.wantsLayer = true
        view.layer?.cornerRadius = 9
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = NSColor(white: 1, alpha: 0.07).cgColor
        view.layer?.borderWidth = 1
        view.layer?.borderColor = NSColor(white: 1, alpha: 0.10).cgColor
    }
}

@MainActor
private final class AgentDialogPanel: NSPanel {
    var onCancel: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// Agent decisions use the answer panel's visual language while retaining
/// document-modal sheets, native controls and NSAlert-compatible result values.
@MainActor
final class AgentDialog: NSObject {
    let window: NSPanel = AgentDialogPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300),
                         styleMask: [.titled], backing: .buffered, defer: false)
    var messageText = ""
    var informativeText = ""
    var accessoryView: NSView?
    private(set) var buttons: [NSButton] = []

    @discardableResult
    func addButton(withTitle title: String) -> NSButton {
        let button = NSButton(title: title, target: self, action: #selector(choose(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.tag = buttons.count
        buttons.append(button)
        return button
    }

    func beginSheetModal(for parent: NSWindow, completionHandler: @escaping (NSApplication.ModalResponse) -> Void) {
        AgentDialogStyle.configure(window)
        window.title = messageText
        (window as? AgentDialogPanel)?.onCancel = { [weak self] in
            guard let window = self?.window else { return }
            window.sheetParent?.endSheet(window, returnCode: .cancel)
        }
        let glass = GlassView(cornerRadius: 16, dimOpacity: 0.8)
        window.contentView = glass
        let header = AgentDialogStyle.header(messageText)
        let rule = NSBox()
        rule.boxType = .custom
        rule.borderWidth = 0
        rule.fillColor = Theme.separator
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 504, height: 10))
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.containerSize = NSSize(width: 504, height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.28
        paragraph.paragraphSpacing = 11
        let body = NSAttributedString(string: informativeText, attributes: [
            .font: AnswerMarkdown.bodyFont, .foregroundColor: Theme.text, .paragraphStyle: paragraph,
        ])
        text.textStorage?.setAttributedString(body)
        let height = ceil(body.boundingRect(with: NSSize(width: 504, height: CGFloat.greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + 8
        // Reserve room for choices and accessories even on smaller displays.
        let cap = max(80, (parent.screen?.visibleFrame.height ?? 900) - 330 - CGFloat(buttons.count) * 42 - (accessoryView?.frame.height ?? 0))
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.documentView = text
        scroll.hasVerticalScroller = height > cap
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        text.setFrameSize(NSSize(width: 504, height: height))
        let stack = NSStackView(views: [header, rule, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        if let accessoryView {
            let accessoryHeight = max(34, accessoryView.frame.height)
            if let field = accessoryView as? NSTextField {
                let well = NSView()
                AgentDialogStyle.well(well)
                field.isBezeled = false
                field.drawsBackground = false
                field.font = .systemFont(ofSize: 14)
                field.textColor = Theme.text
                field.focusRingType = .none
                let placeholder = field.placeholderString ?? "Your answer"
                field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
                    .font: NSFont.systemFont(ofSize: 14), .foregroundColor: Theme.glassSecondaryText,
                ])
                field.setAccessibilityLabel(placeholder)
                field.translatesAutoresizingMaskIntoConstraints = false
                well.addSubview(field)
                stack.addArrangedSubview(well)
                NSLayoutConstraint.activate([
                    well.heightAnchor.constraint(equalToConstant: accessoryHeight),
                    field.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 12),
                    field.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -12),
                    field.centerYAnchor.constraint(equalTo: well.centerYAnchor),
                ])
            } else {
                stack.addArrangedSubview(accessoryView)
                accessoryView.heightAnchor.constraint(equalToConstant: accessoryHeight).isActive = true
            }
        }
        // Vertical choices keep long suggested answers legible at the panel width.
        for (index, button) in buttons.enumerated() {
            if index == 0 { button.keyEquivalent = "\r" }
            stack.addArrangedSubview(button)
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(stack)
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: 504),
            stack.topAnchor.constraint(equalTo: glass.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -28),
            stack.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -22),
            rule.heightAnchor.constraint(equalToConstant: 1),
            scroll.heightAnchor.constraint(equalToConstant: min(height, cap)),
        ])
        window.setContentSize(NSSize(width: 560, height: stack.fittingSize.height + 46))
        parent.beginSheet(window) { [self] response in
            window.orderOut(nil)
            completionHandler(response)
        }
    }

    @objc private func choose(_ sender: NSButton) {
        window.sheetParent?.endSheet(window, returnCode: NSApplication.ModalResponse(
            rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + sender.tag))
    }
}
