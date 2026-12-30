#!/bin/bash
# Makes the macOS base image on this Mac (kvbox #253, decision "No macOS image is published: kvbox-images holds
# only the recipe, each Mac host builds its own"; kvbox #266, decision "The macOS base image carries Xcode and
# Homebrew…"):
#   1. installs macOS from Apple's restore image into a VM with a 128 GiB disk, and takes out its recovery partition
#   2. sets it up for kvbox without booting it (setup-disk.sh, the one step that asks for sudo)
#   3. boots it once and installs this Mac's Xcode, the iOS simulator runtime, Homebrew, gh and Claude Code
#      into it, then takes out what that boot left (provision.sh)
# The result is <images dir>/macos-<macOS version>-xcode<Xcode version>.vm/ (disk.img, aux.img, hardware-model,
# image.json), the folder kvbox-server's vz driver takes as an image; it takes about 46 GB of this Mac's disk.
# About 20 minutes on a fast line with the restore image at hand (17 GB of simulator runtime are downloaded in
# step 3), plus the restore image's 19 GB download without.
#   ./make-image.sh <images dir> [restore.ipsw]
#       a restore image that exists is used (and kept); one named that does not exist is downloaded there and
#       kept; none named: the newest this Mac supports, downloaded for this build and removed after
# A build that fails removes what it made (tens of GB, with the build's SSH key in it). It keeps two things in
# <images dir> for the next run: the restore image it downloaded, when it failed while installing macOS from it
# (.macos-restore.ipsw, used and then removed by the next build that names none) and the log of the step that failed (macos-build-failed.log).
# Needs Apple silicon, macOS 14 or later, and Xcode installed on this Mac (the whole of it, not only the Command
# Line Tools): it is what the image gets, and nothing else can stand in for it.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ $# -ge 1 ] || { echo "usage: make-image.sh <images dir> [restore.ipsw]" >&2; exit 2; }
OUT=$1
IPSW=${2:-}

# Before anything is downloaded: the Xcode this Mac uses, which the image gets.
developer=$(xcode-select -p 2>/dev/null || true)
XCODE=${developer%/Contents/Developer}
if [ "$XCODE" = "$developer" ] || [ ! -f "$XCODE/Contents/version.plist" ]; then
  echo "The macOS image carries Xcode, copied from this Mac, and this Mac has no Xcode (the Command Line Tools alone are not enough)." >&2
  echo "Install Xcode from the App Store, then run this again." >&2
  echo "With Xcode installed already, make it the one this Mac uses first: sudo xcode-select -s /Applications/Xcode.app" >&2
  exit 1
fi
xcode_host=$(plutil -extract CFBundleShortVersionString raw "$XCODE/Contents/version.plist")

# The one root step comes about ten minutes in. The password is asked for now, so the build then runs by itself.
echo "This build needs sudo once, to set up the image's disk. It asks now, so it can run unattended after."
sudo -v
( while sleep 50; do sudo -n -v 2>/dev/null || exit 0; done ) &
keep_sudo=$!

mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
kept_ipsw=$OUT/.macos-restore.ipsw      # a restore image a failed build downloaded
export KVBOX_BUILD_LOG=$OUT/macos-build-failed.log
reused=""
if [ -z "$IPSW" ] && [ -f "$kept_ipsw" ]; then
  echo "Using the restore image an earlier build downloaded ($kept_ipsw)"
  IPSW=$kept_ipsw
  reused=1
fi
work=$(mktemp -d "$OUT/.macos-build.XXXX")   # beside the result: moving it in place is a rename
done_ok=""
finish() {
  kill "$keep_sudo" 2>/dev/null || true
  [ -z "$done_ok" ] || return 0
  set +e
  echo "The build failed." >&2
  if [ -f "$work/vm/restore.ipsw" ] && mv "$work/vm/restore.ipsw" "$kept_ipsw"; then
    echo "The restore image it downloaded is kept for the next run: $kept_ipsw" >&2
  fi
  if [ -s "$work/provision.log" ] && mv "$work/provision.log" "$KVBOX_BUILD_LOG"; then
    echo "The log of the step that failed: $KVBOX_BUILD_LOG" >&2
  fi
  if rm -rf "$work" 2>/dev/null; then
    echo "What it made was removed." >&2
  else
    echo "What it made could not be removed; remove it by hand: $work" >&2
  fi
}
trap finish EXIT

"$HERE/build.sh" "$work" >/dev/null
if [ -n "$IPSW" ]; then
  "$work/kvbox-image" install "$work/vm" --ipsw "$IPSW"
else
  "$work/kvbox-image" install "$work/vm"
fi
# The image's name is known from here on: say that it exists before the rest of the build, not after it.
dest=$OUT/macos-$(plutil -extract macos raw "$work/vm/image.json")-xcode$xcode_host.vm
[ ! -e "$dest" ] || { echo "$dest exists already; remove it first to build it again" >&2; exit 1; }
"$work/kvbox-image" drop-recovery "$work/vm/disk.img"
echo "Setting up the VM's disk (sudo)"
sudo "$HERE/setup-disk.sh" "$work/vm" "$work"
kill "$keep_sudo" 2>/dev/null || true
"$HERE/provision.sh" "$work" "$XCODE"

macos=$(plutil -extract macos raw "$work/vm/image.json")
xcode=$(plutil -extract xcode raw "$work/vm/image.json")
dest=$OUT/macos-$macos-xcode$xcode.vm
[ ! -e "$dest" ] || { echo "$dest exists already; remove it first to build it again" >&2; exit 1; }
mv "$work/vm" "$dest"
rm "$work/kvbox-agent" "$work/kvbox-credential" "$work/kvbox-image"
rmdir "$work"
done_ok=1
[ -z "$reused" ] || rm -f "$kept_ipsw"
rm -f "$KVBOX_BUILD_LOG"
echo "The macOS image is $dest"
