import AppKit
import SwiftUI
import PondsideCore
import SheetMusicCore
import SheetMusicMusicXML
import SheetMusicLayout
import SheetMusicLayoutApple
import SheetMusicUI

@available(macOS 15.0, *)
@MainActor
final class LensScoreHostView: NSView {
    var enteringNotes = false
    var onSelectEvent: ((Int, Bool, Bool) -> Void)?
    private var displayedSelectionHandler: ((Int, Bool, Bool) -> Void)?
    /// A slur was clicked: its opening event and whether it is a phrasing slur.
    var onSelectSlur: ((Int, Bool) -> Void)?
    /// A mark other than a slur was clicked: its event and kind.
    var onSelectMark: ((Int, LensMarkKind, Bool) -> Void)?
    private var displayedMarkHandler: ((Int, LensMarkKind, Bool) -> Void)?
    private var displayedSlurHandler: ((Int, Bool) -> Void)?
    private let scrollView = NSScrollView()
    private var document: LayoutDocument?
    private var target: VoiceElementID?
    private var targetMeasure = 0
    private var lensWindow: LensScoreWindow?
    /// The strip last asked for, laid out or still being laid out.
    private(set) var requested: LensScoreWindow?
    private var renderedScore: Score?
    private var selectionGeometry: LensSelectionGeometry?
    private var targetPoint: CGPoint?
    private(set) var scoreViewInstallCount = 0
    private(set) var selectionUpdateCount = 0
    private var hosting: NSHostingView<ScoreView>?
    private let cursorView = LensCursorView()
    private(set) var layoutCount = 0
    private(set) var lastLayoutWasOnMainThread: Bool?
    private let layoutWorker = LensLayoutWorker()
    private var loadTask: Task<Void, Never>?
    private var loadRevision = 0
    private(set) var isLoading = false
    var onLoad: (() -> Void)?
    var onFailure: ((String) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .none
        scrollView.borderType = .noBorder
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Lays out `lens`. The scroll position carries over, so a refresh
    /// glides from where the strip was rather than jumping back to its start.
    func load(_ lens: LensScoreWindow) throws {
        // Bravura metrics, not the stub: layout runs before any SheetMusicUI view would install them.
        _ = SheetMusicLayoutApple.install
        var options = ScoreViewOptions()
        options.staffSize = 30
        options.wrapToViewWidth = false
        options.breakPolicy = .ignoreAll
        options.breakIndicatorVisibility = .none
        options.includeTitleFrame = false
        options.lyricsVisible = false
        loadRevision += 1
        requested = lens
        let revision = loadRevision
        let selectionHandler = onSelectEvent
        loadTask?.cancel()
        if let previous = lensWindow, LensLayoutWorker.sameMusic(previous, lens),
           renderedScore != nil, document != nil {
            isLoading = false
            updateSelection(lens, selectionHandler: selectionHandler)
            return
        }
        isLoading = true
        let worker = layoutWorker
        loadTask = Task { @MainActor [weak self] in
            do {
                let prepared = try await worker.prepare(lens, options: options)
                guard !Task.isCancelled, let self, self.loadRevision == revision else { return }
                self.isLoading = false
                self.loadTask = nil
                self.layoutCount = prepared.layoutCount
                self.lastLayoutWasOnMainThread = prepared.wasOnMainThread
                self.install(lens, score: prepared.score, document: prepared.document, geometry: prepared.geometry, options: options, selectionHandler: selectionHandler)
            } catch is CancellationError { }
            catch {
                guard let self, self.loadRevision == revision else { return }
                self.isLoading = false
                self.loadTask = nil
                self.onFailure?("Notation Lens could not display this passage: \(error)")
            }
        }
    }

    private func install(_ lens: LensScoreWindow, score: Score, document: LayoutDocument, geometry: LensSelectionGeometry, options: ScoreViewOptions, selectionHandler: ((Int, Bool, Bool) -> Void)?) {
        displayedSelectionHandler = selectionHandler
        displayedSlurHandler = onSelectSlur
        displayedMarkHandler = onSelectMark
        self.document = document
        self.lensWindow = lens
        self.renderedScore = score

        selectionGeometry = geometry
        // The music surface is immutable until its music changes. Selection
        // lives in the AppKit overlay, so arrows never replace a SwiftUI tree.
        let view = ScoreView(document: document, score: score, options: options,
            selection: .none,
            voiceColors: Dictionary(uniqueKeysWithValues: (0..<4).map { ($0, Color(nsColor: Theme.accent)) }))
        scoreViewInstallCount += 1
        let hosting: NSHostingView<ScoreView>
        if let existing = self.hosting {
            hosting = existing
            hosting.rootView = view
        } else {
            hosting = NSHostingView(rootView: view)
            self.hosting = hosting
        }
        hosting.frame = NSRect(origin: .zero, size: document.size)
        cursorView.frame = hosting.bounds
        updateSelection(lens, selectionHandler: selectionHandler)
        hosting.addSubview(cursorView, positioned: .above, relativeTo: nil)
        let clip = scrollView.contentView
        let previous = clip.bounds.origin
        if scrollView.documentView !== hosting { scrollView.documentView = hosting }
        clip.scroll(to: NSPoint(x: min(previous.x, max(0, document.size.width - clip.bounds.width)), y: previous.y))
        scrollView.reflectScrolledClipView(clip)
        onLoad?()
    }

    private func updateSelection(_ lens: LensScoreWindow, selectionHandler: ((Int, Bool, Bool) -> Void)?) {
        selectionUpdateCount += 1
        displayedSelectionHandler = selectionHandler
        displayedSlurHandler = onSelectSlur
        displayedMarkHandler = onSelectMark
        lensWindow = lens
        targetMeasure = lens.target?.measureIndex ?? 0
        let targetIndex = lens.events.firstIndex { $0.sourceEvent == lens.targetEvent }
        let geometry = targetIndex.flatMap { selectionGeometry?.events[$0] }
        target = geometry?.anchor
        targetPoint = geometry?.point
        let selected = Set(lens.selected)
        cursorView.selectionRects = enteringNotes ? [] : lens.events.enumerated().flatMap { index, event in
            selected.contains(event.sourceEvent) ? (selectionGeometry?.events[index]?.rects ?? []) : []
        }
        cursorView.slurRects = []
        if !enteringNotes, let slur = lens.selectedSlur {
            cursorView.selectionRects = []
            cursorView.slurRects = selectionGeometry?.slurs[slur] ?? []
        }
        cursorView.cursor = enteringNotes ? targetPoint : nil
        cursorView.needsDisplay = true
    }

    // Keep AppKit event ownership outside NSHostingView: SwiftUI may replace
    // its internal subviews on layout, covering sibling click overlays.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if NSApp.currentEvent?.type == .scrollWheel { return super.hitTest(point) }
        let local = superview.map { convert(point, from: $0) } ?? point
        return bounds.contains(local) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let document, let lensWindow, let renderedScore,
              let view = scrollView.documentView else { return }
        let point = view.convert(event.locationInWindow, from: nil)
        let hit = ScoreHitTester(document: document).hitTest(at: point)
        if case .slur(let id)? = hit,
           let slur = LensScoreAdapter.slur(for: id, in: lensWindow, score: renderedScore) {
            displayedSlurHandler?(lensWindow.events[slur.start].sourceEvent, slur.phrasing)
            return
        }
        if let (anchor, kind) = Self.mark(hit),
           let sourceEvent = kind == .hairpin ? LensScoreAdapter.event(afterSpanner: anchor, in: lensWindow, score: renderedScore)
                                        : LensScoreAdapter.event(at: anchor, in: lensWindow, score: renderedScore) {
            displayedMarkHandler?(sourceEvent.sourceEvent, kind, event.modifierFlags.contains(.command))
            return
        }
        if case .graceNote(let grace)? = document.editingHitTest(at: point, activeVoice: 0, nearMissTolerance: 4),
           let source = LensScoreAdapter.event(at: grace, in: lensWindow, score: renderedScore) {
            displayedSelectionHandler?(source.sourceEvent, event.modifierFlags.contains(.shift), event.modifierFlags.contains(.command))
        } else if let item = document.editingHitTest(at: point, activeVoice: 0, nearMissTolerance: 4),
           let source = lensWindow.events.first(where: { source in
               guard source.measureIndex == item.measureIndex,
                     let element = LensScoreAdapter.element(of: source, in: lensWindow, score: renderedScore) else { return false }
               return element.slot == item.voiceIndex && element.index == item.elementIndex
           }) {
            displayedSelectionHandler?(source.sourceEvent, event.modifierFlags.contains(.shift), event.modifierFlags.contains(.command))
        } else if let measure = document.editingMeasureHit(at: point),
                  let source = lensWindow.events.first(where: { $0.measureIndex == measure.measureIndex && $0.notes.isEmpty }) {
            displayedSelectionHandler?(source.sourceEvent, event.modifierFlags.contains(.shift), event.modifierFlags.contains(.command))
        }
    }

    /// The chord a clicked mark belongs to, and its kind.
    private static func mark(_ hit: ScoreHitTarget?) -> (VoiceElementID, LensMarkKind)? {
        switch hit {
        case .dynamic(let anchor)?: (anchor, .dynamic)
        case .articulation(let anchor, _)?: (anchor, .articulation)
        case .fermata(let anchor)?: (anchor, .fermata)
        case .spanner(let anchor, .hairpin)?: (anchor, .hairpin)
        default: nil
        }
    }

    func centerTarget(animated: Bool) {
        guard let document, let hosting = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let point: CGPoint
        if let targetPoint {
            point = targetPoint
        } else {
            let system = document.systems.first
            let measure = system?.measures.first { $0.measureIndex == targetMeasure }
            point = CGPoint(
                x: (system?.origin.x ?? 0) + (measure?.origin.x ?? 0),
                y: (system?.origin.y ?? 0) + (measure?.origin.y ?? 0)
            )
        }
        let inset = min(60, clip.bounds.width / 4)
        if clip.bounds.insetBy(dx: inset, dy: 0).contains(point) { return }
        let maxX = max(0, hosting.frame.width - clip.bounds.width)
        let maxY = max(0, hosting.frame.height - clip.bounds.height)
        let origin = NSPoint(
            x: min(max(0, point.x - clip.bounds.width / 2), maxX),
            y: min(max(0, point.y - clip.bounds.height / 2), maxY)
        )
        clip.wantsLayer = true
        clip.layer?.removeAllAnimations()
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.1
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = true
                clip.animator().setBoundsOrigin(origin)
            }
        } else {
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }
    }
}

@available(macOS 15.0, *)
@MainActor
private final class LensCursorView: NSView {
    var cursor: CGPoint?
    /// The selected slur's pieces, outlined like a selection on the page.
    var slurRects: [CGRect] = []
    var selectionRects: [CGRect] = []
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        for rect in selectionRects + slurRects {
            let outline = NSBezierPath(roundedRect: rect.insetBy(dx: -3, dy: -3), xRadius: 3, yRadius: 3)
            outline.lineWidth = 1.5
            Theme.accent.withAlphaComponent(0.15).setFill()
            outline.fill()
            Theme.accent.setStroke()
            outline.stroke()
        }
        guard let cursor else { return }
        Theme.accent.setStroke()
        let line = NSBezierPath()
        line.lineWidth = 2
        line.move(to: CGPoint(x: cursor.x + 16, y: cursor.y - 32))
        line.line(to: CGPoint(x: cursor.x + 16, y: cursor.y + 24))
        line.stroke()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Owns the mutable measure cache, so two layout calls can never race it.
/// Score and LayoutDocument are Sendable; AppKit/SwiftUI stay on the main actor.
@available(macOS 15.0, *)
private actor LensLayoutWorker {
    struct Prepared: Sendable {
        var lens: LensScoreWindow
        var score: Score
        var document: LayoutDocument
        var geometry: LensSelectionGeometry
        var layoutCount: Int
        var wasOnMainThread: Bool
    }
    private let cache = LayoutCache()
    private var recent: [Prepared] = []
    private var count = 0

    nonisolated static func sameMusic(_ a: LensScoreWindow, _ b: LensScoreWindow) -> Bool {
        a.xml == b.xml && a.spacers == b.spacers && a.slurs == b.slurs && a.tuplets == b.tuplets
            && a.dynamics == b.dynamics && a.hairpins == b.hairpins
            && a.tremolos == b.tremolos && a.reachesEnd == b.reachesEnd
            && a.events.map { $0.notes.map(\.forcesAccidental) } == b.events.map { $0.notes.map(\.forcesAccidental) }
    }
    func prepare(_ lens: LensScoreWindow, options: ScoreViewOptions) throws -> Prepared {
        try Task.checkCancellation()
        if var found = recent.first(where: { Self.sameMusic($0.lens, lens) }) {
            found.layoutCount = count
            return found
        }
        let score = try LensScoreAdapter.score(for: lens)
        try Task.checkCancellation()
        let document = LayoutEngine.layout(score: score, options: options, availableWidth: 10_000, cache: cache)
        count += 1
        let geometry = LensSelectionGeometry(lens: lens, score: score, document: document)
        let prepared = Prepared(lens: lens, score: score, document: document, geometry: geometry, layoutCount: count, wasOnMainThread: Thread.isMainThread)
        recent.insert(prepared, at: 0)
        if recent.count > 6 { recent.removeLast() }
        return prepared
    }
}

/// Source identities and screen geometry prepared once beside layout. No XML,
/// score adapter walks, or hit-testing run when selection changes.
@available(macOS 15.0, *)
private struct LensSelectionGeometry: Sendable {
    struct Event: Sendable {
        var rects: [CGRect]
        var anchor: VoiceElementID?
        var point: CGPoint?
    }
    var events: [Int: Event] = [:]
    var slurs: [Int: [CGRect]] = [:]

    init(lens: LensScoreWindow, score: Score, document: LayoutDocument) {
        var rects: [ScoreItemID: CGRect] = [:]
        for system in document.systems {
            for column in system.eventColumns {
                rects[column.id] = column.bbox.offsetBy(dx: system.origin.x, dy: system.origin.y)
            }
        }
        var selected = lens
        for (index, event) in lens.events.enumerated() {
            selected.targetEvent = event.sourceEvent
            selected.selected = [event.sourceEvent]
            for i in selected.events.indices { selected.events[i].isTarget = selected.events[i].sourceEvent == event.sourceEvent }
            let items = LensScoreAdapter.items(of: selected, in: score)
            let target = LensScoreAdapter.target(of: selected, in: score)
            let boxes = items.compactMap { rects[$0] }
            let point = target.flatMap { rects[$0.1] }.map { CGPoint(x: $0.midX, y: $0.midY) }
                ?? target.flatMap { document.chordStemOrigin(at: $0.0) }
            events[index] = Event(rects: boxes, anchor: target?.0, point: point)
        }
        let tester = ScoreHitTester(document: document)
        for index in lens.slurs.indices {
            if let id = LensScoreAdapter.slurID(of: index, in: lens, score: score) {
                slurs[index] = tester.elementHitRects(for: .slur(id))
            }
        }
    }
}
