;;; -*- mode: lisp; coding: us-ascii -*-
;;;
;;; Genesis compiler tests. The raw tests live in compiler-tests.l.
;;;
;;; This file is compiled the same way as eval.l is compiled.
;;;

(eval-in-slave '(begin
                 (set (feature with-upper-realm) true)
                 (set (feature redefinable-functions-in-target) false)))
;;(eval-in-host  '(set *compiler-verbosity* 10))

(require "source/ansiterm.l")

(define *exit-code* 0)

(define-form failure format
  `(let ()
     (platform/diag-print ,(concat-strings term/BOLD term/FG-RED
                                           "\n\n*** FAILURE " term/RESET)
                          ,@format "\n")
     (set *exit-code* -1)))

;; we can't compile quoted lists yet, so define a dumber version of assert
(define-form assert (test . args)
  `(or ,test (failure ,@(or args (list "an assert failed")))))

(require "source/conversion-min.l")

(begin-for-syntax
 (define *tests* ()))

(define-form define-test (name form expected-value)
  (push *tests* name)
  (let ((name-as-string (symbol->string name)))
    `(define-function ,name ()
       (platform/diag-print ,(concat-strings name-as-string ", "))
       (let ((expected ,expected-value)
             (actual ,form))
         (if (not (= actual expected))
             ;; TODO ',form cannot be compiled yet
             (failure (string  ,name-as-string)", expected: "(long expected)", actual: "(long actual))))
       ())))

(define-form run-tests ()
  (let ((tests *tests*)
        (test)
        (forms ()))
    (while (set test (pop tests))
      (push forms '(platform/flush-streams))
      (push forms `(,test)))
    `(let ()
       ,@forms)))

;; The standalone emission (elf-emission-type=standalone) has no link
;; phase, so the platform's C glue (the maru_ wrappers of libc.c)
;; would end up as unresolved UND symbols that ld.so aborts on at
;; startup (GLOB_DAT relocs are processed eagerly). Redefine them here
;; with direct libc references, so the glue <C-function>s stay
;; unreferenced and never enter .dynsym.

(define-form standalone-emission? ()
  (eval-in-slave '(and (= "standalone" elf-emission-type)
                   ;; TODO this, but it's only defined while bootstrapping: (feature platform/libc)
                   (feature cffi))))

(when-at-expand (standalone-emission?)
  (define-C-function libc/fdopen		* fdopen (int *))
  (define-function libc/get_stdin ()		(libc/fdopen 0 (C-string "r")))
  (define-function libc/get_stdout ()		(libc/fdopen 1 (C-string "w")))
  (define-function libc/get_stderr ()		(libc/fdopen 2 (C-string "w")))
  (define-C-function libc/__errno_location	* __errno_location ())
  (define-function libc/get_errno ()		(cell-at (libc/__errno_location) 0))
  (define-C-function libc/chdir			int chdir (*))

  (define-C-function libc/getcwd		* getcwd (* size_t))

  (define-C-function libc/stat			int stat (* *))
  (define libc/file_modification_time
    (lambda (path)
      ;; struct stat's st_mtim.tv_sec lives at offset 80 on x86-64 and
      ;; aarch64; the wrapper's contract only needs a plausible mtime
      (let ((buf (libc/malloc 144)))
        (if (= 0 (libc/stat path buf))
            (cell-at buf 10)
          -1))))

  (define-test compile/foreign-direct-libc/1
      (let ((ret (libc/chdir (C-string "/"))))
        (and (= 0 ret)
             (= 0 (libc/strcmp (libc/getcwd (libc/malloc 128) 128)
                               (C-string "/")))))
    true))

(define uninitialized-global)
(define global42 42)

;; The genesis holds the objects the builder creates: string literals,
;; their opaque <data> bodies, <lower/function> objects, and the initial
;; symbol table (envs, arrays, symbols, exprs). These are the ids the
;; target's constructors stamp into the headers.
(define-constant +genesis/data-type-id+		(<type>-slave-id <data>))
(define-constant +genesis/string-type-id+	(<type>-slave-id <string>))
(define-constant +genesis/lower-function-type-id+
  (<type>-slave-id <lower/function>))
(define-constant +genesis/fixed-type-id+	(<type>-slave-id <fixed>))
(define-constant +genesis/env-type-id+		(<type>-slave-id <env>))
(define-constant +genesis/array-type-id+	(<type>-slave-id <array>))
(define-constant +genesis/oop-vector-type-id+	(<type>-slave-id <oop-vector>))
(define-constant +genesis/symbol-type-id+	(<type>-slave-id <symbol>))
(define-constant +genesis/expr-type-id+		(<type>-slave-id <expr>))
(define-constant +genesis/variable-type-id+	(<type>-slave-id <variable>))

;; The header size in bytes, canary slot included.
(define-constant +genesis/header-bytes+
  (* (if-at-expand (feature object-canary) 5 4) target/cell-size/bytes))

;; A quoted symbol names the interned <symbol> the genesis carries: the
;; same name is one object, a different name is another, and the name
;; slot points at a <string> holding the bytes.

(define global-symbol 'foo)

(define-test compile/quote/symbol/1
    (if (= 'foo 'foo) 1 0)
  1)

(define-test compile/quote/symbol/2
    (if (= 'foo 'bar) 1 0)
  0)

(define-test compile/quote/symbol/3
    (char-at (cell-at (cell-at 'foo 0) 1) 0)
  ?f)

(define-test compile/quote/symbol/4
    (cell-at (- 'foo +genesis/header-bytes+) 3)
  +genesis/symbol-type-id+)

(define-test compile/quote/symbol/5
    (if (= global-symbol 'foo) 1 0)
  1)

(define-test compile/boolean/canonical/1
    (= 1 1)
  true)

(define-test compile/boolean/canonical/2
    (< 1 2)
  true)

(define-test compile/boolean/canonical/3
    (not (= 1 2))
  true)

(define-test compile/boolean/canonical/4
    (and (= 1 1) (= 2 2))
  true)

(define-test compile/boolean/canonical/5
    (or false (= 1 1))
  true)

;; The heap image holds pointers that the assembler bakes (ET_EXEC) or
;; the loader relocates (c-obj, standalone). Walk its chunk chain up to
;; the free chunk the image ends with: every link must stay inside the
;; image, and every chunk must have one of the types the builder emits.
;; A zero first cell means the image carries no chunk chain at all.
(define-test compile/genesis/1
    (let* ((first	(address-of-location 'heap-image-start))
           (static-end	(address-of-location 'static-space-end))
           (empty?	(= 0 (cell-at first 0)))
           (chunk	first)
           (count	0)
           (ok		true))
      (while (and ok
                  (not empty?)
                  (< count 100000)
                  (not (= chunk static-end)))
        (let ((next	(cell-at chunk 0))
              (type	(cell-at chunk 3)))
          (if (and (< chunk static-end)
                   (< next (+ static-end 1))
                   (or (= type +genesis/data-type-id+)
                       (= type +genesis/string-type-id+)
                       (= type +genesis/lower-function-type-id+)
                       (= type +genesis/fixed-type-id+)
                       (= type +genesis/env-type-id+)
                       (= type +genesis/array-type-id+)
                       (= type +genesis/oop-vector-type-id+)
                       (= type +genesis/symbol-type-id+)
                       (= type +genesis/expr-type-id+)
                       (= type +genesis/variable-type-id+)))
              (let ()
                (incr count)
                (set chunk next))
            (set ok false))))
      (or empty?
          (and ok
               (< 0 count)
               (= chunk static-end)
               ;; the first chunk is the root vector: <data>, used and
               ;; opaque, one word per root (the builder starts with 32)
               (= +genesis/data-type-id+ (cell-at first 3))
               (= 3 (cell-at first 2))
               (= (* 32 target/cell-size/bytes) (cell-at first 1))
               ;; the trailing free chunk closes the ring and its payload
               ;; reaches heap-image-end
               (= first (cell-at static-end 0))
               (= 0 (cell-at static-end 2))
               (< 0 (cell-at static-end 1))
               (= (address-of-location 'heap-image-end)
                  (+ static-end
                     (+ +genesis/header-bytes+ (cell-at static-end 1)))))))
  true)

(define-function main (argc argv)
  ;; NOTE no (string ...) around a symbol here: this program is compiled
  ;; without eval.l, so %string->C-string is not linked in.
  (platform/diag-print "Printing test command line args:\n")
  (for (i 0 argc)
    (platform/diag-print "  arg "i": "
                         ;; TODO there's no simple way to print a C-string
                         ;; (string (cell-at argv i))
                         "\n"))

  (when uninitialized-global
    (failure "uninitialized-global is "uninitialized-global))
  (unless (= global42 42)
    (failure "global42 is "global42))

  ;; TODO stdout is a macro on darwin, therefore we wrap it in a
  ;; getter, therefore we can't set it as we did before
  ;; (set libc/stdout (posix/fdopen 0 "w")) ; to test the SET'ting of a <C-variable>

  (platform/diag-print "About to start running the compiled tests\n")
  (run-tests)
  (platform/diag-print "\nFinished running the compiled tests\n")

  *exit-code*)
