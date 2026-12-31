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
                (:name "respawn-pane") (:name "respawn-window"))))
  "Features whose tmux release this library checks, in manifest order.
The keyword names the feature in a refusal; lowercased, it is the feature's ID
in capabilities.json. tools/documentation.lisp generates that file from here.")

(defun capability-entry (feature)
  (or (find feature *capability-registry* :key (lambda (entry) (getf entry :feature)))
      (invalid-argument "Unknown capability ~S" feature)))

(defun capability-minimum-version (feature)
  "Return the tmux release a refusal of FEATURE compares the live daemon with."
  (getf (capability-entry feature) :minimum-version))
