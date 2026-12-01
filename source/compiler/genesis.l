;;; -*- mode: lisp; coding: us-ascii -*-
;;;
;;; The genesis: the next stage's heap, built on the host while compiling.
;;;
;;; The genesis lives in one host <memory-block> addressed by logical byte
;;; offsets. It backs a second env, the genesis env, in which the
;;; target's gc.l, types.l and constructors.l run against the genesis
;;; through shims.
;;;
;;; The genesis stores raw target words. The env is the lower realm,
;;; so its <long>s are plain numbers and arithmetic on them is the
;;; host's raw arithmetic; a <target-cell> carries a raw word read from
;;; the heap. Addresses and cell indices are plain host numbers.
;;;
;;; cell-at and set-cell-at are plain reads and writes of raw cells. The
;;; allocator, the chunk chain and the root vector are the target's own
;;; (gc/initialize, gc/allocate); only the platform memory primitives
;;; and the debug hooks are shimmed. Collection never runs here.

;;;
;;; configuration
;;;

;; The free space emitted after the genesis content, so the runtime has
;; a chunk to allocate the root vector and the startup objects from
;; before the heap grows via brk.
(define +genesis-slack+ (* 4 1024))

;; The genesis starts at the block's heap base; gc/initialize stamps
;; a free chunk over the region. Heap growth (platform/acquire-memory)
;; is a bump allocator above it, from genesis/region-end up.
(define genesis/capacity    (* 8 1024 1024))
(define genesis/heap-start  4096)
(define genesis/region-size (* 4 1024 1024))
(define genesis/region-end  (+ genesis/heap-start genesis/region-size))

(define genesis/target-64-bit? (= 64 (eval-in-slave 'target/cell-size/bits)))
(define genesis/growth-cursor genesis/region-end)
(define genesis/cell-bytes (if genesis/target-64-bit? 8 4))

(define genesis/block (let ((blk (memory-block genesis/capacity)))
                        ;; grow the block's logical size to its
                        ;; capacity, so that reads of unwritten bytes
                        ;; return zero instead of nil
                        (set (i8-at blk (- genesis/capacity 1)) 0)
                        blk))


;;;
;;; The Genesis env
;;;
;;; We load the memory-layout related part of the n+1 into the
;;; *genesis-env* and run it while constructing the initial heap of
;;; the n+1 (which we call genesis).

(let ((genesis-env (environment *slave-env*)))
  (assert (= 0 (<env>-level genesis-env)))
  (define *genesis-env* genesis-env))

(define-function eval-in-genesis (form)
  (eval form *genesis-env*))

(define-form genesis-value (form)
  `(eval-in-genesis ',form))

(define-function define-in-genesis (name value)
  (environment-define *genesis-env* name value)
  ;; a shim that silently stayed inherited from the slave env would leave
  ;; the realm-bound target definition in place
  (assert (= *genesis-env*
             (<variable>-env (defined? name *genesis-env*)))
          "genesis: binding not owned by the genesis env: " name))

;; A host-side handle for a target object created in the genesis. The
;; offset is the object's payload offset; the type is the slave type
;; object, so source-level IS forms can dispatch on it without reading
;; the genesis heap.
(define-record <genesis-oop> () (offset type))

;; Addresses, indices and counts are small enough to fit the low half
;; of a two-cell <i64>.
(define-function genesis/cell->host (cell)
  (typecase cell
    (<genesis-oop>	(<genesis-oop>-offset cell))
    (<long>		cell)
    (<lower-cell>	(lower-cell->long cell))
    (<i32>		(lower-cell->long (i32->i64 cell)))
    (<i64>		(lower-cell->long (<i64>-lo cell)))
    (else
     (error "genesis/cell->host: unexpected value " cell))))

;;;
;;; raw byte access
;;;

(define-function %genesis/assert-range (offset size)
  (unless (and (<= 0 offset) (<= (+ offset size) genesis/capacity))
    (error "genesis: access out of range: offset " offset ", size " size)))

(define-function genesis/load-i8 (offset)
  (%genesis/assert-range offset 1)
  (i8-at genesis/block offset))

(define-function genesis/store-i8 (offset value)
  (%genesis/assert-range offset 1)
  (set (i8-at genesis/block offset)
       (bitwise-and value 0xff))
  value)

(define-function genesis/load-i32 (offset)
  (%genesis/assert-range offset 4)
  (bitwise-or (i8-at genesis/block offset)
              (arithmetic-shift (i8-at genesis/block (+ offset 1)) 8)
              (arithmetic-shift (i8-at genesis/block (+ offset 2)) 16)
              (arithmetic-shift (i8-at genesis/block (+ offset 3)) 24)))

;; The lower byte accessors operate on an object's payload address. The
;; target's i8-at is a primitive; the genesis equivalent must read and
;; write the genesis block.
(define-function genesis/i8-at (data byteindex)
  (genesis/load-i8 (+ (genesis/cell->host data) byteindex)))

(define-function genesis/set-i8-at (data byteindex value)
  (genesis/store-i8 (+ (genesis/cell->host data) byteindex) value)
  value)

;;;
;;; genesis object handles
;;;

(define genesis/string-type (eval-in-slave '<string>))
(define genesis/symbol-type (eval-in-slave '<symbol>))
(define genesis/nil-type (eval-in-slave '<nil>))
(define genesis/long-type (eval-in-slave '<long>))

(define-function genesis/wrap-oop (cell type)
  (make <genesis-oop>
    (offset (genesis/cell->host cell))
    (type   type)))

;;;
;;; string literals
;;;
;;; genesis/string allocates every string here through the target's own
;;; constructor, so the emitted object has the same shape as a
;;; runtime-constructed string: a full header, a boxed size and an
;;; opaque <data> body. The body reserves one byte for a NUL, so
;;; string-ensure-zero-terminated never has to mutate a literal.

(define-function genesis/string (str)
  (let* ((len		(string-length str))
         (obj		(eval-in-genesis `(string/heap ,(+ len 1))))
         ;; TODO drop the elements cell->host mapping by copying
         ;; through the target's string accessors in the genesis env.
         (elements	(genesis/cell->host (eval-in-genesis `(<string>-elements ,obj)))))
    ;; copy the contents
    (for (i 0 len)
      (genesis/store-i8 (+ elements i) (string-at str i)))
    (genesis/store-i8 (+ elements len) 0) ; zero terminated: an optimization for C interop
    (eval-in-genesis `(set (<string>-size ,obj) (box <long> ,len)))

    (let ((oop (genesis/wrap-oop obj genesis/string-type)))
      (safety 2
        (assert (eval-in-genesis `(string? ,oop))
                "genesis/string: the type-of hook does not recognize the string proxy"))
      oop)))

;;;
;;; symbol literals
;;;
;;; A literal symbol names the one interned <symbol> the *symbols* table
;;; holds. Interning it here, before the genesis is emitted, puts it in
;;; the shipped table, so a runtime STRING->SYMBOL of the same name
;;; returns the literal itself.

(define-function genesis/symbol (str)
  (let ((oop (genesis/wrap-oop (eval-in-genesis `(string->symbol ,str))
                               genesis/symbol-type)))
    (safety 2
      (assert (eval-in-genesis `(symbol? ,oop))
              "genesis/symbol: the type-of hook does not recognize the symbol proxy"))
    oop))

;;;
;;; target cells
;;;

;; A target cell read as a raw word. On a 64-bit host with a 64-bit
;; target it is one <i64>; a 32-bit host carries it in two cells.
(define-function genesis/read-cell (offset)
  (if genesis/target-64-bit?
      (if-at-expand (= 64 lower/cell-size/bits)
          (i64-at genesis/block offset)
        (make-i64 (genesis/load-i32 offset)
                  (genesis/load-i32 (+ offset 4))))
    (i32-at genesis/block offset)))

(define-function genesis/write-cell (offset cell)
  (if genesis/target-64-bit?
      (if-at-expand (= 64 lower/cell-size/bits)
          (set-i64-at genesis/block offset cell)
        (let ()
          (set-i32-at genesis/block offset (<i64>-lo cell))
          (set-i32-at genesis/block (+ offset 4) (<i64>-hi cell))))
    (set-i32-at genesis/block offset cell)))

;; A plain <long> is written as its raw bits, zero extended to the
;; target's cell width.
(define-function genesis/write-long (offset value)
  (if genesis/target-64-bit?
      (if-at-expand (= 64 lower/cell-size/bits)
          (set-i64-at genesis/block offset value)
        (let ()
          (set-i32-at genesis/block offset (bitwise-and value 0xffffffff))
          (set-i32-at genesis/block (+ offset 4) (arithmetic-shift value -32))))
    (set-i32-at genesis/block offset (bitwise-and value 0xffffffff))))

(define-function genesis/acquire (size)
  (let* ((size	(bitwise-and (+ size (- genesis/cell-bytes 1))
                              (- genesis/cell-bytes)))
         (start	genesis/growth-cursor)
         (end	(+ start size)))
    (unless (<= end genesis/capacity)
      (error "genesis: out of memory: capacity " genesis/capacity
             ", requested " size))
    (set genesis/growth-cursor end)
    start))

;;;
;;; the shims
;;;

;; The target's cell type, carried by this host image. A 32-bit host
;; carries a 64-bit target's words in a two-cell <i64>; a 64-bit host
;; in one cell. This is the host's <i64>/<i32> object, not the slave's:
;; the slave's <i64> describes the target's layout and a 32-bit host
;; cannot read it.
(define <target-cell>
  (if (= 64 (eval-in-slave 'target/cell-size/bits)) <i64> <i32>))

(assert (is <boxed-type> <target-cell>))
(when-at-expand (not evolving?)
  (assert (= (<boxed-type>-payload-cell-count <target-cell>)
             (if (= 64 (slave-value target/cell-size/bits))
                 (if (= 64 lower/cell-size/bits) 1 2)
               1))))

;; Host objects (type objects, forms) may reach the shims; the genesis
;; block itself only ever sees target words.
(define genesis/host-oop-at oop-at)
(define genesis/host-set-oop-at set-oop-at)

(define-function genesis/oop-at (base index)
  (if (or (is <genesis-oop> base)
          (is <target-cell> base)
          (is <long> base))
      (genesis/read-cell (+ (genesis/cell->host base)
                            (* (genesis/cell->host index) genesis/cell-bytes)))
    (genesis/host-oop-at base index)))

(define-function genesis/set-oop-at (base index value)
  (if (or (is <genesis-oop> base)
          (is <target-cell> base)
          (is <long> base))
      (let ((offset (+ (genesis/cell->host base)
                       (* (genesis/cell->host index) genesis/cell-bytes))))
        (typecase value
          (<genesis-oop>	(genesis/write-long offset (<genesis-oop>-offset value)))
          (<target-cell>	(genesis/write-cell offset value))
          (<long>		(genesis/write-long offset value))
          ;; The nil type's name depends on where the host env was
          ;; bootstrapped from: a host dir belonging to the previous stage
          ;; knows only <undefined>, our own tree knows <nil>.
          ((if-at-expand evolving? <undefined> <nil>)
           (genesis/write-long offset 0))
          (else
           (error "genesis/set-oop-at: not a target word: "value", of type: "(type-of value)))))
    (genesis/host-set-oop-at base index value)))

(define-function genesis/address-of-location (name)
  (case name
    (heap-image-start		genesis/heap-start)
    (heap-image-end		genesis/region-end)
    (read-only-space-start	0)
    (read-only-space-end	0)
    (static-space-start		0)
    (static-space-end		0)
    (else
     (error "genesis: unknown location: " name))))

(define-function genesis/clear-cells (base count)
  (let ((offset (genesis/cell->host base))
        (i 0))
    (while (< i count)
      (genesis/write-long (+ offset (* i genesis/cell-bytes)) 0)
      (incr i))))

;; The platform's move-* are memmove: an overlapping move must copy
;; backwards when the destination is above the source. The genesis has no
;; memmove, and interning into the sorted symbols array shifts it.
(define-function genesis/copy-cells (from to count)
  (let ((src (genesis/cell->host from))
        (dst (genesis/cell->host to))
        (step genesis/cell-bytes))
    (cond
      ((< dst src)
       (for (i 0 count)
         (genesis/write-cell (+ dst (* i step))
                             (genesis/read-cell (+ src (* i step))))))
      ((< src dst)
       (for (i (- count 1) -1 -1)
         (genesis/write-cell (+ dst (* i step))
                             (genesis/read-cell (+ src (* i step)))))))))

(define-function genesis/copy-bytes (from to count)
  (let ((src (genesis/cell->host from))
        (dst (genesis/cell->host to)))
    (cond
      ((< dst src)
       (for (i 0 count)
         (genesis/store-i8 (+ dst i) (genesis/load-i8 (+ src i)))))
      ((< src dst)
       (for (i (- count 1) -1 -1)
         (genesis/store-i8 (+ dst i) (genesis/load-i8 (+ src i))))))))

(define-function genesis/cell-at (offset cell-index)
  (let* ((address	(+ offset (* cell-index genesis/cell-bytes)))
         (lo		(genesis/load-i32 address)))
    (if genesis/target-64-bit?
        (let ((hi (genesis/load-i32 (+ address 4))))
          (if-at-expand (= 64 lower/cell-size/bits)
              (+ lo (arithmetic-shift hi 32))
            (if (= 0 hi)
                lo
              (error "genesis/cell-at: cell value exceeds a 32-bit host"))))
      lo)))

(define genesis/noop-form	(form (lambda (*env* . args) ())))
(define genesis/noop-function	(lambda _ ()))

(list-do entry
    ;; cell-at and oop-at are the same raw cell read; the shims only differ
    ;; from the target in how a cell's content is transported.
    `((cell-at			,genesis/oop-at)
      (set-cell-at		,genesis/set-oop-at)
      (oop-at			,genesis/oop-at)
      (set-oop-at		,genesis/set-oop-at)
      (address-of-location	,genesis/address-of-location)
      (address-of		,(lambda _ 0))
      (platform/acquire-memory	,genesis/acquire)
      (platform/clear-cells	,genesis/clear-cells)
      (platform/move-oops	,genesis/copy-cells)
      (platform/move-bytes	,genesis/copy-bytes)
      (copy-oops		,genesis/copy-cells)
      (copy-bytes		,genesis/copy-bytes)
      (genesis/acquire		,genesis/acquire)
      (genesis/clear-cells	,genesis/clear-cells)
      ;;(genesis/header-size	,genesis/header-size)
      ;; A debug/fatal shim, so the target sources need no platform layer.
      (debug			,genesis/noop-form)
      (debug/identities		,genesis/noop-form)
      (gc/debug			,genesis/noop-form)
      (debug-print		,genesis/noop-form)
      (fatal			,(lambda args (error "genesis fatal: " args)))
      (pointer			,(lambda (value) value))
      ;; KLUDGE if some file we load into genesis triggers a smart
      ;; LOAD or REQUIRE of the slave env, then a later load somewhere
      ;; else will not load it.
      (load			,primitive/load)
      (require			,primitive/load)
      ,@(unless genesis/target-64-bit?
          ;; EXPAND rewrites (set (i64-at ...)) to a call to SET-U64-AT
          ;; only when the setter is defined, so a 32-bit host needs
          ;; this stub.
          `((i64-at		(lambda _ (error "genesis: i64-at called")))
            (set-i64-at		(lambda _ (error "genesis: set-i64-at called")))))
      )

  (let ((name (first entry))
        (value (second entry)))
    (define-in-genesis name value)))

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
    pair? symbol? string? array? long? single-cell-boxed-type?))

;; The fixed forms, captured before the shadows replace their names below.
;; An expansion re-emits the captured object itself, so no lookup in the
;; genesis env is involved.
(define genesis/host-if	if)
(define genesis/host-and	and)
(define genesis/host-or	or)
(define genesis/host-while	while)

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

(define-in-genesis 'if
  (form (lambda (*env* condition then . else)
          (genesis/check-condition condition *env*)
          (cons genesis/host-if (cons condition (cons then else))))))

(define-in-genesis 'while
  (form (lambda (*env* condition . body)
          (genesis/check-condition condition *env*)
          (cons genesis/host-while (cons condition body)))))

(define-in-genesis 'and
  (form (lambda (*env* . args)
          (genesis/check-operands args *env*)
          (cons genesis/host-and args))))

(define-in-genesis 'or
  (form (lambda (*env* . args)
          (genesis/check-operands args *env*)
          (cons genesis/host-or args))))

(define-function genesis/load-target-file (path)
  ;; TODO it should be the following, but eval is messed up
  ;; when it comes to setting *globals*
  ;; (eval-in-genesis
  ;;  ;; using LOAD would register as a loaded file, and a later REQUIRE would not load it
  ;;  `(primitive/load ,path))

  (let ((prev *globals*))
    (set *globals* *genesis-env*)
    ;; using LOAD would register as a loaded file, and a later REQUIRE would not load it
    (primitive/load path)
    (set *globals* prev)))

;;; The header layout, the flags, gc/allocate and gc/initialize.

(genesis/load-target-file "source/evaluator/gc.l")

;; No collection runs in the genesis, so the root bookkeeping is inert.
;; gc/let* still pushes and pops; address-of above returns 0.
(define-in-genesis 'gc/push-root		genesis/noop-function)
(define-in-genesis 'gc/pop-root		genesis/noop-function)

(genesis/load-target-file "source/evaluator/types.l")

;; TODO %types and %type-id-map/host->slave are internal tables; add
;; public type-object lookups so the genesis builder does not reach into
;; them.
(define genesis/slave-types (eval-in-slave '%types))
(define genesis/host->slave-types (eval-in-slave '%type-id-map/host->slave))

;; Host objects and host numbers carry host type objects. Source-level
;; IS forms in the genesis env compare against slave type objects.
(define-function genesis/host-type->slave (type)
  (let* ((host-id	(<type>-id type))
         (slave-id	(array-at genesis/host->slave-types host-id)))
    (or (and slave-id (array-at genesis/slave-types slave-id))
        type)))

(define-constant genesis/header-size
  (genesis-value size-of-<header>))

(define-constant genesis/header-flags-index
  (genesis-value (record/slot-index <header> 'flags)))

(define-constant genesis/header-type-index
  (genesis-value (record/slot-index <header> 'type)))

(define-constant genesis/header-flags/used
  (genesis-value <header>-flags/used))

(define-constant genesis/long-tag-width
  (genesis-value (<immediate-type>-tag-width <long>)))

;; A raw target cell read from a slot carries no type. Read the type
;; from the chunk header in the genesis block; free chunks have no type.
(define-function genesis/header-type-object (cell)
  (let* ((offset	(genesis/cell->host cell))
         (header	(- offset genesis/header-size)))
    (and (<= genesis/heap-start header)
         (< header genesis/capacity)
         (< offset genesis/capacity)
         (= 0 (bitwise-and offset (- genesis/cell-bytes 1)))
         (not (zero? (bitwise-and
                      (genesis/cell-at header genesis/header-flags-index)
                      genesis/header-flags/used)))
         (let ((type-id (genesis/cell-at header genesis/header-type-index)))
           (and (< 0 type-id)
                (array-at genesis/slave-types type-id))))))

;; the form machinery calls TYPE-OF on host objects; evaluator/types.l
;; defines a TYPE-OF that reads genesis headers. a genesis object handle
;; carries its target type, so source-level IS forms can dispatch on
;; handles; raw target cells get their type from the chunk header.
(define genesis/host-type-of type-of)

(define-function genesis/type-of (obj)
  (cond
    ((is <genesis-oop> obj)
     (<genesis-oop>-type obj))
    ((is <target-cell> obj)
     (let ((raw (genesis/cell->host obj)))
       (cond
         ((zero? raw)
          genesis/nil-type)
         ;; <long> is the only tagged immediate type here.
         ((not (zero? (bitwise-and raw (- genesis/cell-bytes 1))))
          genesis/long-type)
         (else
          (or (genesis/header-type-object obj)
              (genesis/host-type->slave (genesis/host-type-of obj)))))))
    (else
     (genesis/host-type->slave (genesis/host-type-of obj)))))

(define-in-genesis 'type-of genesis/type-of)

;;; Representation-sensitive predicates
;;;
;;; Target code tests a cell with these. The compiled forms compare the
;;; cell directly; in the genesis env a raw cell is a <target-cell> carrier
;;; holding the cell's value, and a pointer reaches the heap through the
;;; header. The predicates below are the single place where that changes:
;;; a raw cell that holds 0 is NIL, and a value's type comes from the
;;; genesis TYPE-OF above (the header walk / the handle).
;;;
;;; Only NIL?/TRUE?/NOT must be genesis-owned: the target's NIL? is a form
;;; comparing against (), which is only correct in the tagged realm, and
;;; the target's NOT is a compiled function whose body tests the cell.
;;; PAIR?, SYMBOL?, STRING? and ARRAY? wrap lower-realm primitives that
;;; inspect a host object, so they are wrong on a carrier too.
;;; LONG? and the tag tests already go through TYPE-OF and need no shim.

(define genesis/slave-pair-type		(eval-in-slave '<pair>))
(define genesis/slave-array-type	(eval-in-slave '<array>))

;; The callers only test the result, so the target's symbol/true is not
;; needed here: 1 and () are the two cells, in both realms.
(define-function genesis/is-type-of (obj type)
  (if (= type (genesis/type-of obj)) 1 ()))

(define-function genesis/pair? (obj)
  (genesis/is-type-of obj genesis/slave-pair-type))

(define-function genesis/symbol? (obj)
  (genesis/is-type-of obj genesis/symbol-type))

(define-function genesis/string? (obj)
  (genesis/is-type-of obj genesis/string-type))

(define-function genesis/array? (obj)
  (genesis/is-type-of obj genesis/slave-array-type))

;; () and a raw cell holding 0 are the only nil values. A host number,
;; even zero, is a tagged value: not nil.
(define-function genesis/nil? (obj)
  (if obj
      (if (and (is <target-cell> obj)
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

(define-in-genesis 'nil?	genesis/nil?)
(define-in-genesis 'true?	genesis/true?)
(define-in-genesis 'not		genesis/not)
(define-in-genesis 'pair?	genesis/pair?)
(define-in-genesis 'symbol?	genesis/symbol?)
(define-in-genesis 'string?	genesis/string?)
(define-in-genesis 'array?	genesis/array?)

;;; Target code unboxes <long> with arithmetic-shift on a tagged target
;;; word. A genesis slot read is a raw <target-cell>, whose unboxing must
;;; yield a plain host number. Keep the target's unbox semantics for all
;;; other types and only redirect the <long> case.
(define genesis/original-unbox (eval-in-genesis 'unbox))

(define-function genesis/original-unbox-expand (env type-name obj)
  ((<form>-function genesis/original-unbox) env type-name obj))

(define-function genesis/unbox-long (value)
  (if (is <target-cell> value)
      (arithmetic-shift (genesis/cell->host value) (- genesis/long-tag-width))
    (arithmetic-shift value (- genesis/long-tag-width))))

(define-in-genesis 'genesis/original-unbox-expand genesis/original-unbox-expand)
(define-in-genesis 'genesis/unbox-long genesis/unbox-long)

(eval-in-genesis
 '(define-form unbox (type-name obj)
    (let ((type (eval type-name *env*)))
      (if (and (is <immediate-type> type) (= type <long>))
          (if (< *safety* 2)
              `(genesis/unbox-long ,obj)
            `(let ((__obj__ ,obj))
               (assert (is ,type-name __obj__))
               (genesis/unbox-long __obj__)))
        (genesis/original-unbox-expand *env* type-name obj)))))

;;; gc/allocate receives type objects from the constructors (compiled
;;; code passes their slave ids instead). Normalize above the shim.

(define genesis/slave-id-of (eval-in-slave '<type>-slave-id))

(define-function genesis/type->id (type)
  (if (is <long> type) type (genesis/slave-id-of type)))

(define-in-genesis 'genesis/type->id genesis/type->id)

(eval-in-genesis
 '(define genesis/original-gc-allocate gc/allocate))

(eval-in-genesis
 '(define-function gc/allocate (type requested-size opaque?)
   (genesis/original-gc-allocate (genesis/type->id type)
    requested-size opaque?)))

;;; constructors.l uses define-vm-function to generate the evaluator
;;; stubs. The genesis builder calls the target-domain implementations
;;; directly, so only the implementation is generated here. An explicit
;;; empty implementation name means there is no target implementation
;;; (the name belongs to a lower primitive), so it is skipped.

(define-in-genesis 'define-vm-function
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

;; Install the lower byte primitives before arrays.l: its generated
;; accessors must capture these bindings, and the empty-implementation
;; forms in arrays.l must not replace them.
(define-in-genesis 'i8-at genesis/i8-at)
(define-in-genesis 'set-i8-at genesis/set-i8-at)

(genesis/load-target-file "source/evaluator/constructors.l")
(genesis/load-target-file "source/evaluator/arrays.l")
(genesis/load-target-file "source/evaluator/constructors-late.l")
(genesis/load-target-file "source/env-lower.l")

;;; A host string in a form evaluated in the genesis env becomes a
;;; target string. The handler is indexed by the host's <string> type
;;; id, because ENCODE dispatches on the host TYPE-OF of the expression;
;;; the genesis env's <string> is the next stage's type object.
;;; NOTE install this only after the target files are loaded: otherwise
;;; their own string literals would be rewritten into genesis strings
;;; while their definitions are encoded.
(define-in-genesis '*encoders*
  (let* ((string-type-id	(<type>-id <string>))
         (encoders		(array (+ 1 string-type-id))))
    (set (array-at encoders string-type-id)
         (lambda (str env)
           (genesis/string str)))
    encoders))

;;;
;;; function objects
;;;
;;; The target's <target-function> object is built in the genesis, so the
;;; runtime reads its code pointer and name from heap cells. The code
;;; pointer cannot be filled here (the code layout is not known yet), so
;;; the slot holds a placeholder and the emitter writes the entry label;
;;; the name is the genesis offset of the function's name literal.

(eval-in-genesis
 '(define-function genesis/new-target-function (name-offset)
    (make/heap <target-function>
      (program-code 0)
      (when-at-expand (feature track-expr-names)
        (name name-offset))
      (when-at-expand (feature profiler)
        (profiler-counter (box <long> 0))))))

;;;
;;; the chunk chain
;;;

;; Walk the circular chunk chain and return the chunk headers in address
;; order.
(define-function genesis/walk-chain (base)
  (let ((headers ())
        (header  base)
        (done    ())
        (count   0))
    (while (not done)
      (push headers header)
      (let ((next (genesis/cell-at header 0)))
        (unless (and (< 0 next) (<= next genesis/capacity))
          (error "genesis scan: bad chunk link at " header ": " next))
        (set header next))
      (incr count)
      (when (= header base)
        (set done true))
      (when (> count 100000)
        (error "genesis scan: the chunk chain does not terminate")))
    (list-reverse! headers)))

;; Every chunk of the genesis, in address order: the used chunks and the
;; trailing free chunk the image ends with.
(define-function genesis/chain ()
  (genesis/walk-chain (eval-in-genesis 'gc/memory-base)))

;; The end of the used region: the free chunk that follows the last
;; allocated chunk. When nothing was allocated it is the single free
;; chunk, i.e. the heap start.
(define-function genesis/limit ()
  (genesis/cell-at
   (genesis/cell->host (eval-in-genesis 'gc/allocation-cursor)) 0))

;; The image ships one free chunk: the genesis's trailing chunk, clipped
;; to the slack. The emitter copies it with the rest of the chain, so the
;; runtime adopts it instead of stamping one.
(define-function genesis/clip-tail! ()
  (let ((size (- +genesis-slack+ (genesis-value size-of-<header>))))
    (assert (< 0 size) "genesis: the slack does not hold a free chunk header")
    (genesis/write-long (+ (genesis/limit) genesis/cell-bytes) size)))

;; The genesis starts as a real heap: gc/initialize stamps the initial
;; chunk and grows the root vector that the runtime adopts as
;; GC/ROOTS. Everything compiled afterwards allocates from it.
(eval-in-genesis '(gc/initialize false))

;; The default *globals*, i.e. the maru-user env, is allocated here and
;; shipped in the image. Its offset is recorded so that the emitter can
;; put the GENESIS/*GLOBALS* label on it: that is how the runtime finds
;; it. No GC root of its own is needed, every static-space chunk is a
;; root.
(eval-in-genesis
 `(let* ((env/*maru*	(environment () 0 0))
         (env/maru-user	(environment env/*maru* 0 0)))

    (when-at-expand (feature debug-info)
      (set (<env>-name env/maru-user)	"maru-user")
      (set (<env>-name env/*maru*)	"maru"))

    (let* ((value/*symbols*	(array/heap 128))
           (intern		(lambda (str)
                                  (%intern-symbol value/*symbols* str)))
           (symbol/*maru*	(intern "*maru*"))
           (symbol/*globals*	(intern "*globals*"))
           (symbol/*symbols*	(intern ,"*symbols*"))
           (define-in-maru	(lambda (name value)
                                  (environment-define env/*maru* name value))))
      (define-in-maru symbol/*maru*		env/*maru*)
      (define-in-maru symbol/*symbols*	value/*symbols*)

      ;; the genesis env's interning entry point, for the compiler's
      ;; literal symbols
      (define string->symbol intern)

      (define genesis/*globals* env/maru-user))))
