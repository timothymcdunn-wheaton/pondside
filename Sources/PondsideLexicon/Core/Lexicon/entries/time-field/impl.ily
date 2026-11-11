% time-field: a bracket over the span, hooks at each end, the duration in a
% gap at the middle and an optional label above its start.
#(define-graphic! "time-field"
  (lambda (g p)
    (let* ((w (g-width g)) (y (assq-ref p 'y)) (th (assq-ref p 'thickness)) (hk (assq-ref p 'hook))
           (dur (assq-ref p 'duration)) (label (assq-ref p 'label))
           (has? (lambda (m) (and m (not (and (string? m) (string-null? m))))))
           ; like a box: from before the first note to past the last one's head
           (u0 -0.4) (u1 (+ w 1.3)) (mid (* 0.5 (+ u0 u1)))
           (line (list 'stroke (list (cons u0 (- y hk)) (cons u0 y) (cons u1 y) (cons u1 (- y hk))) th)))
      (append (list line)
              (if (has? label)
                  (list (list 'text u0 (+ y 0.7) (markup #:italic label)))
                  '())
              (if (has? dur)
                  (list (list 'text mid y (markup #:center-align #:vcenter #:whiteout #:pad-x 0.5 dur)))
                  '())))))
