;;; -*- mode: lisp; coding: us-ascii -*-
;;;
;;; The genesis, target side: the definitions that run in the genesis
;;; env. genesis-host.l creates that env and installs the shims; this
;;; file is loaded into it with
;;;
;;;   (eval-in-genesis '(load "source/evaluator/genesis-early.l"))
;;;
;;; so its top-level definitions land in the genesis env and its LOAD
;;; calls evaluate into the same env. The host only reads back the chain
;;; cursor, genesis/function and genesis/*globals* through
;;; eval-in-genesis.

;;;
;;; Host forms captured before the target names replace them
;;;
;; The fixed forms, captured before the shadows replace their names below.
;; An expansion re-emits the captured object itself, so no lookup in the
;; genesis env is involved.
(define genesis/host-if	if)
(define genesis/host-and	and)
(define genesis/host-or	or)
(define genesis/host-while	while)

;;;
;;; Representation-sensitive predicates
;;;
;;; Target code tests a cell with these. The compiled forms compare the
;;; cell directly; in the genesis env a raw cell is a <target-cell> carrier
;;; holding the cell's value, and a pointer reaches the heap through the
;;; header. The predicates below are the single place where that changes:
;;; a raw cell that holds 0 is NIL, and a value's type comes from the
;;; host's genesis TYPE-OF (the header walk / the handle).
;;;
;;; Only NIL?/TRUE?/NOT must be genesis-owned: the target's NIL? is a form
;;; comparing against (), which is only correct in the tagged realm, and
;;; the target's NOT is a compiled function whose body tests the cell.
;;; PAIR?, SYMBOL?, STRING? and ARRAY? wrap lower-realm primitives that
;;; inspect a host object, so they are wrong on a carrier too.
;;; LONG? and the tag tests already go through TYPE-OF and need no shim.

(define genesis/pair-type		<pair>)
(define genesis/array-type	<array>)

;; The callers only test the result, so the target's symbol/true is not
;; needed here: 1 and () are the two cells, in both realms.
(define-function genesis/is-type-of (obj type)
  (if (= type (genesis/type-of obj)) 1 ()))

(define-function genesis/pair? (obj)
  (genesis/is-type-of obj genesis/pair-type))

(define-function genesis/symbol? (obj)
  (genesis/is-type-of obj <symbol>))

(define-function genesis/string? (obj)
  (genesis/is-type-of obj <string>))

(define-function genesis/array? (obj)
  (genesis/is-type-of obj genesis/array-type))

;; () and a raw cell holding 0 are the only nil values. A host number,
;; even zero, is a tagged value: not nil.
(define-function genesis/nil? (obj)
  (if obj
      (if (and (genesis/target-cell? obj)
               (zero? (genesis/cell->host obj)))
          1
        ())
    1))

(define-function genesis/true? (obj)
  (if (genesis/nil? obj) () 1))

;; The target's NOT is a compiled function whose body tests the cell, so
;; a carrier would read as truthy. This one asks NIL?.
(define-function genesis/not (obj)
  (if (genesis/nil? obj) 1 ()))

;;;
;;; the define-vm-function shim
;;;
;;; constructors.l uses define-vm-function to generate the evaluator
;;; stubs. The genesis builder calls the target-domain implementations
;;; directly, so only the implementation is generated here. An explicit
;;; empty implementation name means there is no target implementation
;;; (the name belongs to a lower primitive), so it is skipped.

(define define-vm-function
  (form (lambda (*env* name-and-props args . body)
          (let* ((impl-name
                   (lambda (name-and-props)
                     (if (pair? name-and-props)
                         (if (pair? (cdr name-and-props))
                             (second name-and-props)
                           (car name-and-props))
                       name-and-props)))
                 (arg-names (lambda (args)
                              (if (= '_ args)
                                  ()
                                (map (lambda (entry) (car (ensure-list entry))) args))))
                 (name (impl-name name-and-props)))
            (if name
                `(define-function ,name ,(arg-names args)
                   ,@body)
              '(let ()))))))

;;;
;;; conditions are predicates
;;;
;;; The fixed forms (IF, AND, OR, WHILE) are compiled into the compiler
;;; binary, and they test the *cell*. A raw cell as their condition thus
;;; means different things in the two realms: the test of the cell in
;;; compiled code, the truthiness of the host object in the genesis env,
;;; where a raw cell is a carrier object and therefore always true.
;;;
;;; So the genesis env shadows those four forms and requires the condition
;;; to be a predicate: a call whose result is a boolean. A raw cell is then
;;; only ever tested through NIL?/a relation/a predicate helper, which are
;;; the shims that decode it.
;;;
;;; The check runs at macroexpansion time, on the *expanded* condition, so
;;; a macro that expands to a predicate (IS, NIL?, TRUE?, WHEN, UNLESS,
;;; COND, ...) is fine; the fixed forms inside such an expansion are
;;; re-emitted by the shadows below. Rejected: a bare variable or place (it
;;; carries no information about the realm), and a non-predicate call
;;; (e.g. BITWISE-AND). A compile-time FEATURE test stays rejected: write
;;; IF-AT-EXPAND instead.

;; Root predicates. NIL? and TRUE? are forms in the target, so the
;; compiled realm expands them; in the genesis env they are the shim
;; functions, which stay in the head.
(define +genesis/condition-heads+
  '(= < <= > >= zero? not nil? true?
    pair? symbol? string? array? long? single-cell-boxed-type?
    genesis/target-cell?))

(define-function genesis/last-of (list)
  (if (pair? (rest list)) (genesis/last-of (rest list)) (first list)))

;; Is the expanded condition a boolean-valued expression? A non-symbol head
;; is a fixed form re-emitted by a shadow: IF/WHILE have their condition
;; checked there, AND/OR operands are all tested in condition position. The
;; wrapper forms are looked through to the expression whose value is used.
(define-function genesis/boolean-form? (form)
  (cond
    ((not form)
     1)					; () is false
    ((not (pair? form))
     (if (and (long? form) (not (zero? form)))	; a true literal
         1
       ()))
    ((not (symbol? (first form)))
     (let ((head (first form)))
       (cond
         ((or (= head genesis/host-if) (= head genesis/host-while))
          1)
         ((or (= head genesis/host-and) (= head genesis/host-or))
          ;; in condition position the whole aggregate is tested, so the
          ;; last operand is held to the same rule
          (let ((pending (rest form))
                (boolean 1))
            (while (and pending boolean)
              (unless (genesis/boolean-form? (first pending))
                (set boolean ()))
              (set pending (rest pending)))
            boolean))
         (else
          ()))))
    (else
     (let ((head (first form)))
       (cond
         ((member? head +genesis/condition-heads+)
          1)
         ((= head 'set)
          (genesis/boolean-form? (third form)))
         ((member? head '(let let*))
          (genesis/boolean-form? (genesis/last-of (rest form))))
         (else
          ()))))))

(define-function genesis/boolean-expression? (form env)
  (genesis/boolean-form? (expand form env)))

(define-function genesis/check-condition (source env)
  (unless (genesis/boolean-expression? source env)
    (error "genesis: a condition must be a predicate, got: " source
           "\n  a raw cell carries no realm-independent truth value; test"
           " it with NIL?/a relation, or add the predicate to"
           " +genesis/condition-heads+")))

;; In value position the aggregate is not tested, so the last operand's
;; value is returned as is and must not be a predicate (e.g. (or x (fatal
;; ...)) or (or cached (compute))). Every preceding operand *is* tested.
(define-function genesis/check-operands (args env)
  (if args
      (let ((next (rest args)))
        (when next
          (genesis/check-condition (first args) env)
          (genesis/check-operands next env)))))

(define if
  (form (lambda (*env* condition then . else)
          (genesis/check-condition condition *env*)
          (cons genesis/host-if (cons condition (cons then else))))))

(define while
  (form (lambda (*env* condition . body)
          (genesis/check-condition condition *env*)
          (cons genesis/host-while (cons condition body)))))

(define and
  (form (lambda (*env* . args)
          (genesis/check-operands args *env*)
          (cons genesis/host-and args))))

(define or
  (form (lambda (*env* . args)
          (genesis/check-operands args *env*)
          (cons genesis/host-or args))))

;;; The header layout, the flags, gc/allocate and gc/initialize.

(load "source/evaluator/gc.l")

;; No collection runs in the genesis, so the root bookkeeping is inert.
;; gc/let* still pushes and pops; address-of above returns 0.
(define gc/push-root (lambda _ ()))
(define gc/pop-root (lambda _ ()))

(load "source/evaluator/types.l")

;; The header layout is defined by types.l; fill the host-side constants
;; before installing the header-aware TYPE-OF. (ordering KLUDGE)
(genesis/install-type-constants)

;; The host published the header-aware TYPE-OF under genesis/type-of.
(define type-of genesis/type-of)

;; Representation-sensitive predicates, installed over the target's.
(define nil?		genesis/nil?)
(define true?		genesis/true?)
(define not		genesis/not)
(define pair?		genesis/pair?)
(define symbol?		genesis/symbol?)
(define string?		genesis/string?)
(define array?		genesis/array?)

;;; Target code unboxes <long> with arithmetic-shift on a tagged target
;;; word. A genesis slot read is a raw <target-cell>, whose unboxing must
;;; yield a plain host number. Keep the target's unbox semantics for all
;;; other types and only redirect the <long> case.
(define genesis/original-unbox unbox)

(define genesis/long-tag-width (<immediate-type>-tag-width <long>))

(define-function genesis/original-unbox-expand (env type-name obj)
  ((<form>-function genesis/original-unbox) env type-name obj))

(define-function genesis/unbox-long (value)
  (if (genesis/target-cell? value)
      (arithmetic-shift (genesis/cell->host value) (- genesis/long-tag-width))
    (arithmetic-shift value (- genesis/long-tag-width))))

(define-form unbox (type-name obj)
  (let ((type (eval type-name *env*)))
    (if (and (is <immediate-type> type) (= type <long>))
        (if (< *safety* 2)
            `(genesis/unbox-long ,obj)
          `(let ((__obj__ ,obj))
             (assert (is ,type-name __obj__))
             (genesis/unbox-long __obj__)))
      (genesis/original-unbox-expand *env* type-name obj))))

;;; gc/allocate receives type objects from the constructors (compiled
;;; code passes their slave ids instead). Normalize above the shim.

(define-function genesis/type->id (type)
  (if (is <long> type) type (<type>-slave-id type)))

(define genesis/original-gc-allocate gc/allocate)

(define-function gc/allocate (type requested-size opaque?)
  (genesis/original-gc-allocate (genesis/type->id type)
   requested-size opaque?))

(load "source/evaluator/constructors.l")
(load "source/evaluator/arrays.l")
(load "source/evaluator/constructors-late.l")
(load "source/env-lower.l")

;;; A host string in a form evaluated in the genesis env becomes a
;;; target string. The encoder table is a host object, installed only
;;; here, after the target files: their own literals must stay host
;;; strings. The installer also refreshes the VM's cached encoder table,
;;; so the forms below are encoded as target strings. (ordering KLUDGE)
(genesis/install-encoders)

;;;
;;; function objects
;;;
;;; The target's <lower/function> object is built in the genesis, so the
;;; runtime reads its code pointer and name from heap cells. The code
;;; pointer cannot be filled here (the code layout is not known yet), so
;;; the slot holds a placeholder and the emitter writes the entry label;
;;; the name is the genesis offset of the function's name literal.

(define-function genesis/function (name-offset)
  (make/heap <lower/function>
    (program-code 0)
    (when-at-expand (feature track-expr-names)
      (name name-offset))
    (when-at-expand (feature profiler)
      (profiler-counter (box <long> 0)))))

;; The genesis starts as a real heap: gc/initialize stamps the initial
;; chunk and grows the root vector that the runtime adopts as
;; GC/ROOTS. Everything compiled afterwards allocates from it.
(gc/initialize false)

;; The default *globals*, i.e. the maru-user env, is allocated here and
;; shipped in the image. Its offset is recorded so that the emitter can
;; put the GENESIS/*GLOBALS* label on it: that is how the runtime finds
;; it. No GC root of its own is needed, every static-space chunk is a
;; root.
(let* ((env/*maru*	(environment () 0 0))
       (env/maru-user	(environment env/*maru* 0 0)))

  (when-at-expand (feature debug-info)
    (set (<env>-name env/maru-user)	"maru-user")
    (set (<env>-name env/*maru*)	"maru"))

  (let* ((value/*symbols*	(array/heap 128))
         (intern		(lambda (str)
                                (%intern-symbol value/*symbols* str)))
         (symbol/*maru*	(intern "*maru*"))
         (symbol/*globals*	(intern "*globals*"))
         (symbol/*symbols*	(intern "*symbols*"))
         (define-in-maru	(lambda (name value)
                                (environment-define env/*maru* name value))))
    (define-in-maru symbol/*maru*		env/*maru*)
    (define-in-maru symbol/*symbols*	value/*symbols*)

    ;; the genesis env's interning entry point, for the compiler's
    ;; literal symbols
    (define string->symbol intern)

    (define genesis/*globals* env/maru-user)))

;;; The late genesis phase. genesis-late.l redefines this to wire the
;;; compiled definitions into *maru*. Empty until then.
(define-function genesis-late-hook ()
  ())
