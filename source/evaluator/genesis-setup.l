;;; -*- mode: lisp; coding: us-ascii -*-
;;;
;;; The genesis: the next stage's heap, built on the host while compiling.
;;;
;;; This is the host-side half. It lives in the host env: it owns the
;;; host <memory-block> addressed by logical byte offsets, creates the
;;; genesis env, and installs the shims that let the target's own
;;; gc.l/types.l/constructors.l run against the genesis. It also holds
;;; the host views the emitter consumes.
;;;
;;; genesis.l is loaded into the genesis env (see load-platform.l); it
;;; holds the target-realm setup and loads the target files.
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
;;; Compiler API
;;;
;;; The compiler and the genesis literal overrides use only these; the
;;; sections below implement them.
;;;
;;;   bridge      (eval-in-genesis form), (genesis-value form)
;;;   construct   (genesis/string str), (genesis/symbol str),
;;;               (genesis/function name-offset) [genesis.l]
;;;   handles     <genesis-oop>, (genesis/object-offset oop),
;;;               (genesis/cell->host value), genesis/heap-start,
;;;               target/cell-size/bytes
;;;   lower env   (genesis/create-lower-env),
;;;               (genesis/define-lower name value)
;;;   image       (genesis/chain), (genesis/limit), (genesis/clip-tail!),
;;;               (genesis/cell-at offset index), (genesis/load-i8 offset),
;;;               (genesis/load-i32 offset)
;;;   reference   (genesis/reference oop) [backend]

;; Filled by the backend: the operand that denotes a genesis object.
(define genesis/reference)

;;;
;;; configuration
;;;

;; The free space emitted after the genesis content, so the runtime has
;; a chunk to allocate the root vector and the startup objects from
;; before the heap grows via brk.
(define +genesis-reserve+ (* 4 1024))

;; The genesis starts at the block's heap base; gc/initialize stamps
;; a free chunk over the region. Heap growth (platform/acquire-memory)
;; is a bump allocator above it, from genesis/region-end up.
(define genesis/capacity    (* 8 1024 1024))
(define genesis/heap-start  4096)
(define genesis/region-size (* 4 1024 1024))
(define genesis/region-end  (+ genesis/heap-start genesis/region-size))

(define genesis/target-64-bit? (= 64 (slave-value target/cell-size/bits)))
(define genesis/growth-cursor genesis/region-end)

;; TODO this is kludgey. why only this one, etc...
(define-constant target/cell-size/bytes (target-value target/cell-size/bytes))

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
;;; the n+1 (which we call genesis). genesis.l itself runs in that env.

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

;; The payload byte offset of a genesis object. Compiler code uses this
;; instead of the handle's slot.
(define-function genesis/object-offset (oop)
  (<genesis-oop>-offset oop))

;; Addresses, indices and counts are small enough to fit the low half
;; of a two-cell <i64>.
(define-function genesis/cell->host (cell)
  (typecase cell
    (<genesis-oop>	(<genesis-oop>-offset cell))
    (<long>		cell)
    (<cell>		(cell->long cell))
    (<i32>		(cell->long (i32->i64 cell)))
    (<i64>		(cell->long (<i64>-lo cell)))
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
;;; the lower env
;;;
;;; run-compiler creates it before loading the late phase; the
;;; compile-env loops project the function definitions into it. It is a
;;; genesis env, so its bindings hold genesis references, not host
;;; objects.
;;;
;;; *lower* is read from the higher realm of the n+1 at runtime, so every
;;; binding must be a value valid there. A pointer is stored as is;
;;; every non-pointer (long, nil, ...) must be boxed into a <cell>.
;;; Only functions are projected for now.
;;;
;;; TODO literals are copied into the genesis per use. A future literal
;;; table should intern them (and mark literals read-only), so names and
;;; literal strings can be reused instead of copied.

(define-function genesis/create-lower-env ()
  (let ((env (genesis/wrap-oop (eval-in-genesis '(environment () 0 0))
                               (eval-in-slave '<env>))))
    (define-in-genesis 'genesis/*lower* env)
    env))

(define-function genesis/define-lower (name value)
  (eval-in-genesis
   `(environment-define genesis/*lower*
                        (string->symbol ,(symbol->string name))
                        (quote ,value))))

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
;;; the encoder table
;;;
;;; The encoder table itself must stay a host object: the host ENCODE
;;; inspects it. Install it only after the target files are loaded (see
;;; genesis.l), so their debug literals stay host strings.
;;; (ordering KLUDGE)
(define-function genesis/install-encoders ()
  (define-in-genesis '*encoders*
      (let* ((string-type-id	(<type>-id <string>))
             (encoders		(array (+ 1 string-type-id))))
        (set (array-at encoders string-type-id)
             (lambda (str env)
               (genesis/string str)))
        encoders))
  ;; FIXME The VM caches the variable holding the table, so refresh it
  ;; after the binding changes, or the forms that follow are still
  ;; encoded without it.
  (set (current-globals) *genesis-env*))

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
  (let* ((size	(bitwise-and (+ size (- target/cell-size/bytes 1))
                              (- target/cell-size/bytes)))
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

;; The shims deal in raw target cells; the genesis predicates need to
;; distinguish a carrier from a host object.
(define-function genesis/target-cell? (obj)
  (is <target-cell> obj))

;; Host objects (type objects, forms) may reach the shims; the genesis
;; block itself only ever sees target words.
(define genesis/host-oop-at oop-at)
(define genesis/host-set-oop-at set-oop-at)

(define-function genesis/oop-at (base index)
  (if (or (is <genesis-oop> base)
          (is <target-cell> base)
          (is <long> base))
      (genesis/read-cell (+ (genesis/cell->host base)
                            (* (genesis/cell->host index) target/cell-size/bytes)))
    (genesis/host-oop-at base index)))

(define-function genesis/set-oop-at (base index value)
  (if (or (is <genesis-oop> base)
          (is <target-cell> base)
          (is <long> base))
      (let ((offset (+ (genesis/cell->host base)
                       (* (genesis/cell->host index) target/cell-size/bytes))))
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
           (error "genesis/set-oop-at: not a target word: "value", of type: "(type-of value))))
        ;; the write helpers return the low half they wrote (an <i32> on a
        ;; 32-bit host); a set must evaluate to the value, like the host
        ;; setter under strict-semantics-for-compiled-set
        value)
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
      (genesis/write-long (+ offset (* i target/cell-size/bytes)) 0)
      (incr i))))

;; The platform's move-* are memmove: an overlapping move must copy
;; backwards when the destination is above the source. The genesis has no
;; memmove, and interning into the sorted symbols array shifts it.
(define-function genesis/copy-cells (from to count)
  (let ((src (genesis/cell->host from))
        (dst (genesis/cell->host to))
        (step target/cell-size/bytes))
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
  (let* ((address	(+ offset (* cell-index target/cell-size/bytes)))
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

(list-do entry
    ;; cell-at and oop-at are the same raw cell read; the shims only differ
    ;; from the target in how a cell's content is transported.
    `((cell-at			,genesis/oop-at)
      (set-cell-at		,genesis/set-oop-at)
      (oop-at			,genesis/oop-at)
      (set-oop-at		,genesis/set-oop-at)
      (genesis/cell->host	,genesis/cell->host)
      (genesis/target-cell?	,genesis/target-cell?)
      (genesis/string		,genesis/string)
      (genesis/install-encoders	,genesis/install-encoders)
      (i8-at			,genesis/i8-at)
      (set-i8-at		,genesis/set-i8-at)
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

;; The values come from the target's types.l, which genesis.l loads into
;; the genesis env; genesis/install-type-constants fills them in there.
(define genesis/header-size ())
(define genesis/header-flags-index ())
(define genesis/header-type-index ())
(define genesis/header-flags/used ())

;; A raw target cell read from a slot carries no type. Read the type
;; from the chunk header in the genesis block; free chunks have no type.
(define-function genesis/header-type-object (cell)
  (let* ((offset	(genesis/cell->host cell))
         (header	(- offset genesis/header-size)))
    (and (<= genesis/heap-start header)
         (< header genesis/capacity)
         (< offset genesis/capacity)
         (= 0 (bitwise-and offset (- target/cell-size/bytes 1)))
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
         ((not (zero? (bitwise-and raw (- target/cell-size/bytes 1))))
          genesis/long-type)
         (else
          (or (genesis/header-type-object obj)
              (genesis/host-type->slave (genesis/host-type-of obj)))))))
    (else
     (genesis/host-type->slave (genesis/host-type-of obj)))))

(define-in-genesis 'genesis/type-of genesis/type-of)

;; The header layout lives in the target's types.l, which loads into the
;; genesis env only once genesis.l starts. Fill the constants in there.
;; (ordering KLUDGE)
(define-function genesis/install-type-constants ()
  (set genesis/header-size		(genesis-value size-of-<header>))
  (set genesis/header-flags-index	(genesis-value (record/slot-index <header> 'flags)))
  (set genesis/header-type-index	(genesis-value (record/slot-index <header> 'type)))
  (set genesis/header-flags/used	(genesis-value <header>-flags/used)))

(define-in-genesis 'genesis/install-type-constants genesis/install-type-constants)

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
  (let ((size (- +genesis-reserve+ (genesis-value size-of-<header>))))
    (assert (< 0 size) "genesis: the slack does not hold a free chunk header")
    (genesis/write-long (+ (genesis/limit) target/cell-size/bytes) size)))
