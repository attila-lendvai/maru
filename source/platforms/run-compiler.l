;;; -*- mode: lisp; coding: us-ascii -*-

;; this whole file is just a load-order KLUDGE waiting to be cleaned up...

;; The genesis literal overrides redefine a few compiler functions so
;; that literals are emitted as valid GC objects into the genesis image.
(when (feature emit-with-object-headers)
  (eval-in-host
   '(case *compiler-backend*
     (("x86" "arm")
      (load "source/evaluator/genesis-elf.l"))
     (else
      (load (concat-strings "source/evaluator/genesis-"*compiler-backend*".l"))))))

;; write out a .dep file that contains a list of the
;; dependencies. used/read by build.l.
(eval-in-host
 `(let ((output-file (pop *command-line-arguments*)))
    ;; The target env is loaded, so the vm-function registry exists. The
    ;; late phase needs both it and the lower env; create the env first,
    ;; then load the hook before compilation fills the env.
    (genesis/create-lower-env)
    (eval-in-genesis '(load (quote "source/evaluator/genesis-late.l")))
    (set *load-history* (cons "source/evaluator/genesis-late.l" *load-history*))
    (run-compiler ,*target-env* output-file)
    (with-open-stream (stream (concat-string output-file ".dep") "w")
      (dump-all  stream (concat-list ',*load-history* *load-history*))
      (print-all stream "\n"))))

;;;
;;; This prints LoC statistics
;;;

;; TODO currently it takes an extra 3 seconds with the LLVM backend,
;; and a lot more when compiled with the x86 backend.
(when (and () (and bootstrapping?
                   (not evolving?)))
  ;; let's take a snapshot before we load more files
  (let ((host-files (host-value *load-history*)))

    (eval-in-host
     '(let ()
       (require "source/sequences.l")
       (require "source/streams.l")
       (require "source/ansiterm.l")
       ))

    (eval-in-host
     `(let ((host-files ',host-files)
            (slave-files (slave-value *load-history*)))
        (let ((print-it
                (lambda (env-name file-list suffix)
                  (let ((loc (foldr + 0 (map count-maru-loc file-list))))
                    (print-all *debug-output* env-name " env loaded "
                               (list-length file-list) " files, "
                               term/FG-GREEN term/BOLD loc term/RESET" LoC "
                               suffix "\n")
                    loc))))
          (print-it "Host"  host-files  "(the compiler)")
          (print-it "Slave" slave-files "(the next eval)")
          (print-all *debug-output* "Host: "  host-files  "\n")
          (print-all *debug-output* "Slave: " slave-files "\n")
          ))))
  ())
