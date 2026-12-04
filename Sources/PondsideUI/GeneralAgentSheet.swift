import AppKit

/// An explicit document sheet for requests about a file or the project.
/// The existing agents retain their own conversation, undo and contract checks.
@MainActor
final class GeneralAgentSheet: NSObject {
    /// `both`: the score's agent makes the LilyPond side, then the patch's
    /// agent follows it in SuperCollider.
    enum Target: Int { case score, patch, both }
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 430), styleMask: [.titled], backing: .buffered, defer: false)
    private let target = NSSegmentedControl(labels: ["LilyPond", "SuperCollider", "Both"], trackingMode: .selectOne, target: nil, action: nil)
    private let files = NSPopUpButton()
    private let request = NSTextView()
    private let note = NSTextField(wrappingLabelWithString: "")
    private static let notes = [
        "Describe any change to the selected file or the project. The agent keeps the score's .ly contract.",
        "Describe any change to the selected file or the project. The agent keeps the patch's SuperCollider performance contract.",
        "The score's agent makes the LilyPond change first; the patch's agent then follows it in SuperCollider. One ⌘Z undoes both.",
    ]
    private var scoreFiles: [URL] = []
    private var patchFiles: [URL] = []
    private var root = URL(fileURLWithPath: "/")
    var onSubmit: ((String, Target, URL?) -> Void)?

    override init() {
        super.init()
        panel.title = "Ask Agent"
        AgentDialogStyle.configure(panel)
        let content = GlassView(cornerRadius: 16, dimOpacity: 0.8)
        panel.contentView = content
        let header = AgentDialogStyle.header("Ask Agent")
        let rule = NSBox()
        rule.boxType = .custom
        rule.borderWidth = 0
        rule.fillColor = Theme.separator
        let scroll = NSScrollView()
        scroll.documentView = request
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        let well = NSView()
        AgentDialogStyle.well(well)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        well.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: well.topAnchor, constant: 1),
            scroll.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -1),
            scroll.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -1),
        ])
        request.drawsBackground = false
        request.insertionPointColor = Theme.accent
        request.font = Theme.bodyFont
        request.backgroundColor = Theme.editorBackground
        request.textColor = Theme.text
        request.isRichText = false
        request.textContainerInset = NSSize(width: 8, height: 8)
        request.setAccessibilityLabel("Describe the requested project or file changes")
        note.stringValue = Self.notes[0]
        note.font = Theme.secondaryFont
        note.textColor = Theme.glassSecondaryText
        let send = NSButton(title: "Send Request", target: self, action: #selector(submit))
        send.bezelStyle = .rounded
        send.keyEquivalent = "\r"
        send.keyEquivalentModifierMask = .command
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(close))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        target.selectedSegment = 0
        // Fixed segment and menu widths: switching tabs never resizes the sheet.
        for i in 0..<target.segmentCount { target.setWidth(104, forSegment: i) }
        (files.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingMiddle
        files.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        files.setContentHuggingPriority(.defaultLow, for: .horizontal)
        target.target = self
        target.action = #selector(targetChanged)
        for view in [header, rule, target, files, well, note, send, cancel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: 620),
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            rule.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16),
            rule.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            rule.heightAnchor.constraint(equalToConstant: 1),
            target.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 18),
            target.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            files.centerYAnchor.constraint(equalTo: target.centerYAnchor),
            files.leadingAnchor.constraint(equalTo: target.trailingAnchor, constant: 16),
            files.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            well.topAnchor.constraint(equalTo: target.bottomAnchor, constant: 16),
            well.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            well.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            well.heightAnchor.constraint(equalToConstant: 180),
            note.topAnchor.constraint(equalTo: well.bottomAnchor, constant: 10),
            note.leadingAnchor.constraint(equalTo: well.leadingAnchor),
            note.trailingAnchor.constraint(equalTo: well.trailingAnchor),
            send.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            send.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            cancel.trailingAnchor.constraint(equalTo: send.leadingAnchor, constant: -10),
            cancel.centerYAnchor.constraint(equalTo: send.centerYAnchor),
        ])
    }

    func present(on window: NSWindow, root: URL, scores: [URL], patches: [URL], target initial: Target, file: URL? = nil, request text: String = "") {
        self.root = root
        scoreFiles = scores
        patchFiles = patches
        target.selectedSegment = initial.rawValue
        request.string = text
        targetChanged()
        if let file, let item = files.itemArray.first(where: { ($0.representedObject as? URL)?.standardizedFileURL == file.standardizedFileURL }) {
            files.select(item)
        }
        window.beginSheet(panel)
        panel.makeFirstResponder(request)
    }
    @objc private func targetChanged() {
        files.removeAllItems()
        files.addItem(withTitle: "Whole project")
        note.stringValue = Self.notes[min(target.selectedSegment, Self.notes.count - 1)]
        let list = [scoreFiles, patchFiles, scoreFiles + patchFiles][min(target.selectedSegment, 2)]
        for file in list {
            let title = file.path.hasPrefix(root.path + "/") ? String(file.path.dropFirst(root.path.count + 1)) : file.lastPathComponent
            files.addItem(withTitle: title)
            files.lastItem?.representedObject = file
        }
    }
    @objc private func close() { panel.sheetParent?.endSheet(panel) }
    @objc private func submit() {
        let text = request.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let scope = Target(rawValue: target.selectedSegment) ?? .score
        let file = files.selectedItem?.representedObject as? URL
        close()
        onSubmit?(text, scope, file)
    }
}
