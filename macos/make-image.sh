#!/bin/bash
# Makes the macOS base image on this Mac (kvbox #253, decision "No macOS image is published: kvbox-images holds
# only the recipe, each Mac host builds its own"): installs macOS from Apple's restore image into a VM, takes out
# its recovery partition, and sets it up for kvbox without booting it (setup-disk.sh, asks for sudo). The result is
# <images dir>/macos-<macOS version>.vm/ (disk.img, aux.img, hardware-model, image.json), the folder kvbox-server's
# vz driver takes as an image. About 10 minutes with the restore image at hand, plus its 19 GB download without.
#   ./make-image.sh <images dir> [restore.ipsw]
#       a restore image that exists is used (and kept); one named that does not exist is downloaded there and
#       kept; none named: the newest this Mac supports, downloaded for this build and removed after
# Needs Apple silicon, macOS 14 or later and the Xcode Command Line Tools (swiftc).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ $# -ge 1 ] || { echo "usage: make-image.sh <images dir> [restore.ipsw]" >&2; exit 2; }
OUT=$1
IPSW=${2:-}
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

version=$(plutil -extract macos raw "$work/vm/image.json")
dest=$OUT/macos-$version.vm
[ ! -e "$dest" ] || { echo "$dest exists already; remove it first to build it again" >&2; exit 1; }
mv "$work/vm" "$dest"
rm "$work/kvbox-agent" "$work/kvbox-image"
rmdir "$work"
done_ok=1
echo "The macOS image is $dest"
