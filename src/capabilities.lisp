(in-package #:libtmux.internal)

(defparameter *minimum-tmux-version* "3.3a"
  "The oldest tmux release SUPPORTED-VERSION admits, as a client binary or a daemon.")

(defparameter *capability-registry*
  `((:feature :program-argv :name "Literal program arguments"
     :summary "Start a program in a pane from an executable and literal arguments that no shell reads."
     :minimum-version ,*minimum-tmux-version*
     :apis ("libtmux:new-session" "libtmux:new-window" "libtmux:split-pane"
            "libtmux:respawn-pane" "libtmux:respawn-window")
     :commands ((:name "new-session") (:name "new-window") (:name "split-window")
                (:name "respawn-pane") (:name "respawn-window")))
    (:feature :program-owned :name "Owned programs"
     :summary "Run a program in a pane the call creates, wait for its exit status or signal, read bounded output, terminate it and remove only what the call created."
     :minimum-version "3.7"
     :apis ("libtmux:start-program" "libtmux:wait-program" "libtmux:terminate-program"
            "libtmux:close-program" "libtmux:run-program" "libtmux:with-program")
     :commands ((:name "new-session" :flags ("-d" "-F" "-P" "-s"))
                (:name "set-option" :flags ("-F" "-p"))
                (:name "respawn-pane" :flags ("-k"))
                (:name "set-hook" :flags ("-p"))
                (:name "list-panes" :flags ("-F" "-a"))
                (:name "display-message" :flags ("-p"))
                (:name "capture-pane" :flags ("-J" "-p" "-S"))
                (:name "kill-pane"))))
  "Features whose tmux release this library checks, in manifest order.
The keyword names the feature in a refusal; lowercased, it is the feature's ID
in capabilities.json. tools/documentation.lisp generates that file from here.")

(defun capability-entry (feature)
  (or (find feature *capability-registry* :key (lambda (entry) (getf entry :feature)))
      (invalid-argument "Unknown capability ~S" feature)))

(defun capability-minimum-version (feature)
  "Return the tmux release a refusal of FEATURE compares the live daemon with."
  (getf (capability-entry feature) :minimum-version))
