;;; -*- mode: lisp; coding: us-ascii -*-
;;;
;;; This file contains any temporary extra definitions that are needed
;;; in the slave module while evolving from the previous stage.
;;;

;; The previous stage knows the shift operator under its old name; the
;; evaluator sources (e.g. the BOX/UNBOX form bodies) are encoded in the
;; slave env.
(define arithmetic-shift bitwise-shift)

(eval-in-host
 `(when-at-expand (feature debug-info)
    (assert (= "slave" (<env>-name ,*globals*)))))
