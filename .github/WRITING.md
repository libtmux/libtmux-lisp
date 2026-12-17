# Writing

This guide governs documentation, user-facing text, comments, and commit
messages alongside the shared organization rules in
[`libtmux/.github/WRITING.md`](https://github.com/libtmux/.github/blob/main/WRITING.md).
See [CONTRIBUTING.md](CONTRIBUTING.md) for setup and verification.

Lead with the conclusion or observable behavior, then give the evidence needed
to assess it. Use active voice, concrete nouns, and short sentences. Assume
the reader has no conversation history; explain what an issue or commit is
about instead of citing only its identifier.

Document what exists. Distinguish scaffolding, implemented behavior, tested
behavior, and a published release. Remove filler, promotional claims, emojis,
personal information, and machine-specific paths. Keep comments that explain
a non-obvious constraint; remove narration of the next line.

Describe the caller's task before implementation details. Explain defaults,
errors, side effects, ownership, ordering, and concurrency when they affect
the contract. Keep examples aligned with available APIs and show required
setup and cleanup. Once executable examples exist, quote their tested source
instead of maintaining a second copy.

Keep the README focused on purpose, truthful installation, a useful native
workflow and routes to the guides. Preserve its task/navigation table when
adding examples. Put detailed contracts in their owning guide. Link the first
useful prose mention of a library symbol to its actual reference anchor; use
Common Lisp package and call syntax. Keep links out of executable code fences.

Repository links stay relative. Use a published package or hosted reference
only when it exists, and check that it reaches the intended symbol and version.
Registry installation and source-checkout setup are different reader paths.
Do not invent a package release, documentation deployment or capability badge.

Give each non-test secondary ASDF system a README entry point. Use the shared
centered Common Lisp logo header with relative asset links; link source setup,
dependencies, runnable examples, API references and caller-visible limits.
These systems share one distribution and changelog. Do not imply independent
package releases or copy source into documentation directories.

Shared conventions govern observable behavior, evidence and terminology.
Keep Common Lisp's API, ASDF systems, FiveAM workflow and documentation layout.
An open or closed-unmerged proposal is not an accepted cross-port rule.

## README shape

A README is scanned, not read. Each line has to survive a glance.

- A section is a task. Its `###` heading is the API, linked to its reference
  page, then a colon and its job in plain words.
- Under the heading: a line or two, the tested example, what it prints, at
  most one note. Detail goes in a guide, linked with `More:`.
- No paragraph over three lines. A list of facts is a bullet list.
- No feature inventory. A section and its example show the feature.
- State requirements as floors a reader can act on, such as "tmux 3.3a or
  newer". Toolchain pins and CI matrices stay in their own files.
- Cut what a reader would assume or never need: that examples are tested,
  how the documentation is built, what the checks cover.
- Show the headline features that exist, each under a linked API heading with
  an example: queries, explain, workspace plans and control mode. Never
  describe one the API lacks.
- An example starts with its package or system setup and comes from a file the
  example runner executes. It starts and stops its own private daemon through
  the library, never through shell commands.

## Native documentation

Public functions, macros, classes and conditions carry real Lisp documentation.
Make the first sentence useful on its own in REPL help. Explain arguments,
return values and multiple values, absence, ownership, ordering, I/O, blocking,
errors and stale-target behavior where they affect callers. Keep signatures
and method applicability in generated references rather than duplicating them
by hand. Package documentation explains package-wide contracts; ASDF component
descriptions identify module responsibilities.

Use `See also:` with exported symbol names for API-browser references. Qualify
references to another package, such as `LIBTMUX:OUTCOME-STATUS`. The exporter
rejects unknown or ambiguous references and preserves their package identity.

Use Lisp docstring conventions and actual exported symbols. Describe CLOS
objects, sequence inputs and conditions through their native contracts.
Similar names across ports require their own semantic evidence. Document only
tested implementation/platform combinations.

## Examples

<!-- shared:examples -->

An example is code written for a reader: a program under `examples/`, code in
a doc comment or docstring, and every fenced block in a README or docs page.
Shell blocks also follow [Code blocks](#code-blocks).

The text between the shared markers is the same in every libtmux port.
Change it in all of them together.

### Width

- **Examples stay within 80 columns.** They render in fixed-width boxes that
  scroll sideways, and 80 columns fits a libtmux.org code block in a
  laptop-width window. Comments inside examples wrap at 80 too.
- **The width check enforces it.** It reads the tracked files that
  `.github/example-width.toml` names and fails on a wider line. It measures
  the whole source line, so code in a doc comment counts its indent and
  comment marker. It skips output (a fence tagged `text`, and what a
  `console` block prints), hidden setup lines, and a line that is only a URL;
  an untagged fence counts as code.
- **A line that must stay wider is listed there with its reason.** An entry
  that no longer matches a line fails the check, so no stale entry stays.
- **The formatter's width is the hard limit for all other source.** Example
  directories set their formatter to 80 where the formatter takes a width.

### Reaching 80

- **Change the code, not the line breaks.** A formatter rejoins any line that
  fits its width. Name a sub-expression, use a short example name, hide setup
  the reader does not need, or print less.
- **Break at the outermost level when a break is still needed:** after an
  opening parenthesis with one argument per line, one call per line in a
  chain, one field per line in a literal.
- **Put a comment on its own line above the code it explains.** Never trail
  one after code in an example, unless the repository's example runner reads
  it there, as with an assertion marker.
- **Break a long string at a word boundary,** never inside a tmux format
  (`#{...}`) or an escape sequence; the joined text stays the same.
- **Continue a long command in a `console` block the way its shell does:**
  `\` after a `$ ` prompt, a backtick after `PS> `, one flag per continuation
  line.

### What never breaks

- **Output a test compares.** Wrapping it changes what the test expects.
- **A block copied from a source file.** Fix the width in the source and run
  the sync command; never edit the copy.
- **Marker lines and URLs,** which tools and readers take whole.

<!-- /shared:examples -->

### In this repository

- **Hard limit:** examples use 80 columns, enforced by the
  `check-example-width` action of `libtmux/.github` and
  [`.github/example-width.toml`](example-width.toml).
- **Not formatted:** Common Lisp has no repository-wide auto-formatter;
  `examples/*.lisp` and Markdown code fences are maintained within 80 columns
  by hand, and `scripts/check-source/check-source.lisp` checks whitespace and
  newlines.
- **Runs, compiles, exempt:** `mise run examples` executes `examples/*.lisp`
  and every Lisp block in `docs/tutorial.md` against owned tmux daemons, and
  `mise run package-examples` repeats them from an extracted source archive.
  `docs/_build/` is generated output ignored by Git.
- **Compared output and copied blocks:** `<!-- example:NAME -->` blocks in
  `README.md`, secondary system READMEs, and `docs/*.md` are synced from
  `;;; docs:NAME` regions in `examples/*.lisp` by `mise run docs`;
  `scripts/doc-examples/doc-examples.lisp` rejects drift in `mise run check`.

Bad, over 80:

```lisp
(map 'vector #'tm:entity-data (q:matching (q:compile-filter :pane '(:= :pane/active t)) (tm:panes snapshot)))
```

Good, name the compiled filter:

```lisp
(let ((active (q:compile-filter :pane '(:= :pane/active t))))
  (map 'vector #'tm:entity-data (q:matching active (tm:panes snapshot))))
```

### Executable contracts

A complete program shows loading/package setup, inputs, an entry point, its
run command and an observable result. Do not require hidden aliases, variables
or a fixture imported from the test suite. A function excerpt may stay a
function excerpt when labelled as such and linked to its runnable setup.

Edit the executable source behind an excerpt. Source matching, compilation and
execution are different checks: run the displayed setup and program, assert
the claimed behavior, and verify cleanup. Changing a displayed alias, argument
or command needs execution evidence. Run shipped examples from the extracted
artifact too; successful source-tree loading does not establish consumer use.

Choose an explicit owned endpoint for runnable examples. An owned fixture may
terminate its daemon; a borrowed client releases only its own resources.
Distinguish command completion, application readiness and input consumption.
State feature-specific requirements and keep unsupported examples out of the
first-use path. Do not equate a smoke check with full compatibility or a test
duration with a performance benchmark.

Keep example IDs and extraction markers stable. Preserve directives and
generated-source markers when trimming comments. Imported source follows this
port's native formatting; a sibling's proposed formatter or harness is not a
reason to replace working Lisp tooling.

These practices follow the shared
[documented-example policy](https://github.com/libtmux/docs/blob/ff7b2e484b4503e599dc83c212ffd21f14c35dbe/WRITING.md#documented-examples-that-run)
and accepted [packed-consumer example checks](https://github.com/libtmux/libtmux-elixir/pull/14).

## Errors and comments

Error messages name the failed operation, its immediate cause, and a useful
next action. Performance claims need a measurement and a reproduction command.

Keep source comments only when they preserve a non-obvious invariant, protocol
constraint, ordering requirement or upstream quirk. Delete narration of the
next line, duplicated defaults, speculative work and history already in Git.
Keep rationale and rejected alternatives in the commit message.

## Markdown

Use descriptive links, a blank line before lists, and a blank line after
headings. Wrap repository prose at 80 columns where practical without breaking
URLs, identifiers, or tables. Never hard-wrap GitHub release notes, issue,
pull request, or comment bodies; keep each prose paragraph and list item on one
line (unwrap entries copied from `CHANGELOG.md`).

### Code blocks

Code blocks are paste-and-run units:

- Put one command in each block; explicit chaining or continuation counts as
  one command.
- Put explanations and comments outside the fence.
- Use `console` with a `$ ` prefix for shell commands.
- Split long commands with `\`, one flag or flag-value pair per continuation
  line.
- Use the source language tag for code examples and verify examples as shown.

## Commit messages

Use this format, with a lowercase scope unless it is a proper name:

```text
scope(type[detail]): concise description

why: Explain the necessity or impact.

what:
- State the concrete change
- Keep the commit focused on one topic
```

Keep subjects to 50 characters, excluding a trailing `(#NN)`, and body lines to
72. Common types include `feat`, `fix`, `refactor`, `docs`, `chore`, and
`test`. Explain what changed and why it matters. Keep temporary validation
results in the review discussion. Do not add emojis or agent attribution.
