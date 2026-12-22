#!/bin/sh
# End-to-end smoke test for bones-pkg using a throwaway local registry.
# Usage: tests/integration.sh [path-to-bones-pkg-binary]
set -eu

BIN="${1:-$(pwd)/zig-out/bin/bones-pkg}"
BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"
WORK="$(mktemp -d)"
PORT="${PORT:-8765}"
cleanup() {
  [ -f "$WORK/http.pid" ] && kill "$(cat "$WORK/http.pid")" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

REG="$WORK/reg"
PAY="$WORK/payload/echoer-1.0.0/bin"
mkdir -p "$REG/registry" "$PAY" "$WORK/gitpkg"
printf '#!/bin/sh\necho "echoer: $*"\n' > "$PAY/echoer"
chmod +x "$PAY/echoer"
tar -czf "$REG/echoer-1.0.0.tar.gz" -C "$WORK/payload" echoer-1.0.0
SHA="$(sha256sum "$REG/echoer-1.0.0.tar.gz" | cut -d' ' -f1)"

( cd "$WORK/gitpkg" && \
  git init -q && git config user.email t@t && git config user.name t && \
  printf 'hello\n' > README.md && \
  mkdir -p bin && printf '#!/bin/sh\necho "gittool: $*"\n' > bin/gittool && chmod +x bin/gittool && \
  git add -A && git commit -qm init && git tag v1.0.0 )

cat > "$REG/registry/index.toml" <<EOF
[packages.echoer]
description = "Echo test tool"

[packages.echoer.versions."1.0.0"]
deps = ["gitpkg@^1.0.0"]
bins = []

[packages.echoer.versions."1.0.0".platforms.linux-x86_64]
url = "http://127.0.0.1:$PORT/echoer-1.0.0.tar.gz"
sha256 = "$SHA"
strip = 1
bins = ["bin"]

[packages.gitpkg]
description = "Git test package"

[packages.gitpkg.versions."1.0.0"]
git = "$WORK/gitpkg"
rev = "v1.0.0"
deps = []
bins = ["bin"]
EOF

( cd "$REG" && exec python3 -m http.server "$PORT" >/dev/null 2>&1 ) &
echo $! > "$WORK/http.pid"
i=0
while ! curl -sf "http://127.0.0.1:$PORT/registry/index.toml" -o /dev/null; do
  i=$((i + 1))
  [ "$i" -gt 50 ] && { echo "http server did not start" >&2; exit 1; }
  sleep 0.2
done

mkdir -p "$WORK/proj"
cd "$WORK/proj"
export BONES_DATA_HOME="$WORK/data" XDG_CACHE_HOME="$WORK/cache" BONES_REGISTRY_URL="http://127.0.0.1:$PORT/registry/index.toml"

"$BIN" init demo >/dev/null
"$BIN" add echoer@^1.0.0 >/dev/null
"$BIN" install
"$BIN" list
"$BIN" verify
test -f "$XDG_CACHE_HOME/bones-pkg/index.toml"
test -d "$BONES_DATA_HOME/store"
test "$("$BIN" exec -- echoer hi)" = "echoer: hi"
test "$("$BIN" exec -- gittool hi)" = "gittool: hi"
test "$("$BIN" search echo | grep -c echoer)" -ge 1
grep -q '^echoer = "\^1.0.0"' bones.toml
grep -q '\[packages.echoer\]' bones.lock
grep -q '\[packages.gitpkg\]' bones.lock
"$BIN" remove echoer >/dev/null
! grep -q 'echoer' bones.toml
# install <pkg> saves to the manifest, --no-save does not.
"$BIN" install echoer@^1.0.0 >/dev/null
grep -q '^echoer = "\^1.0.0"' bones.toml
"$BIN" install --no-save gitpkg@^1.0.0 >/dev/null
! grep -q 'gitpkg' bones.toml
# update <pkg> refreshes only that package.
"$BIN" update echoer >/dev/null
grep -q '\[packages.echoer\]' bones.lock
# Local directory as registry source (offline/dev).
BONES_REGISTRY_URL="$REG" "$BIN" search echo | grep -q echoer
echo "integration test OK"
