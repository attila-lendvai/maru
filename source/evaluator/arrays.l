;;; -*- mode: lisp; coding: us-ascii -*-

;; TODO this is only slightly different from what is in source/buffer.l.
;; maybe try to merge them by eliminating the differences between the level-shifted code and normal maru code.
;; TODO this has no proper bounds checking. decide whether it's really a good idea to just return nil when index is out of range
(define-form define-vector-accessors (type-name basename elements-are-pointers? accessor copier mover element-size-in-bytes)
  ;; TODO this assert itself is broken, probably due to some peciuliarity of define-form/target
  ;;(assert (or (not elements-are-pointers?) (= element-size-in-bytes +word-size-in-bytes+)))
  (let ((setter-name (concat-symbols 'set- basename 'at))
        (getter-name (concat-symbol basename 'at))
        (length-name (concat-symbol basename 'length))
        (append-name (concat-symbol basename 'append))
        (insert-name (concat-symbol basename 'insert))
        (zeroed-name (concat-symbol basename 'ensure-zero-terminated)))
    `(let ()

       (define-function ,length-name (obj)
         (unbox <long> (slot-value ,type-name size obj)))

       (define-function ,getter-name (obj idx)
         (safety 2 (unless (and (is ,type-name obj) (<= 0 idx)) (fatal (string ,(symbol->string getter-name)) ": called with object of type" (type-of obj) ", index " idx)))
         (let ((elements (slot-value ,type-name elements obj))
               (size     (,length-name obj)))
           (and (< idx size)
                (,accessor elements idx))))

       (define-function ,setter-name (obj idx val)
         (safety 2 (or (and (is ,type-name obj) (<= 0 idx)) (fatal (string ,(symbol->string setter-name)) ": called with object of type " (type-of obj) ", index " idx)))
         (let* ((elements	(slot-value ,type-name elements obj))
                (size		(,length-name obj))
                (capacity	(if elements
                                    (/ (gc/object-size elements)
                                       ,element-size-in-bytes)
                                  0)))
           (unless (< idx capacity)
             (when (= 0 capacity)
               (set capacity 4)) ; start from a reasonably not-small number
             (while (not (< idx capacity))
               (set capacity (* capacity 2)))
             (gc/let* ((new-elements (,@(if elements-are-pointers? '(allocate <data>) '(allocate-data))
                                        (* capacity ,element-size-in-bytes)))) ; note: gc/protect is not strictly necessary here, because we store it before any new allocation
               (,copier elements new-elements size)
               (set elements (set (slot-value ,type-name elements obj) new-elements))))
           (when (<= size idx)
             ;; record the largest ever written index + 1 (aka size) in the size slot
             (set (slot-value ,type-name size obj) (box <long> (+ 1 idx))))
           (set (,accessor elements idx) val)))

       (define-function ,append-name (obj val)
         (,setter-name obj (,length-name obj) val))

       (define-function ,insert-name (obj idx value)
         (safety 2 (or (and (is ,type-name obj) (<= 0 idx)) (fatal (string ,(symbol->string insert-name)) ": called with object of type " (type-of obj) ", index " idx)))
         (let ((size (,length-name obj)))
           (when (< idx size)
             ;; TODO how about insering far out into the new territory?
             (,append-name obj 0)    ; ensure that we have enough room, and that the size slot gets updated
             (when (< idx size)
               (let* ((elements	(slot-value ,type-name elements obj))
                      (src	(+ elements (* idx ,element-size-in-bytes)))
                      (dest	(+ src ,element-size-in-bytes)))
                 (,mover src dest (- size idx))))))
         (,setter-name obj idx value))

       (define-function ,zeroed-name (obj)
         (if (gc/read-only-object? obj)
             (safety 3 (or (and (is ,type-name obj) (not (,getter-name obj (,length-name obj)))) (fatal (string ,(symbol->string zeroed-name)) "an ensure-zero-terminated function was called on a read-only object that is not zero terminated")))
           (let ((size (,length-name obj)))
             (,setter-name obj size 0)
             ;; reset back the length
             (set (slot-value ,type-name size obj) (box <long> size))))
         obj))))

(define-vector-accessors <array>	array-		true	oop-at		copy-oops	platform/move-oops	+word-size-in-bytes+)
(define-vector-accessors <string>	string-		()	byte-at		copy-bytes	platform/move-bytes	1)

;;; NOTE: memory-block is currently only used by the assembler and jit
;;; experiments

(when-at-expand (feature memory-block)
  ;; FIXME: if these two when-at-expand's are merged, then a set form
  ;; transform (expand/encode/etc) happens differently and it fails to
  ;; load.
  (define-vector-accessors <memory-block>	memory-block/	()	byte-at		copy-bytes	platform/move-bytes	1))

(when-at-expand (feature memory-block)

;; TODO decide where the DEFINE-VM-FUNCTION should be and make it uniform
;; TODO conditionalize this on a feature?
(define-vm-function memory-block ((capacity <long> 0))
  (make <memory-block>
    (size	(box <long> 0))
    (elements	(when (> capacity 0)
                  (allocate-data capacity)))))

(define-vm-function memory-block->lower/function ((array <memory-block>))
  (make <target-function>
    (program-code	(slot-value <memory-block> elements array))))

(define-vm-function (memory-block/length ()) ((array <memory-block>))
  (box <long> (memory-block/length array)))

;; memory-block/at accessor is byte sized
(define-vm-function (memory-block/at ()) ((array <memory-block>) (idx <long>))
  (box <long> (memory-block/at array idx)))

(define-vm-function (set-memory-block/at ()) ((array <memory-block>) (idx <long>) value)
  (typecase value
    (<long>
     ;; TODO add error reporting? this only writes out the lowest
     ;; byte of the value.
     (set (memory-block/at array idx) (unbox <long> value)))
    (<cell>
     ;; ensure the array has enough capacity
     (set (memory-block/at array (+ idx +word-size-in-bytes+)) 0)
     (set (cell-at (<memory-block>-elements array) idx)
          (unbox <cell> value)))
    (else
     (error "set-memory-block/at doesn't know how to handle value: "value)))
  value)

;; cell-at accessor is target cell sized
(with-forms
    ((with-bounds-checking
         (body
          `(begin
             (safety 2 (let ((header (gc/header-of base)))
                         (assert (and (gc/valid-header-canary? header)
                                      (<= 0 byteindex)
                                      (<= (+ byteindex +word-size-in-bytes+) (<header>-size header)))
                                 "[set-]cell-at: trying to access beyond the gc chunk boundaries")))
             ,@body))))

  (define-vm-function (cell-at ()) (base (byteindex <long>))
    (with-bounds-checking
        (box <cell> (cell-at base byteindex))))

  (define-vm-function (set-cell-at ()) (base (byteindex <long>) value)
    (with-bounds-checking
        (set (cell-at base byteindex)
             (typecase value
               (<cell>	(unbox <cell> value))
               ;; FIXME should it allow <long> at all?
               (<long>		value)
               (else (error "set-cell-at called with an unexpected type: "(type-of value))))))))

;; Width-explicit cell access for the genesis builder.  The 64-bit host
;; carries both widths in one host cell; the i32 accessors compose and
;; split bytes so that they never clobber the neighbouring cell.
(when-at-expand (= 64 +word-size-in-bits+)

(define-vm-function (i32-at ()) ((array <memory-block>) (byteindex <long>))
  (let ((value 0)
        (i 0))
    (while (< i 4)
      (set value (bitwise-or value
                             (bitwise-shift (memory-block/at array (+ byteindex i))
                                            (* i 8))))
      (incr i))
    (box <i32> value)))

(define-vm-function (set-i32-at ()) ((array <memory-block>) (byteindex <long>) value)
  (let ((raw (typecase value
               (<long>	(unbox <long> value))
               (<i32>	(unbox <i32> value))
               (else	(error "set-i32-at: don't know how to handle value: "value)))))
    ;; ensure capacity
    (set (memory-block/at array (+ byteindex 3)) 0)
    (let ((i 0))
      (while (< i 4)
        (set (memory-block/at array (+ byteindex i))
             (bitwise-and (bitwise-shift raw (- (* i 8))) 0xff))
        (incr i)))
    value))

(define-vm-function (i64-at ()) ((array <memory-block>) (byteindex <long>))
  (box <i64> (cell-at (<memory-block>-elements array) byteindex)))

(define-vm-function (set-i64-at ()) ((array <memory-block>) (byteindex <long>) value)
  ;; ensure capacity
  (set (memory-block/at array (+ byteindex 7)) 0)
  (typecase value
    (<long>
     (set (cell-at (<memory-block>-elements array) byteindex)
          (unbox <long> value)))
    (<i64>
     (set (cell-at (<memory-block>-elements array) byteindex)
          (unbox <i64> value)))
    (else
     (error "set-i64-at: don't know how to handle value: "value)))
  value)

) ; (= 64 +word-size-in-bits+)

(define-function memory-block/ensure-capacity/cell (array cell-index)
  (set (memory-block/at array (- (* (+ cell-index 1) +word-size-in-bytes+)
                                1))
       0))

(define-function to-lower-array (obj offset)
  (let ((lower-array (memory-block 4))
        (i offset))
    (typecase obj
      (<undefined>)
      (<array>
       (let ((limit (+ 1 (array-length obj))))
         (while (< i limit)
           (memory-block/ensure-capacity/cell lower-array i)
           ;; NOTE: we can't cache the elements slot, because it's
           ;; changing when the array grows.
           (set (oop-at (<memory-block>-elements lower-array) i)
                (string->C-string (array-at obj i)))
           (incr i))))
      (<pair>
       (while (pair? obj)
         (memory-block/ensure-capacity/cell lower-array i)
         (set (oop-at (<memory-block>-elements lower-array) i)
              (string->C-string (pop obj)))
         (incr i)))
      (else (error "to-lower-array: cannot handle passed obj of type "(type-of obj))))
    lower-array))

) ; (feature memory-block)

(define-vm-function string-insert-all ((str <string>) (idx <long>) (insertion <string>))
  (string-do char insertion
    (string-insert str idx char)
    (incr idx))
  str)

(define-function string-append-all (str val)
  (string-insert-all str (string-length str) val))

;; KLUDGE a quick hack to proceed with build.l
(define-vm-function set-string-length ((obj <string>) (len <long>))
  (set (slot-value <string> size obj)
       (box <long> len)))

;; WARNING libc's strcmp, and maybe even memcmp, are not necessarily reliable for
;; sorting strings. see: https://stackoverflow.com/questions/36518931/what-does-strcmp-return-if-two-similar-strings-are-of-different-lengths

(define-function string-compare (str-a str-b)
  (safety 2 (or (and (is <string> str-a) (is <string> str-b)) (fatal "string-compare: called with non-string")))
  (let* ((len-a	(string-length str-a))
         (len-b	(string-length str-b))
         (buf-a	(<string>-elements str-a))
         (buf-b	(<string>-elements str-b))
         (limit	(min len-a len-b))
         (diff	0)
         (i	0))
    (while (and (< i limit)
                (= 0 (set diff (- (byte-at buf-a i)
                                  (byte-at buf-b i)))))
      (incr i))
    (cond
      ((or (not (= 0 diff))
           (= len-a len-b))
       diff)
      ((< len-a len-b)
       (- 0 (byte-at buf-b len-a)))
      (else ;; (> len-a len-b)
       (- (byte-at buf-a len-b) 0)))))

;; we need this because in the target `=` is compiled to a dumb
;; non-dispatching integer comparison. if we want to share the
;; codebase between the kernel and the vm, then we probably need to
;; retain a separate string=. alternatively, we could smarten up the
;; way `=` is compiled, but that would slow down every comparison.
(define-function string= (a b)
  (= 0 (string-compare a b)))

;; NOTE there's a variant of this in sequences.l, but it's not trivial to merge them.
(define-function array-binary-search (array item comparator inserter)
  (let ((lo 0)
        (hi (- (array-length array) 1)))
    (while (<= lo hi)
      (let* ((mid	(/ (+ lo hi) 2))
             (candidate	(array-at array mid))
             (res	(comparator item candidate)))
        (cond
          ((< res 0)	(set hi (- mid 1)))
          ((> res 0)	(set lo (+ mid 1)))
          (else		(return candidate)))))
    (if inserter
        (inserter array lo item)
      ())))
