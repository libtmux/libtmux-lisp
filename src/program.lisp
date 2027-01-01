(in-package #:libtmux.internal)

(defparameter *program-placeholder* '("/bin/sh" "-c" "read -r _")
  "Holds the new pane open until its options are set and the program replaces it.
The owner's name follows as one more argument, which the shell ignores.")

(defparameter *program-status-format*
  "#{pane_dead}|#{pane_dead_status}|#{pane_dead_signal}")

(defparameter *program-start-record* "@libtmux-program-start"
  "The pane option in which a start records the command and process it created.")

(defparameter *program-respawn-mark* "@libtmux-program-respawned"
  "The pane option that a respawn of an owned pane sets, from tmux 3.8.")

(defclass libtmux:program ()
  ((lock :initform (make-lock "owned program"))
   (client :initarg :client)
   (name :initarg :name)
   (pane :initform nil)
   (daemon :initform nil)
   (daemon-pid :initform nil)
   (marked :initform nil)
   (pid :initform nil)
   (process :initform nil)
   (state :initform :running)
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
   (output :initarg :output))
  (:documentation "How an owned program ended and what its pane showed then.
Exactly one of RESULT-EXIT-STATUS and RESULT-SIGNAL is set; a nonzero status is
a result, not a condition. The output is what tmux rendered: the final screen
and the history lines the wait asked for, with standard output and standard
error merged by the terminal. Text that a user's after-capture-pane hook prints
is part of it. Nothing says whether tmux had dropped older lines. Readers return
owned values without I/O.
On tmux 3.8 or newer all of it can be a second process's when a hook restarted
the same command after the program had exited; see PROGRAM-REPLACED.
See also: LIBTMUX:WAIT-PROGRAM, LIBTMUX:RESULT-EXIT-STATUS,
LIBTMUX:RESULT-SIGNAL, LIBTMUX:RESULT-OUTPUT, LIBTMUX:PROGRAM-REPLACED."))

(defmethod print-object ((program libtmux:program) stream)
  (print-unreadable-object (program stream :type t :identity t)
    (write-string (symbol-name (libtmux:program-state program)) stream)))

(defun call-with-program-lock (program function)
  (call-with-lock (slot-value program 'lock) function))

(defun program-reply-format (program format)
  "Return the tmux format that prints FORMAT as a line READ-PROGRAM-REPLY finds."
  (format nil "~A|~A|" (slot-value program 'name) format))

(defun program-start-record (program pid)
  "Return the tmux format for the record of a pane that runs its command as PID.
The reply format ends it, so a record that tmux cut off is not taken for whole."
  (format nil "#{pane_start_command} ~A" (program-reply-format program pid)))

(defun read-program-reply (program text)
  "Return the fields of the line in TEXT that PROGRAM-REPLY-FORMAT printed, or NIL.
Lines from a user's hook surround it. One that tmux cut off lacks its last bar."
  (let ((prefix (format nil "~A|" (slot-value program 'name))))
    (loop for line in (uiop:split-string text :separator '(#\Newline))
          when (and (uiop:string-prefix-p prefix line) (uiop:string-suffix-p line "|"))
            return (uiop:split-string (subseq line (length prefix) (1- (length line)))
                                      :separator "|"))))

(define-condition program-reply-cut (libtmux:decoding-error) ()
  (:documentation "Tmux did not finish a reply or a check that a step asked for.
Nothing was sent after it."))

(defun parse-program-status (fields)
  "Decode the FIELDS of *PROGRAM-STATUS-FORMAT* and an owned flag as four values.
The signal is its number. Tmux prints a name instead where the platform lists
signal names, and that name is looked up here."
  (unless (and (= 4 (length fields)) (member (fourth fields) '("0" "1") :test #'string=))
    (error 'program-reply-cut :message "Tmux did not print the program's pane status"))
  (flet ((digits (field)
           (and (plusp (length field)) (every #'digit-char-p field) (parse-integer field))))
    (destructuring-bind (dead status signal owned) fields
      (values (string= dead "1") (digits status)
              (and (plusp (length signal))
                   (or (digits signal) (signal-number signal)
                       (error 'libtmux:decoding-error
                              :message (format nil "Tmux reported the unknown signal ~A"
                                               signal))))
              (string= owned "1")))))

(defun program-limits (program timeout output-limit)
  (let* ((client (slot-value program 'client))
         (timeout (or timeout (slot-value client 'libtmux::timeout)))
         (output-limit (or output-limit (slot-value client 'libtmux::output-limit))))
    (check-limits timeout output-limit)
    (values timeout output-limit)))

(defun program-options (token deadline output-limit)
  (list :cancel-token token :timeout (max 0 (- deadline (monotonic-seconds)))
        :output-limit output-limit))

(defun read-cut-p (condition)
  "True when CONDITION is a read that did not decode, with no command sent since.
That is a listing the client takes before a command, a status reply, or a check
of the pane that refused its command."
  (and (typep condition 'libtmux:decoding-error)
       (or (typep condition 'program-reply-cut) (preflight-failed-p condition))))

(defun preflight-failed-p (condition)
  (let ((outcome (libtmux:error-outcome condition)))
    (and outcome (eq :preflight-failed (libtmux:outcome-reason outcome)))))

(defun call-repeating-reads (client pause deadline function)
  "Call FUNCTION again while a read in it does not decode; return its values.
From 3.7 tmux stops writing a reply after 100 milliseconds, which a loaded
machine reaches often. READ-CUT-P is true only when nothing was sent after the
read, so no command that changes something runs twice. PAUSE is CALL-WITH-PAUSE's.
At DEADLINE this signals DEADLINE-EXCEEDED with the last such failure as cause."
  (let ((cut nil))
    (flet ((give-up (condition)
             (error 'libtmux:deadline-exceeded
                    :client client :cause cut :outcome (libtmux:error-outcome condition)
                    :message (format nil "Tmux's listings could not be read by the deadline: ~A"
                                     cut))))
      (loop for interval = 1/50 then (min 1/4 (* 2 interval))
            do (handler-case (return (funcall function))
                 (libtmux:decoding-error (condition)
                   (unless (read-cut-p condition) (error condition))
                   (setf cut condition))
                 (libtmux:deadline-exceeded (condition)
                   (if (and cut (preflight-failed-p condition))
                       (give-up condition)
                       (error condition))))
               (let ((remaining (- deadline (monotonic-seconds))))
                 (unless (plusp remaining) (give-up cut))
                 (when (funcall pause (min interval remaining))
                   (error 'libtmux:command-cancelled
                          :client client :cause cut :outcome (libtmux:error-outcome cut)
                          :message "The operation was cancelled")))))))

(defun refresh-program (program options)
  "Capture the owner's pane again; return NIL when it no longer exists.
Its tmux ID names it in whatever window and session it is now. Until the start
has seen that ID, the owner's unique name in the placeholder's command does. A
row that tmux cut short in its last field lacks that command and still decodes,
so a listing with the owner's session and without its pane signals
PROGRAM-REPLY-CUT. Only the daemon that created the pane can say that it is
gone: a client that now reaches another one signals STALE-TARGET."
  (let* ((client (slot-value program 'client))
         (known (slot-value program 'pane))
         (start (monotonic-seconds))
         (snapshot
           (handler-case (apply #'libtmux:fetch-snapshot client options)
             ;; Like the listing before a command: nothing was sent yet.
             ((or libtmux:decoding-error libtmux:deadline-exceeded) (condition)
               (preflight-failure client '("list-panes") start condition)))))
    (unless (eql (slot-value program 'daemon-pid)
                 (server-witness-pid (slot-value client 'libtmux::witness)))
      (error 'libtmux:stale-target :client client :target known
             :message "The client now reaches another tmux daemon than the program's"))
    (let ((pane (find-if (lambda (pane)
                           (if known
                               (equal (libtmux:id known) (libtmux:id pane))
                               (search (slot-value program 'name)
                                       (libtmux:field-value pane :pane/start-command))))
                         (libtmux:panes snapshot))))
      (when pane
        (call-with-program-lock
         program (lambda () (setf (slot-value program 'pane) pane))))
      (when (and (null pane) (null known)
                 (find (slot-value program 'name) (libtmux:sessions snapshot)
                       :key (lambda (session) (libtmux:field-value session :session/name))
                       :test #'equal))
        (error 'program-reply-cut
               :client client :message "Tmux did not finish the row of the program's pane"))
      (and pane t))))

(defun call-with-current-program (program token deadline output-limit function
                                  &optional (gone #'error))
  "Call FUNCTION with step options; after a stale capture, refresh and repeat.
A client that lost its daemon witness, as after an interrupted read, starts a
new generation and refuses every earlier capture. Tmux also refuses a pane's
command when it could not finish the check of the pane's ID in time. Nothing was
dispatched then. Only a fresh capture without the pane shows that it is gone;
GONE is then called with the STALE-TARGET. The steps themselves end at DEADLINE."
  (flet ((options () (program-options token deadline output-limit)))
    (loop
      (handler-case (return (funcall function (options)))
        (libtmux:stale-target (condition)
          (unless (refresh-program program (options))
            (return (funcall gone condition))))))))

(defun program-read-deadline (program)
  "Return the deadline of one read during a wait: the client's own timeout.
A wait's deadline and token act between reads. A read cut short can cost the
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
A respawn with another command changes what the start recorded. Through tmux 3.7
a pane also prints the ID of the process it last started. From 3.8 it prints
none once its terminal is closed, whoever ran there; a respawn then shows by the
mark it left, and from 3.8a a pane emptied by respawn-pane -E names no terminal.
Tmux records an exit on the pane as it collects the process, so the pane has one
exactly when REAPED says the process has gone."
  (let ((pid (slot-value program 'pid)) (marked (slot-value program 'marked)))
    (format-conjunction
     (append
      ;; A bare constant is not true in a tmux conditional.
      '("1")
      (when marked (list (format nil "#{==:#{~A},}" *program-respawn-mark*)))
      (when pid
        (list (format-equal *program-start-record* (program-start-record program pid))
              "#{!=:#{pane_tty},}"
              (if marked
                  (format nil "#{||:~A,#{==:#{pane_pid},}}" (format-equal "pane_pid" pid))
                  (format-equal "pane_pid" pid))
              (format nil "#{~:[==~;!=~]:#{pane_dead_status}#{pane_dead_signal},}"
                      reaped)))))))

(defun call-with-owned-pane (program function)
  "Call FUNCTION with a format that tells whether the pane is PROGRAM's own.
It returns NIL when the format was false. That is another actor's pane, unless
tmux collected the program's process after the format was made: then ask again."
  (let ((reaped (program-reaped-p program)))
    (or (funcall function (program-owned-expression program reaped))
        (and (not reaped) (program-reaped-p program)
             (funcall function (program-owned-expression program t)))
        (error 'libtmux:program-replaced
               :program program :client (slot-value program 'client)
               :message "The program's pane now holds a process its start did not create"))))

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

(defun program-status (program token deadline output-limit)
  "Read the pane's status row; return dead flag, exit status and signal."
  (call-with-program-daemon
   program
   (lambda ()
     (call-with-current-program
      program token deadline output-limit
      (lambda (options)
        (let ((pane (slot-value program 'pane)))
          (values-list
           (call-with-owned-pane
            program
            (lambda (owned)
              (let ((row (multiple-value-list
                          (parse-program-status
                           (read-program-reply
                            program
                            (apply #'printed-command (slot-value program 'client)
                                   (list "display-message" "-p" "-t"
                                         (physical-target pane :pane)
                                         (program-reply-format
                                          program (format nil "~A|#{?~A,1,0}"
                                                          *program-status-format* owned)))
                                   :targets (list pane) options))))))
                (and (fourth row) row)))))))))))

(defun call-with-program-process (program options function)
  "Call FUNCTION; tmux refuses its one dispatch if the pane holds another process.
The check runs in tmux with the command, so no respawn fits between them. Tmux
refuses as well when it could not finish the check in time. PROGRAM-STATUS, read
with the step's OPTIONS, tells the two apart: it signals PROGRAM-REPLACED itself."
  (handler-case
      (call-with-owned-pane
       program
       (lambda (owned)
         (handler-case
             (let ((*dispatch-preconditions*
                     (append (coerce *dispatch-preconditions* 'list)
                             (list (list (physical-target (slot-value program 'pane) :pane)
                                         owned)))))
               (funcall function))
           (dispatch-precondition-failed () nil))))
    (libtmux:program-replaced ()
      (destructuring-bind (&key cancel-token timeout output-limit) options
        (program-status program cancel-token (+ (monotonic-seconds) timeout) output-limit))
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

(defun close-owned-program (program timeout)
  (unless (eq :closed (libtmux:program-state program))
    (multiple-value-bind (timeout output-limit) (program-limits program timeout nil)
      (let ((client (slot-value program 'client))
            (deadline (+ (monotonic-seconds) timeout)))
        (handler-case
            (unless (program-daemon-gone-p program)
              (flet ((options () (program-options nil deadline output-limit))
                     (remove-pane (options)
                       (call-with-program-process
                        program options
                        (lambda ()
                          (apply #'libtmux:kill-pane client
                                 (slot-value program 'pane) options)))))
                (call-with-pause
                 nil
                 (lambda (pause)
                   (call-repeating-reads
                    client pause deadline
                    (lambda ()
                      (when (or (slot-value program 'pane)
                                (refresh-program program (options)))
                        (call-with-current-program
                         program nil deadline output-limit #'remove-pane
                         (constantly nil)))))))))
          (error (condition)
            ;; A daemon that exited meanwhile left nothing to remove.
            (unless (program-daemon-gone-p program)
              (record-program-cleanup-failure program condition)
              (error 'libtmux:program-cleanup-failed
                     :resource program :cause condition :client client
                     :message (format nil "Cannot remove the pane started in session ~A: ~A"
                                      (slot-value program 'name) condition)))))
        (retire-program program :closed))))
  (values))

(defun call-with-program-scope (program function)
  (let ((normal nil))
    (unwind-protect
         (multiple-value-prog1 (funcall function program) (setf normal t))
      (handler-case (libtmux:close-program program)
        ;; CLOSE-PROGRAM retains the failure on the owner before signalling.
        (error (condition) (when normal (error condition)))))))

(defun run-owned-program (program function)
  "Call FUNCTION with PROGRAM, close it and return FUNCTION's value.
Nothing else holds the owner, so a failure of FUNCTION whose cleanup also fails
is reported through the cleanup condition, which carries both."
  (let ((settled nil))
    (unwind-protect
         (let ((result
                 (handler-case (funcall function program)
                   (error (primary)
                     (setf settled t)
                     (handler-case (libtmux:close-program program)
                       (error ()
                         (error 'libtmux:program-cleanup-failed
                                :resource program :cause primary
                                :client (slot-value program 'client)
                                :message (format nil "The run failed and its pane, started in ~
                                                      session ~A, was not removed: ~A"
                                                 (slot-value program 'name) primary))))
                     (error primary)))))
           (setf settled t)
           (libtmux:close-program program)
           result)
      (unless settled
        (handler-case (libtmux:close-program program) (error () nil))))))

(defun spawn-commands (program target argv cwd environment)
  "Return the command that starts ARGV in pane ID TARGET and those that follow it.
They run in one command list. Tmux runs no hook of a user's after a respawn, so
the record that follows it is of this process; the PID printed next comes from
the record. From 3.8 a hook set after the program's own respawn marks the pane
at the next one."
  (values (append (list "respawn-pane" "-t" target "-k")
                  (creation-options cwd environment argv nil t nil))
          (list* (list "set-option" "-p" "-F" "-t" target *program-start-record*
                       (program-start-record program "#{pane_pid}"))
                 (list "display-message" "-p" "-t" target
                       (format nil "#{s/^.* (~A[|][0-9]+[|])$/\\1/:~A}"
                               (slot-value program 'name) *program-start-record*))
                 (when (slot-value program 'marked)
                   (list (list "set-hook" "-p" "-t" target "pane-created"
                               (tmux-command-text (list "set-option" "-p" "-t" target
                                                        *program-respawn-mark* "1"))))))))

(defun check-spawn-envelope (program witness argv cwd environment)
  "Signal INVALID-ARGUMENT unless the command that starts ARGV fits tmux's limit.
Runs before the session exists, so the widest pane ID stands in for the pane's
own: a command that fits here fits the pane it gets."
  (let* ((target "%4294967295")
         (pane (make-instance 'libtmux:pane :model :pane :identity target)))
    (multiple-value-bind (spawn then) (spawn-commands program target argv cwd environment)
      (check-command-envelope spawn)
      (check-command-envelope
       (guarded-command witness (list pane) spawn (format nil "libtmux-~32,'0X" 0) nil then)))))

(defun spawn-program (program argv cwd environment options)
  "Replace the placeholder with ARGV; return the new process's ID.
Tmux records the ID in the command list that starts the process, so the ID is
that process's even when it exits at once or another actor respawns the pane."
  (let* ((pane (slot-value program 'pane))
         (text (outcome-text
                (multiple-value-bind (spawn then)
                    (spawn-commands program (physical-target pane :pane) argv cwd environment)
                  (apply #'perform-command (slot-value program 'client) (list pane) spawn
                         :then then options))))
         (digits (first (read-program-reply program text))))
    (unless (and (plusp (length digits)) (every #'digit-char-p digits))
      (error 'libtmux:decoding-error :message "Tmux did not print the program's process ID"))
    (parse-integer digits)))

(defun start-owned-program (client argv cwd environment width height
                            cancel-token timeout output-limit)
  (setf timeout (or timeout (slot-value client 'libtmux::timeout))
        output-limit (or output-limit (slot-value client 'libtmux::output-limit)))
  (check-limits timeout output-limit)
  ;; Validate every argument before the first effect. The size of the command
  ;; that carries them is checked once the daemon is known, before creation.
  (creation-options cwd environment argv nil t nil)
  (let* ((program (make-instance
                   'libtmux:program
                   :client client
                   :name (format nil "libtmux-program-~32,'0X"
                                 (random (ash 1 128) (make-random-state t)))))
         (creation (append (list "new-session" "-d" "-P" "-F" "#{pane_id}"
                                 "-s" (slot-value program 'name))
                           (when width (list "-x" (integer-argument width 1 65535 "Width")))
                           (when height (list "-y" (integer-argument height 1 65535 "Height")))
                           (creation-options cwd nil
                                             (append *program-placeholder*
                                                     (list (slot-value program 'name)))
                                             nil t nil)))
         (deadline (+ (monotonic-seconds) timeout))
         (daemon nil))
    (labels ((limits () (program-options cancel-token deadline output-limit))
             (repeating (function)
               (call-with-pause
                cancel-token
                (lambda (pause) (call-repeating-reads client pause deadline function))))
             (in-pane (function)
               ;; A read that was cut can cost the client its captures, so the
               ;; pane may have to be captured again before the next step.
               (repeating
                (lambda ()
                  (call-with-current-program
                   program cancel-token deadline output-limit function))))
             (fail (condition)
               (handler-case (libtmux:close-program program) (error () nil))
               ;; With the pane removed there is no owner to hand over, so
               ;; a cancellation or deadline keeps its own type.
               (when (and (typep condition '(or libtmux:command-cancelled
                                             libtmux:deadline-exceeded))
                          (eq :closed (libtmux:program-state program)))
                 (error condition))
               (error 'libtmux:program-start-failed
                      :program program :cause condition :client client
                      :message (format nil "Cannot start the program~:[; its pane, started in ~
                                            session ~A, was not removed~;~*~]: ~A"
                                       (eq :closed (libtmux:program-state program))
                                       (slot-value program 'name) condition)))
             (dispatched-p (condition)
               (let ((outcome (libtmux:error-outcome condition)))
                 (and outcome (not (eq :not-dispatched (libtmux:outcome-status outcome)))))))
      (let ((settled nil))
        (unwind-protect
             (let ((outcome
                     (handler-case
                         (let* ((outer *dispatch-context-check*)
                                (*dispatch-context-check*
                                  ;; Runs under the client's lease, after preflight
                                  ;; accepted the daemon and before the dispatch.
                                  (lambda (client witness targets)
                                    (when outer (funcall outer client witness targets))
                                    (check-command-capability
                                     client :program-owned
                                     (capability-minimum-version :program-owned))
                                    ;; Tmux 3.8 is the first with a hook that
                                    ;; runs for a respawn, and the first whose
                                    ;; pane can print no process ID.
                                    (setf (slot-value program 'marked)
                                          (version-at-least-p
                                           (server-witness-version witness) "3.8"))
                                    (check-spawn-envelope program witness argv cwd environment)
                                    (setf daemon (server-witness-pid witness)
                                          (slot-value program 'daemon-pid) daemon
                                          (slot-value program 'daemon)
                                          (witness-descriptor witness)))))
                           (repeating
                            (lambda ()
                              (apply #'perform-command client nil creation
                                     :observe (observe-created :pane) (limits)))))
                       (libtmux:libtmux-error (condition)
                         (setf settled t)
                         ;; A refusal before dispatch created nothing to own.
                         (cond ((dispatched-p condition) (fail condition))
                               (t (retire-program program :closed) (error condition)))))))
               (handler-case
                   (let ((pane (or (setf (slot-value program 'pane)
                                         (libtmux:outcome-value outcome))
                                   (and (repeating
                                         (lambda () (refresh-program program (limits))))
                                        (slot-value program 'pane)))))
                     (unless pane
                       (error 'libtmux:stale-target :client client :outcome outcome
                              :message "The program's pane is gone"))
                     ;; Retention precedes the program, so no exit can be missed;
                     ;; an empty format keeps tmux's notice out of the output.
                     (dolist (option '(("remain-on-exit" "on") ("remain-on-exit-format" "")))
                       (in-pane
                        (lambda (options)
                          (let ((pane (slot-value program 'pane)))
                            (apply #'perform-command client (list pane)
                                   (list* "set-option" "-p" "-t" (physical-target pane :pane)
                                          option)
                                   options)))))
                     (let ((pid (in-pane
                                 (lambda (options)
                                   (spawn-program program argv cwd environment options)))))
                       (setf (slot-value program 'pid) pid
                             (slot-value program 'process)
                             (program-process-descriptor pid daemon)))
                     (setf settled t)
                     program)
                 (error (condition) (setf settled t) (fail condition))))
          ;; Any other way out, such as a throw from the creating dispatch,
          ;; can leave the session and the daemon's descriptor behind.
          (unless settled
            (handler-case (libtmux:close-program program) (error () nil))))))))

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

(defun await-program-exit (program token deadline output-limit)
  "Read the retained pane until tmux reports how its process ended.
Tmux can close the terminal before it reaps the process, so a dead pane without
a status or signal is not finished. A status or signal is final even in a pane
that is not dead: output was left to read, or a child still holds the terminal.
Tmux then gets up to a second to draw that output. Waits between reads grow to
one second. DEADLINE and TOKEN end the wait between reads; see
PROGRAM-READ-DEADLINE."
  (let ((client (slot-value program 'client)))
    (labels ((cancelled ()
               (error 'libtmux:command-cancelled :client client
                      :message "The wait for the program was cancelled"))
             (read-status (pause deadline)
               (call-repeating-reads
                client pause deadline
                (lambda ()
                  (program-status program nil (program-read-deadline program)
                                  output-limit))))
             (let-output-drain (pause)
               ;; The exit is known by now, whatever becomes of these reads.
               (let ((end (min deadline (+ (monotonic-seconds) 1))))
                 (when (handler-case
                           (loop until (or (>= (monotonic-seconds) end)
                                           (read-status pause end))
                                 thereis (funcall pause 1/20))
                         (libtmux:command-cancelled () t)
                         (libtmux:libtmux-error () nil))
                   (cancelled)))))
      (call-with-pause
       token
       (lambda (pause)
         (loop for interval = 1/50 then (min 1 (* 2 interval))
               do (when (and token (libtmux:cancelled-p token)) (cancelled))
                  (multiple-value-bind (dead status signal) (read-status pause deadline)
                    (when (or status signal)
                      (unless dead (let-output-drain pause))
                      (return (values status signal))))
                  (let ((remaining (- deadline (monotonic-seconds))))
                    (unless (plusp remaining)
                      (error 'libtmux:deadline-exceeded :client client
                             :message "The program had not exited by the wait deadline"))
                    (when (funcall pause (min interval remaining)) (cancelled)))))))))

(defun capture-program-output (program token deadline history-lines output-limit)
  (flet ((capture ()
           (call-with-current-program
            program nil (program-read-deadline program) output-limit
            (lambda (options)
              (call-with-program-process
               program options
               (lambda ()
                 (apply #'libtmux:capture-pane-bytes
                        (slot-value program 'client) (slot-value program 'pane)
                        :start (- history-lines) :join-lines t options)))))))
    (call-with-program-daemon
     program
     (lambda ()
       (call-with-pause
        token
        (lambda (pause)
          (call-repeating-reads (slot-value program 'client) pause deadline #'capture)))))))

(defun read-program-result (program token deadline exit history-lines output-limit)
  "Capture the output of a program that ended with EXIT, a status and a signal.
A failure that leaves no output to read keeps EXIT in its ERROR-RESULT."
  (flet ((result (output)
           (make-instance 'libtmux:program-result
                          :exit-status (first exit) :signal (second exit) :output output)))
    (flet ((fail (type condition message)
             (error type :program program :cause condition
                         :result (result (make-array 0 :element-type '(unsigned-byte 8)))
                         :client (slot-value program 'client)
                         :outcome (libtmux:error-outcome condition) :message message)))
      (handler-case (result (capture-program-output
                             program token deadline history-lines output-limit))
        (libtmux:output-limit-exceeded (condition)
          (fail 'libtmux:program-output-limit-exceeded condition
                (format nil "The program exited, but its output exceeds ~D bytes"
                        output-limit)))
        ((or libtmux:stale-target libtmux:program-replaced) (condition)
          (fail 'libtmux:program-output-unavailable condition
                (format nil "The program exited, but its output is gone: ~A" condition)))))))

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
           ;; Once read, the exit stays known, whatever becomes of the pane.
           (unless exit
             (setf exit (multiple-value-list
                         (await-program-exit program token deadline output-limit)))
             (call-with-program-lock
              program
              (lambda ()
                (setf (slot-value program 'exit) exit)
                (when (eq :running (slot-value program 'state))
                  (setf (slot-value program 'state) :exited)))))
           (let ((result (read-program-result program token deadline exit history-lines
                                              output-limit)))
             (call-with-program-lock
              program
              (lambda ()
                (or (slot-value program 'result)
                    (setf (slot-value program 'result) result)))))))))))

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
the original failure and ERROR-PROGRAM the owner; a cleanup that also failed is
in PROGRAM-CLEANUP-FAILURES, the message then names the session that remains,
and CLOSE-PROGRAM can retry it. A refusal before
anything was created signals its own condition instead of this one, and so
does a cancellation or deadline whose pane was removed.
See also: ERROR-PROGRAM, ERROR-CAUSE, CLOSE-PROGRAM."))

(define-condition program-cleanup-failed (cleanup-failed)
  ((resource :initarg :resource :reader error-program))
  (:documentation "An owned program's pane could not be removed; retry is safe.
ERROR-PROGRAM keeps the owner, which stays open, and the message names the
session the pane was started in. Inspect ERROR-CAUSE or
PROGRAM-CLEANUP-FAILURES and call CLOSE-PROGRAM again.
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
  (:documentation "An owned program exited, but its output can no longer be read.
Between WAIT-PROGRAM's read of the exit and its read of the output, the daemon
exited or another actor removed or respawned the pane. ERROR-RESULT keeps the
exit status or signal, and ERROR-CAUSE is the STALE-TARGET or PROGRAM-REPLACED
that says which. Another WAIT-PROGRAM signals this again with the same exit.
See also: ERROR-RESULT, ERROR-PROGRAM, WAIT-PROGRAM, RUN-PROGRAM."))

(define-condition program-replaced (libtmux-error)
  ((program :initarg :program :reader error-program))
  (:documentation "An owned program's pane holds a process its start did not create.
Another actor respawned the pane. WAIT-PROGRAM signals this instead of reporting
that process, and CLOSE-PROGRAM leaves the pane and reports this as the
ERROR-CAUSE of PROGRAM-CLEANUP-FAILED. Remove the pane with KILL-PANE to end
that process; CLOSE-PROGRAM then succeeds. TERMINATE-PROGRAM still reaches the
owned program if it outlived its pane. ERROR-PROGRAM keeps the owner.

A respawn with another command always shows. So does every respawn on tmux 3.7,
which names the process a pane last started. From 3.8 a pane whose terminal is
closed names none, so START-PROGRAM sets a hook on its pane that marks a
respawn. Tmux runs no hook for a respawn that is itself a hook's command, such
as respawn-pane in pane-died, and runs hooks late while one waits for a
foreground run-shell. If such a respawn also keeps the program's command, as
respawn-pane does when it is given none, the second process is taken for the
program in two cases: both have exited, so WAIT-PROGRAM returns the second one's
exit; or the program still runs and the pane has no terminal, because the second
closed it or, on tmux 3.8 but not from 3.8a, respawn-pane -E emptied the pane.
See also: ERROR-PROGRAM, WAIT-PROGRAM, CLOSE-PROGRAM, KILL-PANE."))

(defun program-state (program)
  "Return PROGRAM's last observed lifecycle state without I/O.
:RUNNING means no exit has been observed yet, :EXITED that WAIT-PROGRAM has read
how the program ended, and :CLOSED that the program's pane is gone.
See also: WAIT-PROGRAM, CLOSE-PROGRAM."
  (libtmux.internal::call-with-program-lock
   program (lambda () (slot-value program 'libtmux.internal::state))))

(defun program-pane (program)
  "Return the captured pane PROGRAM runs in, or NIL if none was observed. No I/O.
Pass it with the program's client to SEND-TEXT, SEND-KEYS or CAPTURE-PANE while
the program runs. It identifies the pane; its captured fields predate the
program, so use REFRESH for current ones. It is stale after CLOSE-PROGRAM.
See also: START-PROGRAM, SEND-TEXT, CAPTURE-PANE, REFRESH."
  (slot-value program 'libtmux.internal::pane))

(defun program-cleanup-failures (program)
  "Return a fresh vector of PROGRAM's retained cleanup conditions. No I/O.
Conditions are shared diagnostics, newest first, bounded to sixteen entries.
See also: CLOSE-PROGRAM, PROGRAM-CLEANUP-FAILED, WITH-PROGRAM."
  (libtmux.internal::call-with-program-lock
   program (lambda () (coerce (slot-value program 'libtmux.internal::cleanup-failures)
                              'simple-vector))))

(defun result-exit-status (result)
  "Return the program's exit status, or NIL when a signal ended it. No I/O.
On tmux 3.8 or newer it can be a second process's when a hook restarted the same
command after the program had exited; see PROGRAM-REPLACED.
See also: RESULT-SIGNAL, WAIT-PROGRAM, PROGRAM-REPLACED."
  (slot-value result 'libtmux.internal::exit-status))

(defun result-signal (result)
  "Return the number of the signal that ended the program, or NIL. No I/O.
NIL means the program exited. The value is always an integer: 15 after
TERMINATE-PROGRAM's :TERM and 9 after its :KILL. On tmux 3.8 or newer it can
be a second process's when a hook restarted the same command after the program
had exited; see PROGRAM-REPLACED.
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

(defun start-program (client argv &key cwd environment width height
                                    cancel-token timeout output-limit)
  "Start ARGV in a new detached session of its own and return its PROGRAM owner.
ARGV is a nonempty list or vector of strings: an executable and its literal
arguments. No shell reads them, so spaces, dollars, semicolons and empty strings
arrive unchanged, and a one-element ARGV runs that executable. CWD is a literal
directory and ENVIRONMENT a list or vector of (name . value) string pairs for
the program. WIDTH and HEIGHT are the pane's cell dimensions through 65535;
omit them for tmux's default size.

The session gets a unique name and holds a placeholder until the pane is set to
outlive its process; then the program replaces the placeholder. From tmux 3.8
the pane also gets a pane-created hook of its own, which takes the place of a
global one when that pane is respawned. Nothing else on the daemon is changed.

TIMEOUT is one deadline for these steps, and OUTPUT-LIMIT bounds each step's
I/O. Each step first lists the server. From 3.7 tmux cuts a reply short after
100 milliseconds, and a listing that does not decode is read again until
TIMEOUT; DEADLINE-EXCEEDED then has its DECODING-ERROR as ERROR-CAUSE. No step
that changes something is sent twice. Arguments are checked before any effect,
and so is the size of the tmux command that carries ARGV, CWD and ENVIRONMENT:
one over 16,000 bytes with its
quoting signals INVALID-ARGUMENT and creates nothing.
A program that cannot be executed is a result with an exit status, not an error
here: 127 when a one-element ARGV names no file and 126 when that file cannot
be executed, from the env command that runs it, and 1 from tmux for a longer
ARGV.

Owned programs need tmux 3.7 or newer. An older daemon signals
UNSUPPORTED-CAPABILITY, whose ERROR-FEATURE is :PROGRAM-OWNED, and one below
this library's tmux floor UNSUPPORTED-TMUX; either comes before a session is
created. A failure after the session exists removes its pane, for which the
client's timeout starts anew, and signals PROGRAM-START-FAILED. A cancellation
or a deadline then signals COMMAND-CANCELLED or DEADLINE-EXCEEDED itself once
the pane is removed, and PROGRAM-START-FAILED only when that removal failed. Its
message then names the session.
See also: WAIT-PROGRAM, TERMINATE-PROGRAM, CLOSE-PROGRAM, WITH-PROGRAM,
RUN-PROGRAM."
  (check-type client client)
  (let ((libtmux.internal::*hook-failures-accepted* t))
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
because the pane outlives it. So is one whose child still holds the terminal:
the wait gives tmux up to a second to draw the output and then returns. The end
of the output can be missing when the program exits right after writing; the
exit status and signal are exact.

A pane another actor respawned signals PROGRAM-REPLACED, also when both
processes have exited. One respawn escapes that on tmux 3.8 or newer: when a
hook restarted the same command after the program had exited, the exit and
output returned can be the second process's. PROGRAM-REPLACED says when.

TIMEOUT, by default the client's 30 seconds or what OPEN-CLIENT was given,
bounds the whole wait. Reaching it signals DEADLINE-EXCEEDED and cancelling
CANCEL-TOKEN, from any thread, signals COMMAND-CANCELLED; either leaves PROGRAM
running and its owner open, so the wait can be repeated. Both act between
reads: a read in progress finishes first, within the client's own timeout, so
the wait never costs the client the captures it has handed out. Each read
takes a fresh snapshot of the server, six tmux launches with its command. A read
that tmux cut short is repeated until TIMEOUT, and DEADLINE-EXCEEDED then has
its DECODING-ERROR as ERROR-CAUSE; an exit already read is kept for the next
wait. A pane that disappeared or a daemon that exited signals STALE-TARGET; once the
exit has been read, that is PROGRAM-OUTPUT-UNAVAILABLE, a STALE-TARGET whose
ERROR-RESULT keeps the exit status or signal. The first completed wait fixes
the result; later calls return it without I/O.
See also: RESULT-EXIT-STATUS, RESULT-SIGNAL, RESULT-OUTPUT, TERMINATE-PROGRAM,
PROGRAM-REPLACED."
  (check-type program program)
  (check-type cancel-token (or null cancellation-token))
  (let ((libtmux.internal::*hook-failures-accepted* t))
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

PROGRAM is closed only once its pane is gone: removed here, missing from a
fresh capture of its daemon, or taken along by a daemon that exited. Idempotent
after that. A pane that another actor respawned stays, and the failure's
ERROR-CAUSE is then PROGRAM-REPLACED, which names the one respawn that tmux 3.8
can hide. TIMEOUT, by default the client's, is one deadline for the removal. A
listing that tmux cut short is read again until then; the removal is sent once.
Failure signals PROGRAM-CLEANUP-FAILED and keeps the owner open for a retry; the
client must still be open and reach the same daemon.
See also: WITH-PROGRAM, PROGRAM-CLEANUP-FAILURES, TERMINATE-PROGRAM,
PROGRAM-REPLACED."
  (check-type program program)
  (let ((libtmux.internal::*hook-failures-accepted* t))
    (libtmux.internal::close-owned-program program timeout)))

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
signalled. Output that exceeds OUTPUT-LIMIT or is gone is such a failure;
PROGRAM-OUTPUT-LIMIT-EXCEEDED and PROGRAM-OUTPUT-UNAVAILABLE still carry the
exit status in ERROR-RESULT. If that cleanup fails too, PROGRAM-CLEANUP-FAILED
carries the owner, with the original failure as ERROR-CAUSE and the cleanup's
in PROGRAM-CLEANUP-FAILURES.
On tmux 3.8 or newer the exit and output can be a second process's when a hook
restarted the same command after the program had exited; see PROGRAM-REPLACED.
See also: START-PROGRAM, WITH-PROGRAM, RESULT-EXIT-STATUS, RESULT-OUTPUT,
PROGRAM-REPLACED."
  (check-type client client)
  (let* ((timeout (or timeout (slot-value client 'timeout)))
         (deadline (+ (libtmux.internal::monotonic-seconds) timeout)))
    (libtmux.internal::run-owned-program
     (start-program client argv :cwd cwd :environment environment :width width :height height
                                :cancel-token cancel-token :timeout timeout
                                :output-limit output-limit)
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
in PROGRAM-CLEANUP-FAILURES.
See also: START-PROGRAM, WAIT-PROGRAM, CLOSE-PROGRAM, RUN-PROGRAM."
  (let ((owner (gensym "PROGRAM")))
    `(let ((,owner (start-program ,client ,argv ,@options)))
       (libtmux.internal::call-with-program-scope ,owner (lambda (,name) ,@body)))))
