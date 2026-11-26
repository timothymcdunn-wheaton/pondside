import PondsideTiming

extension SessionSettings {
    /// Logs the engraving's layout (`PageLayout`): each page's first moment,
    /// after page breaking, and every spanner's extent. Read only on the
    /// canvas; it changes nothing LilyPond draws.
    public static let layoutDump = """
    #(define (pondside-layout-row . fields)
       (display (string-join (cons "PONDSIDE-LAYOUT" (map (lambda (f) (format #f "~a" f)) fields)) "\\t"))
       (newline))
    #(define pondside-layout-spanners '())
    % a legend example (a \\score in markup, front-matter.ily) is not the piece
    #(if (not (module-defined? (current-module) 'pondside-in-example))
         (module-define! (current-module) 'pondside-in-example #f))
    #(define (pondside-layout-example?) pondside-in-example)
    % whole-staff spanners: every page has them, they cut nothing
    #(define pondside-layout-ignored
       '(StaffSymbol LedgerLineSpanner VerticalAxisGroup SpacingSpanner VerticalAlignment
         SystemStartBrace SystemStartBar SystemStartBracket SystemStartSquare StaffGrouper
         InstrumentName System))
    #(define (Pondside_layout_engraver context)
       (make-engraver
        (acknowledgers
         ((grob-interface engraver grob source)
          (if (and (ly:spanner? grob) (not (memq (grob::name grob) pondside-layout-ignored))
                   (not (pondside-layout-example?)))
              (set! pondside-layout-spanners (cons grob pondside-layout-spanners)))))
        ((finalize engraver)
         (for-each
          (lambda (g)
            (let* ((when-of (lambda (b)
                              (let ((c (and (ly:item? b) (ly:item-get-column b))))
                                (and c (ly:grob-property c 'when #f)))))
                   (l (when-of (ly:spanner-bound g LEFT)))
                   (r (when-of (ly:spanner-bound g RIGHT))))
              (if (and l r (ly:moment<? l r))
                  (pondside-layout-row "span" (ly:moment-main l) (ly:moment-main r)))))
          pondside-layout-spanners)
         (set! pondside-layout-spanners '()))))
    \\layout { \\context { \\Score \\consists #Pondside_layout_engraver } }
    % called once per book part, in order: the pages are numbered on
    #(define pondside-layout-pages 0)
    \\paper {
      page-post-process =
      #(lambda (paper pages)
         (let loop ((ps pages) (i (1+ pondside-layout-pages)))
           (if (pair? ps)
               (let* ((sys (let first ((ls (ly:prob-property (car ps) 'lines '())))
                             (cond ((null? ls) #f)
                                   ((ly:grob? (ly:prob-property (car ls) 'system-grob #f))
                                    (ly:prob-property (car ls) 'system-grob))
                                   (else (first (cdr ls))))))
                      (col (and sys (ly:spanner-bound sys LEFT)))
                      (when (and (ly:grob? col) (ly:grob-property col 'when #f))))
                 (pondside-layout-row "page" i (if (ly:moment? when) (ly:moment-main when) "-"))
                 (set! pondside-layout-pages i)
                 (loop (cdr ps) (1+ i))))))
    }

    """

    /// Typesets only `job`'s moments (`PageRanges`): `skipTypesetting` on
    /// elsewhere, in the score with a `\\layout` only. Interpretation is
    /// whole, so the timing rows are the full score's.
    ///
    /// When the job starts after the beginning, what precedes the score
    /// (the cover, the notes: markups and book parts) is replaced by blank pages, one per page
    /// before `firstPage`, so page numbers and first-page rules (titles,
    /// copyright) fall as in the whole score. The first typeset system is
    /// then not the score's first: it is indented, and its staves hidden
    /// when empty, as a later system would be. When it ends before the
    /// end, what follows the score is left out, and a blank page keeps the
    /// last real one from being the book's last. A score played only
    /// (`\\midi` alone) is left out: the canvas has no use for it. A legend
    /// example (a `\\score` in markup) is typeset whole. Needs `layoutDump`.
    public static func pageRange(_ job: PageRangeJob) -> String {
        """
        #(define pondside-range-from \(job.from))
        #(define pondside-range-to \(job.to.map { "\($0)" } ?? "#f"))
        #(define pondside-range-page \(job.firstPage))
        """ + pageRangeKit
    }

    static let pageRangeKit = """

    #(define pondside-range-main-seen #f)
    #(define (pondside-range-blank-page!)
       (collect-scores-for-book (ly:make-page-permission-marker 'page-break-permission 'force))
       (collect-scores-for-book (list (make-null-markup))))
    #(define (pondside-range-layout-score? score)
       (let ((defs (ly:score-output-defs score)))
         (or (null? defs)
             (let any ((ds defs))
               (and (pair? ds)
                    (or (eq? (ly:output-def-lookup (car ds) 'output-def-kind #f) 'layout) (any (cdr ds))))))))
    #(define (Pondside_range_engraver context)
       (make-engraver
        ((initialize engraver)
         (if (and (> pondside-range-from 0) (not (pondside-layout-example?)))
             (ly:context-set-property! context 'skipTypesetting #t)))
        ((start-translation-timestep engraver)
         (let ((m (ly:moment-main (ly:context-current-moment context))))
           (if (not (pondside-layout-example?))
               (ly:context-set-property! context 'skipTypesetting
                 (not (and (>= m pondside-range-from)
                           (or (not pondside-range-to) (<= m pondside-range-to))))))))
        (acknowledgers
         ((hara-kiri-group-spanner-interface engraver grob source)
          (if (> pondside-range-from 0) (ly:grob-set-property! grob 'remove-first #t))))))
    #(define toplevel-score-handler
       (lambda (score)
         (cond ((not (pondside-range-layout-score? score)) #f)
               (pondside-range-main-seen (collect-scores-for-book score))
               (else
                (set! pondside-range-main-seen #t)
                (if (> pondside-range-from 0)
                    (begin
                      (ly:parser-define! 'toplevel-scores '())
                      (collect-scores-for-book (list (make-null-markup)))
                      (do ((i 2 (1+ i))) ((>= i pondside-range-page)) (pondside-range-blank-page!))
                      (collect-scores-for-book (ly:make-page-permission-marker 'page-break-permission 'force))
                      (if (null? (ly:score-output-defs score))
                          (ly:score-add-output-def! score (ly:output-def-clone $defaultlayout)))
                      (for-each (lambda (d)
                                  (if (eq? (ly:output-def-lookup d 'output-def-kind #f) 'layout)
                                      (ly:output-def-set-variable! d 'indent (ly:output-def-lookup d 'short-indent 0))))
                                (ly:score-output-defs score))))
                (collect-scores-for-book score)
                (if pondside-range-to (pondside-range-blank-page!))))))
    #(define (pondside-range-keeps-around?)
       (if pondside-range-main-seen (not pondside-range-to) (= pondside-range-from 0)))
    #(define toplevel-text-handler
       (lambda (text) (if (pondside-range-keeps-around?) (collect-scores-for-book text))))
    % Score Setup's cover, notes and legend are book parts (front-matter.ily)
    #(define toplevel-bookpart-handler
       (lambda (part) (if (pondside-range-keeps-around?) (collect-bookpart-for-book part))))
    \\layout { \\context { \\Score \\consists #Pondside_range_engraver } }

    """
}
