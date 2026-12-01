;;; -*- mode: lisp; coding: us-ascii -*-

(require "source/conversion-min.l")

;; NOTE: not all of them are in this file.

(define-vm-function (define () fixed) ((variable <variable>) value-form)
  (let ((value (eval value-form -ctx-)))
    (set (<variable>-value variable) value)
    ;; maybe set the <expr>'s name slot
    (when-at-expand (feature track-expr-names)
      (let ((tmp value))
        (when (is <form> tmp)
          (set tmp (<form>-function tmp)))
        (when (and (is <expr> tmp)
                   (not (<expr>-name tmp)))
          (set (<expr>-name tmp) (<variable>-name variable)))))
    value))

;; TODO ideally, but it needs a gc/let*:(define-vm-function (eval ()) (form (env <env> (environment *globals* 1 0)))
(define-vm-function (eval ()) _
  (let ((env (if (cdr -args-) ; let's fail early when called with nil env
                 (cadr -args-)
               *globals*)))
    (let ((toplevel-env?	(= 0 (unbox <long> (<env>-level env))))
          (prev-globals	*globals*)
          result)
      (when toplevel-env?
        (set-current-globals env))
      (set result (gc/let* ((child-env (environment env 1 0)))
                    ;; TODO resolve this naming anomaly somehow
                    (expand-encode-eval* (car -args-) child-env)))
      (when toplevel-env?
        (set-current-globals prev-globals))
      result)))

(define-vm-function (lambda () fixed) ((env <env>) parameters . body)
  (assert (or (not parameters) (is <variable> parameters) (pair? parameters)) "lambda vm-function: parameters is of wrong type: " parameters)
  (expr parameters body env -ctx-))

(define-vm-function (let () fixed) (env bindings . body)
  (let ((locals (<context>-bindings -ctx-)))
    (gc/let* (tmp)
      (list-do binding bindings
        (when (pair? binding)
          (let ((var  (get/head binding))
                (prog (get/tail binding)))
            (debug-print "let vm-function is initializing var "var" in context "-ctx-)
            (set tmp ())
            (while (pair? prog)
              (set tmp (eval (get/head prog) -ctx-))
              (set prog (get/tail prog)))
            (debug-print "let vm-function is setting var "var" to value "tmp" in context "-ctx-)
            (set (array-at locals (unbox <long> (<variable>-index var))) tmp))))
      (set tmp ())
      (list-do exp body
        (set tmp (eval exp -ctx-)))
      tmp)))

(define-vm-function (set () fixed) ((var <variable>) value-form)
  (debug-print "SET "var" = "value-form" IN "-ctx-)
  (gc/let* ((value (eval value-form -ctx-)))
    (if (global-variable? var)
        (set (<variable>-value var) value)
      (let ((delta (- (unbox <long> (<env>-level (<context>-env -ctx-)))
                  (unbox <long> (<env>-level (<variable>-env var))))))
        (debug-print "set vm-function is writing local var "var" with delta "(box <long> delta))
        (while (< 0 delta)
          (set -ctx- (<context>-home -ctx-))
          (decr delta))
        (let ((index (unbox <long> (<variable>-index var))))
          (debug-print "set vm-function is setting local var in context "-ctx-" at index "(box <long> index)", to value "value)
          (set (array-at (<context>-bindings -ctx-) index) value))))))

(define-vm-function (while () fixed) _
  (let ((test	(car -args-))
        (prog	-args-))
    (while (eval test -ctx-)
      (let ((body prog))
        (while (pair? (set body (cdr body)))
          (eval (get/head body) -ctx-))))))

(define-vm-function (if () fixed) (test then . else)
  (if (eval test -ctx-)
      (eval then -ctx-)
    (let ((ans ()))
      (while (pair? else)
        (set ans (eval (get/head else) -ctx-))
        (set else (cdr else)))
      ans)))

(define-vm-function (or () fixed) _
  (let ((ans ()))
    (while (pair? -args-)
      (and (set ans (eval (get/head -args-) -ctx-))
           (return ans))
      (set -args- (get/tail -args-)))))

(define-vm-function (and () fixed) _
  (let ((ans symbol/true))
    (while (pair? -args-)
      (or (set ans (eval (get/head -args-) -ctx-))
          (return ()))
      (set -args- (get/tail -args-)))
    ans))

(define-vm-function (quote () fixed) (thing)
  thing)

(define-vm-function (not ()) (thing)
  (if thing () symbol/true))

;;;
;;; boxed words
;;;
;;; <i32> and <i64> are one host cell.  The 64-bit host is the only
;;; supported genesis host; the two-cell <i64> is not backported.
;;; The helpers use the lower-realm raw operators.

(define-function %i32-mask () (- (bitwise-shift 1 32) 1))

(define-function %long->i32 (x)
  (box <i32> (bitwise-and (unbox <long> x) (%i32-mask))))

(define-function %long->i64 (x)
  (box <i64> (unbox <long> x)))

(define-function %i32-sign-extend (raw)
  (bitwise-shift (bitwise-shift raw 32) -32))

(define-function %i32->i64 (x)
  (box <i64> (%i32-sign-extend (unbox <i32> x))))

(define-function %numeric? (x)
  (or (is <long> x) (is <i32> x) (is <i64> x)))

(define-function %to-i32 (x)
  (cond
    ((is <i32> x) x)
    ((is <long> x) (%long->i32 x))
    (else (error "%to-i32: not a number: " x))))

(define-function %to-i64 (x)
  (cond
    ((is <i64> x) x)
    ((is <i32> x) (%i32->i64 x))
    ((is <long> x) (%long->i64 x))
    (else (error "%to-i64: not a number: " x))))

(define-vm-function (make-i32 ()) ((value <long>))
  (%long->i32 value))

(define-vm-function (make-i64 ()) ((lo <long>) (hi <long> 0))
  (box <i64> (bitwise-or lo (bitwise-shift hi 32))))

;;; <i32>

(define-function %i32-add (a b)
  (box <i32> (bitwise-and (+ (unbox <i32> a) (unbox <i32> b))
                          (%i32-mask))))

(define-function %i32-sub (a b)
  (box <i32> (bitwise-and (- (unbox <i32> a) (unbox <i32> b))
                          (%i32-mask))))

(define-function %i32-mul (a b)
  (box <i32> (bitwise-and (* (unbox <i32> a) (unbox <i32> b))
                          (%i32-mask))))

(define-function %i32-div (a b)
  (box <i32> (/ (%i32-sign-extend (unbox <i32> a))
                (%i32-sign-extend (unbox <i32> b)))))

(define-function %i32-and (a b)
  (box <i32> (bitwise-and (unbox <i32> a) (unbox <i32> b))))

(define-function %i32-or (a b)
  (box <i32> (bitwise-or (unbox <i32> a) (unbox <i32> b))))

(define-function %i32-xor (a b)
  (box <i32> (bitwise-xor (unbox <i32> a) (unbox <i32> b))))

(define-function %i32-not (a)
  (box <i32> (bitwise-and (bitwise-not (unbox <i32> a))
                          (%i32-mask))))

(define-function %i32-= (a b)
  (= (unbox <i32> a) (unbox <i32> b)))

(define-function %i32-< (a b)
  (< (%i32-sign-extend (unbox <i32> a))
     (%i32-sign-extend (unbox <i32> b))))

;;; <i64>

(define-function %i64-add (a b)
  (box <i64> (+ (unbox <i64> a) (unbox <i64> b))))

(define-function %i64-sub (a b)
  (box <i64> (- (unbox <i64> a) (unbox <i64> b))))

(define-function %i64-mul (a b)
  (box <i64> (* (unbox <i64> a) (unbox <i64> b))))

(define-function %i64-div (a b)
  (box <i64> (/ (unbox <i64> a) (unbox <i64> b))))

(define-function %i64-and (a b)
  (box <i64> (bitwise-and (unbox <i64> a) (unbox <i64> b))))

(define-function %i64-or (a b)
  (box <i64> (bitwise-or (unbox <i64> a) (unbox <i64> b))))

(define-function %i64-xor (a b)
  (box <i64> (bitwise-xor (unbox <i64> a) (unbox <i64> b))))

(define-function %i64-not (a)
  (box <i64> (bitwise-not (unbox <i64> a))))

(define-function %i64-= (a b)
  (= (unbox <i64> a) (unbox <i64> b)))

(define-function %i64-< (a b)
  (< (unbox <i64> a) (unbox <i64> b)))

;;; shifts

(define-function %i32-arithmetic-shift (x n)
  (let ((raw (unbox <i32> x)))
    (if (< n 0)
        (let ((m (- n)))
          (if (<= 32 m)
              (box <i32> (if (< raw 0) -1 0))
            (box <i32> (bitwise-shift (%i32-sign-extend raw) (- m)))))
      (if (<= 32 n)
          (box <i32> 0)
        (box <i32> (bitwise-shift raw n))))))

(define-function %i64-arithmetic-shift (x n)
  (let ((raw (unbox <i64> x)))
    (if (< n 0)
        (let ((m (- n)))
          (if (<= 64 m)
              (box <i64> (if (< raw 0) -1 0))
            (box <i64> (bitwise-shift raw (- m)))))
      (if (<= 64 n)
          (box <i64> 0)
        (box <i64> (bitwise-shift raw n))))))

;;; dispatch

(define-function %add (a b)
  (cond
    ((is <i64> a) (%i64-add a (%to-i64 b)))
    ((is <i64> b) (%i64-add (%to-i64 a) b))
    ((is <i32> a) (%i32-add a (%to-i32 b)))
    ((is <i32> b) (%i32-add (%to-i32 a) b))
    (else (box <long> (+ (unbox <long> a) (unbox <long> b))))))

(define-function %sub (a b)
  (cond
    ((is <i64> a) (%i64-sub a (%to-i64 b)))
    ((is <i64> b) (%i64-sub (%to-i64 a) b))
    ((is <i32> a) (%i32-sub a (%to-i32 b)))
    ((is <i32> b) (%i32-sub (%to-i32 a) b))
    (else (box <long> (- (unbox <long> a) (unbox <long> b))))))

(define-function %mul (a b)
  (cond
    ((is <i64> a) (%i64-mul a (%to-i64 b)))
    ((is <i64> b) (%i64-mul (%to-i64 a) b))
    ((is <i32> a) (%i32-mul a (%to-i32 b)))
    ((is <i32> b) (%i32-mul (%to-i32 a) b))
    (else (box <long> (* (unbox <long> a) (unbox <long> b))))))

(define-function %div (a b)
  (cond
    ((is <i64> a) (%i64-div a (%to-i64 b)))
    ((is <i64> b) (%i64-div (%to-i64 a) b))
    ((is <i32> a) (%i32-div a (%to-i32 b)))
    ((is <i32> b) (%i32-div (%to-i32 a) b))
    (else (box <long> (/ (unbox <long> a) (unbox <long> b))))))

(define-function %lt (a b)
  (cond
    ((is <i64> a) (%i64-< a (%to-i64 b)))
    ((is <i64> b) (%i64-< (%to-i64 a) b))
    ((is <i32> a) (%i32-< a (%to-i32 b)))
    ((is <i32> b) (%i32-< (%to-i32 a) b))
    (else (< (unbox <long> a) (unbox <long> b)))))

(define-function %eq (a b)
  (cond
    ((is <i64> a) (%i64-= a (%to-i64 b)))
    ((is <i64> b) (%i64-= (%to-i64 a) b))
    ((is <i32> a) (%i32-= a (%to-i32 b)))
    ((is <i32> b) (%i32-= (%to-i32 a) b))
    ((and (is <long> a) (is <long> b)) (= (unbox <long> a) (unbox <long> b)))
    (else ())))

(define-function %le (a b) (or (%lt a b) (%eq a b)))
(define-function %gt (a b) (%lt b a))
(define-function %ge (a b) (%le b a))

(define-function %bitand (a b)
  (cond
    ((is <i64> a) (%i64-and a (%to-i64 b)))
    ((is <i64> b) (%i64-and (%to-i64 a) b))
    ((is <i32> a) (%i32-and a (%to-i32 b)))
    ((is <i32> b) (%i32-and (%to-i32 a) b))
    (else (box <long> (bitwise-and (unbox <long> a) (unbox <long> b))))))

(define-function %bitor (a b)
  (cond
    ((is <i64> a) (%i64-or a (%to-i64 b)))
    ((is <i64> b) (%i64-or (%to-i64 a) b))
    ((is <i32> a) (%i32-or a (%to-i32 b)))
    ((is <i32> b) (%i32-or (%to-i32 a) b))
    (else (box <long> (bitwise-or (unbox <long> a) (unbox <long> b))))))

(define-function %bitxor (a b)
  (cond
    ((is <i64> a) (%i64-xor a (%to-i64 b)))
    ((is <i64> b) (%i64-xor (%to-i64 a) b))
    ((is <i32> a) (%i32-xor a (%to-i32 b)))
    ((is <i32> b) (%i32-xor (%to-i32 a) b))
    (else (box <long> (bitwise-xor (unbox <long> a) (unbox <long> b))))))

(define-vm-function (- ()) _
  (cond
    ((and -args- (pair? (get/tail -args-)))
     (let ((value (pop -args-)))
       (while -args-
         (set value (%sub value (pop -args-))))
       value))
    (-args- (%sub (box <long> 0) (pop -args-)))
    (else (box <long> 0))))

(define-vm-function (+ ()) _
  (let ((value (box <long> 0)))
    (while -args-
      (set value (%add value (pop -args-))))
    value))

(define-vm-function (/ ()) _
  (if -args-
      (let ((value (pop -args-)))
        (while -args-
          (set value (%div value (pop -args-))))
        value)
    (error "operator '/' needs at least one argument")))

(define-vm-function (* ()) _
  (let ((value (box <long> 1)))
    (while -args-
      (set value (%mul value (pop -args-))))
    value))

(define-form define-bitwise-operator (op helper)
  `(define-vm-function (,op ()) _
     (or -args- (error ,(concat-strings "operator '"(symbol->string op)"': called with zero arguments")))
     (let ((value (pop -args-)))
       (while -args-
         (set value (,helper value (pop -args-))))
       value)))

(define-bitwise-operator bitwise-and %bitand)
(define-bitwise-operator bitwise-or %bitor)
(define-bitwise-operator bitwise-xor %bitxor)

(define-vm-function (bitwise-not ()) _
  (or -args- (error "operator 'bitwise-not': called with zero arguments"))
  (let ((value (pop -args-)))
    (cond
      ((is <i64> value) (%i64-not value))
      ((is <i32> value) (%i32-not value))
      (else (box <long> (bitwise-not (unbox <long> value)))))))

(define-vm-function (bitwise-shift ()) ((value _) (shift <long>))
  (cond
    ((is <i64> value) (%i64-arithmetic-shift value shift))
    ((is <i32> value) (%i32-arithmetic-shift value shift))
    (else (box <long> (bitwise-shift (unbox <long> value) shift)))))

(define-form define-relation (op helper)
  `(define-vm-function (,op ()) _
     (unless -args-
       (return symbol/true))
     (let ((current (pop -args-))
           next)
       (while -args-
         (let ((next (pop -args-)))
           (unless (,helper current next)
             (return false))
           (set current next)))
       symbol/true)))

(define-relation < %lt)
(define-relation <= %le)
(define-relation >= %ge)
(define-relation > %gt)

(define-vm-function (= ()) _
  (let* ((lhs  (get/head -args-))
         (rhs  (get/head (get/tail -args-))))
    (cond
      ((is <i64> lhs) (if (and (%numeric? rhs) (%i64-= lhs (%to-i64 rhs))) symbol/true ()))
      ((is <i64> rhs) (if (and (%numeric? lhs) (%i64-= (%to-i64 lhs) rhs)) symbol/true ()))
      ((is <i32> lhs) (if (and (%numeric? rhs) (%i32-= lhs (%to-i32 rhs))) symbol/true ()))
      ((is <i32> rhs) (if (and (%numeric? lhs) (%i32-= (%to-i32 lhs) rhs)) symbol/true ()))
      ((is <long> lhs) (if (and (long? rhs) (= (unbox <long> lhs) (unbox <long> rhs))) symbol/true ()))
      ((is <string> lhs) (if (and (string? rhs) (= 0 (string-compare lhs rhs))) symbol/true ()))
      ((is <cell> lhs) (if (and (is <cell> rhs) (= (unbox <cell> lhs) (unbox <cell> rhs))) symbol/true ()))
      (else (if (= lhs rhs) symbol/true ())))))

(define-vm-function (exit ()) ((exit-code <long> 0))
  (when-at-expand (feature profiler)
    (profiler/disable))
  (platform/flush-streams)
  (platform/halt exit-code))

(define-vm-function (warn ()) _
  (list-do arg -args-
    (do-print *error-output* arg false))
  (platform/flush-streams))

(define-vm-function (type-of ())	(thing) (box <long> (type-of thing)))
(define-vm-function (string? ())	(thing) (and (string? thing) symbol/true))
(define-vm-function (symbol? ())	(thing) (and (symbol? thing) symbol/true))
(define-vm-function (pair?   ())	(thing) (and (pair?   thing) symbol/true))
(define-vm-function (array?  ())	(thing)	(and (array?  thing) symbol/true))

(define-vm-function set-car ((pair <pair>) value)
  (set (<pair>-head pair) value))

(define-vm-function set-cdr ((pair <pair>) value)
  (set (<pair>-tail pair) value))

;; TODO change this to a with-forms with-range-check, and
;; then implement the setter so that it unboxes <cell> values.
;; probably the getter should also box its return value into it.
;; FIXME is this oop-at or a raw cell-at? rename/cleanup
(with-forms
    ((with-bounds-checking
         (body
          `(begin
            (safety 2 (let ((header (gc/header-of base)))
                        (assert (and (gc/valid-header-canary? header)
                                     (<= 0 cellindex)
                                     (<= (words-to-bytes (+ 1 cellindex)) (<header>-size header)))
                                "[set-]oop-at: trying to access beyond the gc chunk boundaries")
                        (assert (not (bitwise-and (<header>-flags header) <header>-flags/opaque))
                                "[set-]oop-at: trying to access an opaque object")))
            ,@body))))

  (define-vm-function (oop-at ()) (base (cellindex <long>))
    (with-bounds-checking
      (oop-at base cellindex)))

  (define-vm-function (set-oop-at ()) (base (cellindex <long>) value)
    (with-bounds-checking
      (set (oop-at base cellindex) value))))

(define-vm-function cell->long ((value <cell>))
  ;; this is potentially a lossy conversion, depending on the chosen
  ;; representation of <long>. when <long> is a tagged immediate, then
  ;; this loses some bits of precision from the high end, typically
  ;; just one bit, though.
  (box <long> value))

(define-vm-function long->cell ((value <long>))
  (box <cell> value))

;; Conversions for the genesis builder's raw target cells.  A <cell> is
;; a distinct type on this host, so the accessors return <cell> rather
;; than <i32>: genesis/cell->host passes the result to cell->long.
(define-function %i32-sign-extend (value)
  (bitwise-shift (bitwise-shift value 32) -32))

(define-vm-function (<i64>-lo ()) ((value <i64>))
  (box <cell> (unbox <i64> value)))

(define-vm-function (<i64>-hi ()) ((value <i64>))
  (error "<i64>-hi: a 64-bit host has no high half"))

(define-vm-function (i32->i64 ()) ((value <i32>))
  (box <cell> (%i32-sign-extend (unbox <i32> value))))

;; (define-vm-function (copy-oops ()) (from to (wordcount <long>))
;;   (error "copy-oops: who called me in interpreted code?! TODO i need proper bounds checking added.")
;;   (copy-oops from to wordcount))

(define-vm-function (array-length ()) ((arg <array>))
  (<array>-size arg))

(define-vm-function (string-length ()) ((arg <string>))
  (<string>-size arg))

(define-vm-function (string-compare ()) ((s1 <string>) (s2 <string>)))

(define-vm-function (array-at ()) ((array <array>) (index <long>))
  (array-at array index))

(define-vm-function (string-at ()) ((string <string>) (index <long>))
  (box <long> (string-at string index)))

;; adding [set-]char-at to the evaluator makes it source-level compatible with the level-shifted code, and with that enables us to load files like buffer.l into both worlds
(define-vm-function (char-at ()) ((string <string>) (index <long>))
  (box <long> (string-at string index)))

(define-vm-function (set-array-at ()) ((array <array>) (index <long>) value)
  (set-array-at array index value))

(define-vm-function (set-string-at ()) ((string <string>) (index <long>) (value <long>))
  ;; NOTE set-string-at happily extends the string with a gap of zeores, so
  ;; we also assert here that idx is out of bounds at most by +1.
  (safety 2 (assert (<= index (string-length string))))
  (set-string-at string index value)
  (box <long> value))

(define-vm-function (set-char-at ()) ((string <string>) (index <long>) (value <long>))
  ;; NOTE set-string-at happily extends the string with a gap of zeores, so
  ;; we also assert here that idx is out of bounds at most by +1.
  (safety 2 (assert (<= index (string-length string))))
  (safety 2 (assert (and (<= value 256) (<= 0 value)) "set-char-at: value is out of range: "(box <long> value)))
  (set-string-at string index value)
  (box <long> value))

(define-vm-function (array-insert ()) ((array <array>) (index <long>) value))

(define-vm-function (string-insert ()) ((string <string>) (index <long>) (value <long>))
  (safety 2 (assert (and (<= value 256) (<= 0 value)) "string-insert: value is out of range: "(box <long> value)))
  (string-insert string index value)
  (box <long> value))

(define-vm-function (array-append ()) ((array <array>) value))

(define-vm-function (string-append ()) ((string <string>) (value <long>))
  (safety 2 (assert (and (<= value 255) (<= 0 value)) "string-append: value is out of range: "(box <long> value)))
  (box <long> (string-append string value)))

(define-vm-function number->string ((num <long>) (radix <long> 10))
  (long->string* num radix))

(define-vm-function integer->string ((num <long>) (radix <long> 10))
  (long->string* num radix))

(define-vm-function string->number ((str <string>) (radix <long> 10))
  (let ((res (string->long* str radix)))
    (when (= res +end+)
      (error "string->number: failed for "str))
    (box <long> res)))

(define-vm-function string->integer ((str <string>) (radix <long> 10))
  (let ((res (string->long* str radix)))
    (when (= res +end+)
      (error "string->integer: failed for "str))
    (box <long> res)))

;; TODO delme; instead somehow export $put-all as a selector into the upper
(define-vm-function lower/$put-all (stream thing)
  ($put-all stream thing))

(define-vm-function pointer->target-function (ptr)
  (make <target-function>
    (program-code ptr)))

(when-at-expand (= +architecture+ 'IA-32)
  (define-vm-function call-IA-32-machine-code (fn)
    (debug-print "call-IA-32-machine-code will call "fn)
    (assert (is <target-function> fn) "call-IA-32-machine-code: cannot call object of type "(type-of fn)", printing as "fn)
    (let ((result (box <long> (fn))))
      (debug-print "call-IA-32-machine-code got back the control from "fn)
      result)))

(when-at-expand (= +architecture+ 'x86-64)
  (define-vm-function call-x86-64-machine-code (fn)
    (debug-print "call-x86-64-machine-code will call "fn)
    (assert (is <target-function> fn) "call-x86-64-machine-code: cannot call object of type "(type-of fn)", printing as "fn)
    (let ((result (box <long> (fn))))
      (debug-print "call-x86-64-machine-code got back the control from "fn)
      result)))

(when-at-expand (feature debug-output)
  (define-vm-function enable-debug-output	() (set *debug-output-enabled?* true))
  (define-vm-function disable-debug-output	() (set *debug-output-enabled?* false)))

;; FIXME WHEN-AT-EXPAND body loses toplevelness, so it must be outside of it
(define-form with-open-pipe (args . body)
  (let ((read-fd-name  (pop args))
        (write-fd-name (pop args)))
    `(let ((__pipe-val__ 0)
           ,read-fd-name
           ,write-fd-name)
       (posix/pipe (address-of __pipe-val__))
       (set ,read-fd-name  (bitwise-and   __pipe-val__ 0xFFFFFFFF))
       (set ,write-fd-name (bitwise-shift __pipe-val__ -32))
       ,@body)))

;; FIXME: why do i need the HOST-VALUE here?! WHEN-AT-EXPAND should be
;; evaluating in the slave env, where the unwrapped DEFINED? should
;; just work. instead i get: form encountered in interpreted code with
;; args ((oop-at.0+29 obj.2+0 0) 1)
(when-at-expand (and (feature memory-block)
                     (host-value (defined? 'posix/spawn-program *target-env*)))

(define-vm-function spawn-program ((path <string>)
                                   argv envp
                                   (stdout-fd <long> -1) (stderr-fd <long> -1))
  (safety 2 (or (not argv) (pair? argv) (is <array> argv) (error "spawn-program: argv is of type " (type-of argv))))
  ;; TODO actually use envp
  (let ((argv/lower (to-lower-array argv 1))
        (path/lower (string->C-string path)))
    ;; argv[0] is the path of the binary
    (set (oop-at (<memory-block>-elements argv/lower) 0) path/lower)
    ;; NULL terminated
    (let ((i (bytes-to-words (memory-block/length argv/lower))))
      (memory-block/ensure-capacity/cell argv/lower i)
      (set (oop-at (<memory-block>-elements argv/lower) i) 0))

    (box <long> (posix/spawn-program path/lower
                                     (<memory-block>-elements argv/lower)
                                     (posix/envp)
                                     stdout-fd
                                     stderr-fd))))

(define-function waitpid-or-die (child-pid)
  (let ((exit-code (posix/waitpid child-pid 0)))
    (unless (= 0 exit-code)
      (error "spawn-program returned exit code: "(box <long> exit-code)))
    exit-code))

(define-function run-program/stdout/slurp (path argv envp)
  (with-open-pipe (stdout-read-fd stdout-write-fd)
    (let ((child-pid (unbox <long> (spawn-program path argv envp
                                                  stdout-write-fd -1))))
      (posix/close stdout-write-fd)

      (let ((result (string 16))
            char)
        (while (<= 0 (set char (posix/read-byte stdout-read-fd)))
          (string-append result char))

        (posix/close stdout-read-fd)
        (waitpid-or-die child-pid)
        result))))

(define-function run-program/stdout/file (path argv envp stdout-path)
  (let* ((stdout-fd (posix/open stdout-path
                                (bitwise-or (bitwise-or posix/O_WRONLY
                                                        posix/O_CREAT)
                                            posix/O_TRUNC)
                                posix/default-file-mode))
         (child-pid (unbox <long> (spawn-program path argv envp
                                                 stdout-fd -1))))
    (posix/close stdout-fd)
    (waitpid-or-die child-pid)))

(define-vm-function (run-program ()) _
  (let* ((path (or (pop -args-)
                   (error "run-program/capture: path is mandatory")))
         (argv (pop -args-))
         (envp (pop -args-))
         (stdin  (pop -args-))          ; TODO
         (stdout (pop -args-))
         (stderr (pop -args-))          ; TODO
         )
    (set envp 0)            ; TODO
    (cond
      ((string? stdout)
       (run-program/stdout/file path argv envp (string->C-string stdout)))
      ;; TODO replace when we can emit symbols: (= 'string stdout)
      ((and (symbol? stdout)
            (string= "string" (symbol->string stdout)))
       (run-program/stdout/slurp path argv envp))
      ((= () stdout)
       (waitpid-or-die
        (unbox <long> (spawn-program path argv envp -1 -1))))
      (else (error "run-program: unexpected stdout value: "stdout)))))
)
