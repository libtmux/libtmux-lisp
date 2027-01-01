(in-package #:libtmux.tests)

(in-suite program-hooks-integration)

;;; What a user's hooks, and a pipe of a user's, do beside an owned program.

(defun fixture-file (fixture name)
  (concatenate 'string (namestring (fixture-directory fixture)) name))

(defun set-slow-hook (fixture event seconds)
  "Set EVENT's hook to wait SECONDS and then print; return the two files it touches.
It touches the first when it starts, and the second right before it prints."
  (let ((entered (fixture-file fixture "entered")) (ended (fixture-file fixture "ended")))
    (fixture-ok fixture "set-hook" "-g" event
                (format nil "run-shell 'touch ~A; sleep ~D; touch ~A; echo saved'"
                        entered seconds ended))
    (values entered ended)))

(defun check-server-outlives-hook (fixture ended label)
  "Wait until the slow hook has printed; check that the user's session is still there.
Before tmux 3.8 its server exits at that moment if the client that waited is gone."
  (is (await-file ended) "~A: the hook did not end" label)
  (sleep 1/2)
  (is (equal (format nil "$0 fixture~%")
             (handler-case (fixture-sessions fixture)
               (error (condition) (princ-to-string condition))))
      "~A: the sessions changed" label))

(test owned-program-close-does-not-wait-for-a-hook
  ;; Tmux has removed the pane long before the hook ends.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((owner (libtmux:start-program client '("/bin/sleep" "1000"))))
        (multiple-value-bind (entered ended) (set-slow-hook fixture "after-kill-pane" 8)
          (handler-case (libtmux:close-program owner :timeout 7)
            (libtmux:libtmux-error (condition)
              (fail "The close signalled ~S: ~A" (type-of condition) condition)))
          (is (probe-file entered))
          (is (not (probe-file ended)))
          (is (eq :closed (libtmux:program-state owner)))
          ;; The client was left to run on, and ends with the hook.
          (is (not (await-left-children 1/20)))
          (check-server-outlives-hook fixture ended "close"))
        (is (await-left-children))))))

(test owned-program-start-left-during-a-hook-ends-neither-server-nor-session
  (loop
    for kind in '(:cancel :throw)
    do (with-tmux-fixture (fixture)
         (with-owned-program-client (client fixture)
           (multiple-value-bind (entered ended) (set-slow-hook fixture "after-new-session" 3)
             (let* ((token (libtmux:make-cancellation-token))
                    (starter sb-thread:*current-thread*)
                    (thread
                      (sb-thread:make-thread
                       (lambda ()
                         (when (await-file entered)
                           (ecase kind
                             (:cancel (libtmux:cancel token))
                             (:throw (sb-thread:interrupt-thread
                                      starter (lambda () (throw 'left :thrown)))))))))
                    (left (catch 'left
                            (handler-case
                                (libtmux:start-program
                                 client '("/bin/sleep" "1000") :cancel-token token :timeout 30)
                              (libtmux:libtmux-error (condition) (type-of condition))))))
               (sb-thread:join-thread thread)
               (is (eq left (ecase kind
                              (:cancel 'libtmux:command-cancelled)
                              (:throw :thrown)))
                   "~A: the start ended with ~S" kind left))
             (is (equal (format nil "$0 fixture~%") (fixture-sessions fixture))
                 "~A: a session was left" kind)
             (check-server-outlives-hook fixture ended kind))))))

(test owned-program-ignores-hooks-that-fail-print-or-both
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (loop
        ;; The second of two hooks resets the exit status that the first one
        ;; left, but not the message. The last prints a byte that is no UTF-8.
        for (label . commands) in '(("fails and prints" "run-shell 'echo noise; exit 1'")
                                    ("fails, then succeeds"
                                     "kill-window -t nosuch" "run-shell true")
                                    ("prints Latin-1" "run-shell 'printf \"caf\\351\\n\"'"))
        ;; Each event is that of one step of the run.
        do (dolist (event '("after-new-session" "after-set-option" "after-display-message"
                            "after-capture-pane" "after-kill-pane"))
             (fixture-command fixture "set-hook" "-gu" event)
             (loop for command in commands for index from 0
                   do (fixture-command fixture "set-hook" "-g"
                                       (format nil "~A[~D]" event index) command)))
           (handler-case
               (let ((owner (libtmux:start-program client '("/bin/sh" "-c" "exit 7"))))
                 (is (eql 7 (libtmux:result-exit-status (libtmux:wait-program owner))))
                 (libtmux:close-program owner)
                 (is (eq :closed (libtmux:program-state owner))))
             (libtmux:libtmux-error (condition)
               (fail "A hook that ~A: ~S: ~A" label (type-of condition) condition))))
      (is (equal (format nil "$0 fixture~%") (fixture-sessions fixture))))))

(test owned-program-start-takes-no-row-of-a-hook
  ;; Tmux tells a hook the format that the start asked for, mark and all. This one
  ;; prints it for the user's pane. The start's own row is cut in two ways, and
  ;; last the reply is the user's pane alone.
  (loop
    for (label . edit) in (list (cons "cut row" (lambda (row) (subseq row 0 34)))
                                (cons "empty row" (constantly ""))
                                (cons "other pane" nil))
    do (with-tmux-fixture (fixture)
         (with-owned-program-client (client fixture)
           (fixture-ok fixture "set-hook" "-g" "after-new-session"
                       "display-message -p -t fixture: '#{E:hook_flag_F}'")
           (let ((transport (make-instance 'edited-reply-transport))
                 (processes (fixture-processes fixture)))
             (setf (slot-value client 'libtmux::transport) transport
                   (slot-value client 'libtmux::timeout) 20
                   (edit transport)
                   (lambda (step text)
                     (if (string/= step "new-session")
                         text
                         (let* ((lines (uiop:split-string text :separator '(#\Newline)))
                                (own (position-if (lambda (line) (eql 32 (position #\| line)))
                                                  lines)))
                           (is (search "|%0|" (nth (1+ own) lines))
                               "The hook did not repeat the row: ~S" lines)
                           (if edit
                               (setf (nth own lines) (funcall edit (nth own lines)))
                               (setf lines (append (subseq lines 0 own)
                                                   (nthcdr (1+ own) lines))))
                           (format nil "~{~A~^~%~}" lines)))))
             (handler-case
                 (let ((result (libtmux:run-program client '("/bin/sh" "-c" "exit 7"))))
                   (is-true edit "The start took the user's pane")
                   (is (eql 7 (libtmux:result-exit-status result))))
               (libtmux:program-start-failed (condition)
                 (is (null edit) "~A: ~A" label condition)
                 (is (typep (libtmux:error-cause condition) 'libtmux:program-replaced))
                 (let ((name (slot-value (libtmux:error-program condition)
                                         'libtmux.internal::name)))
                   (is (search name (libtmux:error-message condition)))
                   (fixture-ok fixture "kill-session" "-t" (format nil "=~A" name)))))
             (is (equal processes (fixture-processes fixture))
                 "~A: the user's pane changed" label)
             (is (equal (format nil "$0 fixture~%") (fixture-sessions fixture))))))))

(test owned-program-wait-lets-a-pipe-finish
  ;; The pipe's command starts to read late. Until then most of the output is
  ;; still in tmux, and removing the pane would cut it from the user's log.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((log (fixture-file fixture "log")))
        (flet ((wait-beside-pipe (command timeout)
                 (libtmux:with-program
                     (owner client '("/bin/sh" "-c" "read -r _; seq 1 20000; exit 7"))
                   (let ((pane (libtmux:id (libtmux:program-pane owner))))
                     (fixture-ok fixture "pipe-pane" "-t" pane command)
                     (fixture-ok fixture "send-keys" "-t" pane "Enter")
                     (handler-case (libtmux:wait-program owner :timeout timeout)
                       (libtmux:libtmux-error (condition)
                         (fail "~A: ~S: ~A" command (type-of condition) condition)
                         nil))))))
          (let ((result (wait-beside-pipe
                         (format nil "sleep 2; cat >~A; touch ~:*~A.ended" log) 30)))
            (when result
              (is (eql 7 (libtmux:result-exit-status result)))
              (is (not (libtmux:result-output-partial-p result))))
            (is (await-file (concatenate 'string log ".ended")))
            (is (uiop:string-suffix-p (remove #\Return (uiop:read-file-string log))
                                      (format nil "~%19999~%20000~%"))))
          ;; One that never reads does not cost the exit.
          (let ((result (wait-beside-pipe
                         (format nil "echo $$ >~A.pid; exec sleep 20" log) 4)))
            (when result
              (is (eql 7 (libtmux:result-exit-status result)))
              (is (libtmux:result-output-partial-p result)))
            (sb-posix:kill (parse-integer
                            (uiop:read-file-line (concatenate 'string log ".pid")))
                           sb-posix:sigkill)))))))
