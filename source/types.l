;;; -*- mode: lisp; coding: us-ascii -*-

;;;
;;; types
;;;
;;;
;;; type-id-of: returns the type-id that the target VM is working with,
;;; i.e. the "level-shifted name" of the type (an integer).
;;;
;;; type-of: returns a maru record holding the metadata for that type
;;; (i.e. its name, type-id, etc).
;;;
;;; the <foo> global definitions are also holding full maru type objects.

(define-form is (type obj)
  ;; TODO use subtype? because this ignores inheritance
  `(= ,type (type-of ,obj)))

(assert (not (= 'not-yet-bootstrapped type-of)))

(define type-id-of type-of) ; we will replace type-of later
(define type-of 'not-yet-bootstrapped)

(define %first-type-id		1) ; i.e. the first allocated type will be 1 (so that we can assert for non-zero type in the gc)
(define %last-type-id		(- %first-type-id 1))
(define %types			(array 16))

(define-form types-do (var . body)
  `(for (__i__ %first-type-id %last-type-id)
     (let ((,var (array-at %types __i__)))
       ,@body)))

(if-at-expand bootstrapping?
    (let ()
      ;; integrate with the host vm's type machinery to instantiate slave objects
      ;; in the framework of the host while we are being bootstrapped.
      (define-function allocate-type-id ()
        (eval-in-host '(allocate-type-id)))

      (define-function allocate-type-id/slave ()
        (incr %last-type-id))

      (define %type-id-map/host->slave (array 16)))

  (define-function allocate-type-id ()
    (incr %last-type-id)))

(define-function %make-accessor-forms (type-name slot-names slot-index accessor)
  (when slot-names
    (cons (let* ((slot-name (car slot-names))
                 (accessor-name (concat-symbol type-name (concat-symbol '- slot-name))))
            (case accessor
              (slot-value
               `(define-form ,accessor-name (obj)
                  (list 'slot-value ',type-name ',slot-name obj)))
              (else                     ; a cell-at or oop-at accessor: no typecheck
               `(define-form ,accessor-name (obj)
                  (list ',accessor obj ,slot-index)))))
          (%make-accessor-forms type-name (cdr slot-names) (+ 1 slot-index) accessor))))

(define <type>)
(define <record>)

(if-at-expand bootstrapping?
    (let ()
      ;; if we want to e.g. use the host's multimethods on the slave's types
      ;; (for example in the compiler) while we are being bootstrapped, then
      ;; we need to "bind" the slave's <type> and <record> to their
      ;; respective versions in the host.
      (define type-id-of-<type>		(eval-in-host '(<type>-id <type>)))
      (define type-id-of-<record>	(eval-in-host '(<type>-id <record>)))
      (define slots-of-<type>		(eval-in-host '(<record>-direct-slots <type>)))
      (define slots-of-<record>		(eval-in-host '(<record>-direct-slots <record>))))

  (define type-id-of-<type>		(allocate-type-id))
  (define type-id-of-<record>		(allocate-type-id))
  (define slots-of-<type>		'(id name))
  (define slots-of-<record>		'(super direct-slots effective-slots)))

;; define temporary, non-typechecking accessors for <type> and <record>
(eval `(let ()
         ,@(%make-accessor-forms	'<type>		slots-of-<type>		0				'oop-at)
         ,@(%make-accessor-forms	'<record>	slots-of-<record>	(list-length slots-of-<type>)	'oop-at)))

(assert <type>-name)

(if-at-expand bootstrapping?
;;;
;;; bootstrap is happening, i.e. <type> and <record> is mapped into the slave from the host in early.l
;;;
    (let ()
      (set <type>		(eval-in-host '<type>))
      (set <record>		(eval-in-host '<record>))

      (let ((slave-id (allocate-type-id/slave)))
        (set (array-at %type-id-map/host->slave (<type>-id <type>)) slave-id)
        (set (array-at %types slave-id) <type>))

      (let ((slave-id (allocate-type-id/slave)))
        (set (array-at %type-id-map/host->slave (<type>-id <record>)) slave-id)
        (set (array-at %types slave-id) <record>))

      (define-function <type>-slave-id (type)
        (let* ((type-id  (<type>-id type))
               (slave-id (array-at %type-id-map/host->slave type-id)))
          (assert slave-id "no host->slave mapping exists for host type-id: " type-id "?!")
          slave-id))

      (define-function register-type (type)
        ;; while bootstrapping we instantiate types in the host (so that we can use e.g. method dispatch),
        ;; and keep an additional host-id->slave-id map.
        (let ((slave-id	(allocate-type-id/slave))
              (host-id	(<type>-id type)))
          (verbosity 3 (warn "register-type: "type", "host-id" -> "slave-id"\n"))
          (set (array-at %type-id-map/host->slave host-id) slave-id)
          (set (array-at %types slave-id) type)
          (eval-in-host `(register-type ',type))))

      (define-function type-object-for-id (host-id)
        (or (array-at %types (let ((slave-id (array-at %type-id-map/host->slave host-id)))
                               ;; we could make this smarter and only do the remap when there's an entry...
                               ;; but do we want to? wouldn't that hide some nasty bugs?
                               (safety 2
                                 (assert slave-id "type-object-for-id: no host->slave mapping exists for host type-id: "host-id", type: "(array-at %types host-id)))
                               slave-id))
            (error "type-object-for-id has failed for type id "host-id", known types are: "%types))))
;;;
;;; we are not being bootstrapped, therefore we need to instantiate <type> and <record> ourselves
;;;
  (define-function register-type (type)
    (set (array-at %types (<type>-id type)) type))

  (define-function type-object-for-id (type-id)
    (or (array-at %types type-id)
        (error "type-object-for-id has failed for type id "type-id", known types are: "%types)))

  (define-function %bootstrap-type (type-name type-id type-type-id slot-count)
    (let ((type-obj (allocate-object/heap type-type-id slot-count)))
      (set (<type>-id	type-obj)	type-id)
      (set (<type>-name	type-obj)	type-name)
      (register-type type-obj)
      type-obj))

  (define-function %bootstrap-record (type-name type-id super direct-slots)
    (let ((type-obj (%bootstrap-type type-name type-id type-id-of-<record> (+ (list-length slots-of-<type>)
                                                                              (list-length slots-of-<record>)))))
      (set (<record>-super		type-obj)		super)
      (set (<record>-direct-slots	type-obj)		direct-slots)
      (set (<record>-effective-slots	type-obj)		'not-yet-bootstrapped)
      type-obj))

  (set <type>	(%bootstrap-record '<type>		type-id-of-<type>	()	slots-of-<type>))
  (set <record>	(%bootstrap-record '<record>		type-id-of-<record>	<type>	slots-of-<record>)))

(assert (and <type> <record>))
(assert (= (<type>-id <type>) %first-type-id))
(assert (= (<type>-id <record>) (+ %first-type-id 1)))

(assert (= (type-object-for-id (<type>-id <type>)) <type>))
(assert (= (type-object-for-id (<type>-id <record>)) <record>))

(verbosity 2
  (warn "<type> is instantiated: "	<type>		", id: "	(<type>-id <type>)"\n")
  (warn "<record> is instantiated: "	<record>	", id: "	(<type>-id <record>)"\n"))

(assert (= 'not-yet-bootstrapped type-of))

(define-function type-of (obj)
  (type-object-for-id (type-id-of obj)))

(assert (not (= 'not-yet-bootstrapped type-of)))
(assert (= (type-of <type>) <record>))
(assert (= (type-of <record>) <record>))

(define-function name-of-type (type)
  (<type>-name type))

(define-function type-name-of (obj)
  (name-of-type (type-of obj)))

(define subtype?) ; forward

(define-function record-inherits-from? (type super)
  (and type
       (or (= type super)
           (and (subtype? (type-of type) <record>)
                (record-inherits-from? (<record>-super type) super)))))

(define-function subtype? (subtype supertype)
  (assert (and subtype supertype))
  (or (= subtype supertype)
      (record-inherits-from? subtype supertype)))

(assert (subtype? (type-of <type>) <record>))
(assert (subtype? <record> <type>))
(assert (not (subtype? <type> <record>)))

(define-function sanity-check-record-slots (record slots)
  (let ((f slots))
    (while (pair? f)
      (unless (symbol? (car f))
        (error "slot is not symbol?: "(car f)))
      (when (member? (car f) (cdr f))
        (error "slot '"(car f)"' multiply-defined in record: "record" "slots))
      (set f (cdr f)))))

(define-function %record/compute-effective-slots (type)
  (and type
       (subtype? (type-of type) <record>)
       (concat-list (%record/compute-effective-slots (<record>-super type))
                    (<record>-direct-slots type))))

(define-function record/compute-effective-slots (type)
  ;;(print "record/compute-effective-slots for type " (<type>-name type) " of type " (<type>-name (type-of type)) " ?= <record>" (= type <record>) "\n") ; TODO delme
  (assert (subtype? (type-of type) <record>) "record/compute-effective-slots called with a non-record type " type)
  (let ((slots (%record/compute-effective-slots type)))
    (sanity-check-record-slots type slots)
    slots))

(when-at-expand (not bootstrapping?)
  (set (<record>-effective-slots <type>)	(record/compute-effective-slots <type>))
  (set (<record>-effective-slots <record>)	(record/compute-effective-slots <record>)))

(assert (equal slots-of-<type> (<record>-effective-slots <type>)))
(assert (equal (concat-list slots-of-<type> slots-of-<record>) (<record>-effective-slots <record>)))

(define-function record/effective-slot-count (type)
  (list-length (<record>-effective-slots type)))

(define-function record/slot-index (type slot-name)
  (assert (is <record> type))
  (let ((i 0)
        (list (<record>-effective-slots type)))
    (while (and (pair? list)
                (not (= slot-name (car list))))
      (set list (cdr list))
      (incr i))
    (or (and (pair? list)
             i)
        (error "record-slot-index has failed for type "type", slot-name "slot-name))))

;; now that <type> and <record> is instantiated, we can implement type checking in the accessors.
;; let's also redefine the basic accessors that we have defined earlier.
(define-function %accessor-typecheck (expected-type-id slot-name object)
  (unless (= (type-id-of object) expected-type-id)
    (let ((expected-type (type-object-for-id expected-type-id))
          (actual-type (type-of object)))
      (unless (subtype? actual-type expected-type)
        ;; (warn "about to process an %accessor-typecheck failure, which may fail to properly print the error output\nslot name is "slot-name", expected-type-id is "expected-type-id", object's actual type id is "(type-id-of object)"\n")
        (error "type check failed for record slot accessor: expected type "expected-type", slot name "slot-name", got " actual-type))))
  object)

;; slot-value is a "choke-point" that we can override while loading and expanding
;; the level-shifted code. see compile-begin for more details, or compiled peg parsers
;; that inhibit the expansion of slot-value while generating the maru code.
(define-form slot-value (type-name slot-name object)
  (let* ((type (eval type-name *env*))
         (slot-index (record/slot-index type slot-name)))
    `(oop-at
      ,(if (feature typecheck-slot-access)
           `(%accessor-typecheck ,(<type>-id type) ',slot-name ,object)
         object)
      ,slot-index)))

;; sometimes (see e.g. compiled peg parsers) we prevent slot-value to get expanded to keep
;; the generated code a little less fragile to changes in the object layout. in those
;; situations, at a later time, when the generated code is expanded, we may
;; encounter set-slot-value forms, so let's provide them, too.
(define-form set-slot-value (type-name slot-name object value)
  (let* ((type (eval type-name *env*))
         (slot-index (record/slot-index type slot-name)))
    `(set-oop-at
      ,(if (feature typecheck-slot-access)
           `(%accessor-typecheck ,(<type>-id type) ',slot-name ,object)
         object)
      ,slot-index
      ,value)))

(define-function type/slot-count-of-instances (type)
  (cond
    ((subtype? (type-of type) <record>)	(record/effective-slot-count type))
    ((subtype? (type-of type) <type>)	0)
    (else				(error "type/slot-count-of-instances: called with something unexpected: " type))))

(define-function %make-record-accessors (type accessor)
  (assert (subtype? (type-of type) <record>) "%make-record-accessors called with a non-record type " type)
  (%make-accessor-forms (<type>-name type)
                        (<record>-direct-slots type)
                        (or (and (<record>-super type)
                                 (subtype? (<record>-super type) <record>)
                                 (record/effective-slot-count (<record>-super type)))
                            0)
                        accessor))

;; redefine the preliminary bootstrap accessors with full featured ones
(eval `(let ()
         ,@(%make-record-accessors <type> 'slot-value)
         ,@(%make-record-accessors <record> 'slot-value)))

(verbosity 2 (warn "type registry is alive\n"))

;;; at this point the type registry is bootstrapped, containing two types: <type> and <record>

(assert (= (type-of <type>)	<record>))
(assert (= (type-of <record>)	<record>))

(assert (= 2 (list-length (<record>-effective-slots <type>))))
(assert (= (+ 3 (list-length (<record>-effective-slots <type>))) (list-length (<record>-effective-slots <record>))))

(define-function new-type-instance (name type)
  (assert (subtype? type <type>))
  (let ((id (allocate-type-id))
        (result (allocate-object/heap (<type>-id type) (type/slot-count-of-instances type))))
    (verbosity 3 (warn "new <type> instance: " name ", id: " id"\n"))
    (set (<type>-name	result) name)
    (set (<type>-id	result) id)
    (register-type result)
    result))

(define-function new-<type> (name)
  (new-type-instance name <type>))

(define-form define-type (name)
  (let ((type (new-<type> name)))
    ;; TODO we want this to be defined already when the upcoming forms get expanded. but it feels like a kludge...
    (eval `(define ,name ,type))
    `(define ,name ,type)))

(define-function new-<record> (name super slots)
  (assert (or (not super) (and (not (pair? super)) (subtype? (type-of super) <type>))))
  (let ((type (new-type-instance name <record>)))
    (set (<record>-super		type) super)
    (set (<record>-direct-slots		type) slots)
    (set (<record>-effective-slots	type) (record/compute-effective-slots type))
    type))

;; args: name super slots . props
(define-form define-record (name . rest)
  (let ((super (pop rest))
        (slots (pop rest))
        (props rest))
    (set slots (map-with expand slots *env*))
    (set slots (list-remove () slots))
    (let ((record-type		(new-<record> name (eval super) slots))
          (accessor		'slot-value))
      (list-do prop props
        (case prop
          (cell-slot-access	(set accessor 'cell-at))
          (else			(error "define-record: unexpected property "prop))))
      ;; so that it's already available at expand time...
      (eval `(define ,name ,record-type))
      ;; ...and at runtime.
      `(let ((type-obj ,record-type))
         (define ,name type-obj)
         ,@(%make-record-accessors record-type accessor)
         type-obj))))

;; A memory layout maps a cell address to cell offsets, for code that works
;; with the target's raw memory layout (e.g. <header>): it has no instances,
;; no identity, no typecheck and no value semantics. It shares the record
;; slot machinery; its accessors read cells.
(define-form define-memory-layout (name super slots)
  ;; KLUDGE we punt by mapping it to DEFINE-RECORD
  `(define-record ,name ,super ,slots cell-slot-access))

;;; immediate type (i.e. a word with some tag bits)

(define-record <immediate-type> <type> (tag-value tag-width))

(define-function new-<immediate-type> (name tag-value tag-width)
  (let ((type (new-type-instance name <immediate-type>)))
    (set (<immediate-type>-tag-value	type) tag-value)
    (set (<immediate-type>-tag-width	type) tag-width)
    type))

(define-form define-immediate (name tag-value tag-width)
  `(define ,name ,(new-<immediate-type> name (eval tag-value) (eval tag-width))))

;;; boxed type (i.e. a full object with a header)

(define-record <boxed-type> <type>
  ;; NOTE: it's possible to allocate heap objects of any length and
  ;; then set whatever type we want on them. so, it's possible to
  ;; e.g. allocate a large opaque object, put <symbol> as its type,
  ;; and memcpy an arbitrary long cstring into the object payload.

  ;; The fixed number of cells in the payload, or () for a variable
  ;; body whose size is chosen at allocation time. A multi-cell payload
  ;; (e.g. <i64> on a 32-bit image) is copied in from an <array>.
  (payload-cell-count))

(define-function new-<boxed-type> (name payload-cell-count)
  (let ((type (new-type-instance name <boxed-type>)))
    (set (<boxed-type>-payload-cell-count type) payload-cell-count)
    type))

(define-function single-cell-boxed-type? (type)
  (and (is <boxed-type> type)
       (= 1 (<boxed-type>-payload-cell-count type))))

;; TODO rename to define-boxed-cell, or maybe define-boxed-cell-type
(define-form define-boxed-word (name . cell-count)
  `(define ,name ,(new-<boxed-type> name
                                    (if (pair? cell-count)
                                        (eval (car cell-count) *env*)
                                      1))))

(define-form define-boxed (name)
  `(define ,name ,(new-<boxed-type> name ())))

;;; classes

(define-form define-class (name basis fields)
  ;; TODO source-level compatibility. decide whether to delme.
  ;; TODO accessor regression: there used to be <peg>-result, now there's only a <parser>-result (inheritance)
  `(define-record ,name ,basis ,fields))

;;; field accesors

(define-function make-instance-accessors (var-name type-name slots)
  (when (pair? slots)
    (cons `(,(concat-symbols var-name '. (car slots))
             ()
             ((_)
              `(slot-value ,type-name ,(car slots) ,var-name)))
          (make-instance-accessors var-name type-name (cdr slots)))))

;; Bind symbol macros for each slot on VAR-NAME.SLOT-NAME.  TODO is
;; this really what we want? instead of e.g. binding the slot names as
;; local variables?
(define-form with-instance-accessors (var-name type-name . body)
  (let ((accessors	())
        (super		(eval type-name *env*)))
    (while (is <record> super)
      (list-do accessor (make-instance-accessors var-name
                                                 (<type>-name super)
                                                 (<record>-direct-slots super))
        (push accessors accessor))
      (set super (<record>-super super)))
    `(with-forms ,accessors
       ,@body)))

;;; constructors

(define-form new (type-name . inits)
  (let* ((i -1)
         (type (eval type-name *env*))
         (allocate-form `(allocate-object/heap ,(<type>-id type) ,(type/slot-count-of-instances type))))
    ;; TODO singletons for types whose instances have no slots?
    (if inits
        `(let ((_self_ ,allocate-form))
           ;; TODO the usefulness of this is questionable... delme and rename make to new?
           ,@(map (lambda (_init_)
                    (list 'set-oop-at '_self_ (incr i) _init_))
                  inits)
           _self_)
      allocate-form)))

(define-form new* (type . inits)
  ;; this one doesn't need to know the type at expand-time
  (let ((i -1))
    `(let* ((_type_ ,type)
            (_self_ (allocate-object/heap (<type>-id _type_)
                                          (type/slot-count-of-instances _type_))))
       ,@(map (lambda (_init_) (list 'set-oop-at '_self_ (set i (+ i 1)) _init_)) inits)
       _self_)))

(define-function %make-make-inits (env prefix inits)
  (when inits
    (let ((entry (first inits)))
      (when (= (first entry) 'when-at-expand) ; well, if we look at it as a DSL... or is it a KLUDGE?
        (set entry (expand entry env)))
      (when entry
        (cons `(set ,(concat-symbol prefix (first entry)) ,(second entry))
              (%make-make-inits env prefix (cdr inits)))))))

(define-form make (type . inits)
  `(let ((self (new ,type)))
     (with-instance-accessors self ,type
       ,@(%make-make-inits *env* 'self. inits)
       self)))

;;; built-in types

;; NOTE the vm-functions provided by the eval executable assume
;; a certain memory layout for the built-in types.
;; what actually happens is encoded in the executable, and if you change any of these
;; then you need to bootstrap to reflect the changes in the next executable.
;; types are represented in the target as successive integers.

;; NOTE these type definitions also encode the object layout in the
;; target, which may or may not be a good idea. maybe there should be
;; separate define-object-layout forms in the target code for that?

;; TODO type objects and their accessors should be serialized into the
;; compiled binary and this should be wrapped in a big (when-at-expand
;; bootstrapping? ...). this would also reflect the fact that editing
;; these and bringing it out of sync with the level-shifted binary is
;; not an option without grave consequences. such a setup would
;; hopefully also simplify the bootstrapping dance above.
(define-type		<data>)					; opaque blob; string/memory-block elements, buffers, the gc root vector

;; The unit type: exactly one value, and it is (), which serves as the
;; empty list, false, and the empty-cell (null) marker. No tag width: the
;; whole cell is the well-known value 0. Zero because zeroed memory is a
;; valid nil-filled region (bss, fresh pages, clear-cells), because nil
;; then coincides with the null pointer, and because the falsity test is
;; one comparison. The price is that nil,
;; null and uninitialised are indistinguishable at the cell level: code
;; that means "this cell is empty" says NIL?, it does not test the
;; truthiness of a raw cell. Not CL's nil, which as a type denotes the
;; empty type.
(define-immediate	<nil>		0 ())
(if-at-expand true
  (define-immediate	<long>			1 1)
  (define-boxed-word	<long>))				; provides a full-word integer, but bootstrap is about 25% slower
(define-record		<fixed>			() (function))
;;(define-boxed		<symbol>)				; a cstr is inline into the object's body
(define-record		<symbol>		() (name))

(define-record		<array>			() (size elements)) ; an array of oop's
(define-record		<memory-block>		() (size elements)) ; an array of raw bytes
(define-record		<string>		() (size elements))
;; TODO rename body to program-code, or maybe machine-code is better
;; NOTE not <function>: unlike <lower/function> this is a true closure, it
;; captures its defining env and context.
(define-record		<expr>			() (parameters body env ctx
                                                     (when-at-expand (feature track-expr-names)	name)
                                                     (when-at-expand (feature profiler)		profiler-counter)
                                                     (when-at-expand (feature debug-info)	source)))
(define-record		<form>			() (function symbol))	; these are expander lambda's
(define-record		<variable>		() (name value env index))
;; TODO rename to <environment>
(define-record		<env>			() (parent level offset bindings stable
                                                     (when-at-expand (feature debug-info)		name)))
(define-record		<context>		() (home env bindings callee))
(define-record		<pair>			() (head tail))

;; a heap object with a function pointer, and optionally a name.
(define-record <lower/function> ()
  (program-code
   (when-at-expand (feature track-expr-names)	name)
   (when-at-expand (feature profiler)		profiler-counter)))

;; <i32>/<i64> are fixed-width bit patterns: the name says only how many
;; bits the payload holds, not how the bits are interpreted. The operation
;; decides the interpretation; the dialect's <, / and arithmetic right
;; shift are the signed ones (as their machine instructions are), and the
;; unsigned variants have names of their own. <i64> is one cell on a
;; 64-bit image and two on a 32-bit one, so that a 32-bit host can carry
;; a full 64-bit value; target code only sees it on 64-bit targets.
(define-boxed-word <i32>)
(if-at-expand bootstrapping?
    (define-boxed-word <i64> (if (= 64 target/cell-size/bits) 1 2))
  (define-boxed-word <i64> (if (= 64 lower/cell-size/bits) 1 2)))

;; a word/cell/pointer in the lower realm, boxed, so that it can be
;; stored in the maru heap. sized like the running image's natural word.
(if-at-expand bootstrapping?
    (if-at-expand (= 64 target/cell-size/bits)
        (define <cell> <i64>)
      (define <cell> <i32>))
  (if-at-expand (= 64 lower/cell-size/bits)
      (define <cell> <i64>)
    (define <cell> <i32>)))

;; PRINTING.L is encoded before the vm-functions are defined, so while
;; evolving its CELL->LONG reference has to resolve against the previous
;; stage's host, which knows the accessors under their old names. This
;; cannot live in host-extras/slave-extras: BOOT.L loads PRINTING.L before
;; either of them. The real definition in vm-functions.l replaces it.
(when-at-expand (not (defined? 'cell->long)) ; evolving?
  (define cell->long	lower-cell->long)
  (define long->cell	long->lower-cell))

;; New types go at the end: the host binary's type ids must keep
;; matching the types that this source redefines while it evolves.
(define-type		<oop-vector>)				; N cells of oop's, traced by the GC

;; TODO why are some of these here, and some are vm-functions? unify one way or another!

;; A form, not a function: it must be one comparison at any *safety*
;; level, and IS cannot provide that -- SETUP-TARGET.L:53-54 enables
;; optimize-space, which disables optimize-speed, leaving IS as
;; (= type (type-of obj)).
;; The tested value is () itself, not the literal 0: 0 is a number, ()
;; is the nil cell. The () literal is encoded from the nil type's
;; declaration (the compiler emits the immediate type's tag value), so
;; this stays correct if nil ever becomes a tagged value.
;; NOTE if this is ever used in the genesis env it needs a shim: a raw
;; cell read there is a host object, and (= () carrier) is false.
(define-form nil? (obj)
  `(= () ,obj))

;; TRUE? is NIL?'s complement. A form, like NIL?, so that both realms
;; expand it the same way: in compiled code it becomes (not (= () obj)),
;; and in the genesis env NIL? and NOT resolve to the genesis shims.
(define-form true? (obj)
  `(not (nil? ,obj)))

(define-function long?		(obj)	(= <long>	(type-of obj)))
(define-function expr?		(obj)	(= <expr>	(type-of obj)))
(define-function variable?	(obj)	(= <variable>	(type-of obj)))

(when-at-expand bootstrapping?
  ;; host-slave leakage: let's map the following host types to their
  ;; respective slave equivalents, so that calling the slave's TYPE-OF
  ;; on one of their instances will return the slave type object
  ;; instead of that of the host's. this is mainly needed to
  ;; seamlessly interact with the data returned by the host's reader
  ;; while we are inside the slave; e.g. to be able to install
  ;; <selector> methods on these types in the slave, and expect them
  ;; to be called when e.g. DO-PRINT is called in the slave on some
  ;; source code returned by the host's reader.
  (list-do entry
           `((""	,<string>)
             (42	,<long>)
             (t		,<symbol>)
             ((1)	,<pair>)
             (()	,<nil>)		; the empty list: the host's () maps to the slave's nil
             )
    (apply (lambda (instance type)
             (set (array-at %type-id-map/host->slave (type-id-of instance))
                  (<type>-slave-id type))
             (assert (= (type-of instance) type)))
           entry))
  (verbosity 2
    (warn "host->slave type mapping:\n")
    (types-do type
      (let ((id (<type>-id type)))
        (warn "  "type": " id " -> "(array-at %type-id-map/host->slave id)"\n")))))
