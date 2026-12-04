;;; -*- mode: lisp; coding: us-ascii -*-
;;;
;;; The late genesis phase: runs in the genesis env after the target env
;;; has been compiled and before emit-genesis lays out the heap.
;;;
;;; The lower env holds the projection of the target env's functions (see
;;; genesis-setup.l's genesis/define-lower). The *maru* env gets the
;;; vm-functions: LOWER-VALUES carries the projected lower functions in
;;; registry order, so each entry binds its value (or its <fixed>
;;; wrapper) directly, without a lower-env lookup.

(define-function genesis-late-hook (lower-values)
  (let ((maru (<env>-parent genesis/*globals*))
        (entries *vm-function-registry*))
    ;; TODO literal strings are copied into the genesis per use. A
    ;; future literal table should intern them (and mark literals
    ;; read-only), so a name lookup reuses the existing string instead
    ;; of copying a new one.
    (while (pair? entries)
      (let* ((entry	(first entries))
             (upper	(first entry))
             (fixed?	(third entry))
             (upper-str	(genesis/string (symbol->string upper)))
             (value	(first lower-values)))
        (environment-define maru
                            (string->symbol upper-str)
                            (if (nil? fixed?) value (fixed value))))
      (set entries (rest entries))
      (set lower-values (rest lower-values)))

    (environment-define maru
                        (string->symbol "*lower*")
                        genesis/*lower*)))
