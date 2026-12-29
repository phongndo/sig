#!/usr/bin/env bash
# Run from the root in the pinned shell. Compile the probe into a temporary
# copy so that neither the editor nor the usual test build links AppKit test code.
set -euo pipefail
[[ $(uname -s) == Darwin ]]
tmp=$(mktemp -d)
trap 'rm -r "$tmp"' EXIT
mkdir "$tmp/apps"
mkdir "$tmp/home"
cp -R apps/desktop "$tmp/apps/"
ln -s "$PWD/src" "$tmp/src"
ln -s "$PWD/examples" "$tmp/examples"
cp tests/native_wheel/probe.odin.in "$tmp/apps/desktop/native_wheel_test_darwin.odin"
clang -fobjc-arc -c tests/native_wheel/packet.m -o "$tmp/packet.o"
HOME="$tmp/home" odin test "$tmp/apps/desktop" -out:"$tmp/test" -thread-count:4 \
  -define:ODIN_TEST_INLINE=true -define:ODIN_TEST_TRACK_MEMORY=false \
  -define:ODIN_TEST_NAMES=main.native_wheel
