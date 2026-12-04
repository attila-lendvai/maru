;;; -*- mode: lisp; coding: us-ascii -*-

;;; The genesis literal overrides for the LLVM backend: redefines a few
;;; compiler functions so that literals are emitted as full GC objects
;;; into the genesis image.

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
           (alias	(emit/genesis-alias offset)))
      (llvm/register-genesis-code-pointer offset entry-label)
      (when (and name (not (feature redefinable-functions-in-target)))
        (print (GLOBAL name) " = private alias [0 x i8], ptr "
               "getelementptr (i8, ptr " (GLOBAL 'heap-image-start)
               ", i64 " (- offset genesis/heap-start) ")\n"))
      (cons (CONSTANT alias) offset))))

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
  (let* ((oop		(genesis/string self))
         (alias		(emit/genesis-alias (genesis/object-offset oop))))
    (CONSTANT alias)))

;;;
;;; Function calls
;;;
;;; They depend on (feature emit-with-object-headers), hence they are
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
