(defsystem "libtmux"
  :description "Native Common Lisp tmux library"
  :version "0.1.0"
  :license "MIT"
  :homepage "https://libtmux.org/lisp/"
  :source-control (:git "https://github.com/libtmux/libtmux-lisp.git")
  :depends-on ("uiop")
  :in-order-to ((test-op (test-op "libtmux/tests")
                         (test-op "libtmux/tests/query")))
  :serial t
  :components ((:file "src/package"
                      :description "Public and internal packages; connection, observation and operation contracts.")
               (:file "src/conditions"
                      :description "Typed failure conditions and retained diagnostic readers.")
               (:file "src/transport"
                      :description "Owned command outcomes, cancellation tokens and transport validation.")
               (:file "src/backend-sbcl" :if-feature (:and :sbcl :linux :x86-64)
                      :description "SBCL/Linux synchronization and native operating-system capability checks.")
               (:file "src/process-sbcl" :if-feature (:and :sbcl :linux :x86-64)
                      :description "Bounded subprocess lifecycle, nonblocking pipe service and cleanup ownership.")
               (:file "src/capabilities"
                      :description "The tmux floor and the version-gated feature registry behind capabilities.json.")
               (:file "src/client"
                      :description "Connection scopes, single-operation leases and explicit raw tmux commands.")
               (:file "src/command-policy"
                      :description "Required built-in command meanings and daemon alias validation.")
               (:file "src/registry"
                      :description "Typed captured fields, relationships and wire scalar validation.")
               (:file "src/records"
                      :description "Reversible bounded tmux row framing and strict text decoding.")
               (:file "src/model"
                      :description "Captured CLOS observations, local readers, identity and owned projections.")
               (:file "src/graph"
                      :description "Physical-entity normalization, explicit window links and graph consistency.")
               (:file "src/witness-sbcl" :if-feature (:and :sbcl :linux :x86-64)
                      :description "Server generation authority using socket and Linux process identities.")
               (:file "src/capture"
                      :description "Explicit bounded acquisition and replacement observations.")
               (:file "src/daemon"
                      :description "Owned daemon resources, startup diagnostics and lexical shutdown scopes.")
               (:file "src/daemon-sbcl" :if-feature (:and :sbcl :linux :x86-64)
                      :description "Foreground daemon supervision, event-driven readiness and checked endpoint cleanup.")
               (:file "src/command-encoding"
                      :description "Literal, format, argv and shell-source boundaries for tmux commands.")
               (:file "src/configuration-codec"
                      :description "Private bounded decoding of tmux values, guarded prefixes and environment frames.")
               (:file "src/options-catalog"
                      :description "Generated exact-version tmux option and hook schema facts.")
               (:file "src/configuration-registry"
                      :description "Native option discovery, scope authority and typed value/key normalization.")
               (:file "src/configuration-options"
                      :description "Private typed decoding of known option and hook records across exact tmux schemas.")
               (:file "src/dispatch"
                      :description "Target and private consumer guards, dispatch evidence and independent observation outcomes.")
               (:file "src/configuration-operations"
                      :description "Native configuration printer inspection and typed option, hook and environment mutations.")
               (:file "src/configuration-acquisition"
                      :description "Decoded named configuration reads, explicit inheritance and shared acquisition budgets.")
               (:file "src/operations"
                      :description "Rename, select and terminal capture operations with explicit clients.")
               (:file "src/client-operations"
                      :description "Captured terminal-client targeting, switching and explicit frontend requests.")
               (:file "src/server-operations"
                      :description "Literal message printing, server ACL changes, locks and wait-channel state.")
               (:file "src/key-bindings"
                      :description "Command/key printer inspection and explicit native key-binding source.")
               (:file "src/creation"
                      :description "Detached session/window/pane creation from argv or explicit shell source.")
               (:file "src/process-operations"
                      :description "Explicit pane respawn and daemon-owned shell pipe configuration.")
               (:file "src/terminal-operations"
                      :description "Literal text, key input, prefix, copy mode and history operations.")
               (:file "src/geometry"
                      :description "Bounded pane/window dimensions and tmux layout operations.")
               (:file "src/selection"
                      :description "Contextual next, previous and last window/pane selection.")
               (:file "src/placement"
                      :description "Physical pane placement and contextual window-link operations.")
               (:file "src/buffers"
                      :description "Owned binary buffers, file transfer and explicit pane paste operations.")
               (:file "src/termination"
                      :description "Exact entity deletion and separately proven explicit server termination.")
               (:file "src/program"
                      :description "Owned programs: literal argv, exit status or signal, bounded output and scoped cleanup.")))

(defsystem "libtmux/tests"
  :description "Local semantic tests for libtmux"
  :depends-on ("libtmux" "fiveam")
  :serial t
  :components ((:file "tests/package")
               (:file "tests/resources")
               (:file "tests/records")
               (:file "tests/configuration-codec")
               (:file "tests/configuration-registry")
               (:file "tests/configuration-options")
               (:file "tests/configuration-acquisition")
               (:file "tests/model"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (unless (uiop:symbol-call :libtmux.tests :run-suite :unit)
               (error "libtmux unit tests failed"))))

(defsystem "libtmux/query"
  :description "Validated native queries over captured observations"
  :homepage "https://libtmux.org/lisp/reference/libtmux-query/"
  :depends-on ("libtmux")
  :in-order-to ((test-op (test-op "libtmux/tests/query")))
  :serial t
  :components ((:file "src/query"
                      :description "Owned expressions, relation traversal, eager query sets and strict cardinality.")
               (:file "src/query-source"
                      :description "Private bounded tmux-format inspection without acquisition or row pruning.")))

(defsystem "libtmux/regex"
  :description "Optional CL-PPCRE operators for native captured queries"
  :homepage "https://libtmux.org/lisp/reference/libtmux-query/"
  :depends-on ("libtmux/query" "cl-ppcre")
  :in-order-to ((test-op (test-op "libtmux/tests/regex")))
  :serial t
  :components ((:file "src/regex"
                      :description "Validated CL-PPCRE search and full-match query operators.")))

(defsystem "libtmux/json"
  :description "Optional bounded JSON interchange for native query filters"
  :homepage "https://libtmux.org/lisp/reference/libtmux-json/"
  :depends-on ("libtmux/query" "com.inuoe.jzon")
  :in-order-to ((test-op (test-op "libtmux/tests/json")))
  :serial t
  :components ((:file "src/json"
                      :description "Closed versioned filter documents with bounded event decoding.")))

(defsystem "libtmux/control"
  :description "Persistent native control requests, scoped connections and byte events"
  :homepage "https://libtmux.org/lisp/reference/libtmux-control/"
  :depends-on ("libtmux")
  :in-order-to ((test-op (test-op "libtmux/tests/control")))
  :serial t
  :components ((:file "src/control-codec"
                      :description "Private bounded LF assembly and byte-preserving pane-output decoding.")
               (:file "src/control-peer" :if-feature (:and :sbcl :linux :x86-64)
                      :description "Private persistent control connection, queued requests, bounded events and owned worker cleanup.")
               (:file "src/control-reconnect" :if-feature (:and :sbcl :linux :x86-64)
                      :description "Explicit control cutover, generation renewal and fresh captured observations.")
               (:file "src/control"
                      :description "Public CLOS control resources, cancellation, conditions and lexical cleanup scopes.")))

(defsystem "libtmux/tests/control"
  :description "Local control-output byte-codec tests; no tmux connection"
  :depends-on ("libtmux/tests" "libtmux/control")
  :serial t
  :components ((:file "tests/control-codec")
               (:file "tests/control-state")
               (:file "tests/control"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (unless (uiop:symbol-call :libtmux.tests :run-suite :control)
               (error "libtmux control codec tests failed"))))

(defsystem "libtmux/workspace"
  :description "Owned workspace descriptions, pure plans and explicit application"
  :homepage "https://libtmux.org/lisp/workspace/reference/libtmux-workspace/"
  :depends-on ("libtmux" "com.inuoe.jzon")
  :in-order-to ((test-op (test-op "libtmux/tests/workspace")))
  :serial t
  :components ((:file "src/workspace"
                      :description "Closed workspace data, bounded JSON, pure topology plans and explicit apply.")
               (:file "src/workspace-owned"
                      :description "Private bounded workspace/2 declarations and canonical ownership records.")
               (:file "src/workspace-geometry"
                      :description "Private source-qualified and complete workspace geometry observations.")
               (:file "src/workspace-state"
                      :description "Private explicit owned metadata acquisition and captured mapping validation.")
               (:file "src/workspace-inspection"
                      :description "Private explicit incomplete-workspace inspection with retained read evidence.")
               (:file "src/workspace-plan"
                      :description "Private local owned declaration and observed-drift planning.")
               (:file "src/workspace-writer"
                      :description "Private writer metadata, guarded core operations and retained outcomes.")
               (:file "src/workspace-apply"
                      :description "Private exact-ID application, live predicates, committed records and final publication.")
               (:file "src/workspace-api"
                      :description "Public workspace schema dispatch and native consumer boundary.")))

(defsystem "libtmux/workspace/cli"
  :description "Explicit-endpoint workspace command-line interface"
  :homepage "https://libtmux.org/lisp/workspace/reference/libtmux-workspace-cli/"
  :depends-on ("libtmux/workspace")
  :serial t
  :components ((:file "src/workspace-cli"
                      :description "Validate, preview, apply and inspect workspace documents with retained JSON evidence.")))

(defsystem "libtmux/tests/query"
  :description "Local native-query semantic tests"
  :depends-on ("libtmux/tests" "libtmux/query")
  :serial t
  :components ((:file "tests/query"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (unless (uiop:symbol-call :libtmux.tests :run-suite :query)
               (error "libtmux query tests failed"))))

(defsystem "libtmux/tests/regex"
  :description "Optional CL-PPCRE query semantic tests"
  :depends-on ("libtmux/tests" "libtmux/regex")
  :serial t
  :components ((:file "tests/regex"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (unless (uiop:symbol-call :libtmux.tests :run-suite :regex)
               (error "libtmux regex tests failed"))))

(defsystem "libtmux/tests/json"
  :description "Optional bounded query-interchange semantic tests"
  :depends-on ("libtmux/tests" "libtmux/regex" "libtmux/json")
  :serial t
  :components ((:file "tests/json"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (unless (uiop:symbol-call :libtmux.tests :run-suite :json)
               (error "libtmux JSON tests failed"))))

(defsystem "libtmux/tests/scripts"
  :description "Tests of the support scripts; each script loads here as a library"
  :depends-on ("libtmux/tests" "libtmux/workspace" "cl-ppcre")
  :serial t
  :components ((:file "scripts/support/support")
               (:file "scripts/test-processes/test-processes")
               (:file "scripts/test-processes/tests/test-processes")
               (:file "scripts/check-source/check-source")
               (:file "scripts/check-source/tests/check-source")
               (:file "scripts/api-directory/api-directory")
               (:file "scripts/api-directory/tests/api-directory")
               (:file "scripts/doc-examples/doc-examples")
               (:file "scripts/doc-examples/tests/doc-examples")
               (:file "scripts/check-documentation-artifact/check-documentation-artifact")
               (:file "scripts/check-documentation-artifact/tests/check-documentation-artifact")
               (:file "scripts/options-catalog/options-catalog")
               (:file "scripts/options-catalog/extract-options-catalog")
               (:file "scripts/options-catalog/tests/options-catalog")
               (:file "scripts/benchmark/benchmark")
               (:file "scripts/benchmark/tests/benchmark")
               (:file "scripts/examples/examples")
               (:file "scripts/examples/tests/examples")
               (:file "scripts/package/package")
               (:file "scripts/package/tests/package")
               (:file "scripts/provision-tmux/provision-tmux")
               (:file "scripts/provision-tmux/tests/provision-tmux"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (unless (uiop:symbol-call :libtmux.tests :run-suite :scripts)
               (error "libtmux script tests failed"))))

(defsystem "libtmux/tests/workspace"
  :description "Local workspace validation and planning tests"
  :depends-on ("libtmux/tests" "libtmux/workspace/cli")
  :serial t
  :components ((:file "tests/workspace")
               (:file "tests/workspace-owned")
               (:file "tests/workspace-state")
               (:file "tests/workspace-geometry")
               (:file "tests/workspace-plan")
               (:file "tests/workspace-public")
               (:file "tests/workspace-cli"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (unless (uiop:symbol-call :libtmux.tests :run-suite :workspace)
               (error "libtmux workspace tests failed"))))

(defsystem "libtmux/tests/integration"
  :description "Owned tmux fixtures and external-operation tests"
  :depends-on ("libtmux/tests" "libtmux/workspace/cli" "libtmux/control")
  :serial t
  :components ((:file "tests/fixture")
               (:file "tests/process")
               (:file "tests/daemon")
               (:file "tests/capture")
               (:file "tests/control-peer")
               (:file "tests/operations")
               (:file "tests/configuration-reads")
               (:file "tests/client-operations")
               (:file "tests/server-operations")
               (:file "tests/key-bindings")
               (:file "tests/termination")
               (:file "tests/creation")
               (:file "tests/geometry")
               (:file "tests/placement")
               (:file "tests/buffers")
               (:file "tests/pane-processes")
               (:file "tests/program")
               (:file "tests/program-hooks")
               (:file "tests/workspace-integration")
               (:file "tests/workspace-state-integration")
               (:file "tests/workspace-geometry-integration")
               (:file "tests/workspace-inspection-integration")
               (:file "tests/workspace-writer-integration")
               (:file "tests/workspace-apply-integration")
               (:file "tests/workspace-publication-integration")
               (:file "tests/workspace-apply-race-integration")
               (:file "tests/workspace-public-integration"))
  :perform (test-op (operation component)
             (declare (ignore operation component))
             (dolist (suite '(:transport-integration :integration :control-integration :program-integration :program-actors-integration :program-listings-integration :program-hooks-integration :configuration-integration :workspace-integration :workspace-inspection-integration :workspace-writer-integration :workspace-apply-integration :workspace-publication-integration :workspace-apply-race-integration :workspace-public-integration))
               (unless (uiop:symbol-call :libtmux.tests :run-suite suite)
                 (error "libtmux ~A tests failed" suite)))))
