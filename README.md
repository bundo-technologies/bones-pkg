# bones-pkg

Minimal package manager for the Bones ecosystem — libraries, frameworks, tools
and toolchains are all just packages.

- **Zig 0.17**, single static-style binary, no external Zig dependencies.
- **TOML** manifest (`bones.toml`) and lockfile (`bones.lock`).
- **Sources**: default HTTP registry
  (`https://bundo-technologies.github.io/registry/index.toml`), any `git` URL,
  or direct `http(s)` archives with SHA-256 verification.
- **Store**: content-addressed at `~/.local/share/bones-pkg/store/<sha256>`
  (override with `XDG_DATA_HOME` or `BONES_DATA_HOME`).
- **Cache**: fetched registry index cached at `~/.cache/bones-pkg/index.toml`
  (override with `XDG_CACHE_HOME` or `BONES_CACHE_HOME`).
- **Parallel installs**: downloads and git clones run in parallel with up to 5
  workers by default (`-j N`, `--jobs N`, or `BONES_JOBS`).
- **One-shot installs**: `install <pkg>...` records the packages in `bones.toml`
  and installs them (`--no-save` keeps the manifest untouched); `update <pkg>`
  refreshes just those packages.
- **No system package backend** by design.

## Build and test

```sh
zig build
zig build test
sh tests/integration.sh
./zig-out/bin/bones-pkg --help
```

## Quick start

```sh
bones-pkg init my-project
bones-pkg install zig@^0.17.0 bones_rhi@^0.1.0
# or add first, then install everything:
# bones-pkg add zig@^0.17.0
# bones-pkg install
bones-pkg list
bones-pkg exec -- zig version
eval "$(bones-pkg env)"
```

Add packages directly from git or an archive:

```sh
bones-pkg install some-lib --git https://github.com/bundo-technologies/some-lib --rev v1.2.3
bones-pkg install blob --url https://example.com/blob.tar.xz --sha256 <hex>
```

Set `BONES_REGISTRY_URL` to an HTTP(S) URL or a local file/directory to use a
different registry (for example a checkout of the website's `public/registry/`).

See [docs/SPEC.md](docs/SPEC.md) for manifest, lockfile, registry and store
formats.
