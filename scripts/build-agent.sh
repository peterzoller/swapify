#!/bin/sh
# Builds SwapifyAgent.dylib for the arm64 iOS simulator (Apple silicon),
# SwapifyAgent-iphoneos.dylib for arm64 iOS devices, and SwapifyAgent-macos.dylib for
# macOS apps. All three are arm64, so they are three files, not one universal binary.
# The device agent is signed at launch with the identity that signed the app.
# Usage: scripts/build-agent.sh [output directory, default .build/agent]
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
output=${1:-"$root/.build/agent"}
mkdir -p "$output"

build() {
    sdk=$(xcrun --sdk "$1" --show-sdk-path)
    # Every .m file under Agent/, in its folders. They all import Agent/Agent.h.
    find "$root/Agent" -name '*.m' -print0 | xargs -0 xcrun --sdk "$1" clang \
        -target "$2" -isysroot "$sdk" \
        -dynamiclib -fobjc-arc -fvisibility=hidden -O2 -Wall -Werror \
        -framework "$4" -framework CoreGraphics -framework QuartzCore -I "$root/Agent" \
        -install_name @rpath/SwapifyAgent.dylib \
        -o "$3"
    echo "$3"
}

build iphonesimulator arm64-apple-ios17.0-simulator "$output/SwapifyAgent.dylib" UIKit
build iphoneos arm64-apple-ios17.0 "$output/SwapifyAgent-iphoneos.dylib" UIKit
build macosx arm64-apple-macos14.0 "$output/SwapifyAgent-macos.dylib" AppKit
