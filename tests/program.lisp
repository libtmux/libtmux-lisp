(in-package #:libtmux.tests)

(in-suite program-integration)

(defmacro with-program-client ((client fixture) &body body)
  "Like WITH-FIXTURE-CLIENT, with room for the several steps a program takes."
  `(libtmux:with-client (,client :socket-path (fixture-socket ,fixture)
                                :program (test-tmux-program)
                                :config-file "/dev/null" :timeout 30)
     ,@body))

(defun owned-programs-supported-p (client)
  "True when CLIENT's tmux is 3.7 or newer, the release owned programs need."
  (libtmux.internal::version-at-least-p (libtmux:tmux-version client) "3.7"))

(defmacro with-owned-program-client ((client fixture) &body body)
  "Run BODY as WITH-PROGRAM-CLIENT does; skip the test on a tmux older than 3.7."
  `(with-program-client (,client ,fixture)
     (if (owned-programs-supported-p ,client)
         (progn ,@body)
         (skip "Owned programs need tmux 3.7 or newer"))))

(defun fixture-panes (fixture)
  (fixture-ok fixture "list-panes" "-a" "-F" "#{session_name} #{pane_id}"))

(defun fixture-processes (fixture &key except)
  "Return each pane's ID and process ID once, without the pane EXCEPT names."
  (remove-if (lambda (row) (and except (uiop:string-prefix-p (format nil "~A " except) row)))
             (sort (remove-duplicates
                    (uiop:split-string
                     (string-right-trim '(#\Newline)
                                        (fixture-ok fixture "list-panes" "-a" "-F"
                                                    "#{pane_id} #{pane_pid}"))
                     :separator '(#\Newline))
                    :test #'string=)
                   #'string<)))

(defun fixture-sessions (fixture)
  (fixture-ok fixture "list-sessions" "-F" "#{session_id} #{session_name}"))

(defclass reported-version-transport (libtmux.internal::subprocess-transport)
  ((version :initarg :version))
  (:documentation "Runs real tmux, but reports VERSION as the daemon's release."))

(defmethod libtmux.internal::execute-command :around
    ((transport reported-version-transport) argv &key &allow-other-keys)
  (declare (ignore argv))
  (let ((outcome (call-next-method)))
    (flet ((rewrite (line)
             (let ((fields (uiop:split-string line :separator '(#\Tab))))
               (if (member (first fields) '("witness/1" "w/links/1" "w/panes/1" "w/clnts/1")
                           :test #'string=)
                   (format nil "~{~A~^	~}"
                           (append (butlast fields) (list (slot-value transport 'version))))
                   line))))
      (setf (slot-value outcome 'libtmux::stdout)
            (sb-ext:string-to-octets
             (format nil "~{~A~^~%~}"
                     (mapcar #'rewrite
                             (uiop:split-string
                              (sb-ext:octets-to-string (libtmux:outcome-stdout outcome)
                                                       :external-format :latin-1)
                              :separator '(#\Newline))))
             :external-format :latin-1)))
    outcome))

(defclass delayed-transport (libtmux.internal::subprocess-transport)
  ((delay :initarg :delay))
  (:documentation "Runs real tmux after a pause of DELAY seconds, or after calling DELAY."))

(defmethod libtmux.internal::execute-command :before
    ((transport delayed-transport) argv &key &allow-other-keys)
  (declare (ignore argv))
  (let ((delay (slot-value transport 'delay)))
    (if (functionp delay) (funcall delay) (sleep delay))))

(defclass after-creation-transport (libtmux.internal::subprocess-transport)
  ((action :initarg :action))
  (:documentation "Runs real tmux and calls ACTION once a start's session exists."))

(defmethod libtmux.internal::execute-command :around
    ((transport after-creation-transport) argv &key &allow-other-keys)
  (multiple-value-prog1 (call-next-method)
    (when (find-if (lambda (argument)
                     (and (stringp argument) (search "new-session" argument)))
                   argv)
      (funcall (slot-value transport 'action)))))

(defclass before-command-transport (libtmux.internal::subprocess-transport)
  ((text :initarg :text)
   (action :initarg :action))
  (:documentation "Runs real tmux and calls ACTION once, right before TEXT is in a command."))

(defmethod libtmux.internal::execute-command :before
    ((transport before-command-transport) argv &key &allow-other-keys)
  (with-slots (text action) transport
    (when (and action (find-if (lambda (argument)
                                 (and (stringp argument) (search text argument)))
                               argv))
      (funcall (shiftf action nil)))))

(defclass cut-listing-transport (libtmux.internal::subprocess-transport)
  ((cut-p :initform (constantly nil) :accessor cut-p)
   (blank-p :initform (constantly nil) :accessor blank-p)
   (changes :initform nil :accessor changes))
  (:documentation "Runs real tmux and cuts a listing's reply short when CUT-P returns true for it.
The row ends early, its newline stays and the exit status is 0, as when tmux
reaches its limit. BLANK-P does the same for a listing whose pane rows end in
their last field, the start command, and still decode. CHANGES names each
command sent that changes something."))

(defmethod libtmux.internal::execute-command :around
    ((transport cut-listing-transport) argv &key &allow-other-keys)
  (let ((outcome (call-next-method)) (guarded (find "if-shell" argv :test #'equal)))
    (cond
      (guarded
       (let ((change (find-if (lambda (name)
                                (find-if (lambda (argument) (search name argument)) argv))
                              '("new-session" "respawn-pane" "kill-pane" "set-option"))))
         (when change (push change (changes transport)))))
      ((and (find "list-sessions" argv :test #'equal) (funcall (cut-p transport)))
       (let ((bytes (slot-value outcome 'libtmux::stdout)))
         (setf (slot-value outcome 'libtmux::stdout)
               (concatenate '(vector (unsigned-byte 8))
                            (subseq bytes 0 (floor (length bytes) 2)) '(10)))))
      ((and (find "list-panes" argv :test #'equal) (funcall (blank-p transport)))
       (setf (slot-value outcome 'libtmux::stdout)
             (libtmux.internal::encode-utf8
              (format nil "~{~A~^~%~}"
                      (loop for line in (uiop:split-string
                                         (libtmux.internal::strict-text
                                          (slot-value outcome 'libtmux::stdout))
                                         :separator '(#\Newline))
                            collect (if (uiop:string-prefix-p "pane/1" line)
                                        (subseq line 0 (1+ (position #\Tab line :from-end t)))
                                        line)))))))
    outcome))

(defclass cut-guard-transport (libtmux.internal::subprocess-transport)
  ((command :initform nil :accessor cut-command)
   (guard :initform nil :accessor cut-guard)
   (remaining :initform 0 :accessor cut-remaining)
   (sent :initform 0 :accessor cut-sent))
  (:documentation "Runs real tmux and makes it refuse REMAINING dispatches of COMMAND.
A guard that tmux does not finish within its time limit expands to nothing. This
makes the text GUARD in the dispatch do so. SENT counts the dispatches."))

(defmethod libtmux.internal::execute-command :around
    ((transport cut-guard-transport) argv &rest options &key &allow-other-keys)
  (with-slots (command guard remaining sent) transport
    (if (and command (find "if-shell" argv :test #'equal)
             (find-if (lambda (argument) (search command argument)) argv))
        (progn
          (incf sent)
          (apply #'call-next-method transport
                 (if (plusp remaining)
                     (progn
                       (decf remaining)
                       (map 'vector
                            (lambda (argument)
                              (let ((at (search guard argument)))
                                (if at
                                    (concatenate 'string (subseq argument 0 at)
                                                 (subseq argument (+ at (length guard))))
                                    argument)))
                            argv))
                     argv)
                 options))
        (call-next-method))))

(defun cut-first (count)
  "Return a CUT-P that cuts the next COUNT listings."
  (lambda () (and (plusp count) (decf count) t)))

(defun release-after-output (client program text)
  "Wait until TEXT is on PROGRAM's screen, then send the line its read waits for.
The end of the output can be missing when a program exits right after writing,
so a program whose output a test asserts holds on until the test has seen it."
  (let ((pane (libtmux:program-pane program)))
    (unless (loop repeat 100
                  thereis (search text (libtmux:capture-pane client pane))
                  do (sleep 1/20))
      (error "~S never reached the program's screen" text))
    (libtmux:send-keys client pane '("Enter"))))

(defun release-until-ready (client program)
  "Wait until PROGRAM has printed ready, so its traps are in place."
  (unless (loop repeat 100
                thereis (search "ready" (libtmux:capture-pane
                                         client (libtmux:program-pane program)))
                do (sleep 1/20))
    (error "The program never printed ready")))

(defun process-descriptors ()
  "Return the number of process descriptors this Lisp process holds."
  (count-if (lambda (path)
              (search "pidfd" (handler-case (sb-posix:readlink path)
                                (sb-posix:syscall-error () ""))))
            (directory "/proc/self/fd/*" :resolve-symlinks nil)))

(test program-descriptor-names-only-a-child-of-the-daemon
  ;; By the time a program's ID is opened it can name another process. This
  ;; Lisp process stands in for it: its parent's child, and not its own.
  (let* ((self (sb-posix:getpid))
         (before (process-descriptors))
         (fd (libtmux.internal::program-process-descriptor self (sb-posix:getppid))))
    (is (integerp fd))
    (is (= (1+ before) (process-descriptors)))
    (libtmux.internal::close-descriptor fd)
    (is (null (libtmux.internal::program-process-descriptor self self)))
    (is (= before (process-descriptors)))))

(test owned-program-releases-its-descriptors
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      ;; The client opens its own descriptor for the daemon first.
      (libtmux:fetch-sessions client)
      (let* ((before (process-descriptors))
             (owner (libtmux:start-program client '("/bin/sleep" "1000"))))
        ;; One for the program and one for the daemon.
        (is (= (+ 2 before) (process-descriptors)))
        (libtmux:close-program owner)
        (is (= before (process-descriptors)))))))

(test owned-program-reports-exit-status-and-signal
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (libtmux:with-program
          (program client '("/bin/sh" "-c" "echo out; echo err >&2; read -r _; exit 7"))
        (release-after-output client program "err")
        (let ((result (libtmux:wait-program program)))
          (is (eql 7 (libtmux:result-exit-status result)))
          (is (null (libtmux:result-signal result)))
          ;; Standard output and standard error share the terminal.
          (is (uiop:string-prefix-p (format nil "out~%err~%") (libtmux:result-output result)))
          (is (equalp (sb-ext:string-to-octets (libtmux:result-output result)
                                               :external-format :utf-8)
                      (libtmux:result-output-bytes result)))))
      (is (eql 7 (libtmux:result-exit-status
                  (libtmux:run-program client '("/bin/sh" "-c" "exit 7")))))
      (let ((result (libtmux:run-program client '("/bin/sh" "-c" "kill -TERM $$"))))
        (is (null (libtmux:result-exit-status result)))
        (is (eql 15 (libtmux:result-signal result)))))))

(test owned-program-that-exits-at-once-is-still-observed
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (libtmux:with-program (program client '("/bin/true"))
        ;; The process is long gone before this first read of its pane.
        (libtmux:fetch-snapshot client)
        (let ((result (libtmux:wait-program program)))
          (is (eql 0 (libtmux:result-exit-status result)))
          (is (null (libtmux:result-signal result)))
          (is (eq :exited (libtmux:program-state program)))
          (is (eq result (libtmux:wait-program program))))))))

(test owned-program-exit-is-known-while-a-child-keeps-the-terminal
  ;; Tmux keeps the pane open when output was left to read at the program's exit
  ;; and a child holds the terminal. It has the exit status all the same. The
  ;; child's own output leaves some nearly every time, so try twice.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (loop repeat 2
            do (libtmux:with-program
                   (owner client '("/bin/sh" "-c" "trap '' HUP; yes & sleep 0.2; exit 7"))
                 (handler-case
                     (is (eql 7 (libtmux:result-exit-status
                                 (libtmux:wait-program owner :timeout 15 :history-lines 10))))
                   (libtmux:deadline-exceeded (condition)
                     (fail "The wait ran into its deadline with the pane at ~A: ~A"
                           (fixture-ok fixture "display-message" "-p" "-t"
                                       (libtmux:id (libtmux:program-pane owner))
                                       "#{pane_dead}|#{pane_dead_status}")
                           condition)
                     (return))))))))

(test (owned-program-ignores-a-hook-that-fails-and-prints
       :suite program-actors-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      ;; Each hook runs for one step of the run. Tmux does the step, prints the
      ;; hook's text among the replies and exits 1.
      (dolist (hook '("after-new-session" "after-set-option" "after-display-message"
                      "after-capture-pane" "after-kill-pane" "after-set-hook"))
        (fixture-command fixture "set-hook" "-g" hook "run-shell 'echo noise; exit 1'"))
      (let ((owner (libtmux:start-program client '("/bin/sh" "-c" "exit 7"))))
        (is (eql 7 (libtmux:result-exit-status (libtmux:wait-program owner))))
        (libtmux:close-program owner)
        (is (eq :closed (libtmux:program-state owner))))
      (is (equal (format nil "$0 fixture~%") (fixture-sessions fixture))))))

(test owned-program-that-cannot-be-executed-has-an-exit-status
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (loop for (argv status) in '((("/nonexistent/program") 127)
                                   (("/dev/null") 126)
                                   (("/nonexistent/program" "argument") 1)
                                   (("/dev/null" "argument") 1))
            do (is (eql status (libtmux:result-exit-status
                                (libtmux:run-program client argv))))))))

(test owned-program-pane-takes-input
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (libtmux:with-program
          (program client '("/bin/sh" "-c"
                            "read -r line; echo \"got <$line>\"; read -r _; exit 3"))
        (libtmux:send-text client (libtmux:program-pane program) "typed $HOME; x" :enter t)
        (release-after-output client program "got <typed")
        (let ((result (libtmux:wait-program program)))
          (is (eql 3 (libtmux:result-exit-status result)))
          (is (search "got <typed $HOME; x>" (libtmux:result-output result))))))))

(test owned-program-cleanup-removes-only-what-it-created
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((before (fixture-panes fixture)) (owner nil))
        (is (equal (format nil "fixture %0~%") before))
        (libtmux:with-program (program client '("/bin/sleep" "1000"))
          (setf owner program)
          (is (eq :running (libtmux:program-state program)))
          (is (search (libtmux:id (libtmux:program-pane program)) (fixture-panes fixture)))
          (is (= 2 (length (libtmux:fetch-sessions client)))))
        (is (eq :closed (libtmux:program-state owner)))
        (is (equal before (fixture-panes fixture)))
        (is (null (multiple-value-list (libtmux:close-program owner))))
        (is (null (libtmux:terminate-program owner)))
        ;; A body that fails still releases the session, and keeps its error.
        (signals libtmux:invalid-argument
          (libtmux:with-program (program client '("/bin/sleep" "1000"))
            (declare (ignorable program))
            (error 'libtmux:invalid-argument :message "Body failure")))
        (is (equal before (fixture-panes fixture)))
        (is (zerop (nth-value 2 (fixture-command fixture "has-session" "-t" "fixture"))))))))

(test owned-program-is-refused-below-the-tmux-floor
  (with-tmux-fixture (fixture)
    (with-program-client (client fixture)
      (let ((before (fixture-panes fixture)))
        (setf (slot-value client 'libtmux::transport)
              (make-instance 'reported-version-transport :version "3.2a"))
        (handler-case (progn (libtmux:start-program client '("/bin/true"))
                             (fail "A tmux 3.2a daemon was not refused"))
          (libtmux:unsupported-tmux (condition)
            (is (search "3.3a or newer is required; found 3.2a"
                        (libtmux:error-message condition)))
            (is (eq :not-dispatched
                    (libtmux:outcome-status (libtmux:error-outcome condition))))))
        (signals libtmux:unsupported-tmux (libtmux:run-program client '("/bin/true")))
        (is (equal before (fixture-panes fixture)))))))

(test owned-program-is-refused-below-tmux-3.7
  (with-tmux-fixture (fixture)
    (with-program-client (client fixture)
      (if (owned-programs-supported-p client)
          (skip "The refusal needs a daemon older than tmux 3.7")
          (let ((sessions (fixture-sessions fixture))
                (panes (fixture-panes fixture))
                (actual (libtmux:tmux-version client)))
            (dolist (call (list (lambda () (libtmux:start-program client '("/bin/true")))
                                (lambda () (libtmux:run-program client '("/bin/true")))
                                (lambda ()
                                  (libtmux:with-program (program client '("/bin/true"))
                                    (libtmux:wait-program program)))))
              (handler-case (progn (funcall call)
                                   (fail "A tmux ~A daemon was not refused" actual))
                (libtmux:unsupported-capability (condition)
                  (is (eq :program-owned (libtmux:error-feature condition)))
                  (is (equal "3.7" (libtmux:error-required-version condition)))
                  (is (equal actual (libtmux:error-actual-version condition)))
                  (is (eq :not-dispatched
                          (libtmux:outcome-status (libtmux:error-outcome condition)))))))
            (is (equal (format nil "$0 fixture~%") sessions))
            (is (equal sessions (fixture-sessions fixture)))
            (is (equal panes (fixture-panes fixture)))
            (is (zerop (nth-value 2 (fixture-command fixture "has-session" "-t" "fixture")))))))))

(test owned-program-gate-reads-the-capability-registry
  (with-tmux-fixture (fixture)
    (with-program-client (client fixture)
      (let ((before (fixture-panes fixture)))
        (let ((libtmux.internal::*capability-registry*
                (mapcar (lambda (entry)
                          (if (eq :program-owned (getf entry :feature))
                              (list* :minimum-version "99.0" entry)
                              entry))
                        libtmux.internal::*capability-registry*)))
          (handler-case (progn (libtmux:start-program client '("/bin/true"))
                               (fail "The registry's release did not gate the start"))
            (libtmux:unsupported-capability (condition)
              (is (eq :program-owned (libtmux:error-feature condition)))
              (is (equal "99.0" (libtmux:error-required-version condition))))))
        (is (equal before (fixture-panes fixture)))
        (when (owned-programs-supported-p client)
          (is (eql 0 (libtmux:result-exit-status
                      (libtmux:run-program client '("/bin/true"))))))))))

(test owned-program-receives-literal-argv
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let* ((directory (namestring (fixture-directory fixture)))
             (record (concatenate 'string directory "argv"))
             (arguments '("a b" "$HOME" "" "x;" ";" "#{pane_id}" "it's \"quoted\"" "\\" "λ"))
             (result (libtmux:run-program
                      client
                      (list* "/bin/sh" "-c"
                             "out=$1; shift; for a in \"$@\"; do printf '<%s>\\n' \"$a\"; done >\"$out\""
                             "sh" record arguments))))
        (is (eql 0 (libtmux:result-exit-status result)))
        (is (equal (format nil "~{<~A>~%~}" arguments)
                   (uiop:read-file-string (sb-ext:parse-native-namestring record)))))
      ;; One element is an executable, not shell text: this name would not
      ;; survive a shell.
      (let ((script (concatenate 'string (namestring (fixture-directory fixture))
                                 "one $HOME; exit 9")))
        (with-open-file (stream (sb-ext:parse-native-namestring script) :direction :output)
          (format stream "#!/bin/sh~%exit 5~%"))
        (sb-posix:chmod script #o700)
        (is (eql 5 (libtmux:result-exit-status (libtmux:run-program client (list script))))))
      (signals libtmux:invalid-argument (libtmux:start-program client '()))
      (signals libtmux:invalid-argument (libtmux:start-program client '("-x")))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test owned-program-wait-is-bounded-and-terminate-signals
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (libtmux:with-program (program client '("/bin/sleep" "1000"))
        (let ((pane (libtmux:program-pane program))
              (transport (slot-value client 'libtmux::transport)))
          ;; Every tmux launch outlasts this wait, so its deadline falls
          ;; inside a read.
          (setf (slot-value client 'libtmux::transport)
                (make-instance 'delayed-transport :delay 1/5))
          (signals libtmux:deadline-exceeded (libtmux:wait-program program :timeout 1/10))
          (setf (slot-value client 'libtmux::transport) transport)
          (let ((token (libtmux:make-cancellation-token)))
            (libtmux:cancel token)
            (signals libtmux:command-cancelled
              (libtmux:wait-program program :cancel-token token)))
          ;; Neither refusal to wait longer ends the program or its owner, or
          ;; costs the client a capture it handed out before.
          (is (eq :running (libtmux:program-state program)))
          (is (stringp (libtmux:capture-pane client pane)))
          ;; A client that starts a new generation refuses that capture. The
          ;; next wait finds the owner's pane again.
          (libtmux.internal::invalidate-client-generation client)
          (signals libtmux:stale-target (libtmux:capture-pane client pane)))
        (signals libtmux:invalid-argument (libtmux:terminate-program program :signal :hup))
        (is (eq t (libtmux:terminate-program program)))
        (let ((result (libtmux:wait-program program)))
          (is (null (libtmux:result-exit-status result)))
          (is (eql 15 (libtmux:result-signal result))))
        (is (stringp (libtmux:capture-pane client (libtmux:program-pane program))))
        (is (null (libtmux:terminate-program program)))))))

(test owned-program-output-is-bounded
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((lines (concatenate
                    'string "i=0; while [ $i -lt 1500 ]; do echo \"line-$i $1\"; i=$((i+1)); done;"
                    " read -r _"))
            (padding (make-string 60 :initial-element #\.)))
        (libtmux:with-program (program client (list "/bin/sh" "-c" lines "sh" padding)
                                       :height 10)
          (release-after-output client program "line-1499 ")
          ;; About 100,000 bytes of history exceed this byte bound; the owner
          ;; stays usable, and a narrower read succeeds.
          (signals libtmux:output-limit-exceeded
            (libtmux:wait-program program :output-limit 20000))
          (is (eq :exited (libtmux:program-state program)))
          (let ((output (libtmux:result-output
                         (libtmux:wait-program program :history-lines 5 :output-limit 20000))))
            (is (search "line-1499 " output))
            (is (search "line-1490 " output))
            (is (not (search "line-1480 " output)))))))))

(test owned-program-start-and-cleanup-failures-keep-the-owner
  (let ((owner nil))
    (with-tmux-fixture (fixture)
      (with-owned-program-client (client fixture)
        ;; A placeholder that exits takes the new session with it mid-start.
        (let ((libtmux.internal::*program-placeholder* '("/bin/true")))
          (handler-case (progn (libtmux:start-program client '("/bin/sleep" "1000"))
                               (fail "The start did not fail"))
            (libtmux:program-start-failed (condition)
              (is (typep (libtmux:error-cause condition) 'libtmux:stale-target))
              (is (eq :closed (libtmux:program-state (libtmux:error-program condition)))))))
        (is (equal (format nil "fixture %0~%") (fixture-panes fixture)))
        (setf owner (libtmux:start-program client '("/bin/sleep" "1000"))))
      ;; No owner exists when the test was skipped on an older tmux.
      (when owner
        ;; The client is closed, so the session cannot be removed yet.
        (handler-case (progn (libtmux:close-program owner) (fail "Cleanup did not fail"))
          (libtmux:program-cleanup-failed (condition)
            (is (eq owner (libtmux:error-program condition)))
            (is (typep (libtmux:error-cause condition) 'libtmux:client-closed))))
        (is (eq :running (libtmux:program-state owner)))
        (is (= 1 (length (libtmux:program-cleanup-failures owner))))))
    (when owner
      ;; The fixture's daemon has exited; nothing of the program remains.
      (is (null (multiple-value-list (libtmux:close-program owner))))
      (is (eq :closed (libtmux:program-state owner))))))

(defun respawn-from-a-hook (fixture pane &rest command)
  "Respawn PANE with COMMAND from an event's hook, for which tmux runs no hook."
  (fixture-ok fixture "set-hook" "-p" "-t" pane "pane-title-changed"
              (libtmux.internal::tmux-command-text
               (list* "respawn-pane" "-k" "-t" pane command)))
  (fixture-ok fixture "select-pane" "-t" pane "-T" "respawn"))

(defun respawn-from-a-command (fixture pane &rest command)
  (apply #'fixture-ok fixture "respawn-pane" "-k" "-t" pane command))

(defun await-pane-row (fixture pane row)
  "Wait until ROW is PANE's dead flag, exit status and, if it prints one, pid."
  (loop with actual
        repeat 200
        do (setf actual (string-right-trim
                         '(#\Newline)
                         (fixture-ok fixture "display-message" "-p" "-t" pane
                                     "#{pane_dead}|#{pane_dead_status}|#{?pane_pid,pid,}")))
        until (string= row actual) do (sleep 1/20)
        finally (unless (string= row actual)
                  (error "Pane ~A shows ~S, not ~S" pane actual row))))

(defun check-pane-is-refused (fixture owner label)
  "Check that wait and close refuse OWNER's pane and leave it; then end OWNER."
  (let ((others (fixture-processes fixture)))
    (handler-case
        (fail "~A: the wait returned exit status ~A" label
              (libtmux:result-exit-status (libtmux:wait-program owner :timeout 5)))
      (libtmux:libtmux-error (condition)
        (is (typep condition 'libtmux:program-replaced)
            "~A: the wait signalled ~S" label (type-of condition))))
    (handler-case (progn (libtmux:close-program owner)
                         (fail "~A: the close removed the pane" label))
      (libtmux:program-cleanup-failed (condition)
        (is (eq owner (libtmux:error-program condition)))
        (is (typep (libtmux:error-cause condition) 'libtmux:program-replaced))))
    (is (equal others (fixture-processes fixture)) "~A: the panes changed" label)
    (is (eq :running (libtmux:program-state owner))))
  (libtmux:terminate-program owner :signal :kill)
  ;; Once the pane is gone the owner closes.
  (when (eq :running (libtmux:program-state owner))
    (fixture-ok fixture "kill-pane" "-t" (libtmux:id (libtmux:program-pane owner)))
    (libtmux:close-program owner)
    (is (eq :closed (libtmux:program-state owner)))))

(test (owned-program-refuses-another-process-in-its-pane
       :suite program-actors-integration)
  ;; OWNED and REPLACEMENT are what the two processes run, and ROW is what the
  ;; replacement leaves on the pane. Tmux 3.7 prints its process ID as well.
  ;; A respawn without a command repeats the program's, which then takes its
  ;; other branch. A replacement that ignores the hangup outlives its pane, so
  ;; it ends once the daemon's socket is gone.
  (loop
    with ends-with-its-terminal = "echo ready; exec sleep 1000"
    with outlives-its-terminal = "trap '' HUP; echo ready; exec sleep 1000"
    with live = "exec sleep 2000"
    with exited = "exit 3"
    with terminal-closed
      = "trap '' HUP; exec 0<&- 1>&- 2>&-; while [ -S ${TMUX%%,*} ]; do sleep 0.1; done"
    for (label owned respawn command replacement row)
      in `(("live without a terminal"
            ,ends-with-its-terminal respawn-from-a-command :other ,terminal-closed "0||")
           ("exited, with the same command"
            ,ends-with-its-terminal respawn-from-a-command :same ,exited "1|3|")
           ;; Respawned by a hook, which leaves no mark. The other command gives
           ;; the first away and the process ID the second; for the others the
           ;; owned process shows that the pane's exit, or the lack of one, is
           ;; not its own.
           ("exited, from a hook"
            ,ends-with-its-terminal respawn-from-a-hook :other ,exited "1|3|")
           ("live, from a hook, with the same command and the owned program alive"
            ,outlives-its-terminal respawn-from-a-hook :same ,live "0||pid")
           ("exited, from a hook, with the same command and the owned program alive"
            ,outlives-its-terminal respawn-from-a-hook :same ,exited "1|3|")
           ("live without a terminal, from a hook, with the same command"
            ,ends-with-its-terminal respawn-from-a-hook :same ,terminal-closed "0||"))
    do (with-tmux-fixture (fixture)
         (with-owned-program-client (client fixture)
           (let* ((started (format nil "~Astarted" (namestring (fixture-directory fixture))))
                  (owner (libtmux:start-program
                          client
                          (list "/bin/sh" "-c"
                                (ecase command
                                  (:other owned)
                                  (:same (format nil "if mkdir \"$0\"; then ~A; else ~A; fi"
                                                 owned replacement)))
                                started)))
                  (process (slot-value owner 'libtmux.internal::process))
                  (pane (libtmux:id (libtmux:program-pane owner))))
             (release-until-ready client owner)
             (apply respawn fixture pane
                    (ecase command (:other (list "/bin/sh" "-c" replacement)) (:same nil)))
             (await-pane-row fixture pane
                             (if (libtmux.internal::version-at-least-p
                                  (libtmux:tmux-version client) "3.8")
                                 row
                                 (format nil "~Apid" (string-right-trim "pid" row))))
             (when (eq owned ends-with-its-terminal)
               (libtmux.internal::poll-owned (list (list :process process :input)) 10))
             (check-pane-is-refused fixture owner label))))))

(test (owned-program-refuses-an-emptied-pane :suite program-actors-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (if (libtmux.internal::version-at-least-p (libtmux:tmux-version client) "3.8a")
          (let ((owner (libtmux:start-program
                        client
                        '("/bin/sh" "-c" "trap '' HUP; echo ready; exec sleep 1000"))))
            (release-until-ready client owner)
            (let ((pane (libtmux:id (libtmux:program-pane owner))))
              (respawn-from-a-hook fixture pane "-E")
              (await-pane-row fixture pane "0||"))
            (check-pane-is-refused fixture owner "emptied, from a hook"))
          (skip "An emptied pane keeps its terminal's name before tmux 3.8a")))))

(test (owned-program-exit-during-a-read-is-its-own
       :suite program-actors-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (libtmux:with-program (owner client '("/bin/sh" "-c" "read -r _; exit 7"))
        (let ((pane (libtmux:id (libtmux:program-pane owner)))
              (process (slot-value owner 'libtmux.internal::process)))
          ;; Tmux collects the program after the wait has seen it alive and
          ;; before the wait's command reads the pane.
          (setf (slot-value client 'libtmux::transport)
                (make-instance
                 'before-command-transport
                 :text "pane_dead_status"
                 :action (lambda ()
                           (fixture-ok fixture "send-keys" "-t" pane "Enter")
                           (loop repeat 200
                                 while (libtmux.internal::process-descriptor-current-p process)
                                 do (sleep 1/20)))))
          (is (eql 7 (libtmux:result-exit-status (libtmux:wait-program owner)))))))))

(test (owned-program-terminates-after-its-pane-was-respawned
       :suite program-actors-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      ;; The program ignores the hangup that a respawn of its pane sends.
      (let* ((owner (libtmux:start-program
                     client '("/bin/sh" "-c" "trap '' HUP; echo ready; exec sleep 1000")))
             (process (slot-value owner 'libtmux.internal::process))
             (pane (libtmux:id (libtmux:program-pane owner))))
        (release-until-ready client owner)
        (fixture-ok fixture "respawn-pane" "-k" "-t" pane "/bin/sleep" "2000")
        (let ((other (fixture-processes fixture)))
          (is (eq t (libtmux:terminate-program owner)))
          (is (equal '(:process) (libtmux.internal::poll-owned
                                  (list (list :process process :input)) 10)))
          (is (null (libtmux:terminate-program owner)))
          (is (equal other (fixture-processes fixture))))
        (fixture-ok fixture "kill-pane" "-t" pane)
        (libtmux:close-program owner)))))

(test owned-program-terminates-from-another-thread-during-a-wait
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (libtmux:with-program (owner client '("/bin/sleep" "1000"))
        (let ((transport (slot-value client 'libtmux::transport)) (sent nil))
          ;; The signal goes out while the wait holds the client's lease.
          (setf (slot-value client 'libtmux::transport)
                (make-instance
                 'delayed-transport
                 :delay (lambda ()
                          (unless sent
                            (setf sent (sb-thread:join-thread
                                        (sb-thread:make-thread
                                         (lambda ()
                                           (handler-case (libtmux:terminate-program owner)
                                             (error (condition) condition))))))))))
          (unwind-protect
               (is (eql 15 (libtmux:result-signal
                            (libtmux:wait-program owner :timeout 10))))
            (setf (slot-value client 'libtmux::transport) transport))
          (is (eq t sent)))))))

(test owned-program-terminates-after-its-terminal-closed
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      ;; The program ignores the hangup and closes its terminal. Tmux then
      ;; closes the pane's side and, from 3.8, prints no process ID for it.
      (libtmux:with-program
          (owner client '("/bin/sh" "-c"
                          "trap '' HUP; exec 0<&- 1>&- 2>&-; exec sleep 1000"))
        (let ((pane (libtmux:id (libtmux:program-pane owner))))
          (loop repeat 20
                until (string= (format nil "0 ~%")
                               (fixture-ok fixture "display-message" "-p" "-t" pane
                                           "#{pane_dead} #{pane_pid}"))
                do (sleep 1/20)))
        (is (eq t (libtmux:terminate-program owner)))
        (let ((result (libtmux:wait-program owner :timeout 5)))
          (is (null (libtmux:result-exit-status result)))
          (is (eql 15 (libtmux:result-signal result))))))))

(test (owned-program-close-removes-its-pane-and-nothing-else
       :suite program-actors-integration)
  ;; Each arrangement is another actor's doing while the program runs. TMUX runs
  ;; a command, PANE and NAME are the owned pane's ID and its session's name.
  (loop
    for (label . arrange)
      in (list
          (cons "a window opened in the owned session"
                (lambda (tmux pane name)
                  (declare (ignore pane))
                  (funcall tmux "new-window" "-d" "-t" (format nil "~A:" name)
                           "/bin/sleep" "2000")))
          (cons "his pane swapped with the owned one"
                (lambda (tmux pane name)
                  (declare (ignore name))
                  ;; Another window keeps his session: tmux ends one that is
                  ;; left with the owned pane alone.
                  (funcall tmux "new-window" "-d" "-t" "fixture:" "/bin/sleep" "2000")
                  (funcall tmux "swap-pane" "-d" "-s" "%0" "-t" pane)))
          (cons "the owned pane joined to his window"
                (lambda (tmux pane name)
                  (declare (ignore name))
                  (funcall tmux "join-pane" "-d" "-s" pane "-t" "%0")))
          (cons "the owned window linked into his session"
                (lambda (tmux pane name)
                  (declare (ignore name))
                  (funcall tmux "link-window" "-d" "-s" pane "-t" "fixture:")))
          (cons "a grouped session with a window of its own"
                (lambda (tmux pane name)
                  (declare (ignore pane))
                  (funcall tmux "new-session" "-d" "-t" name "-s" "grouped")
                  (funcall tmux "new-window" "-d" "-t" "grouped:" "/bin/sleep" "2000")))
          (cons "the owned session renamed and its old name taken"
                (lambda (tmux pane name)
                  (funcall tmux "rename-session" "-t" pane "renamed")
                  (funcall tmux "new-session" "-d" "-s" name "/bin/sleep" "2000"))))
    do (with-tmux-fixture (fixture)
         (with-owned-program-client (client fixture)
           (let* ((owner (libtmux:start-program client '("/bin/sleep" "1000")))
                  (pane (libtmux:id (libtmux:program-pane owner))))
             (funcall arrange
                      (lambda (&rest arguments) (apply #'fixture-ok fixture arguments))
                      pane (slot-value owner 'libtmux.internal::name))
             ;; A new client generation refuses the owner's capture of its pane.
             (libtmux.internal::invalidate-client-generation client)
             (let ((others (fixture-processes fixture :except pane)))
               (libtmux:close-program owner)
               (is (eq :closed (libtmux:program-state owner)) "~A: not closed" label)
               (let ((left (fixture-processes fixture)))
                 (is (equal others left) "~A: expected ~S after the close, found ~S"
                     label others left))
               (is (search "fixture" (fixture-sessions fixture)))))))))

(test (owned-program-close-needs-the-daemon-that-holds-its-pane
       :suite program-actors-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let* ((owner (libtmux:start-program client '("/bin/sleep" "1000")))
             (pane (libtmux:id (libtmux:program-pane owner)))
             (socket (fixture-socket fixture))
             (aside (concatenate 'string socket ".aside")))
        ;; Another daemon takes over the socket path. It has a pane with the
        ;; owner's ID, and the owner's own daemon still runs.
        (sb-posix:rename socket aside)
        (unwind-protect
             (progn
               (fixture-ok fixture "new-session" "-d" "-s" "other" "/bin/cat")
               (loop until (search pane (fixture-panes fixture))
                     do (fixture-ok fixture "new-window" "-d" "-t" "other:" "/bin/cat"))
               (let ((others (fixture-processes fixture)))
                 (handler-case (progn (libtmux:close-program owner)
                                      (fail "Another daemon's answer closed the owner"))
                   (libtmux:program-cleanup-failed (condition)
                     (is (typep (libtmux:error-cause condition) 'libtmux:stale-target))))
                 (is (eq :running (libtmux:program-state owner)))
                 (is (equal others (fixture-processes fixture)))))
          (fixture-command fixture "kill-server")
          (sb-posix:rename aside socket))
        (libtmux:close-program owner)
        (is (eq :closed (libtmux:program-state owner)))
        (is (equal (format nil "fixture %0~%") (fixture-panes fixture)))))))

(test (owned-program-reads-a-cut-listing-again :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'cut-listing-transport)))
        (setf (slot-value client 'libtmux::transport) transport)
        (flet ((cutting (step function)
                 (setf (cut-p transport) (cut-first 3) (changes transport) nil)
                 (unwind-protect
                      (handler-case (funcall function)
                        (libtmux:libtmux-error (condition)
                          (fail "~A signalled ~S: ~A" step (type-of condition) condition)
                          nil))
                   (setf (cut-p transport) (constantly nil)))))
          (let ((owner (cutting "The start"
                                (lambda ()
                                  (libtmux:start-program client '("/bin/sh" "-c" "exit 7"))))))
            ;; Each command that changes something was sent once.
            (is (equal '("new-session" "set-option" "set-option" "respawn-pane")
                       (reverse (changes transport))))
            (unless owner
              (setf owner (libtmux:start-program client '("/bin/sh" "-c" "exit 7"))))
            (is (eql 7 (cutting "The wait"
                                (lambda ()
                                  (libtmux:result-exit-status
                                   (libtmux:wait-program owner))))))
            (cutting "The close" (lambda () (libtmux:close-program owner)))
            (is (equal '("kill-pane") (changes transport)))
            (is (eq :closed (libtmux:program-state owner)))))
        (is (equal (format nil "fixture %0~%") (fixture-panes fixture)))))))

(test (owned-program-asks-again-after-a-cut-guard :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'cut-guard-transport)) (owner nil))
        (setf (slot-value client 'libtmux::transport) transport)
        (flet ((cutting (step command guard function)
                 (setf (cut-command transport) command (cut-guard transport) guard
                       (cut-remaining transport) 3 (cut-sent transport) 0)
                 (unwind-protect
                      (handler-case (funcall function)
                        (libtmux:libtmux-error (condition)
                          (fail "~A signalled ~S: ~A" step (type-of condition) condition)
                          nil))
                   (is (= 0 (cut-remaining transport)) "~A: ~D refusals were left" step
                       (cut-remaining transport))
                   (setf (cut-command transport) nil (cut-remaining transport) 0))))
          ;; The pane's ID is the guard of every command that names the pane.
          (setf owner (cutting "The start" "respawn-pane" "#{==:#{pane_id},%1}"
                               (lambda ()
                                 (libtmux:start-program client '("/bin/sh" "-c" "exit 7")))))
          (is (= 4 (cut-sent transport)))
          (unless owner
            (setf owner (libtmux:start-program client '("/bin/sh" "-c" "exit 7"))))
          ;; The chosen 1 of a cut ownership check is empty.
          (is (eql 7 (cutting "The wait" "capture-pane" ",1,0}"
                              (lambda ()
                                (libtmux:result-exit-status (libtmux:wait-program owner))))))
          (cutting "The close" "kill-pane" ",1,0}"
                   (lambda () (libtmux:close-program owner)))
          (is (eq :closed (libtmux:program-state owner))))
        (is (equal (format nil "fixture %0~%") (fixture-panes fixture)))))))

(test (owned-program-start-cut-after-its-creation-removes-the-session
       :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let* ((transport (make-instance 'cut-listing-transport))
             (end (+ (libtmux.internal::monotonic-seconds) 6)))
        (setf (slot-value client 'libtmux::transport) transport
              ;; Every listing after the creation is cut until the start's time
              ;; is over. The removal has time of its own.
              (cut-p transport)
              (lambda ()
                (and (changes transport)
                     (< (libtmux.internal::monotonic-seconds) (+ end 1/2)))))
        (handler-case
            (progn (libtmux:start-program
                    client '("/bin/sleep" "1000")
                    :timeout (- end (libtmux.internal::monotonic-seconds)))
                   (fail "The start returned"))
          (libtmux:libtmux-error (condition)
            (is (typep condition 'libtmux:deadline-exceeded)
                "The start signalled ~S: ~A" (type-of condition) condition)
            (is (typep (libtmux:error-cause condition) 'libtmux:decoding-error)))))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test (owned-program-start-finds-its-pane-after-a-row-without-its-command
       :suite program-listings-integration)
  ;; The creation's own listing is cut, so the start has to find its pane by the
  ;; command, which the next two listings leave out.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'cut-listing-transport))
            (cut (cut-first 1)) (blank (cut-first 2)))
        (setf (slot-value client 'libtmux::transport) transport
              (cut-p transport) (lambda () (and (changes transport) (funcall cut)))
              (blank-p transport) (lambda () (and (changes transport) (funcall blank))))
        (handler-case
            (libtmux:with-program (owner client '("/bin/sh" "-c" "exit 7"))
              (is (eql 7 (libtmux:result-exit-status (libtmux:wait-program owner)))))
          (libtmux:libtmux-error (condition)
            (fail "The start signalled ~S: ~A" (type-of condition) condition)))
        (is (not (funcall blank)) "No listing left the command out"))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test (owned-program-start-names-the-session-it-could-not-remove
       :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'cut-listing-transport)))
        ;; The client's timeout bounds the removal.
        (setf (slot-value client 'libtmux::transport) transport
              (slot-value client 'libtmux::timeout) 2
              (cut-p transport) (lambda () (changes transport)))
        (handler-case
            (progn (libtmux:start-program client '("/bin/sleep" "1000") :timeout 8)
                   (fail "The start returned"))
          (libtmux:program-start-failed (condition)
            (let ((owner (libtmux:error-program condition))
                  (cause (libtmux:error-cause condition))
                  (left (remove "fixture" (uiop:split-string
                                           (string-right-trim
                                            '(#\Newline)
                                            (fixture-ok fixture "list-sessions" "-F"
                                                        "#{session_name}"))
                                           :separator '(#\Newline))
                                :test #'equal)))
              (is (typep cause 'libtmux:deadline-exceeded))
              (is (typep (libtmux:error-cause cause) 'libtmux:decoding-error))
              (is (= 1 (length left)))
              (is (search (first left) (libtmux:error-message condition))
                  "The condition does not name ~A: ~A" (first left) condition)
              ;; Once listings can be read again the owner closes.
              (setf (cut-p transport) (constantly nil))
              (libtmux:close-program owner :timeout 30)
              (is (eq :closed (libtmux:program-state owner)))))))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test (owned-program-wait-ends-while-every-listing-is-cut
       :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'cut-listing-transport)))
        (setf (slot-value client 'libtmux::transport) transport)
        (libtmux:with-program (owner client '("/bin/sh" "-c" "exit 7"))
          (setf (cut-p transport) (constantly t))
          (handler-case (progn (libtmux:wait-program owner :timeout 1)
                               (fail "The wait returned"))
            (libtmux:libtmux-error (condition)
              (is (typep condition 'libtmux:deadline-exceeded)
                  "The wait signalled ~S" (type-of condition))
              (is (typep (libtmux:error-cause condition) 'libtmux:decoding-error))))
          (let* ((token (libtmux:make-cancellation-token))
                 (thread (sb-thread:make-thread
                          (lambda () (sleep 1/2) (libtmux:cancel token)))))
            (handler-case (progn (libtmux:wait-program owner :cancel-token token :timeout 25)
                                 (fail "The cancelled wait returned"))
              (libtmux:libtmux-error (condition)
                (is (typep condition 'libtmux:command-cancelled)
                    "The cancelled wait signalled ~S" (type-of condition))))
            (sb-thread:join-thread thread))
          (setf (cut-p transport) (constantly nil))
          (is (eql 7 (libtmux:result-exit-status (libtmux:wait-program owner)))))))))

(test owned-program-start-cancellation-keeps-its-condition
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((token (libtmux:make-cancellation-token))
            (transport (slot-value client 'libtmux::transport)))
        (setf (slot-value client 'libtmux::transport)
              (make-instance 'after-creation-transport
                             :action (lambda () (libtmux:cancel token))))
        (unwind-protect
             (signals libtmux:command-cancelled
               (libtmux:start-program client '("/bin/sleep" "1000") :cancel-token token))
          (setf (slot-value client 'libtmux::transport) transport)))
      ;; The session the cancelled start had created is gone.
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test owned-program-start-left-by-a-throw-removes-the-session
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (slot-value client 'libtmux::transport)))
        ;; The creating dispatch is left by a throw, not by an error, once
        ;; tmux has made the session.
        (setf (slot-value client 'libtmux::transport)
              (make-instance 'after-creation-transport
                             :action (lambda () (throw 'left :left))))
        (unwind-protect
             (is (eq :left (catch 'left
                             (libtmux:start-program client '("/bin/sleep" "1000")))))
          (setf (slot-value client 'libtmux::transport) transport)))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test owned-program-oversize-argv-creates-nothing
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((created nil)
            (transport (slot-value client 'libtmux::transport)))
        (setf (slot-value client 'libtmux::transport)
              (make-instance 'after-creation-transport
                             :action (lambda () (setf created t))))
        (unwind-protect
             (progn
               ;; One argument over tmux's 16,000-byte command limit, then
               ;; 10,000 bytes of arguments that pass it only before quoting.
               (signals libtmux:invalid-argument
                 (libtmux:start-program
                  client (list "/bin/echo" (make-string 20000 :initial-element #\a))))
               (signals libtmux:invalid-argument
                 (libtmux:start-program
                  client (cons "/bin/echo" (make-list 5000 :initial-element "a")))))
          (setf (slot-value client 'libtmux::transport) transport))
        (is (not created))
        (is (equal (format nil "fixture %0~%") (fixture-panes fixture)))))))

(test owned-program-output-over-the-limit-keeps-the-exit-status
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      ;; About 100,000 bytes of history exceed the byte bound of the read
      ;; that follows the exit.
      (handler-case
          (progn
            (libtmux:run-program
             client
             (list "/bin/sh" "-c"
                   "i=0; while [ $i -lt 1500 ]; do echo \"line-$i $1\"; i=$((i+1)); done; exit 7"
                   "sh" (make-string 60 :initial-element #\.))
             :height 10 :output-limit 20000)
            (fail "The output fitted the limit"))
        (libtmux:program-output-limit-exceeded (condition)
          (let ((result (libtmux:error-result condition)))
            (is (eql 7 (libtmux:result-exit-status result)))
            (is (null (libtmux:result-signal result)))
            (is (equalp #() (libtmux:result-output-bytes result))))
          (is (eq :closed (libtmux:program-state (libtmux:error-program condition))))))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test (owned-program-output-that-is-gone-keeps-the-exit-status
       :suite program-actors-integration)
  ;; Another actor runs COMMAND after the wait has read the exit and before it
  ;; reads the output.
  (loop
    for (command cause) in '((("kill-server") libtmux:stale-target)
                             (("kill-pane" "-t" :pane) libtmux:stale-target)
                             (("respawn-pane" "-k" "-t" :pane "/bin/sleep" "2000")
                              libtmux:program-replaced))
    do (with-tmux-fixture (fixture)
         (with-owned-program-client (client fixture)
           (let* ((owner (libtmux:start-program client '("/bin/sh" "-c" "exit 7")))
                  (pane (libtmux:id (libtmux:program-pane owner))))
             (setf (slot-value client 'libtmux::transport)
                   (make-instance 'before-command-transport :text "capture-pane"
                                  :action (lambda ()
                                            (apply #'fixture-command fixture
                                                   (substitute pane :pane command)))))
             ;; The second wait finds what the first one left.
             (loop repeat 2
                   do (handler-case
                          (progn (libtmux:wait-program owner)
                                 (fail "~A: the wait returned a result" (first command)))
                        (libtmux:libtmux-error (condition)
                          (is (typep condition 'libtmux:program-output-unavailable)
                              "~A: the wait signalled ~S" (first command) (type-of condition))
                          (when (typep condition 'libtmux:program-output-unavailable)
                            (is (typep condition 'libtmux:stale-target))
                            (is (eql 7 (libtmux:result-exit-status
                                        (libtmux:error-result condition))))
                            (is (typep (libtmux:error-cause condition) cause))))))
             (is (eq :exited (libtmux:program-state owner)))
             (when (equal "respawn-pane" (first command))
               (fixture-ok fixture "kill-pane" "-t" pane))
             (libtmux:close-program owner)
             (is (eq :closed (libtmux:program-state owner)))))))
  ;; RUN-PROGRAM closes its owner and signals the same.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (setf (slot-value client 'libtmux::transport)
            (make-instance 'before-command-transport :text "capture-pane"
                           :action (lambda () (fixture-command fixture "kill-server"))))
      (handler-case (progn (libtmux:run-program client '("/bin/sh" "-c" "exit 7"))
                           (fail "The run returned a result"))
        (libtmux:program-output-unavailable (condition)
          (is (eql 7 (libtmux:result-exit-status (libtmux:error-result condition))))
          (is (eq :closed (libtmux:program-state (libtmux:error-program condition)))))))))

(test owned-program-wait-is-cancelled-from-another-thread
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (libtmux:with-program (owner client '("/bin/sleep" "1000"))
        (let* ((token (libtmux:make-cancellation-token))
               (thread (sb-thread:make-thread
                        (lambda () (sleep 1/2) (libtmux:cancel token))))
               (start (get-internal-real-time)))
          (signals libtmux:command-cancelled
            (libtmux:wait-program owner :cancel-token token :timeout 25))
          (sb-thread:join-thread thread)
          ;; The cancellation ended the wait, not its deadline.
          (is (< (- (get-internal-real-time) start)
                 (* 20 internal-time-units-per-second)))
          (is (eq :running (libtmux:program-state owner))))))))

(test owned-program-kill-ends-a-program-that-ignores-term
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (libtmux:with-program
          (owner client '("/bin/sh" "-c" "trap '' TERM; echo ready; read -r _"))
        (release-until-ready client owner)
        (is (eq t (libtmux:terminate-program owner)))
        (signals libtmux:deadline-exceeded (libtmux:wait-program owner :timeout 1))
        (is (eq t (libtmux:terminate-program owner :signal :kill)))
        (is (eql 9 (libtmux:result-signal (libtmux:wait-program owner :timeout 10))))))))

(test owned-program-environment-adds-to-the-inherited-one
  (with-tmux-fixture (fixture)
    (fixture-ok fixture "set-environment" "-g" "LIBTMUX_INHERITED" "from the daemon")
    (with-owned-program-client (client fixture)
      (libtmux:with-program
          (owner client '("/bin/sh" "-c"
                          "printf '[%s][%s]\\n' \"$LIBTMUX_INHERITED\" \"$LIBTMUX_GIVEN\"; read -r _")
                 :environment '(("LIBTMUX_GIVEN" . "a b;$HOME")))
        (release-after-output client owner "]")
        (is (search "[from the daemon][a b;$HOME]"
                    (libtmux:result-output (libtmux:wait-program owner))))))))

(defun write-script (fixture name text)
  "Write TEXT to an executable file NAME in FIXTURE's directory; return its path."
  (let ((file (concatenate 'string (namestring (fixture-directory fixture)) name)))
    (with-open-file (stream (sb-ext:parse-native-namestring file) :direction :output)
      (write-string text stream))
    (sb-posix:chmod file #o700)
    file))

(test owned-program-of-one-word-keeps-every-variable
  ;; A shell drops a variable with this name, so none may run before the program.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((program (write-script
                      fixture "owned-name"
                      (format nil "#!/usr/bin/awk -f~%BEGIN { exit ENVIRON[\"libtmux.name\"] }~%"))))
        (is (eql 5 (libtmux:result-exit-status
                    (libtmux:run-program client (list program)
                                         :environment '(("libtmux.name" . "5"))))))))))

(test owned-program-wait-reports-a-daemon-that-exited
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let* ((owner (libtmux:start-program client '("/bin/sleep" "1000")))
             (thread (sb-thread:make-thread
                      (lambda () (sleep 1/2) (fixture-command fixture "kill-server")))))
        ;; The daemon exits under the wait and takes the session along.
        (signals libtmux:stale-target (libtmux:wait-program owner :timeout 25))
        (sb-thread:join-thread thread)
        (is (null (multiple-value-list (libtmux:close-program owner))))
        (is (eq :closed (libtmux:program-state owner)))))))
