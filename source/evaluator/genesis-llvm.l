;;; -*- mode: lisp; coding: us-ascii -*-

;;; The genesis image emission for the LLVM backend, and the literal
;;; overrides that emit literals as full GC objects into it.

;;; Capturing values into closures is a poor man's staged computation
;;; to speed up emission.

;;; FIXME? most of this shouldn't be done by hand, but automated based
;;; on the type meta-data.

;;;
;;; Emitting objects
;;;
;;; Literals are payload references into the genesis image.

(let ((emit-name?	(feature track-expr-names)))
  (define-function emit-object/<lower/function> (expr name entry-label -c-)
    (let* ((name-oop	(when (and name emit-name?)
                              (genesis/string (symbol->string name))))
           (name-offset	(if name-oop
                                (genesis/object-offset name-oop)
                              0))
           (object	(eval-in-genesis `(genesis/function ,name-offset)))
           (offset	(genesis/cell->host object))
           (oop		(genesis/wrap-oop offset (eval-in-slave '<lower/function>)))
           (operand	(genesis/reference oop)))
      (llvm/register-genesis-code-pointer offset entry-label)
      (when (and name (not (feature redefinable-functions-in-target)))
        (print (GLOBAL name) " = private alias [0 x i8], ptr "
               "getelementptr (i8, ptr " (GLOBAL 'heap-image-start)
               ", i64 " (- offset genesis/heap-start) ")\n"))
      (cons operand offset))))

(cond
  ((slave-value (is <immediate-type> <long>))

   (define-method compile-object <long> (-c-)
     (LITERAL (eval-in-slave `(box <long> ,self)))))

  ((slave-value (single-cell-boxed-type? <long>))
   (define-method compile-object <long> (-c-)
     (let* ((oop	(genesis/wrap-oop
                         (eval-in-genesis `(box <long> ,self))
                         (eval-in-slave '<long>)))
            (alias	(emit/genesis-alias (genesis/object-offset oop))))
       (CONSTANT alias))))

  (else (error "compile-object: unexpected slave representation for <long>")))

(define-method compile-object <string> (-c-)
  (genesis/reference (genesis/string self)))

;;;
;;; Function calls
;;;
;;; They depend on (feature with-upper-realm), hence they are
;;; here.

;; TODO should this also go through the COMPILE-OBJECT selector? but
;; what about the NAME arg then?
(define-function closure-code-label (name)
  ;; KLUDGE object "names" (i.e. addresses) should be tied together
  ;; explicitly, not through giving them the "right" name
  (GLOBAL (concat-string (symbol->string name) ".code")))

(define-function compile-expr (self name -c-)
  (emit-comment 1 "compiling fn "name", "self)
  (let ((entry-point-label (if name
                               (closure-code-label name)
                             (GLOBAL (unique-name "fn")))))
    (emit-expr-code self entry-point-label -c-)
    (emit-object/<lower/function> self name entry-point-label -c-)))

(define llvm/genesis-word-type "")
(define llvm/genesis-start 0)
(define llvm/genesis-limit 0)
(define llvm/genesis-first? true)

(define-function llvm/genesis/cell-prefix ()
  (if llvm/genesis-first?
      (set llvm/genesis-first? ())
    (print ",\n")))

;; Print the unsigned decimal value of the little-endian bytes at OFFSET.
;; Schoolbook division by ten keeps every intermediate below 2560, so a
;; 32-bit host can print a cell it cannot carry in a <long> (the tag
;; leaves a signed 31-bit payload).
(define-function llvm/print-u-bytes (offset count)
  (let ((bytes	(array count))
        (digits	())
        (nonzero? ()))
    (for (i 0 count)
      (set (array-at bytes i) (genesis/load-i8 (+ offset (- count 1 i)))))
    (for (i 0 count)
      (unless (zero? (array-at bytes i))
        (set nonzero? true)))
    (if nonzero?
        (let ()
          (while nonzero?
            (let ((carry 0))
              (for (i 0 count)
                (let* ((current	(+ (* carry 256) (array-at bytes i)))
                       (quotient	(/ current 10)))
                  (set (array-at bytes i) quotient)
                  (set carry (- current (* quotient 10)))))
              (push digits carry))
            (set nonzero? ())
            (for (i 0 count)
              (unless (zero? (array-at bytes i))
                (set nonzero? true))))
          (list-do digit digits
            (print digit)))
      (print 0))))

(define-function llvm/genesis/raw-cell (offset)
  (llvm/genesis/cell-prefix)
  (print llvm/genesis-word-type " ")
  (llvm/print-u-bytes offset
                      (if (= 64 (target-value target/cell-size/bits)) 8 4)))

(define-function llvm/genesis/pointer-cell (value offset)
  (if (and (<= llvm/genesis-start value)
           (<= value llvm/genesis-limit)
           (= 0 (bitwise-and value (- target/cell-size/bytes 1))))
      (begin
        (llvm/genesis/cell-prefix)
        (print llvm/genesis-word-type " ptrtoint (ptr getelementptr (i8, ptr "
               (GLOBAL 'heap-image-start) ", i64 "
               (- value llvm/genesis-start) ") to " llvm/genesis-word-type ")"))
    (llvm/genesis/raw-cell offset)))

(define-function llvm/genesis/code-cell (label)
  (llvm/genesis/cell-prefix)
  (print llvm/genesis-word-type " ptrtoint (ptr " label " to "
         llvm/genesis-word-type ")"))

(define-function emit-genesis ()
  (assert (target-value target/little-endian?)
          "LLVM genesis: only little-endian targets are supported")
  ;; genesis-late.l hooks in here; must run before the chain is laid out.
  (eval-in-genesis
   `(genesis-late-hook (quote ,(lower-values-for-registry))))
  (let* ((start		genesis/heap-start)
         (limit		(genesis/limit))
         (end			(+ limit +genesis-reserve+))
         (cell		target/cell-size/bytes)
         (cells		(/ (- end start) cell))
         (header-size		(genesis-value size-of-<header>))
         (code-pointers	(array (+ 1 (/ (- limit start) cell)))))
    (assert (= 0 (bitwise-and (- end start) (- cell 1))))
    (set llvm/genesis-word-type
         (concat-strings "i" (integer->string
                              (target-value target/cell-size/bits))))
    (set llvm/genesis-start start)
    (set llvm/genesis-limit limit)
    (set llvm/genesis-first? true)
    (list-do entry llvm/genesis-code-pointers
      (set (array-at code-pointers (/ (- (car entry) start) cell))
           (cdr entry)))
    (genesis/clip-tail!)
    (print (GLOBAL 'heap-image-start) " = global [" cells " x %word] [\n")
    (list-do header (genesis/chain)
      (let* ((size	(genesis/cell-at header 1))
             (flags	(genesis/cell-at header 2))
             (payload	(+ header header-size)))
        ;; The chain itself is the source of truth for the ring.
        (llvm/genesis/pointer-cell (genesis/cell-at header 0) header)
        (for (j 1 (/ header-size cell))
          (llvm/genesis/raw-cell (+ header (* j cell))))
        (if (zero? (bitwise-and flags (genesis-value <header>-flags/opaque)))
            (for (j 0 (/ size cell))
              (let* ((offset	(+ payload (* j cell)))
                     (code-pointer	(array-at code-pointers
                                                   (/ (- offset start) cell))))
                (if code-pointer
                    (llvm/genesis/code-cell code-pointer)
                  (llvm/genesis/pointer-cell (genesis/cell-at offset 0) offset))))
          (for (j 0 (/ size cell))
            (llvm/genesis/raw-cell (+ payload (* j cell)))))))
    (println "]")
    (print (GLOBAL 'read-only-space-end) " = alias [0 x i8], ptr "
           (GLOBAL 'heap-image-start) "\n")
    (print (GLOBAL 'static-space-start) " = alias [0 x i8], ptr "
           (GLOBAL 'heap-image-start) "\n")
    (print (GLOBAL 'static-space-end) " = alias [0 x i8], ptr "
           "getelementptr (i8, ptr " (GLOBAL 'heap-image-start) ", i64 "
           (- limit start) ")\n")
    (print (GLOBAL 'heap-image-end) " = alias [0 x i8], ptr "
           "getelementptr (i8, ptr " (GLOBAL 'heap-image-start) ", i64 "
           (- end start) ")\n")
    (let ((globals (genesis/cell->host (eval-in-genesis 'genesis/*globals*))))
      (print (GLOBAL 'genesis/*globals*) " = alias [0 x i8], ptr "
             "getelementptr (i8, ptr " (GLOBAL 'heap-image-start) ", i64 "
             (- globals start) ")\n"))))
