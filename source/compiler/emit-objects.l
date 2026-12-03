;;; -*- mode: lisp; coding: us-ascii -*-

;;; This file redefines a few functions in the compiler so that they
;;; emit full objects from the perspective of the GC.

;;; FIXME? most of this shouldn't be done by hand, but automated based
;;; on the type meta-data.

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
    (when name
      (genesis/define-lower name offset))
    ;; (LABEL . OFFSET): the label points to the <lower/function>
    ;; genesis object; the offset is the object's payload.
    (cons (genesis/register-label offset name) offset)))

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
  (GLOBAL-ADDR (genesis/string-literal self)))

;;;
;;; Function calls
;;;

(define-function compiled-expr-wrapper (name entry-point -c-)
  (emit-object/<lower/function> name entry-point -c-))
