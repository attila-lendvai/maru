;;; -*- mode: lisp; coding: us-ascii -*-

;;; This file redefines a few functions in the compiler so that they
;;; emit full objects from the perspective of the GC.

;;; FIXME? most of this shouldn't be done by hand, but automated based
;;; on the type meta-data.

(let ((flags		(slave-value (+ <header>-flags/used <header>-flags/opaque)))
      ;; TODO FIXME adding another level of let, or simply replacing
      ;; let with let* results in confused bindings and/or closure
      ;; capturing.
      ;; TODO undo the inlining once this is fixed
      ;; is fixed (canary-value (slave-value +canary-value+))
      (canary-emitter	(when (feature object-canary)
                          (lambda (-c-)
                            (emit CELL (slave-value +canary-value+))))))

  (define-function emit-object/header (type type-id -c-)
    (emit-comment 3 "emitting object header for type-id: "type-id)

    (with-current-segment 'data
      (.align target/cell-size/bytes)

      ;; NEXT and CHUNK-SIZE should only ever be read by the GC,
      ;; but this here is the emission of read-only literals. the
      ;; GC should never walk these objects, therefore we can
      ;; skip emitting the first two words of the header.

      ;; next         ; not emitted
      ;; chunk size   ; not emitted
      (emit CELL flags)
      (emit CELL type-id)
      (when canary-emitter
        (canary-emitter -c-)))
    ;; the object pointer points here
    ))

;;; The assembler is not loaded when genesis-early.l is compiled, so the
;;; label plumbing lives here, in the ELF backend.
(define-function genesis/string-literal (str)
  (let ((oop (genesis/string str)))
    (genesis/register-label (<genesis-oop>-offset oop) ())))

(define-function emit-object/<lower/function> (name entry-label -c-)
  (let* ((name-offset (if (and name (feature track-expr-names))
                          (<genesis-oop>-offset
                           (genesis/string (symbol->string name)))
                        0))
         (offset (genesis/cell->host
                  (eval-in-genesis `(genesis/function ,name-offset)))))
    (genesis/register-code-pointer offset entry-label)
    ;; return with the label object pointing to the object
    (genesis/register-label offset name)))

(cond
  ((slave-value (is <immediate-type> <long>))
   ;; a <long> occupies one target cell: tag the operand with the
   ;; target's width so CELL/LOAD pick the matching emitter
   (if (= 64 (slave-value target/cell-size/bits))
       (define-method compile-object <long> (-c-)
         (LI64 (eval-in-slave `(box <long> ,self))))
     (define-method compile-object <long> (-c-)
       (LI32 (eval-in-slave `(box <long> ,self))))))

  ((slave-value (single-cell-boxed-type? <long>))
   (if-at-expand (feature emit-with-object-headers)
       (let ((type-id (slave-value (<type>-slave-id <long>))))

         (define-method compile-object <long> (-c-)
           (emit-object/header <long> type-id -c-)
           (GLOBAL-ADDR
            (with-new-label 'data
              (emit CELL self)))))
     (error "Cannot emit boxed <long> when not emitting full objects")))

  (else (error "emit-object: unexpected slave representation for <long>")))

(define-method compile-object <string> (-c-)
  (GLOBAL-ADDR (genesis/string-literal self)))

;;;
;;; Function calls
;;;

(define-function compiled-expr-wrapper (name entry-point -c-)
  (emit-object/<lower/function> name entry-point -c-))
