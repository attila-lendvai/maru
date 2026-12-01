;;; -*- mode: lisp; coding: us-ascii -*-
;;;
;;; This file contains any temporary extra definitions that are needed
;;; in the host env while evolving from the previous evolutionary
;;; stage.
;;;

;; Mark the fact that we are evolving from the previous stage.
(set evolving? true)
(eval-in-slave '(set evolving? true))

;;;
;;; Temporary definitions that are needed to enable our host to bootstrap us.
;;;

;; Make sure that the profiler is not compiled in when evolving. This
;; may only be necessary for maru.9 -> maru.10 because the profiler
;; seems to be broken in maru.9, and the --define interface is not
;; compatible (maru.9 lacks the true/false recognition). (evolving)
(define feature/profiler/build false)

(define-boxed-word <i64>)
(define-boxed-word <i32>)

;; The previous stage knows the shift operator under its old name; the
;; assembler and the ELF writers are loaded into the host env.
(define arithmetic-shift bitwise-shift)

;; The previous stage knows the function object under its old name; the
;; compiler sources (e.g. the ARM emitters name their comments) are
;; encoded in the host env.
(define <lower/function>-name <target-function>-name)

(define i8-at memory-block/at)
(define set-i8-at set-memory-block/at)

(define-function i32-at (obj idx)
  (error "dummy i32-at called"))

(define-function set-i32-at (obj idx value)
  (error "dummy set-i32-at called"))

(define-function i64-at (obj idx)
  (error "dummy i64-at called"))

(define-function set-i64-at (obj idx value)
  (error "dummy set-i64-at called"))
