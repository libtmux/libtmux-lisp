# Source modules

Generated from ASDF component descriptions by `mise run docs`.
These files implement the core `libtmux` system; their internal package is private.

[Public API](api.md) · [Architecture and boundaries](captures.md)

| Source | Responsibility |
| --- | --- |
| [src/package](../src/package.lisp) | Public and internal packages; connection, observation and operation contracts. |
| [src/conditions](../src/conditions.lisp) | Typed failure conditions and retained diagnostic readers. |
| [src/transport](../src/transport.lisp) | Owned command outcomes, cancellation tokens and transport validation. |
| [src/backend-sbcl](../src/backend-sbcl.lisp) | SBCL/Linux synchronization and native operating-system capability checks. |
| [src/process-sbcl](../src/process-sbcl.lisp) | Bounded subprocess lifecycle, nonblocking pipe service and cleanup ownership. |
| [src/capabilities](../src/capabilities.lisp) | The tmux floor and the version-gated feature registry behind capabilities.json. |
| [src/client](../src/client.lisp) | Connection scopes, single-operation leases and explicit raw tmux commands. |
| [src/command-policy](../src/command-policy.lisp) | Required built-in command meanings and daemon alias validation. |
| [src/registry](../src/registry.lisp) | Typed captured fields, relationships and wire scalar validation. |
| [src/records](../src/records.lisp) | Reversible bounded tmux row framing and strict text decoding. |
| [src/model](../src/model.lisp) | Captured CLOS observations, local readers, identity and owned projections. |
| [src/graph](../src/graph.lisp) | Physical-entity normalization, explicit window links and graph consistency. |
| [src/witness-sbcl](../src/witness-sbcl.lisp) | Server generation authority using socket and Linux process identities. |
| [src/capture](../src/capture.lisp) | Explicit bounded acquisition and replacement observations. |
| [src/daemon](../src/daemon.lisp) | Owned daemon resources, startup diagnostics and lexical shutdown scopes. |
| [src/daemon-sbcl](../src/daemon-sbcl.lisp) | Foreground daemon supervision, event-driven readiness and checked endpoint cleanup. |
| [src/command-encoding](../src/command-encoding.lisp) | Literal, format, argv and shell-source boundaries for tmux commands. |
| [src/configuration-codec](../src/configuration-codec.lisp) | Private bounded decoding of tmux values, guarded prefixes and environment frames. |
| [src/options-catalog](../src/options-catalog.lisp) | Generated exact-version tmux option and hook schema facts. |
| [src/configuration-registry](../src/configuration-registry.lisp) | Native option discovery, scope authority and typed value/key normalization. |
| [src/configuration-options](../src/configuration-options.lisp) | Private typed decoding of known option and hook records across exact tmux schemas. |
| [src/dispatch](../src/dispatch.lisp) | Target and private consumer guards, dispatch evidence and independent observation outcomes. |
| [src/configuration-operations](../src/configuration-operations.lisp) | Native configuration printer inspection and typed option, hook and environment mutations. |
| [src/configuration-acquisition](../src/configuration-acquisition.lisp) | Decoded named configuration reads, explicit inheritance and shared acquisition budgets. |
| [src/operations](../src/operations.lisp) | Rename, select and terminal capture operations with explicit clients. |
| [src/client-operations](../src/client-operations.lisp) | Captured terminal-client targeting, switching and explicit frontend requests. |
| [src/server-operations](../src/server-operations.lisp) | Literal message printing, server ACL changes, locks and wait-channel state. |
| [src/key-bindings](../src/key-bindings.lisp) | Command/key printer inspection and explicit native key-binding source. |
| [src/creation](../src/creation.lisp) | Detached session/window/pane creation from argv or explicit shell source. |
| [src/process-operations](../src/process-operations.lisp) | Explicit pane respawn and daemon-owned shell pipe configuration. |
| [src/terminal-operations](../src/terminal-operations.lisp) | Literal text, key input, prefix, copy mode and history operations. |
| [src/geometry](../src/geometry.lisp) | Bounded pane/window dimensions and tmux layout operations. |
| [src/selection](../src/selection.lisp) | Contextual next, previous and last window/pane selection. |
| [src/placement](../src/placement.lisp) | Physical pane placement and contextual window-link operations. |
| [src/buffers](../src/buffers.lisp) | Owned binary buffers, file transfer and explicit pane paste operations. |
| [src/termination](../src/termination.lisp) | Exact entity deletion and separately proven explicit server termination. |
| [src/program](../src/program.lisp) | Owned programs: literal argv, exit status or signal, bounded output and scoped cleanup. |

## Separate systems

| System | Source | Responsibility |
| --- | --- | --- |
| `libtmux/query` | [src/query](../src/query.lisp) | Owned expressions, relation traversal, eager query sets and strict cardinality. |
| `libtmux/query` | [src/query-source](../src/query-source.lisp) | Private bounded tmux-format inspection without acquisition or row pruning. |
| `libtmux/regex` | [src/regex](../src/regex.lisp) | Validated CL-PPCRE search and full-match query operators. |
| `libtmux/json` | [src/json](../src/json.lisp) | Closed versioned filter documents with bounded event decoding. |
| `libtmux/control` | [src/control-codec](../src/control-codec.lisp) | Private bounded LF assembly and byte-preserving pane-output decoding. |
| `libtmux/control` | [src/control-peer](../src/control-peer.lisp) | Private persistent control connection, queued requests, bounded events and owned worker cleanup. |
| `libtmux/control` | [src/control-reconnect](../src/control-reconnect.lisp) | Explicit control cutover, generation renewal and fresh captured observations. |
| `libtmux/control` | [src/control](../src/control.lisp) | Public CLOS control resources, cancellation, conditions and lexical cleanup scopes. |
| `libtmux/workspace` | [src/workspace](../src/workspace.lisp) | Closed workspace data, bounded JSON, pure topology plans and explicit apply. |
| `libtmux/workspace` | [src/workspace-owned](../src/workspace-owned.lisp) | Private bounded workspace/2 declarations and canonical ownership records. |
| `libtmux/workspace` | [src/workspace-geometry](../src/workspace-geometry.lisp) | Private source-qualified and complete workspace geometry observations. |
| `libtmux/workspace` | [src/workspace-state](../src/workspace-state.lisp) | Private explicit owned metadata acquisition and captured mapping validation. |
| `libtmux/workspace` | [src/workspace-inspection](../src/workspace-inspection.lisp) | Private explicit incomplete-workspace inspection with retained read evidence. |
| `libtmux/workspace` | [src/workspace-plan](../src/workspace-plan.lisp) | Private local owned declaration and observed-drift planning. |
| `libtmux/workspace` | [src/workspace-writer](../src/workspace-writer.lisp) | Private writer metadata, guarded core operations and retained outcomes. |
| `libtmux/workspace` | [src/workspace-apply](../src/workspace-apply.lisp) | Private exact-ID application, live predicates, committed records and final publication. |
| `libtmux/workspace` | [src/workspace-api](../src/workspace-api.lisp) | Public workspace schema dispatch and native consumer boundary. |
| `libtmux/workspace/cli` | [src/workspace-cli](../src/workspace-cli.lisp) | Validate, preview, apply and inspect workspace documents with retained JSON evidence. |
