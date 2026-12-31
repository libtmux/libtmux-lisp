(load (merge-pathnames "../tools/load.lisp" *load-truename*))
(asdf:load-system "libtmux")

;;; docs:program
(defun run-owned-programs (&key (program "tmux"))
  "Run one program to its exit and stop another; return what each reported."
  (libtmux:with-daemon (daemon :program program)
    (libtmux:with-client (client :program (libtmux:daemon-program daemon)
                                 :socket-path
                                 (libtmux:daemon-socket-path daemon))
      (let ((result (libtmux:run-program
                     client '("/bin/sh" "-c" "echo built; exit 7"))))
        (list (libtmux:result-exit-status result)
              (libtmux:result-output result)
              (libtmux:with-program (owner client '("/bin/sleep" "600"))
                (libtmux:terminate-program owner)
                (libtmux:result-signal (libtmux:wait-program owner))))))))
;;; docs:end

(destructuring-bind (status output signal) (run-owned-programs)
  (assert (eql 7 status))
  (assert (uiop:string-prefix-p (format nil "built~%") output))
  (assert (eql 15 signal))
  (assert (zerop (length (libtmux:pending-daemon-cleanups))))
  (format t "OWNED PROGRAM PASS: status ~D, signal ~D~%" status signal))
