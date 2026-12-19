#!/usr/bin/env bash
# Sourced by the two native CI proof steps, never by Pi itself.
guard_node_aliases() {
  local source_root=$1 phase=$2 node_guard node_guard_native ext name rc resolved
  [[ "$phase" == check || "$phase" == consumer ]]
  mkdir -p .zig-cache
  node_guard=$(mktemp -d "$PWD/.zig-cache/node-guard.$phase.XXXXXX")
  if [[ "$RUNNER_OS" == Windows ]]; then
    node_guard_native=$(cygpath -am "$node_guard")
    ext=.exe
  else
    node_guard_native=$node_guard
    ext=
  fi
  (
    cd "$source_root"
    zig build-exe tests/native/node_sentinel.zig -OReleaseSafe -fstrip "-femit-bin=$node_guard_native/node$ext"
  )
  for name in nodejs npm npx; do
    cp "$node_guard/node$ext" "$node_guard/$name$ext"
  done
  export PATH="$node_guard:$PATH"
  node_proof_cache="$node_guard_native"
  hash -r
  node_invocation_trace="$node_guard/node-invocation"
  for name in node nodejs npm npx; do
    resolved=$(command -v "$name")
    [[ "$resolved" == "$node_guard/$name" || "$resolved" == "$node_guard/$name$ext" ]]
    rc=0
    "$name" --version || rc=$?
    [[ "$rc" == 99 && -s "$node_invocation_trace" ]]
    mv "$node_invocation_trace" "$node_guard/control-$name"
  done
  if [[ "$RUNNER_OS" == Windows ]]; then
    for name in node nodejs npm npx; do
      [[ "$(command -v "$name.exe")" == "$node_guard/$name.exe" ]]
      rc=0
      "$name.exe" --version || rc=$?
      [[ "$rc" == 99 && -s "$node_invocation_trace" ]]
      mv "$node_invocation_trace" "$node_guard/control-$name.exe"
    done
    for name in npm npx; do
      printf '@echo off\r\n"%%~dp0node.exe" %%*\r\nexit /b %%errorlevel%%\r\n' > "$node_guard/$name.cmd"
      rc=0
      MSYS2_ARG_CONV_EXCL='*' cmd.exe /d /c "$name.cmd --version" || rc=$?
      [[ "$rc" == 99 && -s "$node_invocation_trace" ]]
      mv "$node_invocation_trace" "$node_guard/control-$name.cmd"
    done
  fi
  [[ ! -e "$node_invocation_trace" ]]
  printf '%s\n' "Node guard accepted all named controls for $phase"
}

assert_node_not_invoked() {
  [[ ! -e "$node_invocation_trace" ]]
  printf '%s\n' "Node aliases stayed unused during $1"
}
