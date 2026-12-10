#!/bin/bash
# Unit tests. Command Line Tools (no Xcode) don't always find Swift Testing's macro plugin: pass it.
exec swift test --scratch-path "${AX_TEST_BUILD:-.build/test}" \
  -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing "$@"
