#!/bin/bash
# Checks the scanner, layouts, analysis, reports and cleanups with temporary files.
# Pass a folder and an output folder to also draw every graph of that folder.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
tmp="$(cd "$(mktemp -d "$PWD/.build/EngineChecks.XXXXXX")" && pwd)"
trap 'chmod -R u+rwx "$tmp"; rm -rf "$tmp"' EXIT
xcrun swiftc -swift-version 5 -enable-bare-slash-regex -O -module-cache-path .build/ModuleCache \
    Sources/{Model,Scanner,TreemapLayout,Graph,Analysis,Reports,Cleanup}.swift Tests/EngineChecks.swift -o "$tmp/EngineChecks"
"$tmp/EngineChecks" "$tmp" "$@"
