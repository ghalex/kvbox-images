#!/usr/bin/env bash
# Builds the three programs of the macOS image (kvbox #253) on a Mac with the Xcode Command Line Tools:
#   kvbox-agent   runs inside the guest (macOS 14 and up), an ad hoc signature as Apple silicon asks of any binary
#   kvbox-credential   runs inside the guest: asks the host for an integration's credential (kvbox #274)
#   kvbox-image   runs on the host for make-image.sh; its install and its run boot a VM, so it carries the
#                 virtualization entitlement (an ad hoc signature: it runs only on the Mac that built it)
#   ./build.sh [out dir]        default: this folder
#   ./build.sh <out dir> agent  kvbox-agent alone
set -euo pipefail
cd "$(dirname "$0")"
out=${1:-.}
swiftc -O -target arm64-apple-macos14 -o "$out/kvbox-agent" kvbox-agent.swift kvbox-agent-volumes.swift kvbox-agent-update.swift kvbox-agent-resolver.swift kvbox-agent-integrations.swift
codesign --force --sign - "$out/kvbox-agent"
# A host keeps the current agent to give it to boxes made from an older image (install-server.sh): nothing else is needed for that.
if [ "${2:-}" = agent ]; then
  echo "Built $out/kvbox-agent"
  exit 0
fi
swiftc -O -target arm64-apple-macos14 -o "$out/kvbox-credential" kvbox-credential.swift
codesign --force --sign - "$out/kvbox-credential"
swiftc -O -o "$out/kvbox-image" kvbox-image.swift kvbox-image-run.swift
codesign --force --sign - --entitlements kvbox-image.entitlements "$out/kvbox-image"
echo "Built $out/kvbox-agent, $out/kvbox-credential and $out/kvbox-image"
