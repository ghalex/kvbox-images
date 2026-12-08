#!/bin/bash
# Makes the macOS base image on this Mac (kvbox #253, decision "No macOS image is published: kvbox-images holds
# only the recipe, each Mac host builds its own"; kvbox #266, decision "The macOS base image carries Xcode and
# Homebrew…"):
#   1. installs macOS from Apple's restore image into a VM with a 128 GiB disk, and takes out its recovery partition
#   2. sets it up for kvbox without booting it (setup-disk.sh, the one step that asks for sudo)
#   3. boots it once and installs this Mac's Xcode, the iOS simulator runtime and Homebrew into it, then takes out
#      what that boot left (provision.sh)
# The result is <images dir>/macos-<macOS version>-xcode<Xcode version>.vm/ (disk.img, aux.img, hardware-model,
# image.json), the folder kvbox-server's vz driver takes as an image; it takes about 46 GB of this Mac's disk.
# About 20 minutes on a fast line with the restore image at hand (17 GB of simulator runtime are downloaded in
# step 3), plus the restore image's 19 GB download without.
#   ./make-image.sh <images dir> [restore.ipsw]
#       a restore image that exists is used (and kept); one named that does not exist is downloaded there and
#       kept; none named: the newest this Mac supports, downloaded for this build and removed after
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

mkdir -p "$OUT"
work=$(mktemp -d "$OUT/.macos-build.XXXX")   # beside the result: moving it in place is a rename
done_ok=""
trap '[ -n "$done_ok" ] || echo "The build failed; what it made is left in $work" >&2' EXIT

"$HERE/build.sh" "$work" >/dev/null
if [ -n "$IPSW" ]; then
  "$work/kvbox-image" install "$work/vm" --ipsw "$IPSW"
else
  "$work/kvbox-image" install "$work/vm"
fi
"$work/kvbox-image" drop-recovery "$work/vm/disk.img"
echo "Setting up the VM's disk (sudo)"
sudo "$HERE/setup-disk.sh" "$work/vm" "$work"
"$HERE/provision.sh" "$work" "$XCODE"

macos=$(plutil -extract macos raw "$work/vm/image.json")
xcode=$(plutil -extract xcode raw "$work/vm/image.json")
dest=$OUT/macos-$macos-xcode$xcode.vm
[ ! -e "$dest" ] || { echo "$dest exists already; remove it first to build it again" >&2; exit 1; }
mv "$work/vm" "$dest"
rm "$work/kvbox-agent" "$work/kvbox-image"
rmdir "$work"
done_ok=1
echo "The macOS image is $dest"
