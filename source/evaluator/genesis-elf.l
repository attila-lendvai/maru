;;; -*- mode: lisp; coding: us-ascii -*-

;;; The genesis image emission for the ELF backends, and the literal
;;; overrides that emit literals as full GC objects into it.

;;; FIXME? most of this shouldn't be done by hand, but automated based
;;; on the type meta-data.

;;; The assembler is not loaded when genesis.l is compiled, so the label
;;; plumbing lives in the ELF backend (elf-late.l).
(define-function emit-object/<lower/function> (name entry-label -c-)
  (let* ((name-offset (if (and name (feature track-expr-names))
                          (genesis/object-offset
                           (genesis/string (symbol->string name)))
                        0))
         (offset (genesis/cell->host
                  (eval-in-genesis `(genesis/function ,name-offset))))
         (oop (genesis/wrap-oop offset (eval-in-slave '<lower/function>))))
    (genesis/register-code-pointer offset entry-label)
    ;; (OPERAND . OFFSET): the operand references the <lower/function>
    ;; genesis object; the offset is the object's payload.
    (genesis/register-label offset name)
    (cons (genesis/reference oop) offset)))

(cond
  ((slave-value (is <immediate-type> <long>))
   ;; a <long> occupies one target cell: tag the operand with the
   ;; target's width so CELL/LOAD pick the matching emitter
   (if (= 64 (slave-value target/cell-size/bits))
       (define-method compile-object <long> (-c-)
         (LI64 (eval-in-slave `(box <long> ,self))))
     (define-method compile-object <long> (-c-)
       (LI32 (eval-in-slave `(box <long> ,self))))))

  (else (error "emit-object: unexpected slave representation for <long>")))

(define-method compile-object <string> (-c-)
  (genesis/reference (genesis/string self)))

;;;
;;; Function calls
;;;

(define-function compiled-expr-wrapper (name entry-point -c-)
  (emit-object/<lower/function> name entry-point -c-))

;; Emit the genesis: the genesis's chunk chain, into the heap segment,
;; verbatim. The chain is copied at a fixed offset, so a pointer word is
;; emitted as the address it will have at runtime. Only the object
;; labels the code references need a fixup. The chain includes the
;; trailing free chunk, clipped to the slack, which the runtime adopts
;; as its initial free space.
(define-function emit-genesis (-c-)
  ;; genesis-late.l hooks in here; must run before the chain is laid out.
  (eval-in-genesis
   `(genesis-late-hook (quote ,(lower-values-for-registry))))
  (let* ((header-size	(genesis-value size-of-<header>))
         (cell-bytes	target/cell-size/bytes)
         (chunks	(genesis/chain))
         (start	(current-laddress))
         (limit	(genesis/limit))
         (code-pointers-emitted 0)
         (index	(lambda (offset)
                        (/ (- offset genesis/heap-start) cell-bytes)))
         (address	(lambda (offset)
                        (+ start (- offset genesis/heap-start))))
         ;; Emit a cell holding the runtime address of a label. ET_EXEC
         ;; bakes the link-time address; the relocatable shapes emit a
         ;; hole, and the serializers add the target label's address
         ;; (plus the offset) to it.
         (pointer	(lambda (label offset)
                                (if (= 8 cell-bytes)
                                    (emit-label label emit-u64 8 offset
                                                (if-feature relocatable-elf
                                                    'abs64 ()))
                                  (emit-label label emit-u32 4 offset
                                              (if-feature relocatable-elf
                                                  'abs32 ())))))
         (heap-label	(label 'heap-image-start))
         ;; a heap pointer carries its genesis offset
         (heap-pointer	(lambda (genesis-offset)
                                (pointer heap-label
                                         (- genesis-offset genesis/heap-start))))
         ;; a code pointer names a text label; no offset applies
         (code-pointer	(lambda (label)
                                (assert (resolved-label? label)
                                        "emit-genesis: unresolved code pointer: "
                                        (<label>-%name label))
                                (pointer label 0)))
         (rest		chunks)
         (flags/opaque (eval-in-genesis '<header>-flags/opaque)))

    ;; the genesis knows *globals* only by offset. there's no
    ;; assembler label abstraction there, so we define the asm label
    ;; here. the ultimate goal is that the runtime can
    ;; address/reach/bind it from the genesis heap by this name.
    (let ((name 'genesis/*globals*))
      (genesis/register-label (genesis/cell->host (eval-in-genesis name))
                              name))

    (genesis/clip-tail!)
    (label! 'static-space-start)
    (while rest
      (let* ((header	(car rest))
             (payload	(+ header header-size))
             (size	(genesis/cell-at header 1))
             (flags	(genesis/cell-at header 2))
             (object-label (array-at genesis/labels (index payload))))
        (unless (= (current-laddress) (address header))
          (error "emit-genesis: chunk layout mismatch at " header))
        (unless (cdr rest)
          (label! 'static-space-end))
        ;; the chain itself is the source of truth for the ring
        (heap-pointer (genesis/cell-at header 0))
        ;; size, flags, type and the optional canary: raw words
        (let ((j 1))
          (while (< j (/ header-size cell-bytes))
            (.cell (genesis/cell-at header j))
            (incr j)))
        (when object-label
          (label! object-label))
        (if (zero? (bitwise-and flags/opaque flags))
            (let ((cells	(/ size cell-bytes))
                  (j		0))
              (while (< j cells)
                (let* ((word	(genesis/cell-at payload j))
                       (code-label (array-at genesis/code-pointers
                                             (index (+ payload
                                                       (* j cell-bytes))))))
                  (if code-label
                      (let ()
                        (code-pointer code-label)
                        (incr code-pointers-emitted))
                    (if (and (<= genesis/heap-start word)
                             (< word limit)
                             (= 0 (bitwise-and word
                                               (- cell-bytes 1))))
                        (heap-pointer word)
                      (.cell word))))
                (incr j)))
          (let ((j 0))
            (while (< j size)
              (.u8 (genesis/load-i8 (+ payload j)))
              (incr j)))))
      (set rest (cdr rest)))
    (assert (= code-pointers-emitted genesis/code-pointer-count)
            "emit-genesis: a code pointer was not emitted")
    (label! 'heap-image-end)))
