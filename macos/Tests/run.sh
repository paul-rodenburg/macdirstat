#!/bin/bash
# Checks the scanner, layouts, analysis, reports and cleanups with temporary files.
# Pass a folder and an output folder to also draw every graph of that folder.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
tmp="$(cd "$(mktemp -d "$PWD/.build/EngineChecks.XXXXXX")" && pwd)"
trap 'chmod -R u+rwx "$tmp"; rm -rf "$tmp"' EXIT
/bin/bash mtp.sh
xcrun swiftc -import-objc-header .build/mtp/libmtp.h -L .build/mtp -lmtp -lusb-1.0 -liconv -framework IOKit -framework Security \
    -swift-version 5 -enable-bare-slash-regex -O -whole-module-optimization -module-cache-path .build/ModuleCache \
    Sources/{Model,MTP,SplitSizing,Scanner,TreemapLayout,Graph,Analysis,Reports,Cleanup,Localization,Deletion,History,Recents,Leftovers,Reclaim,Cloud,Disks,DiskAccess,WelcomeView,VersionInstaller,FreshInstall}.swift Tests/EngineChecks.swift -o "$tmp/EngineChecks"
"$tmp/EngineChecks" "$tmp" "$@"
