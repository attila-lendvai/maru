;;; -*- mode: lisp; coding: us-ascii -*-

;; TODO introduce an array-kind type and turn most of this into mere functions
;; TODO audit this for the two use-cases: idx is bytes or cells
;; TODO this has no proper bounds checking. decide whether it's really a good idea to just return nil when index is out of range
(define-form define-vector-accessors (type-name basename element-type accessor copier mover element-size-in-bytes)
  ;; TODO this assert itself is broken, probably due to some peciuliarity of define-form/target
  ;;(assert (or (not (= element-type '<oop-vector>)) (= element-size-in-bytes target/cell-size/bytes)))
  (let ((setter-name (concat-symbols 'set- basename 'at))
        (getter-name (concat-symbol basename 'at))
        (length-name (concat-symbol basename 'length))
        (append-name (concat-symbol basename 'append))
        (insert-name (concat-symbol basename 'insert))
        (ensize-name (concat-symbol basename 'ensure-size))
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

       (define-function ,ensize-name (obj needed-size)
         (safety 2 (or (is ,type-name obj) (fatal (string ,(symbol->string ensize-name)) ": called with object of type " (type-of obj) ", needed-size " needed-size)))
         (let* ((elements	(slot-value ,type-name elements obj))
                (size		(,length-name obj))
                ;; elements, not bytes: ALLOCATE-OOP-VECTOR counts cells,
                ;; ALLOCATE-BYTES counts bytes.
                (capacity	(if (true? elements)
                                    (/ (gc/object-size elements)
                                       ,element-size-in-bytes)
                                  0)))
           (unless (<= needed-size capacity)
             (when (zero? capacity)
               (set capacity 4)) ; start from a reasonably not-small number
             (until (<= needed-size capacity)
               (set capacity (* capacity 2)))
             (gc/let* ((new-elements (,@(if (= element-type '<oop-vector>) '(allocate-oop-vector) '(allocate-bytes))
                                      capacity))) ; note: gc/protect is not strictly necessary here, because we store it before any new allocation
               (,copier elements new-elements size)
               (set elements (set (slot-value ,type-name elements obj) new-elements))))
           (when (<= size needed-size)
             ;; we are growing it beyond the current size
             (set (slot-value ,type-name size obj) (box <long> needed-size)))
           obj))

       (define-function ,setter-name (obj idx val)
         (safety 2 (or (and (is ,type-name obj) (<= 0 idx)) (fatal (string ,(symbol->string setter-name)) ": called with object of type " (type-of obj) ", index " idx)))
         (,ensize-name obj (+ idx 1))  ; ensure space for it
         (set (,accessor (slot-value ,type-name elements obj) idx) val))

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
         (safety 2 (or (is ,type-name obj) (fatal (string ,(symbol->string zeroed-name)) ": called with object of type " (type-of obj))))
         (if (gc/in-read-only-space? obj)
             (safety 3 (or (and (is ,type-name obj) (not (,getter-name obj (,length-name obj)))) (fatal (string ,(symbol->string zeroed-name)) ": an ensure-zero-terminated function was called on an object in the read-only space that is not zero terminated")))
           (let ((size (,length-name obj)))
             (,setter-name obj size 0)
             ;; reset back the length
             (set (slot-value ,type-name size obj) (box <long> size))))
         obj))))

(define-vector-accessors <array>	array-		<oop-vector>	cell-at		copy-oops	platform/move-oops	target/cell-size/bytes)
(define-vector-accessors <string>	string-		<data>		i8-at		copy-bytes	platform/move-bytes	1)

(when-at-expand (feature memory-block)
  ;; FIXME: if these two when-at-expand's are merged, then a set form
  ;; transform (expand/encode/etc) happens differently and it fails to
  ;; load.
  (define-vector-accessors <memory-block>	memory-block/	<data>	i8-at		copy-bytes	platform/move-bytes	1))

(when-at-expand (feature memory-block)

;; TODO decide where the DEFINE-VM-FUNCTION should be and make it uniform
(define-vm-function memory-block ((capacity <long> 0))
  (make <memory-block>
    (size	(box <long> 0))
    (elements	(when (> capacity 0)
                  (allocate-bytes capacity)))))

(define-vm-function memory-block->lower/function ((array <memory-block>))
  (make <lower/function>
    (program-code	(slot-value <memory-block> elements array))))

(define-vm-function (memory-block/length ()) ((array <memory-block>))
  (box <long> (memory-block/length array)))

;; memory-block accessors are byte indexed
;; TODO memory-block/at should be called i8-at, but the macrology above doesn't allow
(define-vm-function (i8-at ()) ((array <memory-block>) (byteindex <long>))
  (box <long> (memory-block/at array byteindex)))

(define-vm-function (set-i8-at ()) ((array <memory-block>) (byteindex <long>) (value <long>))
  ;; TODO? add error reporting for out of range values
  (set (memory-block/at array byteindex) value)
  (box <long> value))

(define-vm-function (i32-at ()) ((array <memory-block>) (byteindex <long>))
  (box <i32> (i32-at (<memory-block>-elements array) byteindex)))

(define-vm-function (set-i32-at ()) ((array <memory-block>) (byteindex <long>) value)
  (memory-block/ensure-size array (+ byteindex 4))
  (typecase value
    (<long>
     ;; TODO? add error reporting for out of range values
     (set (i32-at (<memory-block>-elements array) byteindex) (unbox <long> value)))
    (<i32>
     (set (i32-at (<memory-block>-elements array) byteindex) (unbox <i32> value)))
    (else
     (error "set-i32-at: don't know how to handle value: "value)))
  value)

(when-at-expand (= 64 target/cell-size/bits)

(define-vm-function (i64-at ()) ((array <memory-block>) (byteindex <long>))
  (box <i64> (i64-at (<memory-block>-elements array) byteindex)))

(define-vm-function (set-i64-at ()) ((array <memory-block>) (byteindex <long>) value)
  (memory-block/ensure-size array (+ byteindex 8))
  (typecase value
    (<long>
     ;; TODO? add error reporting for out of range values
     (set (i64-at (<memory-block>-elements array) byteindex) (unbox <long> value)))
    (<i64>
     (set (i64-at (<memory-block>-elements array) byteindex) (unbox <i64> value)))
    (else
     (error "set-i64-at: don't know how to handle value: "value)))
  value)

) ; (= 64 target/cell-size/bits)

(define-function memory-block/ensure-size/cell (array cell-index)
  (memory-block/ensure-size array (* (+ cell-index 1) target/cell-size/bytes)))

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
                (= 0 (set diff (- (i8-at buf-a i)
                                  (i8-at buf-b i)))))
      (incr i))
    (cond
      ((or (not (= 0 diff))
           (= len-a len-b))
       diff)
      ((< len-a len-b)
       (- 0 (i8-at buf-b len-a)))
      (else ;; (> len-a len-b)
       (- (i8-at buf-a len-b) 0)))))

;; we need this because in the target `=` is compiled to a dumb
;; non-dispatching integer comparison. if we want to share the
;; codebase between the kernel and the vm, then we probably need to
;; retain a separate string=. alternatively, we could smarten up the
;; way `=` is compiled, but that would slow down every comparison.
(define-function string= (a b)
  (= 0 (string-compare a b)))
