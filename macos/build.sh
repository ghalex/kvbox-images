#!/usr/bin/env bash
# Builds the two programs of the macOS image (kvbox #253) on a Mac with the Xcode Command Line Tools:
#   kvbox-agent   runs inside the guest (macOS 14 and up), an ad hoc signature as Apple silicon asks of any binary
#   kvbox-image   runs on the host for make-image.sh; its install and its run boot a VM, so it carries the
#                 virtualization entitlement (an ad hoc signature: it runs only on the Mac that built it)
#   ./build.sh [out dir]        default: this folder
set -euo pipefail
cd "$(dirname "$0")"
out=${1:-.}
swiftc -O -target arm64-apple-macos14 -o "$out/kvbox-agent" kvbox-agent.swift kvbox-agent-volumes.swift
codesign --force --sign - "$out/kvbox-agent"
swiftc -O -o "$out/kvbox-image" kvbox-image.swift kvbox-image-run.swift
codesign --force --sign - --entitlements kvbox-image.entitlements "$out/kvbox-image"
echo "Built $out/kvbox-agent and $out/kvbox-image"
