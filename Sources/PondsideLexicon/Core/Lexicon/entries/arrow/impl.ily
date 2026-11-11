% arrow: a line ending in a filled head, from the first note to the last,
% with optional text above each end.
#(define-graphic! "arrow"
  (lambda (g p)
    (let* ((w (g-width g)) (y (assq-ref p 'y)) (th (assq-ref p 'thickness))
           (hl (assq-ref p 'head)) (hw (* 0.5 hl))
           (from (assq-ref p 'from)) (to (assq-ref p 'to))
           (has? (lambda (m) (and m (not (and (string? m) (string-null? m))))))
           ; start clear of the first note's head, stop short of the last
           (u0 1.6) (u1 (max (+ u0 hl 0.5) (- w 0.5)))
           (shaft (list 'stroke (list (cons u0 y) (cons (- u1 hl) y)) th))
           (head (list 'fill (list (cons (- u1 hl) (+ y hw)) (cons u1 y) (cons (- u1 hl) (- y hw))))))
      (append (list shaft head)
              (if (has? from) (list (list 'text u0 (+ y 0.7) (markup #:italic from))) '())
              (if (has? to) (list (list 'text (- u1 hl) (+ y 0.7) (markup #:italic to))) '())))))
