#!/usr/bin/env bash
# Builds the macOS kvbox-agent (kvbox #253) on a Mac with the Xcode Command Line Tools, for every macOS a box may
# run (14 and up). It runs inside the guest, so it needs no entitlement: an ad hoc signature is what Apple silicon
# asks of any binary.
#   ./build.sh [out dir]        default: this folder
set -euo pipefail
cd "$(dirname "$0")"
out=${1:-.}
swiftc -O -target arm64-apple-macos14 -o "$out/kvbox-agent" kvbox-agent.swift
codesign --force --sign - "$out/kvbox-agent"
echo "Built $out/kvbox-agent"
