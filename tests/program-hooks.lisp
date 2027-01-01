(in-package #:libtmux.tests)

(in-suite program-hooks-integration)

;;; What a user's hooks do beside an owned program.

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
