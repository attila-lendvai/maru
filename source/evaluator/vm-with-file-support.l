;;; -*- mode: lisp; coding: us-ascii -*-

;; TODO FIXME file-stream returns an instance of a type that is not
;; available at runtime in the interpreter, yet, we bind its value to
;; *standard-output* & co... it's and extra complexity that this type
;; id will have quite a gap in the type id's (4-5). without fixing
;; this situation the streams will be an object of an unknown type in
;; the evaluator, or even worse: a different type gets loaded and
;; assigned the same type id. need to think more about the compilation
;; of types, because the current setup is clearly inadequate.

(define-form initialize-stream (target-name our-name)
  (assert (symbol? our-name)) ; symbol macros should be expanded after the call form macros
  `(gc/let* ((stream (file-stream ,target-name)))
     (debug (platform/diag-print "initializing " (string ,(symbol->string our-name)) "\n"))
     (set ,our-name stream)
     ;; the maru-user env was create earlier, let's set it there, too.
     ;; TODO clarify: why in maru-user?
     (set (variable-value *maru* ',our-name)
          stream)))

(define-function initialize-streams (in-handle out-handle err-handle)
  ;; NOTE: a WITH-FORMS is tempting here, but the body of WITH-FORMS'
  ;; is not executed in the right env. years later: not sure what that
  ;; means, but a WITH-FORMS indeed seems to lead to a backtrace.
  ;; TODO rename to *input*?
  ;; TODO do we need a *debug-input*?
  (initialize-stream in-handle	*standard-input*)
  (initialize-stream out-handle	*standard-output*)
  (initialize-stream err-handle	*error-output*)
  (initialize-stream err-handle	*debug-output*))

(define-vm-function repl-stream ((input _ *standard-input*)
                                        (output _ *standard-output*)
                                        (interactive? _ true))
  (safety 1 (assert (gc/valid-maru-value? input) (gc/valid-maru-value? output)))
  ;; This won't work as-is now that we have a linux platform where
  ;; there's no fscanf and the streams are not of type <libc-stream>...
  ;; (unless interactive?
  ;;   (let ((libc-handle (unbox <cell> (<libc-stream>-handle input))))
  ;;     (libc/fscanf libc-handle "#!%*[^\x0a\x0d]"))) ; drop the possible #!./eval first line of the file
  (gc/let* (exp
            result)
    (while (let ()
             (when interactive?
               ($put-all output "maru> ")
               (platform/flush-streams))
             (not (= +end+ (set exp (read input)))))
      (unless (= +end+ exp)
        (set result (expand-encode-eval exp))
        (when interactive?
          (do-print output result false)
          ($put output ?\n)             ; newline
          (platform/flush-streams))))
    (when interactive?
      ($put-all output "\nmorituri te salutant\n"))

    ;; FIXME this is somewhat arbitrary
    (if (long? result)
	result
      (box <long> 0))))

(define-form with-input-from-file (args . body)
  (let ((var		(first args))
        (file-name	(second args)))
    ;; file-open is a vm-function, we need to unbox its return value
    `(gc/let* ((__file-name	,file-name)
               (__prev-file	*current-file*)
               (__prev-stream	*current-stream*))
       (let ((__file-handle	(unbox <cell> (file-open-or-die __file-name "r")))
             (__prev-line	*current-line*))
         (gc/let* ((,var	(file-stream __file-handle)))
           (set *current-file*		__file-name)
           (set *current-stream*	,var)
           (set *current-line*		1)
           (let ((__result	(begin ,@body)))
             (set *current-file*	__prev-file)
             (set *current-stream*	__prev-stream)
             (set *current-line*	__prev-line)
             (file-close __file-handle)
             __result))))))

(define-vm-function (load ()) ((path <string>))
  (with-input-from-file (stream path)
    (expand-encode-eval-stream stream)))

(define-function process-command-line-arguments (argc argv)
  (debug-print "start processing argv")

  ;; *command-line-arguments*
  (let ((cla-var (environment-define *globals* (string->symbol "*command-line-arguments*") ())))
    ;; initialize *cla*
    (gc/let* ((tmp ()))
      (let ((idx argc))
        ;; we skip the first, i.e. the name of the executable
        (while (< 0 (decr idx))
          (set tmp (cons () tmp))
          (put/head tmp (C-string->string (cell-at argv idx)))
          (debug-print "processing argv "(box <long> idx)" = "(get/head tmp))))
      (set (<variable>-value cla-var) tmp))

    (debug-print "*command-line-arguments* is initialized to: " (<variable>-value cla-var))

    ;; TODO shouldn't the processing be moved into the upper? into boot.l?

    ;; process *cla*
    (let ((exit-code 0)
          cla)
      (gc/let* (arg
                tmp)
        (with-forms ((pop-cla (_ '(set (<variable>-value cla-var) (set cla (get/tail cla))))))
          (while (and (= 0 exit-code)
                      (pair? (set cla (<variable>-value cla-var))))
            (set arg (get/head cla))
            (pop-cla)
            (cond
              ;; -v
              ((string= "-v" arg)
               (incr *verbosity*)
               ;; KLUDGE propagate the value from the target up into
               ;; the evaluator by hand. ideally this should be done
               ;; automatically.
               (set tmp (box <long> *verbosity*))
               (set (variable-value *maru* '*verbosity*) tmp))

              ((string= "-d" arg)
               (if-at-expand (feature debug-output)
                   (set *debug-output-enabled?* true)
                 (platform/diag-print "WARNING: (feature debug-output) was not enabled while compiling this build, ignoring -d\n")))

              ;; -O
              ((string= "-O" arg)
               (incr *optimised*)
               ;; KLUDGE propagate the value from the target up into
               ;; the evaluator by hand. ideally this should be done
               ;; automatically.
               (set tmp (box <long> *optimised*))
               (set (variable-value *maru* '*optimised*) tmp))

              ;; -p
              ((string= "-p" arg)
               (if-at-expand (feature profiler)
                   (let ((usecs 1000))
                     (install_profiler_handler
                      (<lower/function>-program-code profiler/take-sample))
                     (set_profiler_interval usecs)
                     (platform/diag-print "enabled profiling at every "usecs" uSec(s)"))
                 (platform/diag-print "WARNING: this build has no profiler, ignoring -p\n")))

              ;; -
              ((string= "-" arg)
               (repl-stream *standard-input* *standard-output* true))

              ;; --call to call a function
              ((string= "--call" arg)
               (debug-print "processing a --call")
               (unless (pair? cla)
                 (fatal "--call requires an argument"))
               (set arg (get/head cla))
               (pop-cla)
               (let ((sym (string->symbol arg)))
                 (gc/let* ((form (cons sym ())))
                   (expand-encode-eval form))))

              ;; --define to define a variable
              ((string= "--define" arg)
               (debug-print "processing a --define")
               (unless (and (pair? cla)
                            (pair? (get/tail cla)))
                 (fatal "--define requires two arguments"))
               (gc/let* ((name	(first  cla))
                         (value	(second cla)))
                 (pop-cla)
                 (pop-cla)
                 ;; convert to long when possible
                 (cond
                   ((string= value "true")
                    (set value true))
                   ((string= value "false")
                    (set value false))
                   (else
                    (let ((i (string->long* value 10)))
                      (unless (= +end+ i)
                        (set value (box <long> i))))))
                 (environment-define *globals*
                                     (string->symbol name)
                                     value)))

              ;; read file as a program
              (else
               (verbosity 1 (print-all *debug-output* "loading file: "arg"\t(as a CLA)\n"))
               (with-input-from-file (stream arg)
                 (set exit-code (unbox <long> (repl-stream stream *standard-output* false)))
                 (when (or (<= 2 *verbosity*)
                           (not (= 0 exit-code)))
                   (print-all *debug-output* "exit-code of file "arg": "(box <long> exit-code)"\n"))))))))

      exit-code)))

(define-function %find-enclosing-expr-source (skip-error?)
  (let ((result ()))
    (when-at-expand (and (feature backtrace) (feature debug-info))
      (when (and (true? *call-stack*)
                 (< 0 *call-stack-index*))
        (let ((i (min (- *call-stack-index* 1)
                      (- (array-length *call-stack*) 1)))
              (err-fn (when (and (true? skip-error?)
                                 (is <env> *globals*))
                        (maybe-object-in-env *globals* 'error <expr>))))
          (while (<= 0 i)
            (let ((frame (array-at *call-stack* i)))
              (when (is <call-frame> frame)
                (let ((des    (<call-frame>-callee-designator frame))
                      (callee (<call-frame>-callee frame)))
                  (cond
                    ((or (= des 'expand)
                         (= des 'encode)
                         (= callee load/evaluator-stub)
                         (= callee repl-stream/evaluator-stub))
                     (set i -1))
                    ((and (= des 'apply)
                          (is <expr> callee)
                          (not (= callee err-fn)))
                     (let ((src (<expr>-source callee)))
                       (when (pair? src)
                         (set result src)
                         (set i -1))))))))
            (decr i)))))
    result))

(define-function %capture-expr-source ()
  (or (%find-enclosing-expr-source false)
      (when (and (string? *current-file*)
                 (< 0 *current-line*))
        (gc/let* ((boxed-line (box <long> *current-line*)))
          (cons/heap *current-file* boxed-line)))))

(define-function %diag-print-maru-string (str)
  (let ((buf (<string>-elements str))
        (len (unbox <long> (<string>-size str))))
    (for (i 0 len)
      (platform/diag-print-char (i8-at buf i)))))

(define-function print-source-location ()
  (let ((file ())
        (line 0))
    (if (true? *reading?*)
        (when (and (string? *current-file*)
                   (true? *current-stream*))
          (set file *current-file*)
          (set line ($line *current-stream*)))
      (aif (%find-enclosing-expr-source true)
          (begin
            (set file (get/head it))
            (set line (unbox <long> (get/tail it))))
        (when (and (string? *current-file*)
                   (< 0 *current-line*))
          (set file *current-file*)
          (set line *current-line*))))
    (when (and (string? file)
               (< 0 line))
      (%diag-print-maru-string file)
      (platform/diag-print ":" line ": "))))

(define-vm-function (current-source-location ()) ()
  (if (true? *reading?*)
      (when (and (string? *current-file*)
                 (true? *current-stream*))
        (cons *current-file* (box <long> ($line *current-stream*))))
    (or (%find-enclosing-expr-source true)
        (when (and (string? *current-file*)
                   (< 0 *current-line*))
          (cons *current-file* (box <long> *current-line*))))))
