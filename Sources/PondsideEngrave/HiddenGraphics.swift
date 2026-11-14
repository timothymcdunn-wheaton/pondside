import PondsideCore

/// Hidden notation on the canvas. In the app's own engraving, a grob the
/// score hides (`\hideNotes`, `\hide`, any `transparent`) and an omitted
/// tempo mark (`\once \omit Score.MetronomeMark`, what ⌥H writes) are drawn
/// in one marker colour instead of not at all, taking exactly the room
/// they took before: nothing else on the page moves. The canvas leaves
/// them out of the music and fades them in, boxed, under the pointer; a
/// click selects them like anything else. Exports never see this.
extension RGBA {
    /// The marker colour: nearly black, and used by nothing a score writes.
    public static let hiddenMarker = RGBA(0, 0.00392, 0.00784)

    public var isHiddenMarker: Bool { matches(Self.hiddenMarker) }

    /// A skip's marker (`SkipMarkers`): the canvas draws it, LilyPond never does.
    public static let skipMarker = RGBA(0, 0.00392, 0.01176)

    public var isSkipMarker: Bool { matches(Self.skipMarker) }

    private func matches(_ other: RGBA) -> Bool {
        abs(r - other.r) < 0.0004 && abs(g - other.g) < 0.0004 && abs(b - other.b) < 0.0004
    }
}

extension Graphic {
    /// Drawn by the canvas only on hover: something the score hides.
    public var isHidden: Bool {
        switch content {
        case let .path(_, fill, stroke, _): return (fill ?? stroke).map { $0.isHiddenMarker || $0.isSkipMarker } == true
        case let .text(run): return run.color.isHiddenMarker
        }
    }

    /// A skip's marker: hidden, and an element of its own.
    public var isSkipMarker: Bool {
        guard case let .path(_, fill, stroke, _) = content else { return false }
        return (fill ?? stroke)?.isSkipMarker == true
    }
}

extension EngravedPage {
    /// The page's hidden notation as what reads as one element each: a
    /// hidden run's heads, stems and beam together, a hidden tempo alone,
    /// each skip's marker alone.
    public var hiddenGroups: [(bounds: Rect, graphics: [Graphic])] {
        let hidden = graphics.filter { $0.isHidden && !$0.isSkipMarker }
        let skips = graphics.filter(\.isSkipMarker).map { (bounds: $0.bounds, graphics: [$0]) }
        guard !hidden.isEmpty else { return skips }
        let gap = 1.2 * (staves.first?.space ?? 1)
        return Self.clusters(of: hidden, gap: gap).map { r in
            (r, hidden.filter { r.contains(Point($0.bounds.midX, $0.bounds.midY)) })
        } + skips
    }
}

extension SessionSettings {
    /// See `HiddenGraphics.swift`. Every value it changes is one LilyPond
    /// reads only when drawing (colour, a stencil without extent or skyline),
    /// so the layout is the one an export gets.
    public static let hiddenGraphics = """
    #(define pondside-hidden-color '(0.0 0.00392 0.00784))
    #(define (pondside-show-transparent! grob)
       (if (eq? #t (ly:grob-property-data grob 'transparent))
           (begin (ly:grob-set-property! grob 'transparent #f)
                  (ly:grob-set-property! grob 'color pondside-hidden-color))))
    #(define (pondside-show-omitted! grob)
       (if (not (ly:grob-property-data grob 'stencil))
           (let ((default (let loop ((props (ly:grob-basic-properties grob)))
                            (cond ((null? props) #f)
                                  ((and (eq? (caar props) 'stencil) (procedure? (cdar props))) (cdar props))
                                  (else (loop (cdr props)))))))
             (if default
                 (begin
                   (ly:grob-set-property! grob 'stencil
                     (lambda (g)
                       (let ((s (default g)))
                         (if (ly:stencil? s) (ly:make-stencil (ly:stencil-expr s) '(0 . 0) '(0 . 0)) empty-stencil))))
                   (ly:grob-set-property! grob 'X-extent '(0 . 0))
                   (ly:grob-set-property! grob 'Y-extent '(0 . 0))
                   (ly:grob-set-property! grob 'vertical-skylines (ly:skylines-for-stencil empty-stencil X))
                   (ly:grob-set-property! grob 'horizontal-skylines (ly:skylines-for-stencil empty-stencil Y))
                   ;; Without extent it sits on the staff: lift it to where it would print.
                   (ly:grob-set-property! grob 'extra-offset '(0 . 2))
                   (ly:grob-set-property! grob 'color pondside-hidden-color))))))
    #(define (Pondside_hidden_engraver context)
       (make-engraver
         (acknowledgers
           ((grob-interface engraver grob source)
            (pondside-show-transparent! grob)
            (if (memq 'metronome-mark-interface (ly:grob-interfaces grob)) (pondside-show-omitted! grob))))))
    \\layout { \\context { \\Score \\consists #Pondside_hidden_engraver } }

    """
}
