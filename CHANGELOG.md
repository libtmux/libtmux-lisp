# Changelog

## Unreleased

### Breaking changes

- A command of one word, as in `new-session`, `new-window`, `split-window` and
  `respawn-pane`, now runs through `/usr/bin/env` and no longer through
  `/bin/sh`. The shell dropped environment variables with a name such as `a.b`.
  What tmux shows as the pane's start command changes with it. A word that
  holds an equals sign still takes the shell.

### Fixed

- Run core and owned workspace examples in separate bounded child processes.
  Require both groups for passing source/archive evidence, preserving the
  60-second child cap and descendant cleanup checks. Negative tutorial tests
  require successful supervision of the expected child failure.

- Reject malformed custom-layout headers before dispatch. Named layout calls
  preserve canonical legacy headers and require tmux 3.8+ for JSON layouts;
  tmux still validates checksums and geometry.

- Require tmux 3.8 for persistent control so native notifications remain separate
  from command replies. Reject live 3.7-series daemons even when a client caches
  a newer version; core compatibility remains 3.3a through 3.8.

- Keep failed control cleanup with its own resource rather than closing the
  borrowed core client. Preserve session environment values during attachment
  and verify the observed daemon before reporting a connection ready.

- Preserve dollar-prefixed captured text on tmux 3.4 and control characters on
  tmux 3.4–3.5a. Encode fields before native printing so names retain their
  values and socket witnesses resolve the original endpoint.

- Preserve hash runs before `[` in literal names, paths and pipe commands.
  Tmux keeps those runs during format expansion; doubling them changed stored
  names and could make a requested working directory fall back elsewhere.

- Preserve named and unnamed `break-pane` behavior on tmux 3.7 despite its
  inverted naming branch. Retain partial outcomes when a rename hook fails.

- Report unsupported runtime facilities before resolving the tmux executable.
  Probe failures retain their requirement and cause; script or shim errors
  identify the selected file and the underlying-binary option.

- Preserve partial and uncertain command outcomes in workspace CLI JSON errors,
  including nested causes, failed steps and raw diagnostic bytes.

- Keep a client's captures valid when tmux cuts short the row that names its
  server. Such a reply says nothing about the server, and the operation still
  signals `decoding-error`.

### Changed

- Reduce nonempty capture acquisition from seven tmux launches to five, keeping
  fresh daemon witnesses, per-listing bounds and contradiction retries.

- Start the `tmux` on `PATH` in the shipped examples, which no longer read
  `LIBTMUX_PROGRAM`. The example runner links the tmux it selects into the
  examples' `PATH`, so `LIBTMUX_TEST_TMUX` still chooses the binary under test.

### Added

- Add owned programs. `run-program` starts an executable with literal
  arguments in a detached session of its own and returns its exit status or
  signal with bounded output. `start-program`, `wait-program`,
  `terminate-program`, `close-program` and `with-program` expose the steps.
  Needs tmux 3.7 or newer; an older daemon signals `unsupported-capability`
  before a session is created.

  - Cleanup removes the pane the start created, wherever it was moved, and
    with it only a window or session that held nothing else. An owner is
    closed once that pane is gone.
  - `run-program` and `with-program` remove the pane on every exit. An
    interrupt that arrives during a close waits for it.
  - The owner acts only on the process its start created. A pane another actor
    respawned signals `program-replaced`. On tmux 3.8 or newer, when a hook
    restarts the same command, or another client does while a slow hook holds
    up the others, the second exit can still be taken for the program's.
    Once a call has found a second process, every later one says so.
  - A wait ends with the program, also when a child keeps its terminal open or
    writes to it without a pause. `result-output-partial-p` then says that the
    end of the output may be missing, and also that tmux held more history than
    `:history-lines` asked for. A pane that another client pipes stays until
    tmux has passed on all output, or until the wait's deadline is near.
  - Hooks of the user's that fail or print do not fail a call, and a close does
    not wait for a slow one: it leaves its `tmux` client running until the hook
    ends, at most five minutes. On a tmux older than 3.8, which exits when such a
    hook prints for a client that was killed, every call that ends early does so.
  - A step names one pane and lists no other, so what other clients change does
    not disturb it. One that tmux cut short under load is repeated until the
    call's deadline, and the program is started once. A start that cannot prove
    which pane is its own, or that it removed it, names the session that may
    remain.
  - A `PATH` in `:environment` reaches the program, and an executable without a
    slash is looked up there. Without it both use the Lisp process's `PATH`.
  - `terminate-program` signals through a process descriptor. It takes only
    `:signal`, runs from any thread and reaches a program that closed its
    terminal or outlived its pane.
  - The exit status and signal are exact, and `result-signal` is always a
    number. The end of the output can be missing when a program exits right
    after writing. `program-output-limit-exceeded` and
    `program-output-unavailable` keep the exit in `error-result`.

- Publish `capabilities.json` for the documentation site. `mise run docs`
  generates it from the registry the version checks read, and `mise run check`
  fails when the two differ. It records `program-argv` and `program-owned`;
  the other version-dependent operations are not recorded yet.

- Add a "What is on here" capability directory to the session, window and pane
  reference entries, as the client entry has. Each lists the calls that take
  the type, grouped by task. `mise run check` fails when a directory omits a
  call that takes its class, names an unknown symbol or stops folding into
  rows.

- Add owned workspace/2 construction, bounded file loading, explicit state
  acquisition and local previews. Stable logical IDs map to recorded physical
  entities; legacy workspace/1 keeps its topology-only reuse contract.

- Apply explicit additive, rename and layout reconciliation through guarded
  native operations. Retain per-step outcomes and publication evidence; never
  adopt unowned work, steal busy claims or replay interrupted mutations.

- Inspect stopped work through separate read evidence, including attempts,
  partial records, captured observations and original causes. The CLI exposes
  preview, apply, `--reconcile` and read-only inspection as bounded JSON.

- Ship a complete native workspace program and equivalent JSON declaration,
  with source-derived documentation and extracted API/CLI consumer checks.

- Accept explicit pane shell source, bounded session environment and custom
  tmux layouts in native and JSON workspace declarations. Preserve creation
  outcomes and topology-only reuse.

- Add explicit control reconnection with a new client generation, fresh captured
  observations and a Lisp resource scope. Retain retired results/events and
  refuse stale origins without replaying queued commands.

- Add decoded option, hook and named environment readers with exact live-catalog
  types, presence-aware lookup, sparse arrays and explicit inherited sources.
  Preserve hidden/removal state, shared limits and native failure evidence;
  returned records own their mutable data.

- Add literal user/group server ACL operations and native listing output,
  preserving versioned frontend permission updates and command outcomes.

- Add command/key printer inspection and single-key binding/removal with
  explicit argv versus tmux source, parser effects and future key execution.

- Add literal message printing with explicit tmux format expansion, captured
  target context, preserved printer text and retained command outcomes.

- Add session-wide and server-wide frontend lock requests with retained
  command outcomes and explicit request-versus-frontend completion semantics.

- Add explicit wait-channel signal, wait, lock and unlock requests. Blocking
  operations require tmux 3.8's disconnected-waiter cleanup; locks stay explicit.

- Add captured terminal-client switching, redraw, detach, suspend and lock
  requests with explicit authority, environment policy and retained outcomes.

- Accept function objects and global function names in QuerySet filtering,
  ordering and key selection, resolving each once per operation.
- Add the separately loadable `libtmux/query` system with typed scalar filters,
  bounded owned query data, local predicates, fresh-vector matching, defensive
  inspection and strict cardinality.
- Add registered relationship quantifiers and eager, non-destructive QuerySet
  operations with explicit model metadata and stable private-copy ordering.
- Add separately loadable CL-PPCRE search/full-match operators and bounded Jzon
  filter documents without widening the core/query dependency boundary.
- Add typed option, hook and environment mutations with exact live-catalog
  validation, explicit table scopes and guarded command outcomes.
- Add exact pane, window and session deletion plus separately proven server
  termination with retained dispatch, pidfd and uncertainty evidence.
