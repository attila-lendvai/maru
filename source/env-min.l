;;; -*- mode: lisp; coding: us-ascii -*-

;; NOTE this file loads before TYPES.L, so NIL? is not available yet; and a
;; bare IT binding (AIF, AWHEN) leaves the realm of the tested value open.
;; DEFINED? returns a <variable> or nil, so compare against ().
(define-function variable-value (env name)
  ;;(safety 3 (assert (= 0 (unbox <long> (<env>-level env)))) "variable-value called with non-toplevel env "env)
  (let ((var (defined? name env)))
    (if (= () var)
        (error "variable-value: '"name"' is not defined in env "env)
      (<variable>-value var))))

(define-function maybe-variable-value (env name)
  (let ((var (defined? name env)))
    (if (= () var) () (<variable>-value var))))

(define-function set-variable-value (env name value)
  ;;(safety 3 (assert (= 0 (unbox <long> (<env>-level env)))) "set-variable-value called with non-toplevel env "env)
  ;;(safety 3 (or (symbol? name) (fatal "set-variable-value called with a non-symbol name")))
  ;;(debug (platform/diag-print "set-variable-value for " (string (symbol->string name)) "\n"))
  (let ((var (defined? name env)))
    (if (= () var)
        (environment-define env name value)
      (set (<variable>-value var) value)))
  value)
