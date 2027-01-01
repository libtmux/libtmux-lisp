(in-package #:libtmux.internal)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

(defun make-lock (name) (sb-thread:make-mutex :name name))
(defun call-with-lock (lock function)
  (sb-thread:with-mutex (lock) (funcall function)))
(defun make-condition-variable () (sb-thread:make-waitqueue))
(defun condition-broadcast (variable) (sb-thread:condition-broadcast variable))
(defun condition-wait (variable lock timeout)
  (let ((notified (sb-thread:condition-wait variable lock :timeout timeout)))
    (unless notified (sb-thread:grab-mutex lock))
    notified))
(defun current-thread () sb-thread:*current-thread*)

(defun call-uninterrupted (function)
  "Call FUNCTION; an interrupt that arrives meanwhile waits until it has returned.
A deadline that the caller set with SB-SYS:WITH-DEADLINE does not reach it."
  (sb-sys:without-interrupts
    (sb-sys:with-deadline (:seconds nil :override t) (funcall function))))

(defun call-with-owned-resource (acquire function release)
  "Call FUNCTION with the value of ACQUIRE and return its values.
Every way out calls RELEASE with that value and whether FUNCTION returned. An
interrupt, such as SB-THREAD:TERMINATE-THREAD, can end FUNCTION, and ACQUIRE
where that uses this function itself. One that arrives between them or during
RELEASE waits until RELEASE has returned, and a deadline of the caller's does not
reach RELEASE."
  (sb-sys:without-interrupts
    (let ((resource (sb-sys:allow-with-interrupts (funcall acquire))) (normal nil))
      (unwind-protect
           (multiple-value-prog1
               (sb-sys:with-local-interrupts (funcall function resource))
             (setf normal t))
        (sb-sys:with-deadline (:seconds nil :override t)
          (funcall release resource normal))))))

(defun decode-utf8 (octets)
  (sb-ext:octets-to-string octets :external-format :utf-8))
(defun encode-utf8 (text)
  (sb-ext:string-to-octets text :external-format :utf-8))

(defun absolute-native-path (text)
  (sb-ext:native-namestring
   (merge-pathnames (sb-ext:parse-native-namestring text) (uiop:getcwd))))

(defun canonical-native-path (text)
  (sb-ext:native-namestring (truename (sb-ext:parse-native-namestring text))))

(sb-alien:define-alien-routine ("pidfd_open" pidfd-open) sb-alien:int
  (pid sb-alien:int) (flags sb-alien:unsigned-int))
(sb-alien:define-alien-routine ("pidfd_send_signal" pidfd-signal) sb-alien:int
  (fd sb-alien:int) (signal sb-alien:int)
  (info sb-alien:system-area-pointer) (flags sb-alien:unsigned-int))
(sb-alien:define-alien-routine ("eventfd" eventfd-open) sb-alien:int
  (initial sb-alien:unsigned-int) (flags sb-alien:int))

(defun open-process-descriptor (pid)
  "Return a pidfd for PID, or NIL when that process no longer exists."
  (let ((fd (pidfd-open pid 0)))
    (cond ((>= fd 0) fd)
          ((= (sb-alien:get-errno) sb-posix:esrch) nil)
          (t (error 'libtmux:command-failed
                    :message "Cannot open a descriptor for the program's process")))))

(defun signal-process-group (fd signal)
  "Send SIGNAL to the process group that pidfd FD leads; NIL when it is gone."
  (cond ((zerop (pidfd-signal fd signal (sb-sys:int-sap 0) 4)) t)
        ((= (sb-alien:get-errno) sb-posix:esrch) nil)
        (t (error 'libtmux:command-failed
                  :message "Cannot signal the program's process group"))))

(defparameter *signal-numbers*
  (loop for name in '("HUP" "INT" "QUIT" "ILL" "TRAP" "ABRT" "BUS" "FPE" "KILL" "USR1"
                      "SEGV" "USR2" "PIPE" "ALRM" "TERM" "CHLD" "CONT" "STOP" "TSTP"
                      "TTIN" "TTOU" "URG" "XCPU" "XFSZ" "VTALRM" "PROF" "WINCH" "IO" "SYS")
        for symbol = (find-symbol (concatenate 'string "SIG" name) "SB-POSIX")
        when (and symbol (boundp symbol)) collect (cons name (symbol-value symbol)))
  "This platform's signal numbers by name, without the SIG prefix.")

(defun signal-number (name)
  "Return the number of the signal called NAME in any case, or NIL."
  (cdr (assoc name *signal-numbers* :test #'string-equal)))

(defun process-descriptor-current-p (fd)
  "True while the process that pidfd FD names has not been reaped."
  (zerop (pidfd-signal fd 0 (sb-sys:int-sap 0) 0)))

(defun cancellation-event-open ()
  (eventfd-open 0 (logior #o2000000 sb-posix:o-nonblock)))

(defun close-descriptor (fd) (sb-posix:close fd))

(defun wake-operation (fd)
  (sb-alien:with-alien ((one sb-alien:unsigned-long-long 1))
    (handler-case
        (sb-posix:write fd (sb-alien:alien-sap (sb-alien:addr one)) 8)
      (sb-posix:syscall-error (condition)
        (unless (= (sb-posix:syscall-errno condition) sb-posix:eagain)
          (error condition))))))

(defun consume-wake (fd)
  "Drain an owned eventfd without dispatching application handlers."
  (sb-alien:with-alien ((value sb-alien:unsigned-long-long 0))
    (handler-case
        (sb-posix:read fd (sb-alien:alien-sap (sb-alien:addr value)) 8)
      (sb-posix:syscall-error (condition)
        (unless (member (sb-posix:syscall-errno condition) (list sb-posix:eagain sb-posix:eintr))
          (error condition))))))

(defun nonblocking (fd)
  (sb-posix:fcntl fd sb-posix:f-setfl
                 (logior (sb-posix:fcntl fd sb-posix:f-getfl)
                         sb-posix:o-nonblock)))

(defun resolve-program (program)
  (unless (and (stringp program) (plusp (length program))
               (not (find #\Null program)))
    (invalid-argument "Program must be a nonempty string without NUL"))
  (let ((candidates
          (if (find #\/ program) (list program)
              (mapcar (lambda (directory)
                        (concatenate 'string (if (equal directory "") "." directory)
                                     "/" program))
                      (uiop:split-string (or (uiop:getenv "PATH") "")
                                         :separator '(#\:))))))
    (or (loop for candidate in candidates
              for path = (ignore-errors (truename candidate))
              when (and path
                        (ignore-errors
                          (and (sb-posix:s-isreg (sb-posix:stat-mode
                                                (sb-posix:stat path)))
                               (zerop (sb-posix:access path sb-posix:x-ok)))))
                return (namestring path))
        (invalid-argument "No executable regular file found for ~S" program))))

(defun native-program (program)
  (let ((path (resolve-program program))
        (header (make-array 20 :element-type '(unsigned-byte 8))))
    (with-open-file (stream path :element-type '(unsigned-byte 8))
      (unless (and (= 20 (read-sequence header stream))
                   (equalp (subseq header 0 6) #(127 69 76 70 2 1))
                   (= (aref header 18) 62) (zerop (aref header 19)))
        (invalid-argument
         "Selected program ~S must be a native x86_64 ELF executable; supply the underlying binary with :PROGRAM instead of a script or shim"
         path)))
    path))

(defvar *command-path* nil
  "The PATH each tmux client gets, or NIL for this process's own.")

(defun process-environment ()
  (append '("LC_ALL=C.UTF-8" "SHLVL=0")
          (when *command-path* (list (concatenate 'string "PATH=" *command-path*)))
          (remove-if
         (lambda (entry)
           (some (lambda (prefix)
                   (and (<= (length prefix) (length entry))
                        (string= prefix entry :end2 (length prefix))))
                 (list* "TMUX=" "TMUX_PANE=" "LC_ALL=" "SHLVL="
                        "BASH_COMPAT=" "BASH_XTRACEFD="
                        (when *command-path* '("PATH=")))))
         (sb-ext:posix-environ))))

(sb-alien:define-alien-type poll-entry
  (sb-alien:struct poll-entry
    (fd sb-alien:int) (events sb-alien:short) (returned sb-alien:short)))
(sb-alien:define-alien-routine ("poll" descriptor-poll) sb-alien:int
  (entries (* poll-entry)) (count sb-alien:unsigned-long) (milliseconds sb-alien:int))

(defun poll-owned (entries seconds)
  "Wait only on the supplied descriptors; never dispatch application FD handlers.
NIL seconds waits for an event indefinitely and requires at least one descriptor."
  (assert (<= (length entries) 6))
  (assert (or seconds entries))
  (sb-alien:with-alien ((native (array poll-entry 6)))
    (loop for (tag fd direction) in entries for i from 0
          do (setf (sb-alien:slot (sb-alien:deref native i) 'fd) fd
                   (sb-alien:slot (sb-alien:deref native i) 'events)
                   (ecase direction (:input 1) (:output 4))
                   (sb-alien:slot (sb-alien:deref native i) 'returned) 0))
    (let ((count (descriptor-poll
                  (sb-alien:cast native (* poll-entry)) (length entries)
                  (if seconds (max 0 (ceiling (* (min seconds (/ 2147483647 1000)) 1000))) -1))))
      (when (minusp count)
        (unless (= (sb-alien:get-errno) sb-posix:eintr)
          (error 'libtmux:command-failed :message "Descriptor poll failed")))
      (loop for entry in entries for i from 0
            unless (zerop (sb-alien:slot (sb-alien:deref native i) 'returned))
              collect (first entry)))))

(defvar *process-platform-ready* nil)

(defun probe-platform-facility (feature message function)
  (handler-case (funcall function)
    (libtmux:unsupported-platform (condition) (error condition))
    (error (cause)
      (error 'libtmux:unsupported-platform :feature feature
             :message message :cause cause))))

(defun ensure-process-platform ()
  (require-process-profile)
  (unless *process-platform-ready*
    (let ((fd (probe-platform-facility
               :pidfd "Linux pidfds and the libc pidfd_open wrapper are required"
               (lambda () (pidfd-open (sb-posix:getpid) 0)))))
      (when (minusp fd)
        (error 'libtmux:unsupported-platform :feature :pidfd
               :message (format nil "Linux pidfd_open failed (errno ~D); check kernel and process permissions"
                                (sb-alien:get-errno))))
      (unwind-protect
           ;; A caller outside a group-leader process gets ESRCH for its own PID.
           ;; Unsupported scope flags are rejected with EINVAL before lookup.
           (unless (or (zerop (probe-platform-facility
                              :pidfd-process-group
                              "The libc pidfd_send_signal wrapper is required"
                              (lambda () (pidfd-signal fd 0 (sb-sys:int-sap 0) 4))))
                       (= (sb-alien:get-errno) sb-posix:esrch))
             (error 'libtmux:unsupported-platform :feature :pidfd-process-group
                    :message (format nil "Linux pidfd process-group signalling (kernel 6.9+) failed (errno ~D)"
                                     (sb-alien:get-errno))))
        (close-descriptor fd)))
    (let ((fd (probe-platform-facility
               :eventfd "Linux eventfd and its libc wrapper are required"
               #'cancellation-event-open)))
      (when (minusp fd)
        (error 'libtmux:unsupported-platform :feature :eventfd
               :message (format nil "Linux eventfd failed (errno ~D); check process permissions and descriptor limits"
                                (sb-alien:get-errno))))
      (close-descriptor fd))
    (probe-platform-facility
     :launcher "The process backend requires a native /bin/bash launcher"
     (lambda () (native-program "/bin/bash")))
    (setf *process-platform-ready* t)))
