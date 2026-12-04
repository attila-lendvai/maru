;;; -*- mode: lisp; coding: us-ascii -*-
;;;
;;; The late genesis phase: runs in the genesis env after the target env
;;; has been compiled and before emit-genesis lays out the heap.
;;;
;;; The lower env holds the projection of the target env's functions (see
;;; genesis-setup.l's genesis/define-lower). The *maru* env gets the
;;; vm-functions: for each registry entry, find the compiled stub in the
;;; lower env and bind it, or its <fixed> wrapper, directly.

(define-function genesis-late-hook ()
  (let ((maru (<env>-parent genesis/*globals*))
        (entries *vm-function-registry*))
    ;; TODO literal strings are copied into the genesis per use. A
    ;; future literal table should intern them (and mark literals
    ;; read-only), so a name lookup reuses the existing string instead
    ;; of copying a new one.
    (while (pair? entries)
      (let* ((entry	(first entries))
             (upper	(first entry))
             (stub-name	(second entry))
             (fixed?	(third entry))
             (upper-str	(genesis/string (symbol->string upper)))
             (stub-str	(genesis/string (symbol->string stub-name)))
             (stub-var	(find-local-variable genesis/*lower*
                                            (string->symbol stub-str))))
        (when (nil? stub-var)
          (fatal "genesis-late: no compiled stub "
                 (symbol->string stub-name)))
        (let ((stub (<variable>-value stub-var)))
          (environment-define maru
                              (string->symbol upper-str)
                              (if (nil? fixed?) stub (fixed stub)))))
      (set entries (rest entries)))

    (environment-define maru
                        (string->symbol "*lower*")
                        genesis/*lower*)))
