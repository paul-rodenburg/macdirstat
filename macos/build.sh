#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
root="$(cd .. && pwd)"
workspace="$PWD/.build"
sparkle_version=2.11.1
sparkle_checksum=d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98
sparkle="$workspace/sparkle"
app_name="MacDirStat.app"
minimum_os=14.0
version=""
tag=""
mode=""
archs=(arm64 x86_64)

usage() {
    echo "Usage: $0 [--version X.Y[.Z]] [--dev | --native | --release] [--tag GITHUB_TAG]"
    echo "By default, build the local app, release DMG and signed appcast."
    echo "Use --dev or --native for the local app only, or --release for release files only."
    exit 2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) [[ $# -ge 2 ]] || usage; version="$2"; shift ;;
        --dev|--release|--native) [[ -z "$mode" ]] || usage; mode="$1" ;;
        --tag) [[ $# -ge 2 ]] || usage; tag="$2"; shift ;;
        *) usage ;;
    esac
    shift
done
release=true
if [[ "$mode" == --dev || "$mode" == --native ]]; then
    [[ -z "$tag" ]] || usage
    release=false
    if [[ "$mode" == --native ]]; then archs=("$(uname -m)"); fi
fi

if [[ -z "$version" ]]; then
    version="$(awk '{ sub(/\r$/, "") } /^## [0-9]+\.[0-9]+(\.[0-9]+)?[[:space:]]*$/ { print $2; exit }' versions.md)"
fi
[[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || usage
notes="$(awk -v version="$version" '
    { sub(/\r$/, "") }
    /^## [0-9]+\.[0-9]+(\.[0-9]+)?[[:space:]]*$/ {
        if (reading) exit
        reading = ("v" $2 == "v" version)
        if (reading) found = 1
        next
    }
    reading { print }
    END { if (!found) exit 1 }
' versions.md)" || { echo "Add a ## $version section to versions.md." >&2; exit 1; }

build_version="$version"
if [[ ! "$version" =~ \.[0-9]+\.[0-9]+$ ]]; then build_version="$version.0"; fi

mkdir -p "$workspace"
if [[ ! -x "$sparkle/bin/sign_update" || ! -f "$sparkle/.version" || "$(cat "$sparkle/.version")" != "$sparkle_version" ]]; then
    download="$(mktemp -d "$workspace/sparkle.XXXXXX")"
    trap 'rm -rf "$download"' EXIT
    curl --fail --location --retry 2 -o "$download/Sparkle.tar.xz" \
        "https://github.com/sparkle-project/Sparkle/releases/download/$sparkle_version/Sparkle-$sparkle_version.tar.xz"
    printf '%s  %s\n' "$sparkle_checksum" "$download/Sparkle.tar.xz" | shasum -a 256 -c
    mkdir "$download/payload"
    tar -xJf "$download/Sparkle.tar.xz" -C "$download/payload"
    printf '%s\n' "$sparkle_version" > "$download/payload/.version"
    rm -rf "$sparkle"
    mv "$download/payload" "$sparkle"
fi

# The certificate of certificate.sh gives every version the same identity, so macOS keeps Full Disk Access after an update.
keychain=()
if [[ -n "${MACOS_SIGN_KEYCHAIN:-}" ]]; then keychain=(--keychain "$MACOS_SIGN_KEYCHAIN"); fi
certificate=""
if [[ -f certificate.sha1 ]]; then
    certificate="$(cat certificate.sha1)"
    [[ "$certificate" =~ ^[0-9A-F]{40}$ ]] || { echo "Invalid certificate.sha1." >&2; exit 1; }
    if ! security find-identity ${MACOS_SIGN_KEYCHAIN:+"$MACOS_SIGN_KEYCHAIN"} | grep -q "$certificate"; then
        if "$release" && [[ -z "${MACOS_SIGN_IDENTITY:-}" ]]; then
            echo "The signing certificate $certificate is not in your Keychain. Open its backup (.p12) to add it." >&2
            echo "Another certificate would make every user give Full Disk Access again." >&2
            exit 1
        fi
        certificate=""
    fi
fi

if "$release"; then
    tag="${tag:-$version}"
    [[ "$tag" =~ ^[A-Za-z0-9._-]+$ ]] || usage
    # The test script signs with a temporary key file. Releases use the key in the Keychain.
    key=()
    if [[ -n "${SPARKLE_KEY_FILE:-}" ]]; then key=(--ed-key-file "$SPARKLE_KEY_FILE")
    else
        SPARKLE_PUBLIC_KEY="$("$sparkle/bin/generate_keys" -p)" || {
            echo "Create the update key once with: $sparkle/bin/generate_keys" >&2
            echo "For a local app without release files, run $0 --dev." >&2
            exit 1
        }
    fi
    [[ "${SPARKLE_PUBLIC_KEY:-}" =~ ^[A-Za-z0-9+/]{43}=$ ]] || { echo "Invalid Sparkle public key." >&2; exit 1; }
    identity="${MACOS_SIGN_IDENTITY:-}"
    if [[ -n "$identity" ]]; then
        [[ "$identity" == "Developer ID Application: "* ]] || { echo "MACOS_SIGN_IDENTITY must be a Developer ID Application identity." >&2; exit 1; }
        : "${MACOS_NOTARY_PROFILE:?Set MACOS_NOTARY_PROFILE to the notarytool Keychain profile}"
    fi
fi

staging="$(mktemp -d "$workspace/build.XXXXXX")"
trap 'rm -rf "$staging" "${download:-}"' EXIT
app="$staging/$app_name"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources" "$contents/Frameworks"
/bin/bash mtp.sh
cp "$workspace"/mtp/*-LICENSE "$contents/Resources/"
cp -R Resources/*.lproj "$contents/Resources/"
cp Info.plist "$contents/Info.plist"
cp versions.md "$contents/Resources/versions.md"
cp "$root/LICENSE.md" "$contents/Resources/LICENSE.md"
cp "$sparkle/LICENSE" "$contents/Resources/Sparkle-LICENSE"
ditto "$sparkle/Sparkle.framework" "$contents/Frameworks/Sparkle.framework"
plist=/usr/libexec/PlistBuddy
"$plist" -c "Set :CFBundleShortVersionString $version" "$contents/Info.plist"
"$plist" -c "Set :CFBundleVersion $build_version" "$contents/Info.plist"
printf 'Building MacDirStat %s (%s) for %s\n' "$version" "$build_version" "${archs[*]}"

# The layered icon adapts to the light, dark, clear and tinted icon styles. The .icns file is a fallback for places that need one.
xcrun actool "$PWD/MacDirStat.icon" --compile "$contents/Resources" --app-icon MacDirStat --platform macosx \
    --minimum-deployment-target "$minimum_os" --output-partial-info-plist "$staging/icon.plist" --errors --output-format human-readable-text >/dev/null
[[ -f "$contents/Resources/Assets.car" && -f "$contents/Resources/MacDirStat.icns" ]] || { echo "Could not build the app icon." >&2; exit 1; }

common_flags=(-swift-version 5 -enable-bare-slash-regex -O -whole-module-optimization -module-cache-path "$workspace/ModuleCache")
if [[ "${SWIFT_DISABLE_PLUGIN_SANDBOX:-0}" == 1 ]]; then common_flags+=(-disable-sandbox); fi
toolchain="$(dirname "$(dirname "$(dirname "$(xcrun -f swiftc)")")")"
plutil -extract constValueProtocols json -o "$staging/protocols.json" "$toolchain/usr/share/swift/SwiftConstantValues/AppIntents.json"
# The compiler also writes down the actions for Shortcuts and Spotlight.
swift_flags=("${common_flags[@]}" -import-objc-header "$workspace/mtp/libmtp.h" -L "$workspace/mtp" -lmtp -lusb-1.0 -liconv -framework IOKit -framework Security
    -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks -module-name MacDirStat
    -Xfrontend -const-gather-protocols-file -Xfrontend "$staging/protocols.json")
extension_flags=("${common_flags[@]}" -application-extension -parse-as-library -Xlinker -e -Xlinker _NSExtensionMain)

# macOS 26 and earlier run on Intel Macs. Both builds run at the same time.
builds=()
for arch in "${archs[@]}"; do
    target="$arch-apple-macos$minimum_os"
    xcrun swiftc "${swift_flags[@]}" -target "$target" -emit-const-values-path "$staging/$arch.swiftconstvalues" Sources/*.swift -o "$staging/MacDirStat-$arch" &
    builds+=($!)
    xcrun swiftc "${extension_flags[@]}" -module-name Widget -target "$target" Extensions/Widget.swift Sources/Disks.swift -o "$staging/Widget-$arch" &
    builds+=($!)
    xcrun swiftc "${extension_flags[@]}" -module-name Finder -target "$target" Extensions/Finder.swift -o "$staging/Finder-$arch" &
    builds+=($!)
done
for build in "${builds[@]}"; do wait "$build"; done
lipo -create "${archs[@]/#/$staging/MacDirStat-}" -output "$contents/MacOS/MacDirStat"

printf '%s\n' "$PWD"/Sources/*.swift > "$staging/sources"
printf '%s\n' "$staging/${archs[0]}.swiftconstvalues" > "$staging/values"
xcrun appintentsmetadataprocessor --output "$contents/Resources" --toolchain-dir "$toolchain" --module-name MacDirStat \
    --sdk-root "$(xcrun --show-sdk-path)" --xcode-version "$(xcodebuild -version | awk 'END { print $NF }')" --platform-family macOS \
    --deployment-target "$minimum_os" --target-triple "${archs[0]}-apple-macos$minimum_os" --source-file-list "$staging/sources" \
    --swift-const-vals-list "$staging/values" --no-app-shortcuts-localization --force >"$staging/intents.log" 2>&1 || { cat "$staging/intents.log" >&2; exit 1; }
[[ -f "$contents/Resources/Metadata.appintents/extract.actionsdata" ]] || { echo "Could not prepare the actions for Shortcuts." >&2; exit 1; }

# The widget and the Finder menu are small apps of their own inside the app.
for name in Widget Finder; do
    extension="$contents/PlugIns/$name.appex/Contents"
    mkdir -p "$extension/MacOS" "$extension/Resources"
    lipo -create "${archs[@]/#/$staging/$name-}" -output "$extension/MacOS/$name"
    cp "Extensions/$name.plist" "$extension/Info.plist"
    "$plist" -c "Set :CFBundleShortVersionString $version" "$extension/Info.plist"
    "$plist" -c "Set :CFBundleVersion $build_version" "$extension/Info.plist"
    # Extensions only read their own files, so they get the few texts that they show.
    for folder in Resources/*.lproj; do
        mkdir "$extension/Resources/$(basename "$folder")"
        grep -F -f Extensions/texts "$folder/Localizable.strings" > "$extension/Resources/$(basename "$folder")/Localizable.strings"
    done
done

sign() {
    if "$release" && [[ -n "$identity" ]]; then codesign --force --timestamp --options runtime --sign "$identity" "$@"
    else sign_local "$@"; fi
}
sign_local() {
    if [[ -n "$certificate" ]]; then codesign --force ${keychain[@]+"${keychain[@]}"} --sign "$certificate" "$@"
    else codesign --force --sign - "$@"; fi
}
notarize() {
    xcrun notarytool submit "$1" --keychain-profile "$MACOS_NOTARY_PROFILE" --wait
}

# Compile once. The local app has its own preferences and no automatic updater.
if [[ "$mode" != --release ]]; then
    local_app="$staging/local/$app_name"
    mkdir "$staging/local"
    if "$release"; then ditto "$app" "$local_app"; else mv "$app" "$local_app"; fi
    local_id="com.paul-rodenburg.macdirstat.dev"
    "$plist" -c "Set :CFBundleIdentifier $local_id" "$local_app/Contents/Info.plist"
    for name in Widget Finder; do
        extension="$local_app/Contents/PlugIns/$name.appex"
        "$plist" -c "Set :CFBundleIdentifier $local_id.$(echo "$name" | tr '[:upper:]' '[:lower:]')" "$extension/Contents/Info.plist"
        sign_local --entitlements "Extensions/$name.entitlements" "$extension"
    done
    sign_local "$local_app"
    codesign --verify --deep --strict "$local_app"
    output="$workspace/$app_name"
    rm -rf "$output"
    mv "$local_app" "$output"
    printf 'Built %s\n' "$output"
fi

if "$release"; then
    printf 'Packaging release %s for GitHub tag %s\n' "$version" "$tag"
    "$plist" -c "Add :SUPublicEDKey string $SPARKLE_PUBLIC_KEY" "$contents/Info.plist"
    framework="$contents/Frameworks/Sparkle.framework/Versions/B"
    for component in "$framework/Autoupdate" "$framework/Updater.app" "$framework"/XPCServices/*.xpc "$framework"; do sign "$component"; done
    for name in Widget Finder; do sign --entitlements "Extensions/$name.entitlements" "$contents/PlugIns/$name.appex"; done
    sign --entitlements MacDirStat.entitlements "$app"
    codesign --verify --deep --strict "$app"
    if [[ -z "$identity" && -n "$certificate" ]]; then
        codesign --verify -R="identifier \"com.paul-rodenburg.macdirstat\" and certificate leaf = H\"$certificate\"" "$app" || { echo "The app does not have the identity of the certificate." >&2; exit 1; }
    fi
    if [[ -n "$identity" ]]; then
        ditto -c -k --keepParent "$app" "$staging/notarize.zip"
        notarize "$staging/notarize.zip"
        xcrun stapler staple "$app"
    fi

    artifacts="$staging/artifacts"
    mkdir "$artifacts"
    image="$artifacts/MacDirStat-$build_version-macOS.dmg"
    /bin/bash dmg.sh "$app" "$image"
    if [[ -n "$identity" ]]; then
        sign "$image"
        notarize "$image"
        xcrun stapler staple "$image"
    fi
    printf '%s\n' "$notes" > "$staging/notes.md"
    /bin/bash appcast.sh "$sparkle/bin/sign_update" "$image" "$staging/notes.md" "$artifacts/appcast.xml" \
        "$version" "$build_version" "$minimum_os" "$tag" ${key[@]+"${key[@]}"}
    output="$workspace/releases/$build_version"
    mkdir -p "$output"
    mv "$image" "$artifacts/appcast.xml" "$output/"
    printf 'Attach these files to the GitHub release %s:\n%s\n%s\n' "$tag" "$output/$(basename "$image")" "$output/appcast.xml"
    [[ -n "$identity$certificate" ]] || echo "Without a certificate, users give Full Disk Access again after this update. Run ./certificate.sh once to prevent that."
    [[ -n "$identity" ]] || echo "Without a Developer ID, users approve the first launch in System Settings > Privacy & Security."
fi
