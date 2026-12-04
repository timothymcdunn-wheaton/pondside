import AppKit
import PondsideBridge

/// Deploy Patch as one sheet that stays open from start to finish: choose a
/// saved build or name a new one, watch it build (a note bouncing on the
/// pond), then test or publish the result in the same window. Saved builds
/// can be deleted from its first page.
@MainActor
final class PerformanceDeploymentSheet: NSObject {
    typealias Prepared = PerformanceDeployment.Prepared
    /// Builds a new app named `repository`, reporting each stage.
    var prepare: ((_ repository: String, _ progress: @escaping @MainActor (String) -> Void) async throws -> Prepared)?
    /// Publishes a saved build (GitHub sign-in sheets attach to `window`).
    var publish: ((_ build: Prepared, _ window: NSWindow, _ progress: @escaping @MainActor (String) -> Void) async throws -> Prepared)?
    /// The project's saved builds, newest first.
    var savedBuilds: () -> [Prepared] = { [] }
    var onClose: (() -> Void)?

    private enum Page { case start([Prepared]), name, working(String), review(Prepared), failed(String, back: Bool) }

    private let panel = DeploymentPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    private let header = AgentDialogStyle.header("Performance App")
    private let body = NSView()
    private let leading = NSStackView()
    private let trailing = NSStackView()
    private var defaultName = ""
    private var page = Page.name
    private var busy = false
    private weak var parent: NSWindow?

    override init() {
        super.init()
        panel.title = "Deploy Patch"
        AgentDialogStyle.configure(panel)
        panel.onCancel = { [weak self] in self?.cancel() }
        let content = GlassView(cornerRadius: 16, dimOpacity: 0.8)
        panel.contentView = content
        let rule = NSBox()
        rule.boxType = .custom
        rule.borderWidth = 0
        rule.fillColor = Theme.separator
        for stack in [leading, trailing] { stack.orientation = .horizontal; stack.spacing = 10 }
        for view in [header, rule, body, leading, trailing] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: 580),
            content.heightAnchor.constraint(equalToConstant: 400),
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            header.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -28),
            rule.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16),
            rule.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            rule.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            rule.heightAnchor.constraint(equalToConstant: 1),
            body.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 16),
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            body.bottomAnchor.constraint(equalTo: trailing.topAnchor, constant: -16),
            trailing.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            trailing.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            trailing.heightAnchor.constraint(equalToConstant: 28),
            leading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            leading.centerYAnchor.constraint(equalTo: trailing.centerYAnchor),
        ])
    }

    func present(on window: NSWindow, defaultName: String) {
        parent = window
        self.defaultName = defaultName
        let builds = savedBuilds()
        show(builds.isEmpty ? .name : .start(builds))
        window.beginSheet(panel)
    }

    // MARK: Pages

    private func show(_ page: Page) {
        self.page = page
        body.subviews.forEach { $0.removeFromSuperview() }
        leading.setViews([], in: .leading)
        trailing.setViews([], in: .trailing)
        switch page {
        case .start(let builds): showStart(builds)
        case .name: showName()
        case .working(let message): showWorking(message)
        case .review(let build): showReview(build)
        case .failed(let message, let back): showFailure(message, back: back)
        }
    }

    private func showStart(_ builds: [Prepared]) {
        let intro = label("Test or publish a saved build as it is, or build again from the current score and patch.")
        let choices = NSPopUpButton()
        choices.setAccessibilityLabel("Saved performance builds")
        (choices.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingMiddle
        for build in builds {
            choices.addItem(withTitle: Self.name(of: build) + " · " + Self.date(of: build) + (PerformanceDeployment.publishedURL(build) == nil ? " · local" : " · published"))
            choices.lastItem?.representedObject = build.folder.path
        }
        let delete = iconButton("trash", label: "Delete this saved build") { [weak self] in
            guard let self, builds.indices.contains(choices.indexOfSelectedItem) else { return }
            self.confirmDelete([builds[choices.indexOfSelectedItem]])
        }
        let row = NSStackView(views: [choices, delete])
        row.spacing = 8
        choices.setContentHuggingPriority(.defaultLow, for: .horizontal)
        choices.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let size = Self.byteCount(of: builds)
        let footnote = label("\(builds.count) saved build\(builds.count == 1 ? "" : "s")" + (size.isEmpty ? "" : " · " + size) + ". Deleting a build never touches a published GitHub release.", secondary: true)
        stack([intro, row, footnote])
        row.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        leading.addView(textButton("Delete All…") { [weak self] in self?.confirmDelete(builds) }, in: .leading)
        trailing.addView(textButton("Cancel", key: "\u{1b}") { [weak self] in self?.cancel() }, in: .trailing)
        trailing.addView(textButton("New Build") { [weak self] in self?.show(.name) }, in: .trailing)
        trailing.addView(textButton("Review Build", key: "\r") { [weak self] in
            guard let self, builds.indices.contains(choices.indexOfSelectedItem) else { return }
            self.show(.review(builds[choices.indexOfSelectedItem]))
        }, in: .trailing)
    }

    private func showName() {
        let intro = label("Name the GitHub repository for this performance app. Pondside first saves a local build you can test; nothing goes online until you publish it.")
        let field = NSTextField(string: defaultName)
        field.placeholderString = "Repository name"
        field.setAccessibilityLabel("New public GitHub repository name")
        let hint = label("Letters, numbers, periods, hyphens and underscores.", secondary: true)
        stack([intro, field, hint])
        field.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        let builds = savedBuilds()
        if !builds.isEmpty { leading.addView(textButton("Back") { [weak self] in self?.show(.start(self?.savedBuilds() ?? [])) }, in: .leading) }
        trailing.addView(textButton("Cancel", key: "\u{1b}") { [weak self] in self?.cancel() }, in: .trailing)
        trailing.addView(textButton("Build App", key: "\r") { [weak self] in
            guard let self else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard PerformanceDeployment.validRepository("owner/" + name) else { NSSound.beep(); hint.textColor = Theme.warning; return }
            self.defaultName = name
            self.build(name)
        }, in: .trailing)
        DispatchQueue.main.async { [weak self] in self?.panel.makeFirstResponder(field) }
    }

    private func showWorking(_ message: String) {
        let pond = PondProgressView()
        let status = label(message)
        status.alignment = .center
        status.identifier = NSUserInterfaceItemIdentifier("status")
        pond.setAccessibilityLabel(message)
        pond.translatesAutoresizingMaskIntoConstraints = false
        status.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(pond)
        body.addSubview(status)
        NSLayoutConstraint.activate([
            pond.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            pond.topAnchor.constraint(equalTo: body.topAnchor, constant: 4),
            pond.widthAnchor.constraint(equalToConstant: 260),
            pond.heightAnchor.constraint(equalToConstant: 150),
            status.topAnchor.constraint(equalTo: pond.bottomAnchor, constant: 10),
            status.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: body.trailingAnchor),
        ])
    }

    /// A new stage while the working page shows: only its words change.
    private func progress(_ message: String) {
        guard case .working = page else { return }
        page = .working(message)
        if let status = body.subviews.first(where: { $0.identifier?.rawValue == "status" }) as? NSTextField { status.stringValue = message }
        (body.subviews.first { $0 is PondProgressView })?.setAccessibilityLabel(message)
    }

    private func showReview(_ build: Prepared) {
        let published = PerformanceDeployment.publishedURL(build) != nil
        let title = label((published ? "Published: " : "Ready to test: ") + Self.name(of: build))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = Theme.text
        let extensions = (build.extensions ?? []).isEmpty ? "" : "\n\nSuperCollider extensions in the app: " + (build.extensions ?? []).joined(separator: ", ") + "."
        let text = label(published
            ? "The app, score and sounds are on GitHub, and the score's cover links to the download. A rebuild publishes as a new release."
            : "Run it here to rehearse, or publish the app, score and sounds to a new public GitHub repository, with the patch and a SuperCollider guide for Windows and Linux. You can come back to publish this same build later." + extensions)
        let note = label("No installer is needed. Downloaded copies of a locally signed build may need approval in System Settings › Privacy & Security.", secondary: true)
        stack([title, text, note])
        leading.addView(iconButton("folder", label: "Show the saved build in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([build.app])
        }, in: .leading)
        trailing.addView(textButton("Done", key: published ? "\r" : "\u{1b}") { [weak self] in self?.cancel() }, in: .trailing)
        trailing.addView(textButton("Run Locally") {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: build.app, configuration: configuration) { _, _ in }
        }, in: .trailing)
        if published {
            trailing.addView(textButton("Open Release") {
                if let url = URL(string: "https://github.com/" + build.repository + "/releases/tag/" + build.tag) { NSWorkspace.shared.open(url) }
            }, in: .trailing)
        } else {
            trailing.addView(textButton("Publish Release", key: "\r") { [weak self] in self?.publishBuild(build) }, in: .trailing)
        }
    }

    private func showFailure(_ message: String, back: Bool) {
        let title = label("The performance app could not be finished")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = Theme.text
        let scroll = NSTextView.scrollableTextView()
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.drawsBackground = false
        text.font = Theme.secondaryFont
        text.textColor = Theme.glassSecondaryText
        text.string = message
        scroll.drawsBackground = false
        let well = NSView()
        AgentDialogStyle.well(well)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        well.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: well.topAnchor, constant: 6),
            scroll.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -6),
            scroll.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -6),
            well.heightAnchor.constraint(equalToConstant: 150),
        ])
        stack([title, well])
        well.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        if back { leading.addView(textButton("Back") { [weak self] in self?.show(.name) }, in: .leading) }
        trailing.addView(textButton("Done", key: "\r") { [weak self] in self?.cancel() }, in: .trailing)
    }

    // MARK: Actions

    private func build(_ name: String) {
        guard let prepare else { return }
        busy = true
        show(.working("Preparing the performance app…"))
        Task { @MainActor in
            defer { self.busy = false }
            do {
                let build = try await prepare(name) { [weak self] in self?.progress($0) }
                self.show(.review(build))
            } catch {
                self.show(.failed("\(error)", back: true))
            }
        }
    }

    private func publishBuild(_ build: Prepared) {
        guard let publish else { return }
        busy = true
        show(.working("Connecting to GitHub…"))
        Task { @MainActor in
            defer { self.busy = false }
            do {
                let published = try await publish(build, self.panel) { [weak self] in self?.progress($0) }
                self.show(.review(published))
            } catch is CancellationError {
                self.show(.review(build))
            } catch {
                self.show(.failed("Publishing failed: \(error)\n\nThe saved build is kept; publish it again from Deploy Patch.", back: false))
            }
        }
    }

    private func confirmDelete(_ builds: [Prepared]) {
        guard !builds.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = builds.count == 1 ? "Delete the saved build “\(Self.name(of: builds[0])) · \(Self.date(of: builds[0]))”?" : "Delete all \(builds.count) saved builds?"
        alert.informativeText = "Removes the app, its release archives and the copy it made when it ran here. Published GitHub releases stay online. This can’t be undone."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: panel) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            Task { @MainActor in
                let failures = await Task.detached(priority: .userInitiated) {
                    builds.compactMap { build -> String? in
                        do { try PerformanceDeployment.delete(build); return nil } catch { return "\(error)" }
                    }
                }.value
                let remaining = self.savedBuilds()
                if let failure = failures.first { self.show(.failed("Could not delete a saved build: \(failure)", back: false)) }
                else { self.show(remaining.isEmpty ? .name : .start(remaining)) }
            }
        }
    }

    private func cancel() {
        guard !busy else { NSSound.beep(); return }
        parent?.endSheet(panel)
        onClose?()
    }

    // MARK: Pieces

    private func stack(_ views: [NSView]) {
        let column = NSStackView(views: views)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 12
        column.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: body.topAnchor),
            column.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: body.trailingAnchor),
        ])
    }

    private func label(_ text: String, secondary: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = secondary ? Theme.secondaryFont : Theme.bodyFont
        field.textColor = secondary ? Theme.glassSecondaryText : Theme.text
        field.preferredMaxLayoutWidth = 524
        return field
    }

    private func textButton(_ title: String, key: String = "", action: @escaping () -> Void) -> NSButton {
        let button = ClosureButton(title: title, action: action)
        button.bezelStyle = .rounded
        button.keyEquivalent = key
        return button
    }

    private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> NSButton {
        let button = ClosureButton(title: "", action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.bezelStyle = .rounded
        button.toolTip = label
        button.setAccessibilityLabel(label)
        return button
    }

    private static func name(of build: Prepared) -> String {
        build.repository.split(separator: "/").last.map(String.init) ?? build.repository
    }

    /// The build's tag (v20261204153012) as a date people read.
    private static func date(of build: Prepared) -> String {
        let digits = build.tag.dropFirst()
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(identifier: "UTC")
        parser.dateFormat = "yyyyMMddHHmmss"
        guard let date = parser.date(from: String(digits.prefix(14))) else { return build.tag }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private static func byteCount(of builds: [Prepared]) -> String {
        var total: Int64 = 0
        for build in builds {
            guard let files = FileManager.default.enumerator(at: build.folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { continue }
            for case let file as URL in files {
                total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
            }
        }
        return total > 0 ? ByteCountFormatter.string(fromByteCount: total, countStyle: .file) : ""
    }
}

@MainActor
private final class DeploymentPanel: NSPanel {
    var onCancel: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

@MainActor
private final class ClosureButton: NSButton {
    private var handler: () -> Void = {}
    convenience init(title: String, action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        handler = action
        target = self
        self.action = #selector(run)
    }
    @objc private func run() { handler() }
}

/// Progress as a pond: a note bounces on the water, and each landing sends
/// out a ripple. With Reduce Motion the note rests on still rings.
@MainActor
final class PondProgressView: NSView {
    private var timer: Timer?
    private var start = Date()
    private static let period: TimeInterval = 1.1
    private static let lime = NSColor(srgbRed: 0.62, green: 0.92, blue: 0.30, alpha: 1)

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        start = Date()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    override func draw(_ dirtyRect: NSRect) {
        let still = timer == nil
        let t = Date().timeIntervalSince(start)
        let water = NSPoint(x: bounds.midX, y: 30)
        // Ripples: one born at each landing, widening and fading over three bounces.
        let rings = still ? [0.35, 0.65, 0.95] : (0..<3).map { k -> Double in
            let age = (t.truncatingRemainder(dividingBy: Self.period) + Double(k) * Self.period) / (3 * Self.period)
            return age
        }
        for age in rings where age >= 0 && age <= 1 {
            let width = 40 + CGFloat(age) * (bounds.width - 50)
            let rect = NSRect(x: water.x - width / 2, y: water.y - width * 0.11, width: width, height: width * 0.22)
            let ring = NSBezierPath(ovalIn: rect)
            ring.lineWidth = 2.2 - CGFloat(age) * 1.4
            Theme.accent.withAlphaComponent(0.85 * (1 - CGFloat(age))).setStroke()
            ring.stroke()
        }
        // The note: a parabola between landings, squashed a little on impact.
        let phase = still ? 0.5 : t.truncatingRemainder(dividingBy: Self.period) / Self.period
        let height = CGFloat(4 * phase * (1 - phase)) * 50
        let squash = still ? 1 : 1 - 0.12 * CGFloat(max(0, 1 - abs(phase - 0) * 10, 1 - abs(phase - 1) * 10))
        drawNote(at: NSPoint(x: water.x - 6, y: water.y + 4 + height), squash: squash)
    }

    /// An eighth note in Pondside's lime and teal, its head's centre at `point`.
    private func drawNote(at point: NSPoint, squash: CGFloat) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.translateBy(x: point.x, y: point.y)
        context.scaleBy(x: 2 - squash, y: squash)
        let note = NSBezierPath()
        let head = NSBezierPath(ovalIn: NSRect(x: -13, y: -9, width: 26, height: 18))
        head.transform(using: AffineTransform(rotationByDegrees: 22))
        note.append(head)
        note.append(NSBezierPath(roundedRect: NSRect(x: 9.5, y: 1, width: 4, height: 56), xRadius: 2, yRadius: 2))
        let flag = NSBezierPath()
        flag.move(to: NSPoint(x: 13.5, y: 57))
        flag.curve(to: NSPoint(x: 30, y: 22), controlPoint1: NSPoint(x: 18, y: 44), controlPoint2: NSPoint(x: 38, y: 38))
        flag.curve(to: NSPoint(x: 13.5, y: 40), controlPoint1: NSPoint(x: 30, y: 32), controlPoint2: NSPoint(x: 22, y: 40))
        flag.close()
        note.append(flag)
        context.setShadow(offset: .zero, blur: 12, color: Theme.accent.withAlphaComponent(0.7).cgColor)
        Theme.accent.setFill()
        note.fill()
        context.setShadow(offset: .zero, blur: 0, color: nil)
        note.addClip()
        NSGradient(starting: Self.lime, ending: Theme.accent)?.draw(in: note.bounds, angle: -70)
        context.restoreGState()
    }
}
