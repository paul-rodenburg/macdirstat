#!/bin/bash
# Checks the scanner, layouts, analysis, reports and cleanups with temporary files, tries to break them, and uses the windows at random and in many fixed ways.
# Pass a folder and an output folder to also draw every graph of that folder.
# Use SANITIZE=thread or SANITIZE=address to also look for threads that disturb each other or for wrong use of memory.
# Use OLDER=1 to check the design and code for versions before macOS 26 on this Mac.
# Use ONLY=text to run just the stress and sidebar checks with that text in their name.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -d .build/sparkle/Sparkle.framework ]] || { echo "Run ./build.sh --native once, which gets the Sparkle framework." >&2; exit 1; }
mkdir -p .build
tmp="$(cd "$(mktemp -d "$PWD/.build/EngineChecks.XXXXXX")" && pwd)"
trap 'chmod -R u+rwx "$tmp"; rm -rf "$tmp"' EXIT
/bin/bash mtp.sh
flags=(-target "$(uname -m)-apple-macos14.0" -import-objc-header .build/mtp/libmtp.h -L .build/mtp -lmtp -lusb-1.0 -liconv -framework IOKit -framework Security
    -swift-version 5 -enable-bare-slash-regex -O -module-cache-path .build/ModuleCache)
if [[ -n "${SANITIZE:-}" ]]; then flags+=(-g "-sanitize=$SANITIZE"); export STACK=8; else flags+=(-whole-module-optimization); fi

# The window checks have a start of their own instead of that of the app.
code=Sources
if [[ -n "${OLDER:-}" ]]; then
    code="$tmp/Sources"
    cp -R Sources "$code"
    sed -i '' -E 's/available\(macOS [0-9.]+/available(macOS 99/' "$code"/*.swift
fi
mkdir -p "$tmp/app" "$tmp/engine" "$tmp/features" "$tmp/stress" "$tmp/window1" "$tmp/window2"
sed 's/^@main$/@MainActor/' "$code/Application.swift" > "$tmp/app/Application.swift"
sources=()
for file in "$code"/*.swift; do [[ "$file" == "$code/Application.swift" ]] || sources+=("$file"); done

xcrun swiftc "${flags[@]}" \
    "$code"/{Model,MTP,SplitSizing,Scanner,TreemapLayout,Graph,Analysis,Reports,Cleanup,Localization,Deletion,History,Recents,Leftovers,Reclaim,Cloud,Disks,Rescan,CleanupFinders,Explanations,SFTP,DiskAccess,WelcomeView,VersionInstaller,FreshInstall,FinderTags,SimilarPhotos,Compatibility}.swift \
    Tests/EngineChecks.swift Tests/FeatureChecks.swift Tests/StressChecks.swift -o "$tmp/EngineChecks" &
engine=$!
xcrun swiftc "${flags[@]}" -F .build/sparkle -framework Sparkle -Xlinker -rpath -Xlinker "$PWD/.build/sparkle" -module-name AppChecks -parse-as-library \
    "${sources[@]}" "$tmp/app/Application.swift" Tests/AppChecks.swift Tests/SidebarChecks.swift -o "$tmp/AppChecks"
wait "$engine"

checks=()
"$tmp/EngineChecks" "$tmp/engine" "$@" & checks+=($!)
"$tmp/EngineChecks" --features "$tmp/features" & checks+=($!)
"$tmp/EngineChecks" --stress "$tmp/stress" & checks+=($!)
# Each number gives another series of random clicks.
# Settings belong to the name of a program, so checks at the same time need different names.
for seed in 1 2; do
    ln "$tmp/AppChecks" "$tmp/AppChecks-window$seed"
    { "$tmp/AppChecks-window$seed" "$tmp/window$seed" "$seed" 15 >"$tmp/window$seed.txt" 2>&1 && echo "Window checks $seed passed"; } || { echo "Window checks $seed failed"; tail -n 15 "$tmp/window$seed.txt"; false; } &
    checks+=($!)
done
# The sidebar has to draw the selected row in bold in every situation. The parts mostly wait, so they run side by side.
parts=7
for ((part = 0; part < parts; part++)); do
    mkdir "$tmp/sidebar$part"
    ln "$tmp/AppChecks" "$tmp/AppChecks-sidebar$part"
    { "$tmp/AppChecks-sidebar$part" "$tmp/sidebar$part" "$part" 0 --sidebar "$parts" >"$tmp/sidebar$part.txt" 2>&1 && echo "Sidebar checks $((part + 1)) of $parts passed"; } ||
        { echo "Sidebar checks $((part + 1)) of $parts failed"; grep -E "^(FAILED|ok)|terminating|Sanitizer|^ +#[0-9] | is located | bytes? (from|after|before)" "$tmp/sidebar$part.txt" | head -n 40; false; } &
    checks+=($!)
done
failed=0
for check in "${checks[@]}"; do wait "$check" || failed=1; done
exit "$failed"
