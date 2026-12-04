;;; -*- mode: lisp; coding: us-ascii -*-

;;; The genesis literal overrides for the ELF backends: redefines a few
;;; compiler functions so that literals are emitted as full GC objects
;;; into the genesis image.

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
