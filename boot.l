;;; -*- mode: lisp; coding: us-ascii -*-
;;;
;;; This is the minimum "standard library" that is needed/used while bootstrapping
;;;

;; NOTE define is implemented so that it unconditionally defines the variable
;; at expand time, therefore we need to "hide" it inside a quote+eval.
(if (not (defined? 'bootstrapping?))
    (eval '(define bootstrapping? ())))

(if (not (defined? 'evolving?))
    (eval '(define evolving? ())))

(if bootstrapping?
    (and (<= 1 *verbosity*)
         (let ()
           (warn "boot.l speaking with *verbosity* " *verbosity* "; we're bootstrapping")
           (if evolving?
               (warn "; we're evolving"))
           (warn "\n"))))

;; This variable is controls the amount of safety features. It's mostly queried at expand time,
;; and its value at bootstrapping also controls the amount of checks compiled into the eval executable.
;; See also the (define-form safety ...).
;; 0: asserts disabled
;; 1: add some checks that are cheap
;; 2: non-trivial runtime costs
;; 3: catch my bug no matter what! (enables typecheck for slot accessors)
;; 4: run a gc before every allocation
;; NOTE re `make SAFETY=2 target`: defining *safety* from the Makefile
;; is not obvious... are we interested in the host or the slave value?
;; or both?
(define *safety* 1)

(define error)

(define primitive/print		print)
(define primitive/print-all	print-all)
(define primitive/dump		dump)
(define primitive/dump-all	dump-all)

(define error/nested/2
  (lambda args
    (set error abort) ; let's give up in case of more recursive errors
    (apply primitive/dump-all (cons *error-output* (cons "\nNESTED ERROR LEVEL 2: " args)))
    (primitive/print-all *error-output* "\n")
    (abort)))

(define error/nested/1
  (lambda args
    (set error error/nested/2)
    (apply primitive/print-all (cons *error-output* (cons "\nNESTED ERROR LEVEL 1: " args)))
    (primitive/print-all *error-output* "\n")
    (abort)))

(if (not (defined? 'current-source-location)) ; evolving?
    (eval '(define current-source-location (lambda () ()))))

(set error
  (lambda args
    (let ((loc (current-source-location)))
      (set error error/nested/1) ; in case a nested error happens while reporting
      (if (pair? loc)
          (apply primitive/print-all
                 (cons *error-output*
                       (cons "\nerror: "
                             (cons (car loc)
                                   (cons ":"
                                         (cons (cdr loc)
                                               (cons ": " args)))))))
        (apply primitive/print-all (cons *error-output* (cons "\nerror: " args)))))
    (primitive/print-all *error-output* "\n")
    (abort)))

(define list (lambda args args))

;;;
;;; require
;;;

(define *load-history* ())

(define primitive/load load)

;; NOTE using SET instead of DEFINE wouldn't introduce a new binding
;; in *maru-user*, but overwrite the one holding the primitive in *maru*.
(define load
  (lambda (path)
    (and (<= 1 *verbosity*) (warn "loading file: "path"\n"))
    (set *load-history* (cons path *load-history*))
    (primitive/load path)))

(define require
  (lambda (path)
    (let ((hist *load-history*))
      (while (and hist
                  (not (= path (car hist))))
        (set hist (cdr hist)))
      (if (not hist)
          (load path)))))

(require "source/list-min.l")

(define assq
  (lambda (object list)
    (let ((result ()))
      (while (pair? list)
        (if (= object (caar list))
            (let ()
              (set result (car list))
              (set list ())))
        (set list (cdr list)))
      result)))

;; TODO merge with the one in eval.l into list-min.l
(define concat-list
  (lambda (x y)
    (if (pair? x)
        (cons (car x) (concat-list (cdr x) y))
      y)))

(define qq-concat-list	'concat-list)
(define qq-cons		'cons)

;; NOTE quasituote is broken with multi-level quasiquotes. see https://github.com/fare/fare-quasiquote
(define quasiquote
  (form
    (let (qq-list qq-element qq-object)
      (set qq-list (lambda (l)
                     (if (pair? l)
                         (let ((obj (car l)))
                           (if (and (pair? obj)
                                    (= (car obj) 'unquote-splicing))
                               (if (cdr l)
                                   (list qq-concat-list (cadr obj) (qq-list (cdr l)))
                                 (cadr obj))
                             (if (and (= 'unquote obj)
                                      (pair? (cdr l))
                                      (not (cddr l)))
                                 (cadr l)
                               ;; in the bootstrap process we want to be able to directly reference the
                               ;; cons primitive-function (as opposed to the 'CONS symbol) so that our
                               ;; expansion will not depend on the environment of the module that is using us.
                               ;; this is relevant in the bootstrap process when the *target-module* gets
                               ;; filled with definitions and it redefines e.g. the CONS evaluator
                               ;; primitive with the lowlevel implementation that is going to be
                               ;; level-shifted and become the CONS primitive when bootstrapped.
                               ;; same applies to CAR below.
                               (list qq-cons (qq-object obj) (qq-list (cdr l))))))
                       (list 'quote l))))
      (set qq-element (lambda (l)
                        (let ((head (car l)))
                          (if (= head 'unquote)
                              (cadr l)
                            (qq-list l)))))
      (set qq-object (lambda (object)
                       (if (pair? object)
                           (qq-element object)
                         (list 'quote object))))
      (lambda (env expr)
        (qq-object expr)))))

(define define-form (form (lambda (env name args . body)
                            `(define ,name (form (lambda (*env* ,@args) ,@body))))))

(define-form define-symbol-form (name replacement)
  ;; NOTE if we didn't instantiate the FORM with an eval in the body
  ;; of this macro, then in the bootstrap environment it would resolve
  ;; to the target implementation of FORM, which is not what we want.
  (let ((replacement (eval replacement *env*)))
    `(define ,name ,(form () (lambda _ replacement)))))

(define-form define-constant (name value-form)
  `(define ,name (form () (lambda _ ',(eval value-form *env*)))))

(define-form define-function (name args . body)
  `(define ,name (lambda ,args ,@body)))

;; a trivial let* without destructuring. it will be redefined later in destructuring.l
;; with one that can also do destructuring.
(define-form let* (bindings . body)
  (if bindings
      `(let (,(car bindings)) (let* ,(cdr bindings) ,@body))
    `(let () ,@body)))

(define-form begin body
  `(let ()
     ,@body))

(define-form != (a b)
  `(not (= ,a ,b)))

(require "source/control-structures.l")

(define-symbol-form *globals* '(current-globals))

(define-form assert (test . args)
  (when (< 0 *safety*)
    (unless args
      (set args (list "assertion failed: " `(quote ,test))))
    `(or ,test (error ,@args))))

(define-form verbosity (level . body)
  `(when (<= ,level *verbosity*)
     ,@body))

(define-form safety (level . prog)
  (when (<= level *safety*)
    `(let () ,@prog)))

(define-constant false ()) ; just a convenience to facilitate code readability

(define-function compose (a b)
  (lambda args
    (b (apply a args))))

(require "source/list-basic.l")
(require "source/destructuring.l")
(require "source/iteration-min.l")

;;; structural equality

(define equal ()) ;; forward

(define-function equal-lists (a b)
  (and (equal (car a) (car b))
       (equal (cdr a) (cdr b))))

(define-function equal (a b)
  (or (= a b)
      (and (pair? a)
           (pair? b)
           (equal-lists a b))))

;;; math

(define-form incr (lval . options)	`(set ,lval (+ ,lval ,(or (car options) 1))))
(define-form decr (lval . options)	`(set ,lval (- ,lval ,(or (car options) 1))))

(define-function max (a . rest)	(list-do b rest (set a (if (> b a) b a))) a)
(define-function min (a . rest)	(list-do b rest (set a (if (< b a) b a))) a)
(define-function sum (a . rest)	(list-do b rest (incr a b)) a)
(define-function zero? (val) (= 0 val))

(require "source/sequences-basic.l")

;;; configuration

(define-form feature (name)
  ;; TODO make this nicer/simpler
  (let ((feature-name (concat-symbol 'feature/ name)))
    `(when (defined? ',feature-name) (eval ',feature-name))))

(define-form set-feature (name value-form)
  (let ((var-name (concat-symbol 'feature/ name))
        (value (eval value-form *env*)))
    (assert (symbol? var-name))
    ;; this is effectively a DEFINE-SYMBOL-FORM
    `(environment-define *globals* ',var-name ,(form () (lambda _ value)))))

(define-form when-feature (feature . true-forms)
  `(when-at-expand (feature ,feature)
     ,@true-forms))

(define-form if-feature (feature true-form . false-forms)
  `(if-at-expand (feature ,feature)
       ,true-form
     ,@false-forms))

(set (feature profiler)			(when (defined? 'feature/profiler/build)
                                          (eval 'feature/profiler/build)))
(set (feature profiler/cumulative)	true) ; walk the stack and increment everyone found
(set (feature debug-info)		true)
(set (feature track-expr-names)		(or (feature debug-info) (feature profiler)))
(set (feature typecheck-slot-access)	(or (<= 3 *safety*)
                                            (and (<= 2 *safety*) (<= *optimised* 0))))
(set (feature debug-output)		(or () (<= 3 *safety*)))

(when-at-expand bootstrapping?
  ;; FIXME: this belongs in setup-target.l, next to the other target
  ;; parameters. It has to be defined earlier because source/types.l
  ;; gates <i64> on the target's word size.
  (define-constant target/cell-size/bits
    (eval-in-host '(case target/arch
                     (("x86_64" "aarch64")	64)
                     (("i686" "i386")	32)
                     (else			(error "unknown target/arch: "target/arch)))))
  (define-constant target/cell-size/bytes
    (eval-in-host '(case target/arch
                     (("x86_64" "aarch64")	8)
                     (("i686" "i386")	4)
                     (else			(error "unknown target/arch: "target/arch))))))

;; The previous stage predates the allocation vocabulary; the target's
;; constructors.l defines the real one. Keep the tree bootable until the
;; host is rebuilt from the cherry-picked cleanup.
(if (not (defined? 'allocate-object/heap))
    (eval '(define allocate-object/heap allocate)))

(require "source/types.l")

;; KLUDGE fake defunct slot accessors for source position to remain compatible
(define-function <pair>-source (x) ())
(define-function set-<pair>-source (x pos) pos)

(define-function global-variable? (var)
  (= 0 (<env>-level (<variable>-env var))))

(define-function self-evaluating-value? (x)
  (or (is <string> x)
      (is <long> x)))

(define-form define-expand (type args . body)   `(set (array-at *expanders*	,(<type>-id (eval type *env*))) (lambda ,args ,@body)))
(define-form define-encode (type args . body)   `(set (array-at *encoders*	,(<type>-id (eval type *env*))) (lambda ,args ,@body)))
(define-form define-eval   (type args . body)   `(set (array-at *evaluators*	,(<type>-id (eval type *env*))) (lambda ,args ,@body)))
(define-form define-apply  (type args . body)   `(set (array-at *applicators*	,(<type>-id (eval type *env*))) (lambda ,args ,@body)))

;;; local syntax

(define-function make-with-form (args-and-body)
  (when args-and-body
    `(lambda (*env* ,@(car args-and-body))
       ,@(cdr args-and-body))))

;; (with-forms
;;     ((fun1 ((arg1 arg2) . body))
;;      (var1 (() ((var-name) . body))))
;;   body)
(define-form with-forms (bindings . body)
  (let ((env (environment *env*)))
    (list-do binding bindings
      (let* ((name    (first  binding))
             (fun     (second binding))
             (var     (third  binding))
             ;; if we read/encode the value of FORM now, then our expansion will not depend on the
             ;; value of FORM in the current module. this is useful when bootstrapping.
             (exp     (list form (make-with-form fun) (make-with-form var))))
        (environment-define env name (eval exp *env*))))
    `(let ()
       ,@(map-with expand body env))))

(require "source/selector.l")
(require "source/printing.l")
(require "source/generic.l")
