#!/bin/bash
# Build the two USB libraries once for both architectures, without a Homebrew runtime dependency.
set -euo pipefail
cd "$(dirname "$0")/.build"
usb=libusb-1.0.30
mtp=libmtp-1.1.23
key="$usb-$mtp-2"
if [[ -f mtp/version && "$(cat mtp/version)" == "$key" ]]; then exit 0; fi

fetch() {
    if [[ ! -f $1 ]]; then
        curl --fail --location --retry 2 -o "$1.part" "$2"
        mv "$1.part" "$1"
    fi
    printf '%s  %s\n' "$3" "$1" | shasum -a 256 -c
}
fetch "$usb.tar.bz2" "https://github.com/libusb/libusb/releases/download/v1.0.30/$usb.tar.bz2" \
    fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
fetch "$mtp.tar.gz" "https://downloads.sourceforge.net/project/libmtp/libmtp/1.1.23/$mtp.tar.gz" \
    74a2b6e8cb4a0304e95b995496ea3ac644c29371649b892b856e22f12a0bdeed

tmp="$(mktemp -d "$PWD/usb.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
tar xf "$usb.tar.bz2" -C "$tmp"
tar xf "$mtp.tar.gz" -C "$tmp"
export MACOSX_DEPLOYMENT_TARGET=14.0
flags="-O2 -arch arm64 -arch x86_64"
configure=(--disable-shared --enable-static --disable-dependency-tracking)
(
    cd "$tmp/$usb"
    ./configure "${configure[@]}"
    make -C libusb -j4 CFLAGS="$flags"
    cd "$tmp/$mtp"
    LIBUSB_CFLAGS="-I../../$usb/libusb" LIBUSB_LIBS="-lusb-1.0" \
        ./configure "${configure[@]}" --disable-mtpz --disable-doxygen
    make -C src -j4 CFLAGS="$flags"
) >mtp-build.log 2>&1 || { tail -40 mtp-build.log; exit 1; }
mkdir -p mtp
cp "$tmp/$usb/libusb/.libs/libusb-1.0.a" "$tmp/$mtp/src/.libs/libmtp.a" "$tmp/$mtp/src/libmtp.h" mtp/
cp "$tmp/$usb/COPYING" mtp/libusb-LICENSE
cp "$tmp/$mtp/COPYING" mtp/libmtp-LICENSE
printf '%s\n' "$key" > mtp/version
