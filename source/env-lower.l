;;; -*- mode: lisp; coding: us-ascii -*-

(require "source/env-min.l")

;; TODO find the set of necessary primitives and install them as <target-function>
;; and then use those primitives to implement here whatever else is needed.

;; this could be a visitor function using closures, but results in some 5-10% slowdown when used in find-local-variable
(define-form %env-do-reverse (env . body)
  `(let* ((-bindings-	(<env>-bindings ,env))
          (-index-	(array-length -bindings-))
          (__result	())
          (__vars	(<array>-elements -bindings-))) ; an early optimization that will bite us somewhere down the road...
     (while (and (not __result)
                 (<= 0 (decr -index-)))
       (let ((-variable- (cell-at __vars -index-)))
         (set __result (let () ,@body))))
     __result))

(define-function find-local-variable (env name)
  (safety 2 (assert (is <env> env) "find-local-variable: env is not an <env>: "env))
  (safety 2 (assert (symbol? name) "find-local-variable: name is not a <symbol>: "name))
  (%env-do-reverse env
    (and (= name (<variable>-name -variable-))
         -variable-)))
