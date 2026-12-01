;;; -*- mode: lisp; coding: us-ascii -*-
;;;
;;; Tests for the compiler backends.
;;;
;;; This file is compiled the same way as eval.l is compiled.
;;;

(eval-in-slave '(begin
                 (set (feature emit-with-object-headers) false)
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

(define uninitialized-global)
(define global42 42)
(define globaltmp)

(define-function sum-of-three (x y z) (+ (+ x y) z))

(define-function compile/bug/push-root/helper/1 (x)
  (let ((x x))
    (set x 99))
  x)

(define-function compile/bug/push-root/helper/2 (x)
  (let ((x (* 2 x)))
    (return x)))

(define-test compile/bug/push-root
    (+ (compile/bug/push-root/helper/1 2)
       (compile/bug/push-root/helper/2 20))
  42)

(define-test compile/call-of-closure
    ((lambda (a b)
       (+ a b)) 40 2)
  42)

(define-function compile/call-with-closure/helper (a fn1 fn2 b)
  (+ (fn1 10)
     (fn2 1)))

(define-test compile/call-with-closure
    (let ((foo 42))
      (+ foo 42)
      (compile/call-with-closure/helper 1000
                                        (lambda (x) (sum-of-three x -10 40))
                                        (lambda (x) (* 2 x))
                                        9999))
  42)

(define escaping/global1 10)
(define escaping/global2 10)

(define-test compile/escaping/1
    (let ((ptr 22))
      (+ escaping/global2 (+ escaping/global1 ptr)))
  42)

(define-test compile/if/1
    (if false 342 343)
  343)

(define-test compile/if/2
    (if true
        (if false
            242
          244)
      243)
  244)

(define-test compile/local-call/1
    (sum-of-three 10 30 2)
  42)

(define-test compile/local-call/2
    (let ((local sum-of-three))
      (local 10 30 2))
  42)

(define-test compile/local-call/3
    (let ((buf (platform/acquire-memory 16)))
      (set (cell-at buf 0) sum-of-three)
      ((cell-at buf 0) 10 30 2))
  42)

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

(when-at-expand (feature platform/libc)

  (define-test compile/foreign-function/1
      (libc/strcmp (C-string "bigyo") (C-string "bigyo"))
    0)

  (define-test compile/foreign-function/2
      (< 0 (libc/strcmp (C-string "foo") (C-string "bar")))
    true)

  (define-test compile/foreign-function/3
      (> 0 (libc/strcmp (C-string "bar") (C-string "foo")))
    true)

  (define-test compile/foreign-function/4
      (let* ((size	128)
             (buf	(platform/acquire-memory size)))
        (libc/snprintf buf size (C-string "foo%sbaz%ld") (C-string "bar") 42)
        (let ((res (= 0 (libc/strcmp (C-string "foobarbaz42") buf))))
          ;; (libc/free buf) ; could come from posix's mmap, so let's just not free it
          res))
    true)

  (define-test compile/set-char-at/1
      ;; NOTE if we just set-char-at on the constant, then LLVM optimizes it into oblivion without any notice
      (let* ((buf (libc/strdup (C-string "bogyo")))
             (value ?i))
        (set (char-at buf 1) value)
        (libc/strcmp buf (C-string "bigyo")))
    0)

  (define-test compile/set-char-at/2
      (let ((buf (libc/strdup (C-string "123"))))
        (set (char-at buf 0) ?x)
        (libc/strcmp buf (C-string "x23")))
    0)

  (define-test compile/set-char-at/3
      (let* ((buf (libc/strdup (C-string "123")))
             (ret (set (char-at buf 1) ?x)))
        ;; let's not rely on the evaluation order of the args until
        ;; there's a commitment in the compiler.
        (+ ret
           (libc/strcmp buf (C-string "1x3")))) ; should return 0 upon match
    ?x)
  )

;;; The compiled (cell) value model. Zeroed cells are the nil value:
;;; there is no tagged "number zero" in compiled code, a literal 0 and
;;; () are the same cell, and falsity is "the cell is 0".
;;; NOTE the interpreter's literal 0 is a tagged <long>, so NIL? says
;;; false there. That divergence is the compiler/interpreter gap; these
;;; tests pin the compiled side of it so a change cannot go unnoticed.
(define-test compile/nil/1 (if (nil? ()) 1 0)				1)
(define-test compile/nil/2 (if (nil? 0) 1 0)				1)
(define-test compile/nil/3 (if 0 1 0)					0)
(define-test compile/nil/4 (if (= 0 ()) 1 0)				1)
(define-test compile/nil/5 (if (= 0 (- 1 1)) 1 0)			1)

(define-test compile/load-store/1
    (let ((x 42))
      (set globaltmp x)
      globaltmp)
  42)

(define-test compile/address-of/1
    (let ((x 42))
      (cell-at (address-of x) 0))
  42)

;; The genesis holds the objects the builder creates: string literals,
;; their opaque <data> bodies, target-function objects, and the initial
;; symbol table (envs, arrays, symbols, exprs). These are the ids the
;; target's constructors stamp into the headers.
(define-constant +genesis/data-type-id+		(<type>-slave-id <data>))
(define-constant +genesis/string-type-id+	(<type>-slave-id <string>))
(define-constant +genesis/target-function-type-id+
  (<type>-slave-id <target-function>))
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
;; slot points at a <string> holding the bytes. No genesis while
;; evolving? and on llvm, hence the guard.
(when-at-expand (feature genesis)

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
    1))

;; The heap image holds pointers that the assembler bakes (ET_EXEC) or
;; the loader relocates (c-obj, standalone). Walk its chunk chain up to
;; the free chunk the image ends with: every link must stay inside the
;; image, and every chunk must have one of the types the builder emits.
;; A zero first link means the image carries no genesis content (the
;; LLVM backend's heap is a zeroed global, stage-0 emits the seed).
(define-test compile/genesis/1
    (let* ((first	(address-of-location 'heap-image-start))
           (static-end	(address-of-location 'static-space-end))
           (empty?	(= 0 (cell-at first 0)))
           (chunk	first)
           (count	0)
           (ok		true))
      (while (and ok (if empty? false (< count 1000))
                  (if (= chunk static-end) false true))
        (let ((next	(cell-at chunk 0))
              (type	(cell-at chunk 3)))
          (if (and (< chunk static-end)
                   (< next (+ static-end 1))
                   (or (= type +genesis/data-type-id+)
                       (= type +genesis/string-type-id+)
                       (= type +genesis/target-function-type-id+)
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
      (if empty?
          true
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

(define-test compile/address-of/2
    (let ((x 42))
      (set (cell-at (address-of x) 0) 43)
      x)
  43)

(define-test compile/address-of/3
    (cell-at (address-of global42) 0)
  42)

(define-function compile/address-of/4/helper (arg)
  (cell-at (address-of arg) 0))

(define-test compile/address-of/4
    (compile/address-of/4/helper 142)
  142)

(define-test compile/and/1
    (and)
  true)

(define-test compile/and/2
    (and 42 43)
  43)

(define-test compile/and/3
    (and 42 () 43)
  ())

(define-test compile/and/4
    (let ((y 0))
      (and 999
           (< 3 (set y 4))
           (< 4 (set y 5))
           (< 6 (set y 6))
           (< 7 (set y 7)))
      y)
  6)

(define-test compile/or/1
    (or)
  false)

(define-test compile/or/2
    (or () 42 43)
  42)

(define-test compile/or/3
    (or () () 42 43)
  42)

(define-test compile/or/4
    (let ((y 0))
      (or ()
          (< 4 (set y 3))
          (< 5 (set y 4))
          (< 7 (set y 8))
          (< 1 (set y 2)))
      y)
  8)

(define-test compile/let/1
    (let ((y 0))
      (set y 3)
      y)
  3)

(define-function min (a b)
  (if (> a b) b a))

(let ()
  (define-function compile/let/2-helper (a b count)
    (let* ((count (- count 1)))
      count)))

(define-test compile/let/2
    (+ (compile/let/2-helper 1 1 41)
       (compile/let/2-helper 1 1 3))
  42)

(define-test compile/let/constant-prop
    (let ((y (+ 2 3)
             40))
      ;; the compiler must not turn 40 into a literal, because let needs temp locations
      (+ y 2))
  42)

(when-at-expand (feature redefinable-functions-in-target)
  (define-function returns-42 ()
    (return 42))

  (define-function returns-43 ()
    (return 43))

  (define-function returner ()
    (return -1))

  (define-test compile/redefinable-functions-in-target/1
      (let ((result 0))
        (set returner returns-42)
        (set result (returner))
        (set returner returns-43)
        (+ result (returner)))
    85))

(define-test compile/while/1
    (let ((x 5)
          (sum 1))
      (while (and (> x 0)
                  sum)
        (set sum (+ sum x))
        (set x (- x 1)))
      sum)
  16)

;; this is supposed to signal a compile time error instead of compiling a call to nil...
;; (define-test compile/call/1
;;     (() 42)
;;   ())

(define-test compile/not/1
    (not ())
  true)

(define-test compile/not/2
    (not 42)
  false)

(define-test compile/neg/1
    (- 42)
  -42)

(define-test compile/neg/2
    (- 0)
  0)

(define-test compile/arithmetic/1
    (let ((x (+ 1 1)))
      (- (+ (/ (* (* x 2) 10) 20) 50) 10))
  42)

;; the compiled dialect is the oracle for the interpreted one: < is
;; signed, / truncates toward zero, and >> fills with the sign bit
(define-test compile/lt/negative
    (< -1 0)
  1)

(when-at-expand (= 64 target/cell-size/bits)
  (define-test compile/lt/sign-bit
      (< (arithmetic-shift 1 63) 0)
    1))

(when-at-expand (= 32 target/cell-size/bits)
  (define-test compile/lt/sign-bit
      (< (arithmetic-shift 1 31) 0)
    1))

(define-test compile/div/negative/1
    (/ -7 2)
  -3)

(define-test compile/div/negative/2
    (/ 7 -2)
  -3)

;;;
;;; AND
;;;

(define-test compile/bitwise-and/1
    (bitwise-and 0xef 0xf0)
  0xe0)

(define-test compile/bitwise-and/2
    (bitwise-and 0x12345678 0)
  0)

(define-test compile/bitwise-and/3
    (bitwise-and 0x12345678 -1)
  0x12345678)

(when-at-expand (= 64 target/cell-size/bits)
  (define-test compile/bitwise-and/4
      (let ((x 0x1122334455667788))
        (bitwise-and x 0xffffffff))
    0x55667788))

;;;
;;; OR
;;;

(define-test compile/bitwise-or/1
    (bitwise-or 0xe0 0x0f)
  0xef)

(define-test compile/bitwise-or/2
    (bitwise-or 0x12345678 0)
  0x12345678)

(define-test compile/bitwise-or/3
    (bitwise-or 0x12345678 -1)
  -1)

(when-at-expand (= 64 target/cell-size/bits)
  (define-test compile/bitwise-or/4
      (let ((x 0x1122334455667788))
        (bitwise-or x 0xffffffff))
    0x11223344ffffffff))

;;;
;;; XOR
;;;
(define-test compile/bitwise-xor/1
    (bitwise-xor 0xff 0xf0)
  0x0f)

(define-test compile/bitwise-xor/2
    (bitwise-xor 0x12345678 0)
  0x12345678)

(define-test compile/bitwise-xor/3
    (bitwise-xor 0x12345678 -1)
  -0x12345679)

(when-at-expand (= 64 target/cell-size/bits)
  (define-test compile/bitwise-xor/4
      (let ((x 0x1122334401010101))
        (bitwise-xor x 0xffffffff))
    0x11223344fefefefe))

;;;
;;; NOT
;;;

(define-test compile/bitwise-not/1
    (bitwise-not -1)
  0)

(define-test compile/bitwise-not/2
    (bitwise-not 0xffff)
  -0x10000)

(when-at-expand (= 64 target/cell-size/bits)
  (define-test compile/bitwise-not/2
      (bitwise-not 0xffffffff)
    -0x100000000))

(define-test compile/arithmetic-shift-left/1
    (arithmetic-shift 0x0f 4)
  0xf0)

(define-test compile/arithmetic-shift-left/2
    (arithmetic-shift 0xffffff0 1000)
  0)

(define-test compile/arithmetic-shift-right/1
    (arithmetic-shift 0x0f -2)
  0x3)

(define-test compile/arithmetic-shift-right/2
    (arithmetic-shift -8 -1)
  -4)

(define-test compile/arithmetic-shift-right/3
    (arithmetic-shift 0xffffff0 -1000)
  0)

(define-test compile/arithmetic-shift-right/4
    (arithmetic-shift -1 -10)
  -1)

(define-test compile/arithmetic-shift/literal/1
    (arithmetic-shift 0x0f 4)
  0xf0)

(define-test compile/arithmetic-shift/literal/2
    (arithmetic-shift 0xf0 -4)
  0x0f)

(define-test compile/arithmetic-shift/literal/3
    (arithmetic-shift 0x42 0)
  0x42)

(define-test compile/arithmetic-shift/local/1
    (let ((shift (+ 2 2)))
      (arithmetic-shift 0x0f shift))
  0xf0)

(define-test compile/arithmetic-shift/local/2
    (let ((shift (- 0 4)))
      (arithmetic-shift 0xf0 shift))
  0x0f)

(define-test compile/arithmetic-shift/local/3
    (let ((shift 0))
      (arithmetic-shift 0x42 shift))
  0x42)

(define-test compile/char-at/1
    (char-at (C-string "alma") 2)
  ?m)

(define-test compile/i32-at/1
    (let ((buf (platform/acquire-memory 16)))
      (set (i32-at buf 0) 0x12345678)
      (i32-at buf 0))
  0x12345678)

(define-test compile/i32-at/2
    ;; the top bit must not sign-extend
    (let ((buf (platform/acquire-memory 16)))
      (set (i32-at buf 0) 0x89abcdef)
      (i32-at buf 0))
  0x89abcdef)

(define-test compile/i32-at/3
    (let ((buf (platform/acquire-memory 16)))
      (set (i32-at buf 4) 0x0badf00d)
      (i32-at buf 4))
  0x0badf00d)

(define-test compile/i32-at/4
    ;; set-i32-at must write exactly 4 bytes, not clobber the neighbour
    (let ((buf (platform/acquire-memory 16)))
      (set (i32-at buf 0) 0x11111111)
      (set (i32-at buf 4) 0x22222222)
      (+ (i32-at buf 0) (i32-at buf 4)))
  (+ 0x11111111 0x22222222))

;; NOTE one must be careful with those 0x123 constants when <long> is tagged, i.e. smaller than the target's word size
;; NOTE a 32 bit eval cannot read 64 bit numbers, so we need to >> everything by 32 bits there
;; NOTE shifting right is signed
(define-test compile/cell-at/1
    (arithmetic-shift (cell-at (C-string "0123456789abcdefghijklmnopqrst") 0)
                   (- (- target/cell-size/bits 32)))
  (case target/cell-size/bits
    (32 (if target/little-endian? 0x33323130 0x30313233))
    ;; TODO add read-time eval for this? to avoid trying to read 64 bits on 32 builds...
    ;; (64
    ;;  (if target/little-endian? 0x3736353433323130 0x303132334353637))
    (64 (if target/little-endian? 0x37363534 0x3031323))))

(define-test compile/cell-at/2
    (arithmetic-shift (cell-at (C-string "0z0000x01z1111x12z2222x23z3333x3") 1)
                   (- (- target/cell-size/bits 32)))
  (case target/cell-size/bits
    (32 (if target/little-endian? 0x30783030 0x30307830))
    (64 (if target/little-endian? 0x31783131 0x317a3131))))

(when-at-expand (feature platform/libc)
  (define-test compile/set-cell-at/1
      (let* ((buf (libc/strdup (C-string "0123456789abcdefghijklmnopqrst")))
             (value 0x316b756b))        ; "1kuk"
        (set (cell-at buf 1) value)
        (libc/strcmp buf
                     (case target/cell-size/bits
                       (32 (if target/little-endian?
                               (C-string "0123kuk189abcdefghijklmnopqrst")
                             (C-string "01231kuk89abcdefghijklmnopqrst")))
                       ;; NOTE the lower 32 bits are zero, so they terminate the cstr
                       (64 (if target/little-endian?
                               (C-string "01234567kuk1")
                             (C-string "TODO fill me in"))))))
    0)

  (define-test compile/set-cell-at/2
      (let* ((buf (libc/strdup (C-string "0123456789abcdefghijklmnopqrst")))
             (value 0x316b756b)         ; "1kuk"
             (index 2))
        (set (cell-at buf index) value)
        (libc/strcmp buf
                     (case target/cell-size/bits
                       (32 (if target/little-endian?
                               (C-string "01234567kuk1cdefghijklmnopqrst")
                             (C-string "012345671kukcdefghijklmnopqrst")))
                       ;; NOTE the lower 32 bits are zero, so they terminate the cstr
                       (64 (if target/little-endian?
                               (C-string "0123456789abcdefkuk1")
                             (C-string "TODO fill me in"))))))
    0)
  )

(define-test compile/set-cell-at/return-value
    (let* ((buf (platform/acquire-memory 16))
           (value 999))
      (set (cell-at buf 0) value))
  999)

(define-test compile/set-cell-at/3
    (let* ((buf (platform/acquire-memory 16)))
      (set (cell-at buf 0) 9940)
      (set (cell-at buf 1) 2)
      (+ (cell-at buf 0)
         (cell-at buf 1)))
  9942)

(define-test compile/set-cell-at/4
    (let* ((place (platform/acquire-memory 16)))
      (set (cell-at place 0) 42))
  42)

(define-test compile/set-cell-at/5
    (let* ((place (platform/acquire-memory 16))
           (value 42))
      (set (cell-at place 0) value))
  42)

(define-test compile/set/bug/1
    (let ((argc 2))
      (< 0 (set argc (- argc 1))))
  true)

(define-test compile/set/bug/2
    (let ((argc 1))
      (< 0 (set argc (- argc 1))))
  false)

(define-function set-second-to-first (x y)
  (set x y)
  x)

(define-test compile/set/bug/3
    (set-second-to-first 33 99)
  99)

(define-function many-args10 (x1 x2 x3 x4 x5 x6 x7 x8 x9 x10)
  ;; TODO operators with 2+ arguments
  (+ (+ x1 x5) x10))

(define-function many-args10/return-last (x1 x2 x3 x4 x5 x6 x7 x8 x9 x10)
  x10)

(define-function many-args10/return-seventh (x1 x2 x3 x4 x5 x6 x7 x8 x9 x10)
  x7)

(define-function many-args16 (x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 x15 x16)
  ;; this call was overwriting our spilled params because the spill
  ;; locations were not part of the temp list (i.e. never
  ;; free-temp'd), so their fixup never happened.
  (many-args10 1 2 3 4 5 6 7 8 9 10)
  ;; TODO operators with 2+ arguments
  (+ (many-args10 1 2 3 4 5 6 7 8 9 10)
     (+ (+ x1 x10) x15)))

(define-test compile/arguments/0
    (many-args10/return-seventh 1 2 3 4 5 6 42 8 9 10)
  42)

(define-test compile/arguments/1
    (many-args10/return-last 1 2 3 4 5 6 7 8 9 42)
  42)

(define-test compile/arguments/bug/1
    (many-args16 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16)
  42)

;; this makes sure that i won't try again to directly store the
;; arguments into the ABI param registers, because there can be
;; expressions with any complexity for arguments, which can overwrite
;; the registers.
(define-test compile/arguments/bug/2
    (sum-of-three 10 (many-args10/return-last 1 2 3 4 5 6 7 8 9 20) 12)
  42)

;; this should error, explicitly noting that the lambda is capturing
;; cariables, which is currently not supported. (the LLVM IR type
;; system actually catched this bug when we used to miscompiled it.)
;; but the current compiler explicitly errors with the following:
;; "error: err, what!?  encountered a variable whose env is *below*
;; the compiler's lambda nesting level!? it's b.2+3"
;; (define-test compile/closures/1
;;     (let ((a 40)
;;           (b 0))
;;       (+ ((lambda (y)
;;             (set b 42)
;;             (+ a y))
;;           2)
;;          b))
;;   (* 2 42))

(begin-for-syntax
 (define-function string+length (str)
   (let ((len (string-length str)))
     (assert (< 0 len))
     `((string->C-string ,str) ,len))))

;;; TODO are we compiled for libc or linux platform? or both?

(when-at-expand (feature platform/linux)

(define-test compile/syscall/1
    (let ()
      ;; (eval-at-expand
      ;;  `(syscall linux/write 2 ,@(string+length "\n\t*** compile/syscall/1 is printing this to fd 2\n")))
      (let ((fd (syscall linux/SYS_openat linux/AT_FDCWD
                         (C-string "/dev/null")
                         linux/O_RDONLY)))
        (<= 0 fd)))
  true)

(define-test compile/syscall/2
    (let ((fd (syscall linux/SYS_openat linux/AT_FDCWD
                       (C-string "/tmp/_maru-test")
                       (bitwise-or linux/O_RDWR
                                   linux/O_CREAT)
                       420              ; "rw-r--r--"
                       )))
      (or (= 4 (eval-at-expand
                `(syscall linux/SYS_write fd ,@(string+length "1234"))))
          (failure "unexpected linux/write return code"))
      (or (= 2 (syscall linux/SYS_lseek fd 2 linux/SEEK_SET))
          (failure "unexpected linux/lseek return code"))
      (let ((buf 0))
        (or (= 1 (syscall linux/SYS_read fd (address-of buf) 1))
            (failure "unexpected linux/read return code"))
        (char-at (address-of buf) 0)))
  ?3)

(define-test compile/syscall/3
    (let ((fd (syscall linux/SYS_openat linux/AT_FDCWD
                       (C-string "/tmp/_maru-test")
                       (bitwise-or linux/O_RDWR
                                   linux/O_CREAT)
                       420              ; "rw-r--r--"
                       )))
      (eval-at-expand
       `(syscall linux/SYS_write fd ,@(string+length "1234")))
      (let ((char ?5))
        (syscall linux/SYS_write fd (address-of char) 1))
      (syscall linux/SYS_lseek fd 2 linux/SEEK_SET)
      (let ((buf 0)
            (char 0)
            (result 0))
        ;; read the char 3
        (syscall linux/SYS_read fd (address-of buf) 1)
        (set char (char-at (address-of buf) 0))
        (incr result (- char ?0))
        ;; read the char 5
        (syscall linux/SYS_lseek fd 4 linux/SEEK_SET)
        (syscall linux/SYS_read fd (address-of buf) 1)
        (set char (char-at (address-of buf) 0))
        (incr result (- char ?0))))
  (+ 3 5))

) ;; when-at-expand (feature platform/linux))

(define-function main (argc argv)
  (platform/diag-print "Printing test command line args:\n")
  (for (i 0 argc)
    (platform/diag-print "  "i" "(string (cell-at argv i))"\n"))

  (when uninitialized-global
    (failure "uninitialized-global is "uninitialized-global))
  (unless (= global42 42)
    (failure "global42 is "global42))

  ;; TODO stdout is a macro on darwin, therefore we wrap it in a
  ;; getter, therefore we can't set it as we did before
  ;; (set libc/stdout (posix/fdopen 0 "w")) ; to test the SET'ting of a <C-variable>

  (platform/diag-print (string term/FG-GREEN)"About to start running the compiled tests\n"(string term/RESET))
  (run-tests)
  (platform/diag-print (string term/FG-GREEN)"\nFinished running the compiled tests\n"(string term/RESET))

  *exit-code*)
