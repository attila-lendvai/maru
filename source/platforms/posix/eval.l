;;; -*- mode: lisp; coding: us-ascii -*-

(load "source/platforms/libc/eval.l")

;; replace libc's main to define both features
(define-function main (argc argv)
  (main/common argc argv
               libc/stdin libc/stdout libc/stderr
               (lambda ()
                 (environment-define *maru* 'feature/platform/libc  true)
                 (environment-define *maru* 'feature/platform/posix true))))
