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

(defmacro with-whole-listings (form)
  "Return FORM's value, and run it again while tmux cuts the listing it starts with.
The client's ordinary calls do not repeat that themselves, and nothing was sent."
  `(loop repeat 20
         do (handler-case (return ,form)
              (libtmux:decoding-error () nil))
         finally (return ,form)))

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
  (:documentation "Runs real tmux after a pause of DELAY seconds, or after calling DELAY.
The call has a thread of its own, since a close runs without interrupts."))

(defmethod libtmux.internal::execute-command :before
    ((transport delayed-transport) argv &key &allow-other-keys)
  (declare (ignore argv))
  (let ((delay (slot-value transport 'delay)))
    (if (functionp delay)
        (sb-thread:join-thread (sb-thread:make-thread delay))
        (sleep delay))))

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

(defclass edited-reply-transport (libtmux.internal::subprocess-transport)
  ((edit :initform nil :accessor edit)
   (steps :initform nil :accessor steps))
  (:documentation "Runs real tmux and lets EDIT change what it replied to an owned program's step.
EDIT gets the step's name and the reply's text and returns the text to hand on,
or :UNREAD for a reply that the library did not read to its end in time. STEPS
has the name of each step sent, newest first."))

(defun step-name (argv)
  "Return the tmux command that tells a guarded step in ARGV from the others.
An owned program's checks name pane formats too, so the order matters. Every
step is preceded by commands without a guard, here called preparation."
  (if (find "if-shell" argv :test #'equal)
      (find-if (lambda (name)
                 (find-if (lambda (argument) (search name argument)) argv))
               '("new-session" "respawn-pane" "kill-pane" "capture-pane" "remain-on-exit"
                 "list-panes" "display-message"))
      "preparation"))

(defmethod libtmux.internal::execute-command :around
    ((transport edited-reply-transport) argv &key &allow-other-keys)
  (let ((outcome (call-next-method)) (step (step-name argv)))
    (push step (steps transport))
    (when (edit transport)
      (let ((reply (funcall (edit transport) step
                            (sb-ext:octets-to-string (slot-value outcome 'libtmux::stdout)
                                                     :external-format :latin-1))))
        (if (eq reply :unread)
            (setf (slot-value outcome 'libtmux::status) :unknown
                  (slot-value outcome 'libtmux::reason) :post-exit-drain
                  (slot-value outcome 'libtmux::stdout)
                  (make-array 0 :element-type '(unsigned-byte 8)))
            (setf (slot-value outcome 'libtmux::stdout)
                  (sb-ext:string-to-octets reply :external-format :latin-1)))))
    outcome))

(defun map-lines (function text)
  (format nil "~{~A~^~%~}"
          (mapcar function (uiop:split-string text :separator '(#\Newline)))))

(defun cut-row (step text)
  "Cut the rows of an owned program in TEXT as tmux does at its time limit.
What precedes the first format, the program's 32-digit mark, is still printed,
and tmux exits 0."
  (declare (ignore step))
  (map-lines (lambda (line)
               (if (eql 32 (position #\| line))
                   (subseq line 0 (floor (+ 33 (length line)) 2))
                   line))
             text))

(defun empty-row (step text)
  "Empty the rows of an owned program in TEXT, for a limit reached before the first format."
  (declare (ignore step))
  (map-lines (lambda (line) (if (eql 32 (position #\| line)) "" line)) text))

(defun cut-receipt (step text)
  "Cut the receipt that says that a step's commands have all run."
  (declare (ignore step))
  (map-lines (lambda (line)
               (if (uiop:string-suffix-p line ":complete") (subseq line 0 20) line))
             text))

(defclass cut-guard-transport (libtmux.internal::subprocess-transport)
  ((command :initform nil :accessor cut-command)
   (guard :initform nil :accessor cut-guard)
   (remaining :initform 0 :accessor cut-remaining)
   (sent :initform 0 :accessor cut-sent)
   (token :initform nil :accessor cut-token))
  (:documentation "Runs real tmux and makes it refuse REMAINING dispatches of COMMAND.
A guard that tmux does not finish within its time limit expands to nothing. This
makes the text GUARD in the dispatch do so. SENT counts the dispatches, and
TOKEN, if there is one, is cancelled after a dispatch."))

(defmethod libtmux.internal::execute-command :around
    ((transport cut-guard-transport) argv &rest options &key &allow-other-keys)
  (with-slots (command guard remaining sent token) transport
    (if (and command (find "if-shell" argv :test #'equal)
             (find-if (lambda (argument) (search command argument)) argv))
        (let ((arguments argv))
          (incf sent)
          (when (plusp remaining)
            (decf remaining)
            (setf arguments
                  (map 'vector
                       (lambda (argument)
                         (let ((at (search guard argument)))
                           (if at
                               (concatenate 'string (subseq argument 0 at)
                                            (subseq argument (+ at (length guard))))
                               argument)))
                       argv)))
          (multiple-value-prog1 (apply #'call-next-method transport arguments options)
            (when token (libtmux:cancel token))))
        (call-next-method))))

(defun first-of-each-step (edit)
  "Return an edit that applies EDIT to the first reply of each kind of step."
  (let ((seen nil))
    (lambda (step text)
      (if (member step seen :test #'string=)
          text
          (progn (push step seen) (funcall edit step text))))))

(defun await-output (fixture program text)
  "Wait until TEXT is on PROGRAM's screen; return its pane's ID."
  (let ((pane (libtmux:id (libtmux:program-pane program))))
    (unless (loop repeat 100
                  thereis (search text (fixture-ok fixture "capture-pane" "-p" "-t" pane))
                  do (sleep 1/20))
      (error "~S never reached the program's screen" text))
    pane))

(defun release-after-output (fixture program text)
  "Wait until TEXT is on PROGRAM's screen, then send the line its read waits for.
The end of the output can be missing when a program exits right after writing,
so a program whose output a test asserts holds on until the test has seen it."
  (fixture-ok fixture "send-keys" "-t" (await-output fixture program text) "Enter"))

(defun release-until-ready (fixture program)
  "Wait until PROGRAM has printed ready, so its traps are in place."
  (await-output fixture program "ready"))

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

(test program-daemon-descriptor-needs-a-daemon-that-still-runs
  ;; The witness's own descriptor names a process that has exited, and this Lisp
  ;; process stands in for one that has the same ID since.
  (let* ((child (sb-ext:run-program "/bin/cat" '() :input :stream :wait nil))
         (fd (libtmux.internal::open-process-descriptor (sb-ext:process-pid child)))
         (self (sb-posix:getpid)) (before (process-descriptors)))
    (flet ((descriptor ()
             (libtmux.internal::witness-descriptor
              (libtmux.internal::make-server-witness :pid self :fd fd))))
      (unwind-protect
           (let ((new (descriptor)))
             (is (integerp new))
             (libtmux.internal::close-descriptor new)
             (close (sb-ext:process-input child))
             (sb-ext:process-wait child)
             (is (null (descriptor)))
             (is (= before (process-descriptors))))
        (libtmux.internal::close-descriptor fd)))))

(test owned-program-releases-its-descriptors
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      ;; The client opens its own descriptor for the daemon first.
      (with-whole-listings (libtmux:fetch-sessions client))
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
        (release-after-output fixture program "err")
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
        (with-whole-listings (libtmux:fetch-snapshot client))
        (let ((result (libtmux:wait-program program)))
          (is (eql 0 (libtmux:result-exit-status result)))
          (is (null (libtmux:result-signal result)))
          (is (eq :exited (libtmux:program-state program)))
          (is (eq result (libtmux:wait-program program))))))))

(test owned-program-exit-is-known-while-a-child-writes-without-a-pause
  ;; Output is then always left to read at the program's exit, so tmux keeps the
  ;; pane open. It has the exit status all the same.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (loop repeat 2
            do (libtmux:with-program
                   (owner client '("/bin/sh" "-c"
                                   "timeout -s KILL 8 yes bg & sleep 0.3; exit 7"))
                 (let ((pane (libtmux:id (libtmux:program-pane owner))))
                   (flet ((flag (name)
                            (string-right-trim
                             '(#\Newline)
                             (fixture-ok fixture "display-message" "-p" "-t" pane name))))
                     (handler-case
                         (let ((result (libtmux:wait-program owner :timeout 5 :history-lines 10)))
                           (is (eql 7 (libtmux:result-exit-status result)))
                           (when (string= "0" (flag "#{pane_dead}"))
                             (is (libtmux:result-output-partial-p result))))
                       (libtmux:deadline-exceeded (condition)
                         (fail "The wait ran into its deadline with the exit status ~A known: ~A"
                               (flag "#{pane_dead_status}") condition)
                         (return))))))))))

(test owned-program-output-is-partial-only-when-a-second-look-finds-it-so
  ;; Tmux has the exit of a program before it has read the rest of its output.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'edited-reply-transport)))
        (setf (slot-value client 'libtmux::transport) transport)
        (flet ((partial-p (looks)
                 (setf (edit transport)
                       (lambda (step text)
                         (let ((at (search "|1|7||0|1|" text)))
                           (if (and at (string= step "display-message") (<= 0 (decf looks)))
                               (replace text "|0|7||0|1|" :start1 at)
                               text))))
                 (let ((result (libtmux:run-program client '("/bin/sh" "-c" "exit 7"))))
                   (is (eql 7 (libtmux:result-exit-status result)))
                   (libtmux:result-output-partial-p result))))
          (is (not (partial-p 0)))
          (is (not (partial-p 1)))
          (is (partial-p 2)))))))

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
        (with-whole-listings
          (libtmux:send-text client (libtmux:program-pane program) "typed $HOME; x" :enter t))
        (release-after-output fixture program "got <typed")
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
          (is (= 2 (length (with-whole-listings (libtmux:fetch-sessions client))))))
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
              (transport (slot-value client 'libtmux::transport))
              (launches 0))
          ;; Every tmux launch outlasts this wait, so its deadline falls
          ;; inside its one read.
          (setf (slot-value client 'libtmux::transport)
                (make-instance 'delayed-transport
                               :delay (lambda () (incf launches) (sleep 1/5))))
          (signals libtmux:deadline-exceeded (libtmux:wait-program program :timeout 1/10))
          (is (= 3 launches) "One read launched tmux ~D times" launches)
          (setf (slot-value client 'libtmux::transport) transport)
          (let ((token (libtmux:make-cancellation-token)))
            (libtmux:cancel token)
            (signals libtmux:command-cancelled
              (libtmux:wait-program program :cancel-token token)))
          ;; Neither refusal to wait longer ends the program or its owner, or
          ;; costs the client a capture it handed out before.
          (is (eq :running (libtmux:program-state program)))
          (is (stringp (with-whole-listings (libtmux:capture-pane client pane))))
          ;; A client that starts a new generation refuses that capture. The
          ;; next wait finds the owner's pane again.
          (libtmux.internal::invalidate-client-generation client)
          (signals libtmux:stale-target (libtmux:capture-pane client pane)))
        (signals libtmux:invalid-argument (libtmux:terminate-program program :signal :hup))
        (is (eq t (libtmux:terminate-program program)))
        (let ((result (libtmux:wait-program program)))
          (is (null (libtmux:result-exit-status result)))
          (is (eql 15 (libtmux:result-signal result))))
        (is (stringp (with-whole-listings
                       (libtmux:capture-pane client (libtmux:program-pane program)))))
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
          (release-after-output fixture program "line-1499 ")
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
  (signals libtmux:program-replaced (libtmux:program-pane owner))
  (libtmux:terminate-program owner :signal :kill)
  ;; Once the pane is gone the owner closes.
  (when (eq :running (libtmux:program-state owner))
    (fixture-ok fixture "kill-pane" "-t" (slot-value owner 'libtmux.internal::id))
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
             (release-until-ready fixture owner)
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

(test (owned-program-pane-once-replaced-stays-so :suite program-actors-integration)
  ;; The second process repeats the program's command, from a hook, and the program
  ;; has ended. While it runs, its process ID gives it away. Once it has exited,
  ;; tmux 3.8 shows nothing that tells it from the program.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let* ((started (format nil "~Astarted" (namestring (fixture-directory fixture))))
             (owner (libtmux:start-program
                     client
                     (list "/bin/sh" "-c"
                           "mkdir \"$0\" && { echo ready; exec sleep 1000; }; read -r _; exit 3"
                           started)))
             (process (slot-value owner 'libtmux.internal::process))
             (pane (libtmux:id (libtmux:program-pane owner))))
        (release-until-ready fixture owner)
        (respawn-from-a-hook fixture pane)
        (await-pane-row fixture pane "0||pid")
        (libtmux.internal::poll-owned (list (list :process process :input)) 10)
        (signals libtmux:program-replaced (libtmux:wait-program owner :timeout 5))
        (fixture-ok fixture "send-keys" "-t" pane "Enter")
        (await-pane-row fixture pane
                        (if (libtmux.internal::version-at-least-p
                             (libtmux:tmux-version client) "3.8")
                            "1|3|"
                            "1|3|pid"))
        (check-pane-is-refused fixture owner "replaced before, and exited since")))))

(test (owned-program-output-belongs-to-the-exit :suite program-actors-integration)
  ;; The same command runs again, from a hook, between the read of the exit and the
  ;; read of the output. Only its other exit status gives it away on tmux 3.8.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let* ((started (format nil "~Astarted" (namestring (fixture-directory fixture))))
             (owner (libtmux:start-program
                     client (list "/bin/sh" "-c" "mkdir \"$0\" && exit 7; echo second; exit 3"
                                  started)))
             (pane (libtmux:id (libtmux:program-pane owner))))
        (setf (slot-value client 'libtmux::transport)
              (make-instance
               'before-command-transport :text "capture-pane"
               :action (lambda ()
                         (respawn-from-a-hook fixture pane)
                         (loop repeat 200
                               until (string= (format nil "1|3~%")
                                              (fixture-ok fixture "display-message" "-p" "-t" pane
                                                          "#{pane_dead}|#{pane_dead_status}"))
                               do (sleep 1/20)))))
        (handler-case (let ((result (libtmux:wait-program owner)))
                        (fail "The wait returned ~S with ~S" (libtmux:result-exit-status result)
                              (string-trim '(#\Newline) (libtmux:result-output result))))
          (libtmux:program-output-unavailable (condition)
            (is (eql 7 (libtmux:result-exit-status (libtmux:error-result condition))))
            (is (typep (libtmux:error-cause condition) 'libtmux:program-replaced))))
        (signals libtmux:program-cleanup-failed (libtmux:close-program owner))
        (fixture-ok fixture "kill-pane" "-t" pane)
        (libtmux:close-program owner)))))

(test (owned-program-refuses-an-emptied-pane :suite program-actors-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (if (libtmux.internal::version-at-least-p (libtmux:tmux-version client) "3.8a")
          (let ((owner (libtmux:start-program
                        client
                        '("/bin/sh" "-c" "trap '' HUP; echo ready; exec sleep 1000"))))
            (release-until-ready fixture owner)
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
        (release-until-ready fixture owner)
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
                            (setf sent (handler-case (libtmux:terminate-program owner)
                                         (error (condition) condition)))))))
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

(test (owned-program-asks-again-after-a-cut-reply :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (loop
        for (kind . edit) in (list (cons "row" #'cut-row) (cons "whole-row" #'empty-row)
                                   (cons "receipt" #'cut-receipt)
                                   (cons "unread" (constantly :unread)))
        for transport = (make-instance 'edited-reply-transport)
        for record = (format nil "~A~A" (namestring (fixture-directory fixture)) kind)
        do (setf (slot-value client 'libtmux::transport) transport)
           (flet ((cutting (name function)
                    (setf (edit transport) (first-of-each-step edit) (steps transport) nil)
                    (handler-case (funcall function)
                      (libtmux:libtmux-error (condition)
                        (fail "~A with each first reply spoilt (~A) signalled ~S: ~A"
                              name kind (type-of condition) condition)
                        nil)))
                  (sent (step) (count step (steps transport) :test #'string=)))
             (let ((owner (cutting
                           "The start"
                           (lambda ()
                             (libtmux:start-program
                              client (list "/bin/sh" "-c" "echo ran >>\"$0\"; exit 7" record))))))
               (is (= 1 (sent "new-session")))
               (is (= 1 (sent "respawn-pane")))
               (when owner
                 (is (eql 7 (cutting "The wait"
                                     (lambda ()
                                       (libtmux:result-exit-status
                                        (libtmux:wait-program owner))))))
                 (is (equal (format nil "ran~%") (uiop:read-file-string record)))
                 (is (stringp (cutting "The capture"
                                       (lambda ()
                                         (libtmux:id (libtmux:program-pane owner))))))
                 (cutting "The close" (lambda () (libtmux:close-program owner)))
                 (is (eq :closed (libtmux:program-state owner)))))))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test (owned-program-row-that-tmux-cut-lacks-its-end :suite program-listings-integration)
  ;; The slow part outlasts the time that tmux gives a format from 3.7. What it
  ;; then leaves empty or unchanged looks whole, except for the end of the row.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((program (make-instance 'libtmux:program :client client :name "owner")))
        (flet ((row (fields)
                 (libtmux.internal::first-program-row
                  program
                  (make-instance
                   'libtmux:command-outcome
                   :stdout (libtmux.internal::encode-utf8
                            (apply #'fixture-ok fixture
                                   (libtmux.internal::receipt-command
                                    (libtmux.internal::program-reply-format program fields))))))))
          (is (equal '("1" "$0") (row "1|#{S:#{session_id}}")))
          (is (null (row (format nil "1|#{=1:~V@{~A~:*~}}" 300 "#{s/x/y/:#{R:x,9000}}")))))))))

(test (owned-program-start-records-its-process-again-after-a-cut
       :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'cut-guard-transport)))
        (setf (slot-value client 'libtmux::transport) transport
              (cut-command transport) "respawn-pane"
              ;; The first of the list's records then ends like one that tmux cut.
              (cut-guard transport) "#{?#{l:1},|,}"
              (cut-remaining transport) 1)
        (is (eql 7 (libtmux:result-exit-status
                    (libtmux:run-program client '("/bin/sh" "-c" "exit 7")))))
        (is (= 0 (cut-remaining transport)))
        (is (= 1 (cut-sent transport)))))))

(test (owned-program-start-cut-after-its-program-ran-removes-the-pane
       :suite program-listings-integration)
  ;; The start never learns which process it created. Its removal does.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'edited-reply-transport))
            (token (libtmux:make-cancellation-token)))
        (setf (slot-value client 'libtmux::transport) transport
              (edit transport) (lambda (step text)
                                 (cond ((string= step "respawn-pane")
                                        (libtmux:cancel token)
                                        (cut-row step text))
                                       (t text))))
        (signals libtmux:command-cancelled
          (libtmux:start-program client '("/bin/sleep" "1000") :cancel-token token)))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test (owned-program-steps-that-tmux-cut-keep-the-clients-captures
       :suite program-listings-integration)
  ;; A cut check of the server, or a cut row that names it, says nothing about it.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((pane (with-whole-listings
                    (first (coerce (libtmux:panes (libtmux:fetch-snapshot client)) 'list))))
            (rows (make-instance 'edited-reply-transport))
            (checks (make-instance 'cut-guard-transport)) (cuts 0))
        (setf (edit rows)
              (lambda (step text)
                (if (and (string= step "preparation") (uiop:string-prefix-p "witness/1" text)
                         (<= (incf cuts) 2))
                    (subseq text 0 (floor (length text) 2))
                    text))
              (cut-command checks) "new-session" (cut-guard checks) "1}}}"
              (cut-remaining checks) 2)
        (dolist (transport (list rows checks))
          (setf (slot-value client 'libtmux::transport) transport)
          (is (eql 7 (libtmux:result-exit-status
                      (libtmux:run-program client '("/bin/sh" "-c" "exit 7")))))
          (is (stringp (handler-case (with-whole-listings (libtmux:capture-pane client pane))
                         (libtmux:stale-target () nil)))
              "The client refuses its capture after a cut ~A"
              (if (eq transport rows) "row" "check")))
        (is (< 2 cuts))
        (is (= 0 (cut-remaining checks)))))))

(test (owned-program-exit-comes-back-however-little-time-is-left
       :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'edited-reply-transport)) (cuts 1))
        (setf (slot-value client 'libtmux::transport) transport)
        (libtmux:with-program (owner client '("/bin/sh" "-c" "exit 7"))
          (loop until (libtmux.internal::program-reaped-p owner) do (sleep 1/20))
          (setf (edit transport)
                (lambda (step text)
                  (if (and (string= step "capture-pane") (<= 0 (decf cuts)))
                      (cut-row step text)
                      text)))
          (setf cuts most-positive-fixnum)
          ;; No reply at all to the read of the output is a failure that has the exit.
          (handler-case (progn (libtmux:wait-program owner :timeout 0)
                               (fail "The wait returned a result"))
            (libtmux:libtmux-error (condition)
              (is (typep condition 'libtmux:program-output-unavailable)
                  "The wait signalled ~S" (type-of condition))
              (when (typep condition 'libtmux:program-output-unavailable)
                (is (eql 7 (libtmux:result-exit-status (libtmux:error-result condition))))
                (is (typep (libtmux:error-cause condition) 'libtmux:deadline-exceeded)))))
          (setf cuts 1)
          (is (eql 7 (libtmux:result-exit-status
                      (libtmux:wait-program owner :timeout 0)))))))))

(test (owned-program-asks-again-after-a-cut-guard :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (with-whole-listings (libtmux:fetch-sessions client))
      (let ((transport (make-instance 'cut-guard-transport)) (owner nil)
            (descriptors (process-descriptors)))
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
                   (setf (cut-command transport) nil (cut-remaining transport) 0)))
               (start () (libtmux:start-program client '("/bin/sh" "-c" "exit 7"))))
          ;; The end of the check of the server. A start that is refused there
          ;; has created nothing, and keeps no descriptor.
          (setf (cut-command transport) "new-session" (cut-guard transport) "1}}}"
                (cut-remaining transport) 1000)
          (handler-case (progn (libtmux:start-program client '("/bin/sleep" "1000") :timeout 1)
                               (fail "The start returned"))
            (libtmux:libtmux-error (condition)
              (is (typep condition 'libtmux:deadline-exceeded)
                  "The refused start signalled ~S: ~A" (type-of condition) condition)))
          (let ((token (libtmux:make-cancellation-token)))
            (setf (cut-token transport) token)
            (signals libtmux:command-cancelled
              (libtmux:start-program client '("/bin/sleep" "1000") :cancel-token token))
            (setf (cut-token transport) nil))
          (setf (cut-command transport) nil)
          (with-whole-listings (libtmux:fetch-sessions client))
          (is (= descriptors (process-descriptors)))
          (setf owner (cutting "The creation" "new-session" "1}}}" #'start))
          (is (= 4 (cut-sent transport)))
          (when owner (libtmux:close-program owner))
          ;; The pane's ID is the guard of every command that names the pane.
          (setf owner (cutting "The start" "respawn-pane" "#{pane_id}" #'start))
          (is (= 4 (cut-sent transport)))
          (unless owner (setf owner (start)))
          ;; Part of a cut ownership check is empty.
          (is (eql 7 (cutting "The wait" "capture-pane" "#{!=:#{pane_tty},}"
                              (lambda ()
                                (libtmux:result-exit-status (libtmux:wait-program owner))))))
          (cutting "The close" "kill-pane" "#{!=:#{pane_tty},}"
                   (lambda () (libtmux:close-program owner)))
          (is (eq :closed (libtmux:program-state owner)))
          (is (= descriptors (process-descriptors))))
        (is (equal (format nil "fixture %0~%") (fixture-panes fixture)))))))

(test (owned-program-steps-ignore-what-another-client-changes
       :suite program-listings-integration)
  ;; Another client opens or closes a window before every launch of tmux, so no
  ;; two listings of the server agree.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((window nil) (changes 0))
        (setf (slot-value client 'libtmux::transport)
              (make-instance
               'delayed-transport
               :delay (lambda ()
                        (when (plusp changes)
                          (decf changes)
                          (if window
                              (fixture-ok fixture "kill-window" "-t" (shiftf window nil))
                              (setf window (string-right-trim
                                            '(#\Newline)
                                            (fixture-ok fixture "new-window" "-d" "-P" "-F"
                                                        "#{window_id}" "-t" "fixture:"
                                                        "/bin/cat"))))))))
        (flet ((changing (name count function)
                 (setf changes count)
                 (handler-case (funcall function)
                   (libtmux:libtmux-error (condition)
                     (fail "~A signalled ~S: ~A" name (type-of condition) condition)
                     nil))))
          (let ((owner (changing "The start" 1000
                                 (lambda ()
                                   (libtmux:start-program client '("/bin/sh" "-c" "exit 7"))))))
            (when owner
              (is (eql 7 (changing "The wait" 1000
                                   (lambda ()
                                     (libtmux:result-exit-status
                                      (libtmux:wait-program owner))))))
              ;; This one has to list the server, and does so until it is quiet.
              (is (stringp (changing "The capture" 45
                                     (lambda () (libtmux:id (libtmux:program-pane owner))))))
              (changing "The close" 1000 (lambda () (libtmux:close-program owner)))
              (is (eq :closed (libtmux:program-state owner)))))))
      (is (equal (format nil "$0 fixture~%") (fixture-sessions fixture))))))

(test (owned-program-start-takes-no-pane-of-a-hook :suite program-listings-integration)
  ;; The hook opens a window whose command holds the new session's name and
  ;; prints something. With the creation's reply cut as well, the start has to
  ;; find its own pane in a list in which the hook's comes first.
  (loop
    for cut in '(nil t)
    do (with-tmux-fixture (fixture)
         (with-owned-program-client (client fixture)
           (let ((transport (make-instance 'edited-reply-transport)))
             (setf (slot-value client 'libtmux::transport) transport)
             (when cut (setf (edit transport) (first-of-each-step #'cut-row)))
             (fixture-ok fixture "set-hook" "-g" "after-new-session"
                         (libtmux.internal::tmux-command-text
                          (list "run-shell"
                                (format nil "'~A' -S '~A' new-window -d -t =fixture: ~
                                             'echo watching #{session_name}; exec sleep 1000'; ~
                                             echo opened a window"
                                        (test-tmux-program) (fixture-socket fixture)))))
             (flet ((watching ()
                      (remove-if-not
                       (lambda (row) (search "watching libtmux-program-" row))
                       (uiop:split-string
                        (fixture-ok fixture "list-panes" "-a" "-F"
                                    "#{pane_id} #{pane_pid} #{pane_start_command}")
                        :separator '(#\Newline)))))
               (let* ((owner (libtmux:start-program client '("/bin/sh" "-c" "exit 7")))
                      (hooked (watching)))
                 (is (= 1 (length hooked)))
                 (is (eql (if cut t nil)
                          (and (member "list-panes" (steps transport) :test #'string=) t)))
                 (is (eql 7 (libtmux:result-exit-status (libtmux:wait-program owner))))
                 (libtmux:close-program owner)
                 (is (equal hooked (watching)))))
             (is (equal (format nil "$0 fixture~%") (fixture-sessions fixture))))))))

(test (owned-program-start-refuses-two-panes-with-its-command
       :suite program-listings-integration)
  ;; The hook repeats the placeholder's whole command in a window of the user's.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'edited-reply-transport)))
        (setf (slot-value client 'libtmux::transport) transport
              (slot-value client 'libtmux::timeout) 10
              (edit transport) (first-of-each-step #'cut-row))
        (fixture-ok fixture "set-hook" "-g" "after-new-session"
                    (libtmux.internal::tmux-command-text
                     (list "run-shell"
                           (format nil "'~A' -S '~A' new-window -d -t =fixture: ~
                                        #{pane_start_command}"
                                   (test-tmux-program) (fixture-socket fixture)))))
        (handler-case (progn (libtmux:start-program client '("/bin/sleep" "1000"))
                             (fail "The start took one of two panes"))
          (libtmux:program-start-failed (condition)
            (let ((owner (libtmux:error-program condition)))
              (is (typep (libtmux:error-cause condition) 'libtmux:stale-target))
              (is (= 3 (length (fixture-processes fixture))))
              (fixture-ok fixture "kill-pane" "-t" "fixture:1")
              (libtmux:close-program owner)
              (is (eq :closed (libtmux:program-state owner)))))))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test (owned-program-start-names-the-session-whose-pane-was-respawned
       :suite program-listings-integration)
  ;; The hook respawns the placeholder's pane before the start knows its ID.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'edited-reply-transport)))
        (setf (slot-value client 'libtmux::transport) transport
              (slot-value client 'libtmux::timeout) 10
              (edit transport) (first-of-each-step #'cut-row))
        (fixture-ok fixture "set-hook" "-g" "after-new-session" "respawn-pane -k '/bin/cat'")
        (handler-case (progn (libtmux:start-program client '("/bin/sleep" "1000"))
                             (fail "The start returned"))
          (libtmux:libtmux-error (condition)
            (is (typep condition 'libtmux:program-start-failed)
                "The start signalled ~S: ~A" (type-of condition) condition)
            (is (= 2 (length (fixture-processes fixture))))
            (when (typep condition 'libtmux:program-start-failed)
              (let* ((owner (libtmux:error-program condition))
                     (name (slot-value owner 'libtmux.internal::name)))
                (is (typep (libtmux:error-cause condition) 'libtmux:program-replaced))
                (is (search name (libtmux:error-message condition)))
                (signals libtmux:program-cleanup-failed (libtmux:close-program owner))
                (fixture-ok fixture "kill-session" "-t" (format nil "=~A" name))
                (libtmux:close-program owner)
                (is (eq :closed (libtmux:program-state owner))))))))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test (owned-program-start-cut-after-its-creation-removes-the-session
       :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let* ((transport (make-instance 'edited-reply-transport))
             (end (+ (libtmux.internal::monotonic-seconds) 6)))
        (setf (slot-value client 'libtmux::transport) transport
              ;; Every row is cut until the start's time is over. The removal
              ;; has time of its own.
              (edit transport)
              (lambda (step text)
                (if (< (libtmux.internal::monotonic-seconds) (+ end 1/2))
                    (cut-row step text)
                    text)))
        (handler-case
            (progn (libtmux:start-program
                    client '("/bin/sleep" "1000")
                    :timeout (- end (libtmux.internal::monotonic-seconds)))
                   (fail "The start returned"))
          (libtmux:libtmux-error (condition)
            (is (typep condition 'libtmux:deadline-exceeded)
                "The start signalled ~S: ~A" (type-of condition) condition))))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test (owned-program-start-names-the-session-it-could-not-remove
       :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'edited-reply-transport)))
        ;; The client's timeout bounds the removal.
        (setf (slot-value client 'libtmux::transport) transport
              (slot-value client 'libtmux::timeout) 2
              (edit transport) #'cut-row)
        (handler-case
            (progn (libtmux:start-program client '("/bin/sleep" "1000") :timeout 8)
                   (fail "The start returned"))
          (libtmux:program-start-failed (condition)
            (let ((owner (libtmux:error-program condition))
                  (left (remove "fixture" (uiop:split-string
                                           (string-right-trim
                                            '(#\Newline)
                                            (fixture-ok fixture "list-sessions" "-F"
                                                        "#{session_name}"))
                                           :separator '(#\Newline))
                                :test #'equal)))
              (is (typep (libtmux:error-cause condition) 'libtmux:deadline-exceeded))
              (is (= 1 (length left)))
              (is (search (first left) (libtmux:error-message condition))
                  "The condition does not name ~A: ~A" (first left) condition)
              ;; Once rows can be read again the owner closes.
              (setf (edit transport) nil)
              (libtmux:close-program owner :timeout 30)
              (is (eq :closed (libtmux:program-state owner)))))))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test (owned-program-wait-ends-while-every-reply-is-cut
       :suite program-listings-integration)
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((transport (make-instance 'edited-reply-transport)))
        (setf (slot-value client 'libtmux::transport) transport)
        (libtmux:with-program (owner client '("/bin/sh" "-c" "exit 7"))
          (setf (edit transport) #'cut-row)
          (handler-case (progn (libtmux:wait-program owner :timeout 3)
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
          (setf (edit transport) nil)
          (is (eql 7 (libtmux:result-exit-status (libtmux:wait-program owner)))))))))

(test owned-program-close-outlasts-an-interrupt
  ;; The interrupt arrives when the close is about to remove the pane. The
  ;; last form is a start that is left at its last step and then interrupted.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (with-whole-listings (libtmux:fetch-sessions client))
      (loop
        with before = (process-descriptors)
        for (name form)
          in (list (list "RUN-PROGRAM" (lambda () (libtmux:run-program client '("/bin/true"))))
                   (list "WITH-PROGRAM"
                         (lambda ()
                           (libtmux:with-program (owner client '("/bin/sleep" "1000"))
                             (libtmux:program-state owner))))
                   (list "CLOSE-PROGRAM"
                         (lambda ()
                           (libtmux:close-program
                            (libtmux:start-program client '("/bin/sleep" "1000")))))
                   (list "START-PROGRAM"
                         (lambda () (libtmux:start-program client '("/bin/sleep" "1000")))))
        do (loop
             for (kind interrupt)
               in (list (list "throw"
                              (lambda ()
                                (sb-thread:interrupt-thread
                                 sb-thread:*current-thread* (lambda () (throw 'left :left)))))
                        (list "terminate"
                              (lambda ()
                                (sb-thread:terminate-thread sb-thread:*current-thread*))))
             do (flet ((before (text action)
                         (setf (slot-value client 'libtmux::transport)
                               (make-instance 'before-command-transport :text text
                                                                        :action action))))
                  (if (string= name "START-PROGRAM")
                      (before "respawn-pane" (lambda ()
                                               (before "kill-pane" interrupt)
                                               (throw 'left :left)))
                      (before "kill-pane" interrupt)))
                (is (eq :left (sb-thread:join-thread
                               (sb-thread:make-thread (lambda () (catch 'left (funcall form))))
                               :default :left))
                    "~A, ~A: the interrupt was lost" name kind)
                (is (equal (format nil "fixture %0~%") (fixture-panes fixture))
                    "~A, ~A: the pane was left" name kind)
                (is (= before (process-descriptors))
                    "~A, ~A: ~D descriptors instead of ~D" name kind
                    (process-descriptors) before))))))

(test owned-program-run-left-by-a-throw-removes-the-session
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (setf (slot-value client 'libtmux::transport)
            (make-instance 'before-command-transport :text "pane_dead_status"
                                                     :action (lambda () (throw 'left :left))))
      (is (eq :left (catch 'left (libtmux:run-program client '("/bin/sleep" "1000")))))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test owned-program-failed-cleanup-keeps-the-first-failure
  ;; Another actor respawns the pane right before the close, which then refuses.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (flet ((failure (function)
               (let ((pane nil))
                 (setf (slot-value client 'libtmux::transport)
                       (make-instance
                        'before-command-transport :text "kill-pane"
                        :action
                        ;; The close runs without interrupts, another thread
                        ;; with them.
                        (lambda ()
                          (sb-thread:join-thread
                           (sb-thread:make-thread
                            (lambda ()
                              (let ((row (find "libtmux-program-"
                                               (uiop:split-string (fixture-panes fixture)
                                                                  :separator '(#\Newline))
                                               :test #'uiop:string-prefix-p)))
                                (setf pane (subseq row (position #\% row)))
                                (fixture-ok fixture "respawn-pane" "-k" "-t" pane
                                            "/bin/cat"))))))))
                 (handler-case (progn (funcall function) nil)
                   (libtmux:libtmux-error (condition)
                     (fixture-ok fixture "kill-pane" "-t" pane)
                     condition))))
             (cleanup-failures (owner)
               (map 'list #'type-of (libtmux:program-cleanup-failures owner))))
        (let* ((owner nil)
               (body (failure (lambda ()
                                (libtmux:with-program (program client '("/bin/sleep" "1000"))
                                  (setf owner program)
                                  (error 'libtmux:invalid-argument :message "Body failure"))))))
          (is (typep body 'libtmux:invalid-argument) "The body's failure became ~S" body)
          (is (equal '(libtmux:program-replaced) (cleanup-failures owner))))
        (let ((cleanup (failure (lambda ()
                                  (libtmux:with-program (program client '("/bin/sleep" "1000"))
                                    (libtmux:program-state program))))))
          (is (typep cleanup 'libtmux:program-cleanup-failed)
              "A failed close after the body gave ~S" cleanup))
        (let ((both (failure (lambda ()
                               (libtmux:run-program client '("/bin/sh" "-c" "seq 1 2000")
                                                    :output-limit 4000)))))
          (is (typep both 'libtmux:program-cleanup-failed) "The run gave ~S" both)
          (when (typep both 'libtmux:program-cleanup-failed)
            (is (typep (libtmux:error-cause both) 'libtmux:program-output-limit-exceeded))
            (is (equal '(libtmux:program-replaced)
                       (cleanup-failures (libtmux:error-program both))))))))))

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

(test owned-program-output-is-partial-when-the-wait-left-lines-out
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (flet ((output (history-lines)
               (libtmux:with-program
                   (program client '("/bin/sh" "-c" "seq 1 60; echo end; read -r _") :height 10)
                 (release-after-output fixture program "end")
                 (let ((result (libtmux:wait-program program :history-lines history-lines)))
                   (list (not (null (search (format nil "1~%2~%3~%") (libtmux:result-output result))))
                         (libtmux:result-output-partial-p result))))))
        (is (equal '(t nil) (output 2000)))
        (is (equal '(nil t) (output 5)))
        (is (equal '(nil t) (output 0)))))))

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
            (is (equalp #() (libtmux:result-output-bytes result)))
            (is (libtmux:result-output-partial-p result)))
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
        (release-until-ready fixture owner)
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
        (release-after-output fixture owner "]")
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

(test owned-program-of-one-word-can-hold-an-equals-sign
  ;; The env command that runs one word takes such a word for a variable.
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((program (write-script fixture "name=value" (format nil "#!/bin/sh~%exit 5~%"))))
        (is (eql 5 (libtmux:result-exit-status
                    (libtmux:run-program client (list program)))))))))

(test owned-program-start-keeps-the-callers-own-error
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (setf (slot-value client 'libtmux::transport)
            (make-instance 'before-command-transport :text "respawn-pane"
                           :action (lambda ()
                                     (sb-thread:interrupt-thread
                                      sb-thread:*current-thread*
                                      (lambda () (error 'arithmetic-error))))))
      (signals arithmetic-error (libtmux:start-program client '("/bin/sleep" "1000")))
      (is (equal (format nil "fixture %0~%") (fixture-panes fixture))))))

(test owned-program-is-found-on-the-path-it-is-given
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((path (format nil "~A:/usr/bin:/bin"
                          (string-right-trim "/" (namestring (fixture-directory fixture))))))
        (write-script fixture "owned-tool"
                      (format nil "#!/bin/sh~%[ \"$PATH\" = '~A' ] && exit 5~%" path))
        (loop for argv in '(("owned-tool" "argument") ("owned-tool"))
              do (is (eql 5 (libtmux:result-exit-status
                             (libtmux:run-program
                              client argv :environment (list (cons "PATH" path)))))))))))

(test owned-program-reports-a-pane-that-is-gone
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let ((owner (libtmux:start-program client '("/bin/sleep" "1000"))))
        (fixture-ok fixture "kill-pane" "-t" (slot-value owner 'libtmux.internal::id))
        (signals libtmux:stale-target (libtmux:program-pane owner))
        (signals libtmux:stale-target (libtmux:wait-program owner))
        (libtmux:close-program owner)
        (is (eq :closed (libtmux:program-state owner)))
        (is (null (libtmux:program-pane owner)))))))

(test owned-program-wait-reports-a-daemon-that-exited
  (with-tmux-fixture (fixture)
    (with-owned-program-client (client fixture)
      (let* ((owner (libtmux:start-program client '("/bin/sleep" "1000")))
             (thread (sb-thread:make-thread
                      (lambda () (sleep 1/2) (fixture-command fixture "kill-server")))))
        ;; The daemon exits under the wait and takes the session along.
        (signals libtmux:stale-target (libtmux:wait-program owner :timeout 25))
        (sb-thread:join-thread thread)
        (signals libtmux:stale-target (libtmux:program-pane owner))
        (is (null (multiple-value-list (libtmux:close-program owner))))
        (is (eq :closed (libtmux:program-state owner)))))))
