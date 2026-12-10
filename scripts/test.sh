#!/bin/bash
# Unit tests. Command Line Tools (no Xcode) don't always find Swift Testing's macro plugin: pass it when present.
plugins=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
extra=()
# Only when the Command Line Tools are the active toolchain: Xcode's compiler must not get their plugin.
if [[ "$(xcode-select -p 2>/dev/null)" == /Library/Developer/CommandLineTools* && -d "$plugins" ]]; then
  extra=(-Xswiftc -plugin-path -Xswiftc "$plugins")
fi
exec swift test --scratch-path "${GHOSTHAND_TEST_BUILD:-.build/test}" "${extra[@]}" "$@"
