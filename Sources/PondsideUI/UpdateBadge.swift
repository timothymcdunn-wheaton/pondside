import AppKit
import QuartzCore

/// The status bar's update notice (`Updater`): a small capsule that arrives
/// with a little motion (it rises in as an icon, bounces, opens to show its
/// words, and a highlight sweeps once across it), stays a minute, closes to
/// an icon for a few minutes, then fades away. Hovering the icon opens it
/// again; clicking installs the update and restarts Pondside. Reduce Motion
/// keeps every step still.
@MainActor
final class UpdateBadge: NSView {
    private static let height: CGFloat = 20
    private static let inset: CGFloat = 3

    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let shimmer = CAGradientLayer()
    private lazy var width = widthAnchor.constraint(equalToConstant: 0)
    private var shownAnnouncement = 0
    private var hovering = false
    private var trackingArea: NSTrackingArea?
    private var observer: NSObjectProtocol?

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var updater: Updater { .shared }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = Self.height / 2
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        isHidden = true
        alphaValue = 0

        icon.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        icon.contentTintColor = Theme.accent
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.font = Theme.secondaryFont
        label.textColor = Theme.text
        label.lineBreakMode = .byClipping
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(icon)
        addSubview(label)

        shimmer.colors = [NSColor.clear.cgColor, NSColor.white.withAlphaComponent(0.32).cgColor, NSColor.clear.cgColor]
        shimmer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmer.locations = [-0.3, -0.15, 0]

        NSLayoutConstraint.activate([
            width,
            heightAnchor.constraint(equalToConstant: Self.height),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: Self.height - 2 * Self.inset),
            icon.heightAnchor.constraint(equalToConstant: Self.height - 2 * Self.inset),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)

        observer = NotificationCenter.default.addObserver(forName: Updater.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: State → appearance

    private var expanded: Bool {
        switch updater.state {
        case .downloading, .installing: return true
        default: return updater.stage == .announced || hovering
        }
    }

    private func refresh() {
        guard let release = updater.release, updater.stage != .hidden else {
            disappear()
            return
        }
        let current = Updater.currentVersion ?? "?"
        switch updater.state {
        case .downloading(let fraction):
            label.stringValue = "Downloading Pondside \(release.version)…" + (fraction.map { " \(Int(($0 * 100).rounded()))%" } ?? "")
        case .installing:
            label.stringValue = "Installing Pondside \(release.version)…"
        default:
            label.stringValue = "Pondside \(release.version) is available · Update and Restart"
        }
        toolTip = "Pondside \(release.version) is available (this is \(current)). Click to install it and restart Pondside; your scores reopen where they were."
        setAccessibilityLabel("Update to Pondside \(release.version) and restart")
        applyColors()
        updateInstallingPulse()

        if isHidden {
            appear(animated: updater.announcement != shownAnnouncement)
            return
        }
        if alphaValue < 1 { animator().alphaValue = 1 }   // re-announced mid-fade
        if updater.announcement != shownAnnouncement {
            shownAnnouncement = updater.announcement
            setExpanded(true, animated: true)
            sweep()
        } else {
            setExpanded(expanded, animated: true)
        }
    }

    private func applyColors() {
        let strong = expanded
        layer?.backgroundColor = Theme.accent.withAlphaComponent(strong ? 0.16 : 0.08).cgColor
        layer?.borderColor = Theme.accent.withAlphaComponent(strong ? 0.5 : 0.25).cgColor
    }

    private var expandedWidth: CGFloat {
        Self.height + 5 + ceil(label.intrinsicContentSize.width) + 2
    }

    private func setExpanded(_ open: Bool, animated: Bool) {
        let target = open ? expandedWidth : Self.height
        guard animated, !reduceMotion, window != nil else {
            width.constant = target
            label.alphaValue = open ? 1 : 0
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = open ? 0.38 : 0.3
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            context.allowsImplicitAnimation = true
            width.animator().constant = target
            label.animator().alphaValue = open ? 1 : 0
            superview?.layoutSubtreeIfNeeded()
        }
    }

    // MARK: Arrival and departure

    private func appear(animated: Bool) {
        shownAnnouncement = updater.announcement
        isHidden = false
        guard animated, !reduceMotion, window != nil else {
            alphaValue = 1
            setExpanded(expanded, animated: false)
            return
        }
        // 1. Rise in as an icon, bounce. 2. Open to the words. 3. One sweep of light.
        width.constant = Self.height
        label.alphaValue = 0
        superview?.layoutSubtreeIfNeeded()
        alphaValue = 0
        let rise = CASpringAnimation(keyPath: "transform.translation.y")
        rise.fromValue = -8
        rise.toValue = 0
        rise.damping = 9
        rise.stiffness = 180
        rise.duration = rise.settlingDuration
        layer?.add(rise, forKey: "pondside.rise")
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            animator().alphaValue = 1
        }
        if #available(macOS 14, *) { icon.addSymbolEffect(.bounce, options: .nonRepeating) }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !self.isHidden else { return }
            self.setExpanded(self.expanded, animated: true)
            try? await Task.sleep(for: .milliseconds(380))
            self.sweep()
        }
    }

    private func disappear() {
        guard !isHidden else { return }
        hovering = false
        guard !reduceMotion, window != nil else { alphaValue = 0; finishHiding(); return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.6
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in MainActor.assumeIsolated { self?.finishHiding() } })
    }

    private func finishHiding() {
        guard updater.stage == .hidden || updater.release == nil else { return }
        isHidden = true
        width.constant = 0
    }

    /// A band of light across the capsule, twice, and the border brightens.
    private func sweep() {
        guard !reduceMotion, let layer else { return }
        shimmer.frame = layer.bounds.insetBy(dx: -layer.bounds.width * 0.1, dy: 0)
        if shimmer.superlayer == nil { layer.addSublayer(shimmer) }
        let move = CABasicAnimation(keyPath: "locations")
        move.fromValue = [-0.3, -0.15, 0]
        move.toValue = [1, 1.15, 1.3]
        move.duration = 0.9
        move.repeatCount = 2
        move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        shimmer.add(move, forKey: "pondside.sweep")
        let glow = CABasicAnimation(keyPath: "borderColor")
        glow.fromValue = Theme.accent.cgColor
        glow.toValue = layer.borderColor
        glow.duration = 1.8
        layer.add(glow, forKey: "pondside.glow")
    }

    /// While installing, the icon breathes: work is happening behind the
    /// administrator prompt.
    private func updateInstallingPulse() {
        let installing = updater.state == .installing
        if installing, !reduceMotion, icon.layer?.animation(forKey: "pondside.installing") == nil {
            icon.wantsLayer = true
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0.35
            pulse.duration = 0.7
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            icon.layer?.add(pulse, forKey: "pondside.installing")
        } else if !installing {
            icon.layer?.removeAnimation(forKey: "pondside.installing")
        }
    }

    override func layout() {
        super.layout()
        if let layer { shimmer.frame = layer.bounds.insetBy(dx: -layer.bounds.width * 0.1, dy: 0) }
    }

    // MARK: Hover and click

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect, .cursorUpdate],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        applyColors()
        setExpanded(true, animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        applyColors()
        setExpanded(expanded, animated: true)
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        updater.install()
    }

    override func accessibilityPerformPress() -> Bool {
        updater.install()
        return true
    }
}
