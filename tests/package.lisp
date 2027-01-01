(defpackage #:libtmux.tests
  (:use #:cl #:fiveam)
  (:export #:run-suite))

(in-package #:libtmux.tests)

(defun child-command (mode &rest arguments)
  "Return argv that runs tests/child.lisp in MODE on this SBCL runtime and core."
  (list* (uiop:native-namestring sb-ext:*runtime-pathname*) "--core" (uiop:native-namestring sb-ext:*core-pathname*)
         "--script" (uiop:native-namestring
                     (asdf:system-relative-pathname "libtmux" "tests/child.lisp"))
         mode arguments))

(defun test-tmux-program ()
  (let ((value (uiop:getenv "LIBTMUX_TEST_TMUX")))
    (if (and value (some (lambda (char)
                           (not (member char '(#\Space #\Tab #\Newline #\Return #\Vt #\Page))))
                         value))
        value
        "tmux")))

(defun call-with-environment-bindings (bindings function)
  (let ((saved (mapcar (lambda (pair) (cons (car pair) (uiop:getenv (car pair)))) bindings)))
    (unwind-protect
         (progn
           (loop for (name . value) in bindings
                 do (if value (sb-posix:setenv name value 1) (sb-posix:unsetenv name)))
           (funcall function))
      (loop for (name . value) in saved
            do (if value (sb-posix:setenv name value 1) (sb-posix:unsetenv name))))))

(defun public-workspace-function (name)
  (multiple-value-bind (symbol visibility) (find-symbol (string name) :libtmux.workspace)
    (unless (and (eq visibility :external) (fboundp symbol))
      (error "Workspace function is not public and defined: ~A" name))
    (symbol-function symbol)))

(def-suite unit)
(def-suite query)
(def-suite regex)
(def-suite json)
(def-suite scripts :description "Support scripts under scripts/ and tools/.")
(def-suite control)
(def-suite workspace)
(def-suite integration)
(def-suite transport-integration)
(def-suite workspace-integration)
(def-suite workspace-inspection-integration :description "Live incomplete metadata and control-change races require owned tmux fixtures.")
(def-suite workspace-writer-integration :description "Writer claims, immutable records and race outcomes require owned tmux fixtures.")
(def-suite workspace-apply-integration :description "Complete owned application and publication require isolated live tmux fixtures.")
(def-suite workspace-publication-integration :description "Publication failures and changed observations require isolated live tmux fixtures.")
(def-suite workspace-apply-race-integration :description "Application refusal and live dispatch races require owned tmux fixtures.")
(def-suite workspace-public-integration :description "Public owned acquisition, preview and application require isolated live tmux fixtures.")
(def-suite control-integration)
(def-suite program-integration :description "Owned programs require isolated live tmux fixtures.")
(def-suite program-actors-integration :description "Other actors on an owned program's pane require live tmux fixtures.")
(def-suite program-listings-integration :description "Listings that tmux cuts short under an owned program require live tmux fixtures.")
(def-suite program-hooks-integration :description "A user's hooks and pipes beside an owned program require live tmux fixtures.")
(def-suite configuration-integration)

(defun run-suite (name)
  (run! (ecase name
          (:unit 'unit)
          (:query 'query)
          (:regex 'regex)
          (:json 'json)
          (:scripts 'scripts)
          (:control 'control)
          (:transport-integration 'transport-integration)
          (:workspace-integration 'workspace-integration)
          (:workspace-inspection-integration 'workspace-inspection-integration)
          (:workspace-writer-integration 'workspace-writer-integration)
          (:workspace-apply-integration 'workspace-apply-integration)
          (:workspace-publication-integration 'workspace-publication-integration)
          (:workspace-apply-race-integration 'workspace-apply-race-integration)
          (:workspace-public-integration 'workspace-public-integration)
          (:control-integration 'control-integration)
          (:program-integration 'program-integration)
          (:program-actors-integration 'program-actors-integration)
          (:program-listings-integration 'program-listings-integration)
          (:program-hooks-integration 'program-hooks-integration)
          (:configuration-integration 'configuration-integration)
          (:workspace 'workspace)
          (:integration 'integration))))
