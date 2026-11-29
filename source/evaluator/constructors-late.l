;;; -*- mode: lisp; coding: us-ascii -*-

;; NOTE there's a variant of this in sequences.l, but it's not trivial to merge them.
(define-function %array-binary-search (array item comparator inserter)
  (let ((lo	0)
        (hi	(- (array-length array) 1))
        (mid	0)
        (dir	0)
        (candidate ())
        (result ()))
    (while (and (not result)
                (<= lo hi))
      (set mid		(/ (+ lo hi) 2))
      (set candidate	(array-at array mid))
      (set dir		(comparator item candidate))
      (cond
        ((< dir 0)	(set hi (- mid 1)))
        ((> dir 0)	(set lo (+ mid 1)))
        (else		(set result candidate))))
    (if (true? result)
        result
      (if (true? inserter)
          (inserter array lo item)
        ()))))

(define-function %intern-symbol (symbols-array str)
  (%array-binary-search symbols-array
                        str
                        (lambda (str candidate) ; TODO there's no support yet for capturing str into the closure
                          (string-compare str (<symbol>-name candidate)))
                        (lambda (array index str)
                          ;; TODO do we want to make a copy of str here? because str may be mutable...
                          ;; TODO instantiate a read-only string as the name
                          (gc/let* ((sym		(symbol str)))
                            (debug (platform/diag-print "interning " (string str) "\n"))
                            (array-insert array index sym)
                            sym))))

;; TODO use quicksearch?
(define-function new-variable (env name)
  (safety 2 (assert (is <env> env)	"new-variable: env arg is not of type <env>: "env))
  (safety 2 (assert (symbol? name)	"new-variable: name arg is not of type <symbol>: "name))
  ;; TODO delme?
  (safety 4 (assert (not (find-local-variable env name)) "new-variable was about to shadow "name))
  (let ((offset (unbox <long> (<env>-offset env))))
    (gc/let* ((var (variable name () env offset)))
      (set (<env>-offset env) (box <long> (+ offset 1)))
      (array-append (<env>-bindings env) var))))
