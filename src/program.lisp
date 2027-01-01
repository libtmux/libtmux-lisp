(in-package #:libtmux.internal)

(defparameter *program-placeholder* '("/bin/sh" "-c" "read -r _")
  "Holds the new pane open until its options are set and the program replaces it.
The owner's mark follows as one more argument, which the shell ignores.")

(defparameter *program-status-format*
  "#{pane_dead}|#{pane_dead_status}|#{pane_dead_signal}|#{pane_pipe}")

(defparameter *program-start-record* "@libtmux-program-start"
  "The pane option in which a start records the command and process it created.")

(defparameter *program-start-mark* "@libtmux-program-started"
  "The pane option that a start sets right before it runs the program.")

(defparameter *program-respawn-mark* "@libtmux-program-respawned"
  "The pane option that a respawn of an owned pane sets, from tmux 3.8.")

(defun random-digits ()
  (format nil "~32,'0X" (random (ash 1 128) (make-random-state t))))

(defclass libtmux:program ()
  ((lock :initform (make-lock "owned program"))
   (client :initarg :client)
   (name :initarg :name)
   (mark :initform (random-digits))
   (id :initform nil)
   (pane :initform nil)
   (daemon :initform nil)
   (daemon-pid :initform nil)
   (marked :initform nil)
   (pid :initform nil)
   (process :initform nil)
   (state :initform :running)
   (replaced :initform nil)
   (exit :initform nil)
   (result :initform nil)
   (cleanup-failures :initform nil))
  (:documentation "A program this library started in a tmux session of its own.
START-PROGRAM creates the session with one pane, which the program runs in.
CLOSE-PROGRAM or WITH-PROGRAM removes that pane, wherever another actor may
have moved it. Tmux removes a window or session that held nothing else with it;
every other pane, window and session stays. The owner keeps the client it was
started with, and its calls share that client's one-operation lease: use an
owner from one thread at a time, since a call that lands during another
thread's read of tmux signals CLIENT-BUSY. TERMINATE-PROGRAM alone does not use
the client and may run from any thread.
WAIT-PROGRAM returns a PROGRAM-RESULT once the program has exited,
TERMINATE-PROGRAM signals it, and PROGRAM-PANE supplies the pane for input and
capture operations. The owner records the process its start created; a pane
that holds another one signals PROGRAM-REPLACED, which names the one respawn
that tmux 3.8 can hide. An owner whose cleanup failed stays open for another
CLOSE-PROGRAM.
See also: LIBTMUX:START-PROGRAM, LIBTMUX:RUN-PROGRAM, LIBTMUX:WITH-PROGRAM,
LIBTMUX:WAIT-PROGRAM, LIBTMUX:CLOSE-PROGRAM, LIBTMUX:PROGRAM-REPLACED."))

(defclass libtmux:program-result ()
  ((exit-status :initarg :exit-status)
   (signal :initarg :signal)
   (output :initarg :output)
   (partial :initarg :partial))
  (:documentation "How an owned program ended and what its pane showed then.
Exactly one of RESULT-EXIT-STATUS and RESULT-SIGNAL is set; a nonzero status is
a result, not a condition. The output is what tmux rendered: the final screen
and the history lines the wait asked for, with standard output and standard
error merged by the terminal. Text that a user's after-capture-pane hook prints
is part of it. RESULT-OUTPUT-PARTIAL-P is true when tmux had not finished with
the terminal, or held more history than the wait asked for. Without that sign
too, the last lines of a program that exits right after writing can be missing,
and so can older lines that tmux dropped. Readers return owned values without
I/O.
On tmux 3.8 or newer all of it can be a second process's, when another actor
restarted the same command after the program had exited and tmux left no sign of
it; see PROGRAM-REPLACED.
See also: LIBTMUX:WAIT-PROGRAM, LIBTMUX:RESULT-EXIT-STATUS,
LIBTMUX:RESULT-SIGNAL, LIBTMUX:RESULT-OUTPUT, LIBTMUX:RESULT-OUTPUT-PARTIAL-P,
LIBTMUX:PROGRAM-REPLACED."))

(defmethod print-object ((program libtmux:program) stream)
  (print-unreadable-object (program stream :type t :identity t)
    (write-string (symbol-name (libtmux:program-state program)) stream)))

(defun call-with-program-lock (program function)
  (call-with-lock (slot-value program 'lock) function))

(defparameter *program-row-end* "#{?#{l:1},|,}"
  "Prints the bar that ends a row, if tmux still has time to expand it.
Once its time is up, tmux prints nothing for what a format nests. So this bar
says that everything before it is whole.")

(defun program-reply-format (program format)
  "Return the tmux format that prints FORMAT as a row MAP-PROGRAM-ROWS finds.
The owner's mark starts it. That is no secret: tmux tells a user's hook the
arguments of the command it follows."
  (format nil "~A|~A~A" (slot-value program 'mark) format *program-row-end*))

(defun program-start-record (program pid)
  "Return the tmux format for the record of a pane that runs its command as PID."
  (format nil "#{pane_start_command} ~A" (program-reply-format program pid)))

(defun map-program-rows (function program octets)
  "Call FUNCTION with each row in OCTETS that PROGRAM-REPLY-FORMAT printed.
Its arguments are the row's fields and the position after the row. The fields are
NIL for a row that tmux cut. Such a row lacks its last bar, or is an empty line
when tmux gave it up before its first character. Other lines are a user's hook's,
in any encoding."
  (loop with prefix = (format nil "~A|" (slot-value program 'mark))
        for start = 0 then (1+ end)
        for end = (position 10 octets :start start)
        while end
        do (let* ((line (map 'string #'code-char (subseq octets start end)))
                  (first (length prefix)) (last (1- (length line))))
             (cond ((string= line "") (funcall function nil (1+ end)))
                   ((not (uiop:string-prefix-p prefix line)))
                   ((and (<= first last) (char= #\| (char line last)))
                    (funcall function (uiop:split-string (subseq line first last) :separator "|")
                             (1+ end)))
                   (t (funcall function nil (1+ end)))))))

(defun first-program-row (program outcome)
  "Return the fields of the row OUTCOME's command printed and the position after it.
The fields are NIL when tmux cut that row. A command prints before the hooks of a
user's that follow it. So a row that a hook repeats for another pane comes later,
and is never an answer."
  (map-program-rows (lambda (fields end) (return-from first-program-row (values fields end)))
                    program (slot-value outcome 'libtmux::stdout))
  nil)

(define-condition program-reply-cut (libtmux:decoding-error) ()
  (:documentation "Tmux did not finish a reply or a check that a step asked for.
Repeating the step does no harm."))

(define-condition program-pane-gone (libtmux:stale-target) ()
  (:documentation "The pane a start created no longer exists on its daemon."))

(defun parse-program-status (fields)
  "Decode the FIELDS of *PROGRAM-STATUS-FORMAT* and an owned flag as six values.
They are the dead flag, the exit status, the signal, whether a pipe is open, both
parts of the exit as tmux printed them, and the owned flag. The signal is its
number. Tmux prints a name instead where the platform lists signal names, and
that name is looked up here."
  (unless (and (= 5 (length fields))
               (every (lambda (field) (member field '("0" "1") :test #'string=))
                      (list (first fields) (fourth fields) (fifth fields))))
    (error 'program-reply-cut :message "Tmux did not print the program's pane status"))
  (flet ((digits (field)
           (and (plusp (length field)) (every #'digit-char-p field) (parse-integer field))))
    (destructuring-bind (dead status signal piped owned) fields
      (values (string= dead "1") (digits status)
              (and (plusp (length signal))
                   (or (digits signal) (signal-number signal)
                       (error 'libtmux:decoding-error
                              :message (format nil "Tmux reported the unknown signal ~A"
                                               signal))))
              (string= piped "1") (format nil "~A|~A" status signal) (string= owned "1")))))

(defun program-limits (program timeout output-limit)
  (let* ((client (slot-value program 'client))
         (timeout (or timeout (slot-value client 'libtmux::timeout)))
         (output-limit (or output-limit (slot-value client 'libtmux::output-limit))))
    (check-limits timeout output-limit)
    (values timeout output-limit)))

(defun step-limits (token deadline output-limit)
  "Return a function that gives a step's options, with the time left until DEADLINE."
  (lambda ()
    (list :cancel-token token :timeout (max 0 (- deadline (monotonic-seconds)))
          :output-limit output-limit)))

(defun preflight-failed-p (condition)
  (let ((outcome (libtmux:error-outcome condition)))
    (and outcome (eq :preflight-failed (libtmux:outcome-reason outcome)))))

(defun step-repeatable-p (condition)
  "True when CONDITION kept a step from an answer and the step can run again.
That is a listing or reply that is not whole, rows that changed while tmux
listed them, or a check that tmux did not finish."
  (typecase condition
    (program-reply-cut t)
    ((or libtmux:decoding-error libtmux:incomplete-snapshot libtmux:outcome-unknown)
     (preflight-failed-p condition))
    (libtmux:stale-target
     (let ((outcome (libtmux:error-outcome condition)))
       (and outcome (eq :server-unchecked (libtmux:outcome-reason outcome)))))))

(defun call-repeating-steps (client pause deadline function)
  "Call FUNCTION again while STEP-REPEATABLE-P is true of its failure; return its values.
From 3.7 tmux stops writing a reply after 100 milliseconds, which a loaded
machine reaches often. PAUSE is CALL-WITH-PAUSE's. At DEADLINE this signals
DEADLINE-EXCEEDED with the last such failure as cause."
  (let ((unanswered nil))
    (flet ((give-up (condition)
             (error 'libtmux:deadline-exceeded
                    :client client :cause unanswered :outcome (libtmux:error-outcome condition)
                    :message (format nil "Tmux did not answer a step by the deadline: ~A"
                                     unanswered))))
      (loop for interval = 1/50 then (min 1/4 (* 2 interval))
            do (handler-case (return (funcall function))
                 (libtmux:libtmux-error (condition)
                   (cond ((step-repeatable-p condition) (setf unanswered condition))
                         ((and unanswered (typep condition 'libtmux:deadline-exceeded)
                               (preflight-failed-p condition))
                          (give-up condition))
                         (t (error condition)))))
               (let ((remaining (- deadline (monotonic-seconds))))
                 (unless (plusp remaining) (give-up unanswered))
                 (when (funcall pause (min interval remaining))
                   (error 'libtmux:command-cancelled
                          :client client :cause unanswered
                          :outcome (libtmux:error-outcome unanswered)
                          :message "The operation was cancelled")))))))

(defun check-program-daemon (program witness)
  "Signal unless WITNESS is the daemon that created PROGRAM's pane.
Every daemon numbers its panes from zero, so another one can have the same ID."
  (cond ((program-daemon-gone-p program)
         (error 'program-pane-gone :message "The program's daemon has exited"))
        ((not (eql (slot-value program 'daemon-pid) (server-witness-pid witness)))
         (error 'libtmux:stale-target
                :message "The client now reaches another tmux daemon than the program's"))))

(defun option-name-cut-p (outcome)
  "True when tmux refused to set an option because its time was up.
It expands the option's name as well, and then finds an empty one."
  (let ((errors (slot-value outcome 'libtmux::stderr)))
    (some (lambda (message) (search (encode-utf8 (format nil "~A~%" message)) errors))
          '("ambiguous option: " "invalid option: "))))

(defun receipt-cut-p (outcome)
  "True when tmux exited by itself but its receipt for a command is not whole.
It can have run the command, or refused it. Tmux cuts a receipt at its time
limit and exits 0. It can also cut an option's name, which ends the command list.
On a busy machine the library can also fail to read a reply to its end in the
time it allows after the exit."
  (case (libtmux:outcome-reason outcome)
    ((:missing-dispatch-receipt :missing-completion-receipt)
     (or (eql 0 (libtmux:outcome-exit-code outcome)) (option-name-cut-p outcome)))
    (:post-exit-drain (and (libtmux:outcome-exit-code outcome) t))))

(defun perform-uncertain-command (client arguments options)
  "Run ARGUMENTS; return the outcome, also when its receipt is cut."
  (handler-case (apply #'perform-command client nil arguments options)
    (libtmux:outcome-unknown (condition)
      (let ((outcome (libtmux:error-outcome condition)))
        (if (and outcome (receipt-cut-p outcome)) outcome (error condition))))))

(defun perform-for-program (program limits arguments &key preconditions then uncertain)
  "Run ARGUMENTS and the commands in THEN on PROGRAM's daemon, as one command list.
LIMITS is STEP-LIMITS's. The client does not list the server before it. What
other clients open, close or move cannot disturb the step then, and
PRECONDITIONS say what has to hold. Unless UNCERTAIN asks for the outcome, a cut
receipt signals PROGRAM-REPLY-CUT, so ARGUMENTS must do no harm a second time."
  (let* ((client (slot-value program 'client))
         (outer *dispatch-context-check*)
         (*dispatch-context-check*
           (lambda (client witness targets)
             (when outer (funcall outer client witness targets))
             (check-program-daemon program witness)))
         (*dispatch-preconditions*
           (append (coerce *dispatch-preconditions* 'list) preconditions))
         (outcome (perform-uncertain-command client arguments
                                             (list* :then then (funcall limits)))))
    (when (and (receipt-cut-p outcome) (not uncertain))
      (error 'program-reply-cut :client client :outcome outcome
                                :message "Tmux did not finish its receipt for a command"))
    outcome))

(defun program-placeholder-command (program)
  "Return PROGRAM's whole placeholder as tmux prints a pane's start command."
  (format nil "~{~A~^ ~}"
          (loop for word in (append *program-placeholder* (list (slot-value program 'mark)))
                collect (if (find #\Space word) (format nil "\"~A\"" word) word))))

(defun program-placeholder-expression (program)
  "Return the tmux format that is true in a pane that runs PROGRAM's placeholder."
  (format-equal "pane_start_command" (program-placeholder-command program)))

(defun find-program-pane (program limits)
  "Learn the ID of the pane PROGRAM's start created, when no reply named it.
Return true, or NIL when that pane is gone. Only its whole start command, which
ends in the owner's mark, identifies it: a hook can put the session's name in
the command of a pane of its own. A session that is still there without that
pane holds what other actors started, a respawn of the pane included."
  (let ((rows nil))
    (map-program-rows
     (lambda (row end)
       (declare (ignore end))
       (unless (and (= 3 (length row)) (subsetp (rest row) '("0" "1") :test #'string=))
         (error 'program-reply-cut :message "Tmux did not finish its list of panes"))
       (push row rows))
     program
     (slot-value (perform-for-program
                  program limits
                  (list "list-panes" "-a" "-F"
                        (program-reply-format
                         program
                         (format nil "#{pane_id}|#{?~A,1,0}|#{?~A,1,0}"
                                 (program-placeholder-expression program)
                                 (format-equal "session_name" (slot-value program 'name))))))
                 'libtmux::stdout))
    (let ((ids (remove-duplicates (loop for (id own) in rows
                                        when (string= own "1") collect id)
                                  :test #'string=)))
      (when (rest ids)
        (error 'libtmux:stale-target
               :message "More than one pane holds the placeholder of the program's start"))
      (when (and (null ids) (find "1" rows :key #'third :test #'string=))
        (error 'libtmux:program-replaced
               :program program :client (slot-value program 'client)
               :message "The session of the program's start no longer holds its placeholder"))
      (and ids (setf (slot-value program 'id) (first ids)) t))))

(defun program-read-deadline (program)
  "Return the deadline of one read during a wait: the client's own timeout.
A wait's deadline and token act between reads. A read that is stopped can cost the
client its daemon witness, and with it every capture the client has handed out."
  (+ (monotonic-seconds) (slot-value (slot-value program 'client) 'libtmux::timeout)))

(defun program-reaped-p (program)
  "True once tmux has collected the exit of the process the start created."
  (call-with-program-lock
   program
   (lambda ()
     (let ((fd (slot-value program 'process)))
       (not (and fd (process-descriptor-current-p fd)))))))

(defun program-owned-expression (program reaped)
  "Return the tmux format that is true while PROGRAM's pane is still its own.
Until the program's process is known, that is a pane with the placeholder.
A respawn with another command changes what the start recorded. Through tmux 3.7
a pane also prints the ID of the process it last started. From 3.8 it prints
none once its terminal is closed, whoever ran there; a respawn then shows by the
mark it left, and from 3.8a a pane emptied by respawn-pane -E names no terminal.
Tmux records an exit on the pane as it collects the process, so the pane has one
exactly when REAPED says the process has gone, and keeps the one that was read."
  (let ((pid (slot-value program 'pid)) (marked (slot-value program 'marked))
        (ended (third (slot-value program 'exit))))
    (format-conjunction
     (append
      (when marked (list (format nil "#{==:#{~A},}" *program-respawn-mark*)))
      (if (null pid)
          (list (program-placeholder-expression program))
          (list (format-equal *program-start-record* (program-start-record program pid))
                "#{!=:#{pane_tty},}"
                (if marked
                    (format nil "#{||:~A,#{==:#{pane_pid},}}" (format-equal "pane_pid" pid))
                    (format-equal "pane_pid" pid))
                (if ended
                    (format nil "#{==:#{pane_dead_status}|#{pane_dead_signal},~A}" ended)
                    (format nil "#{~:[==~;!=~]:#{pane_dead_status}#{pane_dead_signal},}"
                            reaped))))))))

(defun call-with-owned-pane (program function)
  "Call FUNCTION with a format that tells whether the pane is PROGRAM's own.
It returns NIL when the format was false, and so does this. That is another
actor's pane, unless tmux collected the program's process after the format was
made: then ask again."
  (let ((reaped (program-reaped-p program)))
    (or (funcall function (program-owned-expression program reaped))
        (and (not reaped) (program-reaped-p program)
             (funcall function (program-owned-expression program t))))))

(defun call-with-program-daemon (program function)
  "Call FUNCTION, which reads PROGRAM's pane; return its values.
A daemon that exited took the pane along, however the read then failed, so that
signals STALE-TARGET like any other pane that is gone."
  (handler-case (funcall function)
    (libtmux:command-failed (condition)
      (if (and (not (typep condition '(or libtmux:command-cancelled
                                       libtmux:deadline-exceeded
                                       libtmux:output-limit-exceeded)))
               (program-daemon-gone-p program 1/2))
          (error 'libtmux:stale-target
                 :client (slot-value program 'client) :cause condition
                 :outcome (libtmux:error-outcome condition)
                 :message "The program's daemon has exited")
          (error condition)))))

(defun read-program-fields (program limits format)
  "Return the fields that FORMAT, a row with bars between them, has in PROGRAM's pane.
Signals PROGRAM-PANE-GONE when tmux says that there is no such pane. A check
that tmux did not finish expands to nothing and says neither. DISPLAY-MESSAGE
takes a percent sign for a time, so FORMAT cannot hold the pane's ID."
  (let* ((id (slot-value program 'id))
         (fields (first-program-row
                  program
                  (perform-for-program
                   program limits
                   (list "if-shell" "-F" "-t" id
                         (format nil "#{?~A,,1}" (format-equal "pane_id" id))
                         (tmux-command-text
                          (receipt-command (program-reply-format program "gone")))
                         (tmux-command-text
                          (list "display-message" "-p" "-t" id
                                (program-reply-format program format))))))))
    (when (equal fields '("gone"))
      (error 'program-pane-gone :client (slot-value program 'client)
                                :message "The program's pane is gone"))
    (or fields
        (error 'program-reply-cut :client (slot-value program 'client)
                                  :message "Tmux did not finish a row of the program's pane"))))

(defun program-status (program limits)
  "Read the status row of PROGRAM's own pane; return PARSE-PROGRAM-STATUS's values.
Signals PROGRAM-PANE-GONE or PROGRAM-REPLACED when there is no such pane. A pane
once found to be another process's stays that: what ran there first can end, and
then look like the program."
  (flet ((read-row (owned)
           (let ((row (multiple-value-list
                       (parse-program-status
                        (read-program-fields
                         program limits
                         (format nil "~A|#{?~A,1,0}" *program-status-format* owned))))))
             (and (sixth row) (not (slot-value program 'replaced)) row))))
    (values-list
     (or (call-with-program-daemon
          program (lambda () (call-with-owned-pane program #'read-row)))
         (progn
           (setf (slot-value program 'replaced) t)
           (error 'libtmux:program-replaced
                  :program program :client (slot-value program 'client)
                  :message (format nil "The program's pane ~A now holds a process its start ~
                                        did not create" (slot-value program 'id))))))))

(defun program-pane-precondition (id owned)
  "Return a dispatch precondition: pane ID exists and OWNED is true in it."
  (list id (format-conjunction (list (format-equal "pane_id" id) owned))))

(defun perform-on-program-pane (program limits arguments &optional then)
  "Run ARGUMENTS and THEN, which name PROGRAM's pane by its ID, while it is its own.
Tmux checks the pane together with the command, so nothing fits between them. It
refuses as well when it could not finish the check in time. PROGRAM-STATUS tells
the two apart: it signals itself when the pane is gone or another process's."
  (or (and (not (slot-value program 'replaced))
           (call-with-owned-pane
            program
            (lambda (owned)
              (handler-case
                  (perform-for-program
                   program limits arguments
                   :preconditions (list (program-pane-precondition (slot-value program 'id)
                                                                   owned))
                   :then then)
                (dispatch-precondition-failed () nil)))))
      (progn
        (program-status program limits)
        (error 'program-reply-cut
               :client (slot-value program 'client)
               :message "Tmux did not finish the check of the program's pane"))))

(defun record-program-cleanup-failure (program condition)
  (call-with-program-lock
   program
   (lambda ()
     (let ((failures (cons condition (slot-value program 'cleanup-failures))))
       (setf (slot-value program 'cleanup-failures)
             (subseq failures 0 (min 16 (length failures))))))))

(defun witness-descriptor (witness)
  "Return a new pidfd for WITNESS's daemon, or NIL when it has already exited.
The witness's own descriptor still reports a live process after the open, so
the PID was not reused."
  (let ((fd (open-process-descriptor (server-witness-pid witness))))
    (cond ((null fd) nil)
          ((poll-owned (list (list :daemon (server-witness-fd witness) :input)) 0)
           (close-descriptor fd)
           nil)
          (t fd))))

(defun process-parent (pid)
  "Return the parent's process ID from /proc, or NIL when PID names no process."
  (handler-case
      (with-open-file (stream (format nil "/proc/~D/stat" pid)
                              :element-type '(unsigned-byte 8) :if-does-not-exist nil)
        (when stream
          (let* ((buffer (make-array 8192 :element-type '(unsigned-byte 8)))
                 (count (read-sequence buffer stream))
                 ;; The command name precedes this and can hold any byte.
                 (end (position 41 buffer :end count :from-end t))
                 (parent (and end
                              (second (remove "" (uiop:split-string
                                                  (strict-text (subseq buffer (1+ end) count))
                                                  :separator '(#\Space #\Newline))
                                              :test #'equal)))))
            (and parent (every #'digit-char-p parent) (parse-integer parent)))))
    ;; The process went after its file was opened. A file that cannot be
    ;; opened for another reason says nothing about the process.
    (stream-error () nil)))

(defun program-process-descriptor (pid daemon)
  "Return a pidfd for the process that tmux daemon DAEMON just started as PID.
NIL when that process is gone, also when its ID already names another process:
that one is not DAEMON's child."
  (let ((fd (open-process-descriptor pid)) (owned nil))
    (when fd
      (unwind-protect (when (eql daemon (process-parent pid))
                        (setf owned fd))
        (unless owned (close-descriptor fd))))))

(defun program-daemon-gone-p (program &optional (seconds 0))
  "True once the daemon that held PROGRAM's pane has exited, taking it along.
Waits up to SECONDS for that exit."
  (call-with-program-lock
   program
   (lambda ()
     (let ((fd (slot-value program 'daemon)))
       (and fd (poll-owned (list (list :daemon fd :input)) seconds) t)))))

(defun retire-program (program state)
  (call-with-program-lock
   program
   (lambda ()
     (dolist (slot '(daemon process))
       (let ((fd (shiftf (slot-value program slot) nil)))
         (when fd (close-descriptor fd))))
     (when state (setf (slot-value program 'state) state)))))

(defun adopt-program-process (program pid)
  "Make PID, which tmux recorded as it started the process, PROGRAM's own."
  (setf (slot-value program 'pid) pid
        (slot-value program 'process)
        (program-process-descriptor pid (slot-value program 'daemon-pid))))

(defun remove-program-pane (program deadline output-limit)
  "Remove PROGRAM's pane and nothing else; return once it is gone.
A hook of the user's can hold up the client long after tmux removed the pane. So
each attempt gets half of the time that is left, at first a second of it, and the
next one sees what became of the pane."
  (let ((limits (step-limits nil deadline output-limit)) (patience 1))
    (flet ((attempt-limits ()
             (list :timeout (min patience (max 0 (/ (- deadline (monotonic-seconds)) 2)))
                   :output-limit output-limit)))
      (call-with-pause
       nil
       (lambda (pause)
         (handler-case
             (call-repeating-steps
              (slot-value program 'client) pause deadline
              (lambda ()
                (when (or (slot-value program 'id) (find-program-pane program limits))
                  ;; A start that ended early may not have learned its process.
                  (unless (slot-value program 'pid)
                    (let ((pid (read-spawned-process program limits)))
                      (when pid (adopt-program-process program pid))))
                  (handler-case
                      (perform-on-program-pane
                       program #'attempt-limits
                       (list "kill-pane" "-t" (slot-value program 'id)))
                    (libtmux:deadline-exceeded (condition)
                      (setf patience (* 2 patience))
                      (error 'program-reply-cut
                             :client (slot-value program 'client) :cause condition
                             :outcome (libtmux:error-outcome condition)
                             :message "Tmux did not confirm in time that it removed the pane"))))))
           (program-pane-gone () nil)))))))

(defun close-owned-program (program timeout)
  (unless (eq :closed (libtmux:program-state program))
    (multiple-value-bind (timeout output-limit) (program-limits program timeout nil)
      (handler-case
          (remove-program-pane program (+ (monotonic-seconds) timeout) output-limit)
        (error (condition)
          ;; A daemon that exited left nothing to remove.
          (unless (program-daemon-gone-p program)
            (record-program-cleanup-failure program condition)
            (error 'libtmux:program-cleanup-failed
                   :resource program :cause condition :client (slot-value program 'client)
                   :message (format nil "Cannot confirm that the pane started in session ~A ~
                                         is gone: ~A"
                                    (slot-value program 'name) condition)))))
      (retire-program program :closed)))
  (values))

(defun call-with-program-scope (arguments function)
  "Call FUNCTION with a program started from ARGUMENTS and close it on every exit.
CLOSE-PROGRAM retains a failure on the owner. Only a normal exit signals it."
  (let ((failure nil))
    (multiple-value-prog1
        (call-with-owned-resource
         (lambda () (apply #'libtmux:start-program arguments))
         function
         (lambda (program normal)
           (handler-case (libtmux:close-program program)
             (error (condition) (when normal (setf failure condition))))))
      (when failure (error failure)))))

(defun run-owned-program (start function)
  "Call FUNCTION with the program START returns, close it and return the value.
Nothing else holds the owner, so a failure of FUNCTION whose cleanup also fails
is reported through the cleanup condition, which carries both."
  (let* ((owner nil) (primary nil) (cleanup nil)
         (value (call-with-owned-resource
                 start
                 (lambda (program)
                   (handler-case (funcall function program)
                     (error (condition) (setf primary condition) nil)))
                 (lambda (program normal)
                   (declare (ignore normal))
                   (setf owner program)
                   (handler-case (libtmux:close-program program)
                     (error (condition) (setf cleanup condition)))))))
    (cond ((and primary cleanup)
           (error 'libtmux:program-cleanup-failed
                  :resource owner :cause primary :client (slot-value owner 'client)
                  :message (format nil "The run failed and its pane, started in ~
                                        session ~A, may still exist: ~A"
                                   (slot-value owner 'name) primary)))
          ((or primary cleanup) (error (or primary cleanup)))
          (t value))))

(defun program-recorded-pid (program)
  "Return the tmux format for the process ID in the start's record on the pane.
It prints a record without a whole ID as it is."
  (format nil "#{s/^.* ~A[|]([0-9]+)[|]$/\\1/:~A}"
          (slot-value program 'mark) *program-start-record*))

(defun spawn-commands (program id argv cwd environment)
  "Return the command list that starts ARGV in pane ID.
The mark that its first command leaves tells a start whose reply was cut that
the list ran; see READ-SPAWNED-PROCESS. Tmux runs no hook of a user's after a
respawn, so the record that follows it is of this process, and the PID printed
next comes from that. From 3.8 a hook set after the program's own respawn marks
the pane at the next one. Nothing can make up for a record or a hook that tmux
cut, since another actor can then have respawned the pane. So the list itself
writes the record again until it is whole, three times at most, and sets the hook
twice. IF-SHELL keeps a failure of theirs from ending the list."
  (let ((record (tmux-command-text
                 (list "set-option" "-p" "-F" "-t" id *program-start-record*
                       (program-start-record program "#{pane_pid}"))))
        (whole (format nil "#{?#{m:*~A|*|,#{~A}},1,}"
                       (slot-value program 'mark) *program-start-record*))
        (hook (tmux-command-text
               (list "set-hook" "-p" "-t" id "pane-created"
                     (tmux-command-text (list "set-option" "-p" "-t" id
                                              *program-respawn-mark* "1"))))))
    (append (list (list "set-option" "-p" "-t" id *program-start-mark* "1")
                  (append (list "respawn-pane" "-t" id "-k")
                          (creation-options cwd environment argv nil t nil)))
            (loop repeat 3 collect (list "if-shell" "-F" "-t" id whole "" record))
            (list (list "display-message" "-p" "-t" id
                        (program-reply-format program (program-recorded-pid program))))
            (when (slot-value program 'marked)
              (loop repeat 2 collect (list "if-shell" "-F" "-t" id "1" hook))))))

(defun check-spawn-envelope (program witness argv cwd environment)
  "Signal INVALID-ARGUMENT unless the commands that start ARGV fit tmux's limit.
Runs before the session exists, so the widest pane ID stands in for the pane's
own: commands that fit here fit the pane it gets."
  (let* ((id "%4294967295") (commands (spawn-commands program id argv cwd environment)))
    (check-command-envelope
     (guarded-command witness nil (first commands)
                      (concatenate 'string "libtmux-" (random-digits))
                      (append (coerce *dispatch-preconditions* 'list)
                              (list (program-pane-precondition
                                     id (program-owned-expression program t))))
                      (rest commands)))))

(defun environment-path (environment)
  "Return the PATH that ENVIRONMENT, a list or vector of pairs, sets last, or NIL."
  (cdr (find "PATH" (finite-vector environment "Environment")
             :key #'car :test #'string= :from-end t)))

(defun process-id (digits)
  (and (plusp (length digits)) (every #'digit-char-p digits) (parse-integer digits)))

(defun spawn-program (program argv cwd environment limits)
  "Replace the placeholder with ARGV; return the new process's ID, or NIL if unknown.
Tmux records the ID in the command list that starts the process, so the ID is
that process's even when it exits at once or another actor respawns the pane.
Tmux gives the program the PATH of the client that asks for it, above any other."
  (let* ((id (slot-value program 'id))
         (commands (spawn-commands program id argv cwd environment))
         (*command-path* (environment-path environment)))
    (handler-case
        (process-id
         (first (first-program-row
                 program
                 (perform-for-program
                  program limits (first commands) :then (rest commands)
                  :preconditions (list (program-pane-precondition
                                        id (program-owned-expression program t)))
                  :uncertain t))))
      (dispatch-precondition-failed () nil))))

(defun read-spawned-process (program limits)
  "Return the ID of the process the start recorded, or NIL when it ran none yet."
  (let ((fields (read-program-fields
                 program limits
                 (format nil "#{?#{==:#{~A},1},1,0}|~A"
                         *program-start-mark* (program-recorded-pid program)))))
    (cond ((string= (first fields) "0") nil)
          ((and (null (cddr fields)) (process-id (second fields))))
          (t (error 'libtmux:decoding-error
                    :message "Tmux did not record the program's process ID")))))

(defun admit-program (program client witness argv cwd environment)
  "Refuse WITNESS's daemon, or make it PROGRAM's, before anything is created there."
  (check-command-capability client :program-owned (capability-minimum-version :program-owned))
  ;; Tmux 3.8 is the first with a hook that runs for a respawn, and the first
  ;; whose pane can print no process ID.
  (setf (slot-value program 'marked) (version-at-least-p (server-witness-version witness) "3.8"))
  (check-spawn-envelope program witness argv cwd environment)
  ;; A start that asks again can meet another daemon.
  (retire-program program nil)
  (setf (slot-value program 'daemon-pid) (server-witness-pid witness)
        (slot-value program 'daemon) (or (witness-descriptor witness)
                                         (error 'libtmux:stale-target
                                                :message "The daemon has exited"))))

(defun create-program-pane (program creation limits argv cwd environment)
  "Ask for PROGRAM's session with the placeholder and learn its pane's ID from the reply.
Return the outcome. A reply that tmux cut leaves the ID unknown."
  (let* ((outer *dispatch-context-check*)
         (*dispatch-context-check*
           ;; Runs under the client's lease, after preflight accepted the daemon
           ;; and before the dispatch.
           (lambda (client witness targets)
             (when outer (funcall outer client witness targets))
             (admit-program program client witness argv cwd environment)))
         (outcome (perform-uncertain-command (slot-value program 'client) creation
                                             (funcall limits)))
         (id (first (first-program-row program outcome))))
    (when (and id (< 1 (length id)) (char= #\% (char id 0)) (process-id (subseq id 1)))
      (setf (slot-value program 'id) id))
    outcome))

(defun signal-start-failure (program condition)
  "Signal CONDITION, which ended PROGRAM's start after its session could exist.
With the pane removed there is no owner to hand over, so a cancellation or
deadline keeps its own type, and so does an error that the caller's own interrupt
signalled."
  (let ((closed (eq :closed (libtmux:program-state program))))
    (if (and closed
             (typep condition '(or libtmux:command-cancelled libtmux:deadline-exceeded
                                (not libtmux:libtmux-error))))
        (error condition)
        (error 'libtmux:program-start-failed
               :program program :cause condition :client (slot-value program 'client)
               :message (format nil "Cannot start the program~:[; its pane, started in ~
                                     session ~A, may still exist~;~*~]: ~A"
                                closed (slot-value program 'name) condition)))))

(defun start-owned-program (client argv cwd environment width height
                            cancel-token timeout output-limit)
  (setf timeout (or timeout (slot-value client 'libtmux::timeout))
        output-limit (or output-limit (slot-value client 'libtmux::output-limit)))
  (check-limits timeout output-limit)
  ;; Validate every argument before the first effect. The size of the command
  ;; that carries them is checked once the daemon is known, before creation.
  (creation-options cwd environment argv nil t nil)
  (let* ((program (make-instance 'libtmux:program
                                 :client client
                                 :name (concatenate 'string "libtmux-program-" (random-digits))))
         (creation (append (list "new-session" "-d" "-P"
                                 "-F" (program-reply-format program "#{pane_id}")
                                 "-s" (slot-value program 'name))
                           (when width (list "-x" (integer-argument width 1 65535 "Width")))
                           (when height (list "-y" (integer-argument height 1 65535 "Height")))
                           (creation-options cwd nil
                                             (append *program-placeholder*
                                                     (list (slot-value program 'mark)))
                                             nil t nil)))
         (deadline (+ (monotonic-seconds) timeout))
         (limits (step-limits cancel-token deadline output-limit))
         (created nil) (failure nil))
    (labels ((repeating (function)
               (call-with-pause
                cancel-token
                (lambda (pause) (call-repeating-steps client pause deadline function))))
             (create ()
               (loop
                 (let ((outcome (repeating
                                 (lambda ()
                                   (create-program-pane program creation limits
                                                        argv cwd environment)))))
                   (setf created t)
                   (when (or (slot-value program 'id)
                             (repeating (lambda () (find-program-pane program limits))))
                     (return))
                   ;; Without a receipt and a pane, tmux had refused the command.
                   (unless (receipt-cut-p outcome)
                     (error 'program-pane-gone :client client
                                               :message "The program's pane is gone")))))
             (start ()
               (create)
               ;; Retention precedes the program, so no exit can be missed; an
               ;; empty format keeps tmux's notice out of the output.
               (flet ((option (name value)
                        (list "set-option" "-p" "-t" (slot-value program 'id) name value)))
                 (repeating (lambda ()
                              (perform-on-program-pane
                               program limits (option "remain-on-exit" "on")
                               (list (option "remain-on-exit-format" ""))))))
               (adopt-program-process
                program
                (loop thereis (repeating
                               (lambda () (spawn-program program argv cwd environment limits)))
                      thereis (repeating (lambda () (read-spawned-process program limits)))
                      ;; It did not run. That was no cut check if this signals.
                      do (repeating (lambda () (program-status program limits))))))
             (refused-p (condition)
               (and (not created) (typep condition 'libtmux:libtmux-error)
                    (let ((outcome (libtmux:error-outcome condition)))
                      (or (null outcome)
                          (eq :not-dispatched (libtmux:outcome-status outcome)))))))
      (call-with-owned-resource
       (constantly program)
       (lambda (program)
         (declare (ignore program))
         (handler-case (start) (error (condition) (setf failure condition))))
       (lambda (program normal)
         (cond ((or (null (slot-value program 'daemon-pid))
                    (and failure (refused-p failure)))
                ;; A refusal before dispatch created nothing to own.
                (retire-program program :closed))
               ((or failure (not normal))
                (handler-case (close-owned-program program nil) (error () nil))))))
      (cond ((null failure) program)
            ((refused-p failure) (error failure))
            (t (signal-start-failure program failure))))))

(defun call-with-pause (token function)
  "Call FUNCTION with a pause of SECONDS that returns true once TOKEN is cancelled."
  (if (null token)
      (funcall function (lambda (seconds) (poll-owned nil seconds) nil))
      (let ((wake (cancellation-event-open)) (registered nil))
        (when (minusp wake)
          (error 'libtmux:command-failed
                 :message "Cannot allocate the wait's cancellation descriptor"))
        (unwind-protect
             (progn
               (setf registered (register-token token wake))
               (funcall function
                        (lambda (seconds)
                          (or (not registered)
                              (and (poll-owned (list (list :cancel wake :input)) seconds) t)
                              (libtmux:cancelled-p token)))))
          (if registered (retire-token token wake) (close-descriptor wake))))))

(defun signal-wait-cancelled (program)
  (error 'libtmux:command-cancelled :client (slot-value program 'client)
                                    :message "The wait for the program was cancelled"))

(defun await-program-exit (program pause deadline output-limit)
  "Read the retained pane until tmux reports how its process ended.
Return that as the exit status, the signal and the text tmux printed for both,
whether tmux has finished with the terminal, and whether a pipe is open. Tmux can
close the terminal before it reaps the process, so a dead pane without a status
or signal is not finished. A status or signal is final even in a pane that is not
dead. Waits between reads grow to one second. DEADLINE and PAUSE's token end the
wait between reads; see PROGRAM-READ-DEADLINE."
  (let ((client (slot-value program 'client)))
    (loop for interval = 1/50 then (min 1 (* 2 interval))
          do (multiple-value-bind (dead status signal piped ended)
                 (call-repeating-steps
                  client pause deadline
                  (lambda ()
                    (program-status program (step-limits nil (program-read-deadline program)
                                                         output-limit))))
               (when (or status signal)
                 (return (values (list status signal ended) dead piped))))
             (let ((remaining (- deadline (monotonic-seconds))))
               (unless (plusp remaining)
                 (error 'libtmux:deadline-exceeded
                        :client client
                        :message "The program had not exited by the wait deadline"))
               (when (funcall pause (min interval remaining))
                 (signal-wait-cancelled program))))))

(defun await-terminal-end (program pause deadline output-limit piped)
  "Return true once tmux has finished with the terminal of PROGRAM, which has exited.
One look finds out whether output was merely left to read, which tmux has done by
then. Otherwise a child of the program holds the terminal, which can last as long
as the child does. But while a pipe of a user's is open, as PIPED says at first,
tmux can still have output for it, and removing the pane would cut that off. Then
this looks again until DEADLINE is near. No look costs the exit, which is known."
  (let ((reserve (min 1 (/ (max 0 (- deadline (monotonic-seconds))) 4))))
    (loop for interval = 1/20 then (min 1 (* 2 interval))
          do (when (funcall pause interval) (signal-wait-cancelled program))
             (multiple-value-bind (dead status signal still-piped)
                 (handler-case
                     (program-status program (step-limits nil (program-read-deadline program)
                                                          output-limit))
                   (libtmux:libtmux-error (condition)
                     (if (step-repeatable-p condition)
                         (values nil nil nil t)
                         (return nil))))
               (declare (ignore status signal))
               (when dead (return t))
               (unless (or piped still-piped) (return nil))
               (setf piped still-piped))
             (unless (< interval (- deadline reserve (monotonic-seconds))) (return nil)))))

(defun capture-program-output (program pause deadline history-lines output-limit)
  "Return the screen and HISTORY-LINES lines above it, and whether there are more.
Tmux tells that and prints the lines in one command list, so they fit together."
  (let ((id (slot-value program 'id)) (client (slot-value program 'client))
        (first (integer-argument (- history-lines) -2147483647 0 "First line"))
        (more (format nil "#{e|>|:#{history_size},~D}" history-lines)))
    (labels ((choose (condition answer &optional otherwise)
               (append (list "if-shell" "-F" "-t" id condition
                             (tmux-command-text
                              (receipt-command (program-reply-format program answer))))
                       (when otherwise (list (tmux-command-text otherwise)))))
             (capture ()
               (let ((outcome
                       (perform-on-program-pane
                        program (step-limits nil (program-read-deadline program) output-limit)
                        (choose (format nil "#{?~A,,1}" more) "0"
                                (choose (format nil "#{?~A,1,}" more) "1"))
                        (list (list "capture-pane" "-p" "-J" "-t" id "-S" first)))))
                 (multiple-value-bind (fields end) (first-program-row program outcome)
                   (unless fields
                     (error 'program-reply-cut
                            :client client :outcome outcome
                            :message "Tmux did not say how long the pane's history is"))
                   (values (subseq (slot-value outcome 'libtmux::stdout) end)
                           (equal fields '("1")))))))
      (call-with-program-daemon
       program (lambda () (call-repeating-steps client pause deadline #'capture))))))

(defun observe-program-pane (program timeout)
  "Return PROGRAM's pane in a capture its client still accepts, from a new one if needed."
  (let ((client (slot-value program 'client)) (pane (slot-value program 'pane)))
    (when (slot-value program 'replaced)
      (program-status program (multiple-value-bind (timeout output-limit)
                                  (program-limits program timeout nil)
                                (step-limits nil (+ (monotonic-seconds) timeout) output-limit))))
    (if (or (eq :closed (libtmux:program-state program))
            (and pane (target-context-current-p client pane)))
        pane
        (multiple-value-bind (timeout output-limit) (program-limits program timeout nil)
          (let* ((deadline (+ (monotonic-seconds) timeout))
                 (limits (step-limits nil deadline output-limit)))
            (flet ((observe ()
                     (let* ((start (monotonic-seconds))
                            (snapshot
                              (handler-case
                                  (apply #'libtmux:fetch-snapshot client (funcall limits))
                                ;; Like the listing before a command: nothing was sent.
                                ((or libtmux:decoding-error libtmux:incomplete-snapshot
                                     libtmux:outcome-unknown libtmux:deadline-exceeded)
                                    (condition)
                                  (preflight-failure client '("list-panes") start condition)))))
                       (check-program-daemon program (slot-value client 'libtmux::witness))
                       (or (find (slot-value program 'id) (libtmux:panes snapshot)
                                 :key #'libtmux:id :test #'equal)
                           (error 'program-pane-gone :client client
                                                     :message "The program's pane is gone")))))
              (let ((found (call-with-program-daemon
                            program
                            (lambda ()
                              (call-with-pause
                               nil
                               (lambda (pause)
                                 (call-repeating-steps client pause deadline #'observe)))))))
                (setf (slot-value program 'pane) found))))))))

(defun read-program-result (program pause deadline exit finished history-lines output-limit)
  "Capture the output of a program that ended with EXIT, AWAIT-PROGRAM-EXIT's first value.
FINISHED says whether tmux was done with its terminal. However little time is
left, tmux gets two seconds for a reply it cuts. A failure that leaves no output
to read keeps EXIT in its ERROR-RESULT."
  (flet ((result (output partial)
           (make-instance 'libtmux:program-result
                          :exit-status (first exit) :signal (second exit)
                          :output output :partial partial)))
    (flet ((fail (type condition message)
             (error type :program program :cause condition
                         :result (result (make-array 0 :element-type '(unsigned-byte 8)) t)
                         :client (slot-value program 'client)
                         :outcome (libtmux:error-outcome condition) :message message)))
      (handler-case
          (multiple-value-bind (output more)
              (capture-program-output program pause (max deadline (+ 2 (monotonic-seconds)))
                                      history-lines output-limit)
            (result output (or more (not finished))))
        (libtmux:output-limit-exceeded (condition)
          (fail 'libtmux:program-output-limit-exceeded condition
                (format nil "The program exited, but its output exceeds ~D bytes"
                        output-limit)))
        ((or libtmux:stale-target libtmux:program-replaced) (condition)
          (fail 'libtmux:program-output-unavailable condition
                (format nil "The program exited, but its output is gone: ~A" condition)))
        (libtmux:deadline-exceeded (condition)
          (fail 'libtmux:program-output-unavailable condition
                (format nil "The program exited, but tmux did not give its output in time: ~A"
                        condition)))))))

(defun await-owned-program (program token timeout history-lines output-limit)
  (multiple-value-bind (timeout output-limit) (program-limits program timeout output-limit)
    (integer-argument history-lines 0 2147483647 "History lines")
    (let ((deadline (+ (monotonic-seconds) timeout)))
      (destructuring-bind (state exit result)
          (call-with-program-lock
           program (lambda ()
                     (list (slot-value program 'state) (slot-value program 'exit)
                           (slot-value program 'result))))
        (cond
          (result result)
          ((eq state :closed)
           (invalid-argument "The program is closed and retained no result"))
          (t
           (call-with-pause
            token
            (lambda (pause)
              (when (and token (libtmux:cancelled-p token)) (signal-wait-cancelled program))
              (let ((finished nil) (piped nil))
                ;; Once read, the exit stays known, whatever becomes of the pane.
                (unless exit
                  (multiple-value-setq (exit finished piped)
                    (await-program-exit program pause deadline output-limit))
                  (call-with-program-lock
                   program
                   (lambda ()
                     (setf (slot-value program 'exit) exit)
                     (when (eq :running (slot-value program 'state))
                       (setf (slot-value program 'state) :exited)))))
                (unless finished
                  (setf finished (await-terminal-end program pause deadline output-limit
                                                     piped)))
                (let ((result (read-program-result program pause deadline exit finished
                                                   history-lines output-limit)))
                  (call-with-program-lock
                   program
                   (lambda ()
                     (or (slot-value program 'result)
                         (setf (slot-value program 'result) result))))))))))))))

(defun terminate-owned-program (program signal)
  (let ((number (case signal
                  (:term 15) (:kill 9)
                  (otherwise (invalid-argument "Signal must be :term or :kill")))))
    (call-with-program-lock
     program
     (lambda ()
       (let ((fd (slot-value program 'process)))
         ;; A pidfd polls readable once its process has exited.
         (and fd (null (poll-owned (list (list :process fd :input)) 0))
              (signal-process-group fd number)))))))

(in-package #:libtmux)

(defgeneric error-program (condition)
  (:documentation "Return the program owner a program condition is about. No I/O.
The owner may need CLOSE-PROGRAM even when START-PROGRAM did not return.
See also: PROGRAM-START-FAILED, PROGRAM-CLEANUP-FAILED, PROGRAM-REPLACED,
PROGRAM-OUTPUT-LIMIT-EXCEEDED, PROGRAM-OUTPUT-UNAVAILABLE,
PROGRAM-CLEANUP-FAILURES."))

(defgeneric error-result (condition)
  (:documentation "Return the PROGRAM-RESULT of a program whose output was not read.
RESULT-EXIT-STATUS or RESULT-SIGNAL says how the program ended; the output is
empty. No I/O.
See also: PROGRAM-OUTPUT-LIMIT-EXCEEDED, PROGRAM-OUTPUT-UNAVAILABLE,
RESULT-EXIT-STATUS, RESULT-SIGNAL."))

(define-condition program-start-failed (libtmux-error)
  ((program :initarg :program :reader error-program))
  (:documentation "A program's session was created but the program was not started.
START-PROGRAM tries to remove the new pane before signalling. ERROR-CAUSE keeps
the original failure and ERROR-PROGRAM the owner. Only when tmux did not confirm
that the pane is gone does the message name its session; the owner is then open,
its PROGRAM-CLEANUP-FAILURES say why, and CLOSE-PROGRAM can retry. A refusal
before anything was created signals its own condition instead of this one. So do
a cancellation, a deadline and an error that the caller's own interrupt
signalled, once the pane is gone. A tmux client that did not end in time after
one of those, as when the daemon is stopped, is a failure of its own and signals
this.
See also: ERROR-PROGRAM, ERROR-CAUSE, CLOSE-PROGRAM."))

(define-condition program-cleanup-failed (cleanup-failed)
  ((resource :initarg :resource :reader error-program))
  (:documentation "Tmux did not confirm that an owned program's pane is gone.
The pane may still exist, and a retry is safe. ERROR-PROGRAM keeps the owner,
which stays open, and the message names the session the pane was started in.
Inspect ERROR-CAUSE or PROGRAM-CLEANUP-FAILURES and call CLOSE-PROGRAM again.
See also: ERROR-PROGRAM, PROGRAM-CLEANUP-FAILURES, CLOSE-PROGRAM."))

(define-condition program-output-limit-exceeded (output-limit-exceeded)
  ((program :initarg :program :reader error-program)
   (result :initarg :result :reader error-result))
  (:documentation "An owned program exited, but its output exceeds OUTPUT-LIMIT.
WAIT-PROGRAM and RUN-PROGRAM signal this in place of OUTPUT-LIMIT-EXCEEDED once
the exit is known. ERROR-RESULT keeps the exit status or signal. From
WAIT-PROGRAM the owner stays open, and a wait with fewer HISTORY-LINES or a
larger OUTPUT-LIMIT can still read the output.
See also: ERROR-RESULT, ERROR-PROGRAM, WAIT-PROGRAM, RUN-PROGRAM."))

(define-condition program-output-unavailable (stale-target)
  ((program :initarg :program :reader error-program)
   (result :initarg :result :reader error-result))
  (:documentation "An owned program exited, but WAIT-PROGRAM got no output of it.
Between its read of the exit and its read of the output, the daemon exited or
another actor removed or respawned the pane; or tmux did not give the output in
time. ERROR-RESULT keeps the exit status or signal, and ERROR-CAUSE is the
STALE-TARGET, PROGRAM-REPLACED or DEADLINE-EXCEEDED that says which. Another
WAIT-PROGRAM signals this again with the same exit, except after
DEADLINE-EXCEEDED, when it can still read the output.
See also: ERROR-RESULT, ERROR-PROGRAM, WAIT-PROGRAM, RUN-PROGRAM."))

(define-condition program-replaced (libtmux-error)
  ((program :initarg :program :reader error-program))
  (:documentation "An owned program's pane holds a process its start did not create.
Another actor respawned the pane. WAIT-PROGRAM signals this instead of reporting
that process, and CLOSE-PROGRAM leaves the pane and reports this as the
ERROR-CAUSE of PROGRAM-CLEANUP-FAILED. Once a call has found this, every later
one says it too, and so does PROGRAM-PANE. The message names the pane by its ID:
remove it with KILL-PANE to end that process; CLOSE-PROGRAM then succeeds.
TERMINATE-PROGRAM still reaches the owned program if it outlived its pane.
ERROR-PROGRAM keeps the owner.

A respawn with another command always shows. So does every respawn on tmux 3.7,
which names the process a pane last started. From 3.8 a pane whose terminal is
closed names none, so START-PROGRAM sets a hook on its pane that marks a
respawn. Tmux runs no hook for a respawn that is itself a hook's command, such
as respawn-pane in pane-died, and runs hooks late while one waits for a
foreground run-shell. If such a respawn also keeps the program's command, as
respawn-pane does when it is given none, the second process is taken for the
program in two cases: both have exited before WAIT-PROGRAM has read an exit, so
it returns the second one's; or the program still runs and the second closed
the pane's terminal, so CLOSE-PROGRAM removes the pane. CLOSE-PROGRAM also
removes the pane of a second process that ended just as the program did. On
tmux 3.8, but not from 3.8a, CLOSE-PROGRAM also removes a pane that
respawn-pane -E emptied in one of these ways.
See also: ERROR-PROGRAM, WAIT-PROGRAM, CLOSE-PROGRAM, KILL-PANE."))

(defun program-state (program)
  "Return PROGRAM's last observed lifecycle state without I/O.
:RUNNING means no exit has been observed yet, :EXITED that WAIT-PROGRAM has read
how the program ended, and :CLOSED that the program's pane is gone.
See also: WAIT-PROGRAM, CLOSE-PROGRAM."
  (libtmux.internal::call-with-program-lock
   program (lambda () (slot-value program 'libtmux.internal::state))))

(defun program-pane (program &key timeout)
  "Return the captured pane PROGRAM runs in, for SEND-TEXT, CAPTURE-PANE and others.
The first call captures the server, and so does a later one when the client has
started a new generation and refuses the earlier capture. Any other call
returns the same pane without I/O, so use REFRESH for its current fields.
TIMEOUT, by default the client's, is the deadline for a capture; one that tmux
cut short or that changed meanwhile is taken again until then. Signals
STALE-TARGET when the pane is gone, and PROGRAM-REPLACED when an earlier call
found another process in it; this one does not look for that itself. After
CLOSE-PROGRAM this returns the last capture, or NIL, without I/O.
See also: START-PROGRAM, SEND-TEXT, CAPTURE-PANE, REFRESH."
  (check-type program program)
  (libtmux.internal::observe-program-pane program timeout))

(defun program-cleanup-failures (program)
  "Return a fresh vector of PROGRAM's retained cleanup conditions. No I/O.
Conditions are shared diagnostics, newest first, bounded to sixteen entries.
See also: CLOSE-PROGRAM, PROGRAM-CLEANUP-FAILED, WITH-PROGRAM."
  (libtmux.internal::call-with-program-lock
   program (lambda () (coerce (slot-value program 'libtmux.internal::cleanup-failures)
                              'simple-vector))))

(defun result-exit-status (result)
  "Return the program's exit status, or NIL when a signal ended it. No I/O.
On tmux 3.8 or newer it can be a second process's, when another actor restarted
the same command after the program had exited and tmux left no sign of it; see
PROGRAM-REPLACED.
See also: RESULT-SIGNAL, WAIT-PROGRAM, PROGRAM-REPLACED."
  (slot-value result 'libtmux.internal::exit-status))

(defun result-signal (result)
  "Return the number of the signal that ended the program, or NIL. No I/O.
NIL means the program exited. The value is always an integer: 15 after
TERMINATE-PROGRAM's :TERM and 9 after its :KILL. On tmux 3.8 or newer it can be
a second process's, when another actor restarted the same command after the
program had exited and tmux left no sign of it; see PROGRAM-REPLACED.
See also: RESULT-EXIT-STATUS, TERMINATE-PROGRAM, PROGRAM-REPLACED."
  (slot-value result 'libtmux.internal::signal))

(defun result-output-bytes (result)
  "Return a fresh octet vector of the output tmux rendered. No I/O.
See also: RESULT-OUTPUT, WAIT-PROGRAM."
  (copy-seq (slot-value result 'libtmux.internal::output)))

(defun result-output (result)
  "Return the rendered output as strict UTF-8 text. No I/O.
Rows are separated by newlines and the screen's blank rows are kept. Invalid
UTF-8 signals DECODING-ERROR; use RESULT-OUTPUT-BYTES to keep the bytes.
See also: RESULT-OUTPUT-BYTES, WAIT-PROGRAM."
  (libtmux.internal::strict-text (slot-value result 'libtmux.internal::output)))

(defun result-output-partial-p (result)
  "Return true when RESULT's output is known to lack something or may do so. No I/O.
That is so when tmux had not finished with the program's terminal as the output
was read: a child still held it, or output was left to read. It is so when tmux
held more lines above the screen than WAIT-PROGRAM's HISTORY-LINES. And it is so
in an ERROR-RESULT, whose output was not read. NIL is no promise that nothing is
missing: a program that exits right after writing can lose its last lines, and
tmux drops lines above its history-limit, both without a sign.
See also: RESULT-OUTPUT, WAIT-PROGRAM."
  (slot-value result 'libtmux.internal::partial))

(defun start-program (client argv &key cwd environment width height
                                    cancel-token timeout output-limit)
  "Start ARGV in a new detached session of its own and return its PROGRAM owner.
ARGV is a nonempty list or vector of strings: an executable and its literal
arguments. No shell reads them, so spaces, dollars, semicolons and empty strings
arrive unchanged, and a one-element ARGV runs that executable. CWD is a literal
directory. WIDTH and HEIGHT are the pane's cell dimensions through 65535; omit
them for tmux's default size.

ENVIRONMENT is a list or vector of (name . value) string pairs, which the
program gets on top of the daemon's environment. Tmux sets some names itself,
such as SHELL and TMUX_PANE. The program's PATH is the one in ENVIRONMENT, or
else this Lisp process's and not the daemon's; an executable without a slash is
looked up there.

The session gets a unique name and holds a placeholder until the pane is set to
outlive its process; then the program replaces the placeholder. From tmux 3.8
the pane also gets a pane-created hook of its own, which takes the place of a
global one when that pane is respawned. Nothing else on the daemon is changed.

TIMEOUT is one deadline for these steps, and OUTPUT-LIMIT bounds each step's
I/O. A step names the new pane by its ID and lists nothing else, so whatever
other clients open, close or move does not disturb it. From 3.7 tmux cuts a
reply or a check short after 100 milliseconds; such a step is asked again until
TIMEOUT, and DEADLINE-EXCEEDED then has the last failure as ERROR-CAUSE. ARGV
is started once all the same. Arguments are checked before any effect, and so is
the size of the tmux command that carries ARGV, CWD and ENVIRONMENT: one over
16,000 bytes with its quoting signals INVALID-ARGUMENT and creates nothing.
A program that cannot be executed is a result with an exit status, not an error
here: 127 when a one-element ARGV names no file and 126 when that file cannot
be executed, from the env command that runs it, and 1 from tmux for a longer
ARGV.

Owned programs need tmux 3.7 or newer. An older daemon signals
UNSUPPORTED-CAPABILITY, whose ERROR-FEATURE is :PROGRAM-OWNED, and one below
this library's tmux floor UNSUPPORTED-TMUX; either comes before a session is
created. A failure after the session exists removes its pane, for which the
client's timeout starts anew, and signals PROGRAM-START-FAILED; only when tmux
did not confirm the removal does its message name the session. A cancellation or
a deadline signals COMMAND-CANCELLED or DEADLINE-EXCEEDED itself once the pane
is removed, and an error that the caller's own interrupt signals stays that
error. Leaving the start in any other way, such as by a throw or by ending the
thread, removes the pane first.
See also: WAIT-PROGRAM, TERMINATE-PROGRAM, CLOSE-PROGRAM, WITH-PROGRAM,
RUN-PROGRAM."
  (check-type client client)
  (let ((libtmux.internal::*hooks-tolerated* t))
    (libtmux.internal::start-owned-program
     client argv cwd environment width height cancel-token timeout output-limit)))

(defun wait-program (program &key cancel-token timeout (history-lines 2000) output-limit)
  "Wait until PROGRAM has exited and return its PROGRAM-RESULT.
Reads the exit status or signal that tmux keeps on the retained pane, at
intervals that grow from 20 milliseconds to one second, then captures the final
screen and up to HISTORY-LINES lines above it. OUTPUT-LIMIT bounds each read in
bytes; tmux's own history-limit bounds how many lines exist to read. Output
over that bound signals PROGRAM-OUTPUT-LIMIT-EXCEEDED, whose ERROR-RESULT keeps
the exit status or signal. A program that exits at once is still reported,
because the pane outlives it. So is one whose child still holds the terminal or
writes to it without a pause: the wait looks once more after 50 milliseconds,
and RESULT-OUTPUT-PARTIAL-P is true when tmux had still not finished with the
terminal. While the pane has an open pipe, which another actor's pipe-pane made,
the wait goes on looking until tmux has passed on all output or TIMEOUT is near,
and then returns the exit either way. The end of the output can be missing when
the program exits right after writing; the exit status and signal are exact.

A pane another actor respawned signals PROGRAM-REPLACED, also when both
processes have exited. One respawn escapes that on tmux 3.8 or newer: when
another actor restarted the same command after the program had exited, from a
hook or while a slow hook held up the others, the exit and output returned can
be the second process's. PROGRAM-REPLACED says when.

TIMEOUT, by default the client's 30 seconds or what OPEN-CLIENT was given,
bounds the whole wait. Reaching it signals DEADLINE-EXCEEDED and cancelling
CANCEL-TOKEN, from any thread, signals COMMAND-CANCELLED; either leaves PROGRAM
running and its owner open, so the wait can be repeated. Both act between
reads: a read in progress finishes first, within the client's own timeout, so
ending the wait never costs the client the captures it has handed out. A read
asks tmux for the one pane, in three tmux launches. One that tmux cut short is
repeated until TIMEOUT, and DEADLINE-EXCEEDED then has the last failure as
ERROR-CAUSE. A pane that disappeared or a daemon that exited signals
STALE-TARGET. Once the exit has been read, both are PROGRAM-OUTPUT-UNAVAILABLE,
whose ERROR-RESULT keeps the exit status or signal; tmux gets at least two
seconds for the output then, however little of TIMEOUT is left. The first
completed wait fixes the result; later calls return it without I/O.
See also: RESULT-EXIT-STATUS, RESULT-SIGNAL, RESULT-OUTPUT,
RESULT-OUTPUT-PARTIAL-P, TERMINATE-PROGRAM, PROGRAM-REPLACED."
  (check-type program program)
  (check-type cancel-token (or null cancellation-token))
  (let ((libtmux.internal::*hooks-tolerated* t))
    (libtmux.internal::await-owned-program
     program cancel-token timeout history-lines output-limit)))

(defun terminate-program (program &key (signal :term))
  "Send SIGNAL to PROGRAM's process group; return true when it was sent.
SIGNAL is :TERM or :KILL. Returns NIL without signalling when the program has
already exited or its owner is closed. The signal goes through a process
descriptor the start opened for the process it created, and tmux is not asked.
It therefore reaches a program that closed its terminal, or that outlived a
respawn of its pane, and never a process that reused the ID or replaced the
program. Any thread may call this, also while another waits for PROGRAM. This
does not wait: call WAIT-PROGRAM for the resulting RESULT-SIGNAL. A program can
ignore :TERM, and a descendant that left the process group is not reached.
See also: WAIT-PROGRAM, CLOSE-PROGRAM, RESULT-SIGNAL."
  (check-type program program)
  (libtmux.internal::terminate-owned-program program signal))

(defun close-program (program &key timeout)
  "Remove the pane PROGRAM's start created; return no values.
The pane is found by its tmux ID on the daemon that created it, so moving it to
another window or session, or renaming its session, does not hide it. With the
pane, tmux removes a window that held nothing else, and a session that held
nothing but that window. Every other pane, window and session stays, also one
another actor opened in the session the start created, which then stays too.
A program still running loses its terminal, which hangs up its foreground
process group; one that ignores the hangup can outlive its pane, so use
TERMINATE-PROGRAM first when that matters.

PROGRAM is closed only once its pane is gone: removed here, unknown to the
daemon that created it, or taken along by that daemon's exit. Idempotent after
that. A pane that another actor respawned stays, and the failure's ERROR-CAUSE
is then PROGRAM-REPLACED, which names the one respawn that tmux 3.8 can hide.
TIMEOUT, by default the client's, is one deadline for the removal; a check that
tmux cut short is asked again until then. Failure signals
PROGRAM-CLEANUP-FAILED and keeps the owner open for a retry; the client must
still be open and reach the same daemon. A user's after-kill-pane hook can run
much longer than the removal. This does not wait for it: after one second, and
then after longer ones, it asks tmux whether the pane is gone. An interrupt
that arrives during the close, such as the end of the thread, waits for it.
See also: WITH-PROGRAM, PROGRAM-CLEANUP-FAILURES, TERMINATE-PROGRAM,
PROGRAM-REPLACED."
  (check-type program program)
  (let ((libtmux.internal::*hooks-tolerated* t))
    (libtmux.internal::call-uninterrupted
     (lambda () (libtmux.internal::close-owned-program program timeout)))))

(defun run-program (client argv &key cwd environment width height (history-lines 2000)
                                  cancel-token timeout output-limit)
  "Run ARGV to completion in a session of its own and return its PROGRAM-RESULT.
Combines START-PROGRAM, WAIT-PROGRAM and CLOSE-PROGRAM, whose options these are.
Needs tmux 3.7 or newer; START-PROGRAM refuses an older daemon before a session
is created. TIMEOUT, by default the client's 30 seconds or what OPEN-CLIENT was
given, is one deadline for starting and waiting, so a longer program needs a
larger one; the cleanup that follows has its own bound. A nonzero exit status is
a result. On a deadline, a cancellation or any other failure the pane is
removed, which hangs up a program that is still running, and the failure is
signalled. A throw or the end of the thread removes the pane as well, and one
that arrives during the removal waits for it, at most the client's timeout.
Output that exceeds OUTPUT-LIMIT or is gone is such a failure;
PROGRAM-OUTPUT-LIMIT-EXCEEDED and PROGRAM-OUTPUT-UNAVAILABLE still carry the
exit status in ERROR-RESULT. If tmux does not confirm the removal either,
PROGRAM-CLEANUP-FAILED carries the owner, with the original failure as
ERROR-CAUSE and the cleanup's in PROGRAM-CLEANUP-FAILURES.
On tmux 3.8 or newer the exit and output can be a second process's, when another
actor restarted the same command after the program had exited and tmux left no
sign of it; see PROGRAM-REPLACED.
See also: START-PROGRAM, WITH-PROGRAM, RESULT-EXIT-STATUS, RESULT-OUTPUT,
PROGRAM-REPLACED."
  (check-type client client)
  (let* ((timeout (or timeout (slot-value client 'timeout)))
         (deadline (+ (libtmux.internal::monotonic-seconds) timeout)))
    (libtmux.internal::run-owned-program
     (lambda ()
       (start-program client argv :cwd cwd :environment environment :width width
                                  :height height :cancel-token cancel-token :timeout timeout
                                  :output-limit output-limit))
     (lambda (program)
       (wait-program program :cancel-token cancel-token :history-lines history-lines
                             :timeout (max 0 (- deadline (libtmux.internal::monotonic-seconds)))
                             :output-limit output-limit)))))

(defmacro with-program ((name client argv &rest options) &body body)
  "Bind NAME to a program started from ARGV and close it on every exit.
OPTIONS are START-PROGRAM's keyword options, and its refusal of a daemon older
than tmux 3.7 comes before BODY runs. Body declarations and multiple values are
preserved, and so is the primary nonlocal exit. A cleanup failure after normal
completion signals PROGRAM-CLEANUP-FAILED; during another exit it is retained
in PROGRAM-CLEANUP-FAILURES. An interrupt that arrives during the close, such as
the end of the thread, waits for it, at most the client's timeout.
See also: START-PROGRAM, WAIT-PROGRAM, CLOSE-PROGRAM, RUN-PROGRAM."
  `(libtmux.internal::call-with-program-scope
    (list ,client ,argv ,@options) (lambda (,name) ,@body)))
