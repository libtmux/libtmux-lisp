# provision-tmux

Builds one pinned tmux release locally from `tools/tmux-sources.json`: it
downloads the source archive named in the manifest with `curl`, checks its
SHA-256, builds it with the host toolchain and records provenance under the
output directory. CI uses `libtmux/setup-tmux` instead.

```console
$ mise exec -- sbcl --script scripts/provision-tmux/provision-tmux.lisp \
    --manifest tools/tmux-sources.json \
    --version 3.8 \
    --output-dir build/tmux \
    --cache-dir .cache/tmux
```

`--print-cache-key` prints the cache key without building; `--reuse` keeps a
matching earlier build. Tests: `mise run scripts`.
