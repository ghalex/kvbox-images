#!/bin/bash
# The root step of make-image.sh (kvbox #253, decision "No macOS image is published…"): writes onto a freshly
# installed macOS VM's data volume what first setup would have written, so a box boots past Setup Assistant with
# SSH on and kvbox-agent running, and nobody ever clicks a screen:
#   - setup done (/var/db/.AppleSetupDone)
#   - the user kvbox: an administrator (SSH is only for com.apple.access_ssh, which holds the admin group), a random
#     password nobody knows, sudo without one, no SSH key (kvbox-agent writes the box's keys at each boot)
#   - Remote Login on (sshd out of launchd's disabled list)
#   - kvbox-agent as a root LaunchDaemon (only root may listen on vsock 52)
#   - integrations (kvbox #274): kvbox-credential, git's helper and /etc/gitconfig, the gh and claude wrappers
#     (rootfs/); the real gh and claude come with provision.sh
# The VM has never booted here. It boots once after this, for provision.sh to install Xcode and Homebrew, which then
# takes out the SSH host keys, logs and history of that boot: each box makes its own.
#   sudo ./setup-disk.sh <vm dir> <dir holding kvbox-agent, kvbox-credential and kvbox-image>
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "setup-disk.sh must run as root (sudo)" >&2; exit 1; }
VM=$1
TOOLS=$2
HERE=$(cd "$(dirname "$0")" && pwd)
USER_NAME=kvbox
USER_ID=501

dev=$(hdiutil attach -nomount -imagekey diskimage-class=CRawDiskImage "$VM/disk.img" | awk '/GUID_partition_scheme/ {print $1}')
dev=${dev#/dev/}
mnt=""
cleanup() {
  [ -n "$mnt" ] && { diskutil unmount "$mnt" >/dev/null 2>&1 || true; rmdir "$mnt" 2>/dev/null || true; }
  hdiutil detach "$dev" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# The APFS container whose physical store is this image, and its volume with the Data role.
container=$(diskutil list | awk -v store="${dev}s2" '/^\/dev\// {d=$1} $0 ~ "Physical Store " store "$" {print d}')
container=${container#/dev/}
[ -n "$container" ] || { echo "no APFS container on $dev" >&2; exit 1; }
vol=$(diskutil apfs list "$container" | awk '/APFS Volume Disk \(Role\):/ && /\(Data\)/ {print $(NF-1)}')
[ -n "$vol" ] || { echo "no data volume in $container" >&2; exit 1; }
mnt=$(mktemp -d /tmp/kvbox-macos.XXXX)
diskutil mount -mountPoint "$mnt" "$vol" >/dev/null
diskutil enableOwnership "$mnt" >/dev/null   # files written below keep root and kvbox as their owners
D=$mnt

touch "$D/private/var/db/.AppleSetupDone"

users=$D/private/var/db/dslocal/nodes/Default/users
guid=$("$TOOLS/kvbox-image" user "$users" "$USER_NAME" "$USER_ID")
chown root:wheel "$users/$USER_NAME.plist"; chmod 600 "$users/$USER_NAME.plist"
admin=$D/private/var/db/dslocal/nodes/Default/groups/admin.plist
if ! plutil -convert xml1 -o - "$admin" | grep -q "<string>$USER_NAME</string>"; then
  plutil -insert users -string "$USER_NAME" -append "$admin"
  plutil -insert groupmembers -string "$guid" -append "$admin"
fi

home=$D/Users/$USER_NAME
mkdir -p "$home/.ssh"
chmod 750 "$home"; chmod 700 "$home/.ssh"
chown -R "$USER_ID:20" "$home"

printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$USER_NAME" > "$D/private/etc/sudoers.d/$USER_NAME"
chown root:wheel "$D/private/etc/sudoers.d/$USER_NAME"; chmod 440 "$D/private/etc/sudoers.d/$USER_NAME"

disabled=$D/private/var/db/com.apple.xpc.launchd/disabled
mkdir -p "$(dirname "$disabled")"
defaults write "$disabled" com.openssh.sshd -bool false
chown root:wheel "$disabled.plist"; chmod 644 "$disabled.plist"

mkdir -p "$D/usr/local/sbin" "$D/Library/LaunchDaemons"
install -o root -g wheel -m 755 "$TOOLS/kvbox-agent" "$D/usr/local/sbin/kvbox-agent"
install -o root -g wheel -m 644 "$HERE/sh.kvbox.agent.plist" "$D/Library/LaunchDaemons/sh.kvbox.agent.plist"

mkdir -p "$D/usr/local/bin" "$D/usr/local/lib/kvbox" "$D/private/etc/kvbox"
chown root:wheel "$D/usr/local/bin" "$D/usr/local/lib" "$D/usr/local/lib/kvbox" "$D/private/etc/kvbox"
chmod 755 "$D/usr/local/bin" "$D/usr/local/lib" "$D/usr/local/lib/kvbox" "$D/private/etc/kvbox"
install -o root -g wheel -m 755 "$TOOLS/kvbox-credential" "$D/usr/local/bin/kvbox-credential"
ln -sfn ../../bin/kvbox-credential "$D/usr/local/lib/kvbox/git-credential-kvbox"
install -o root -g wheel -m 755 "$HERE/rootfs/usr/local/bin/gh" "$D/usr/local/bin/gh"
install -o root -g wheel -m 755 "$HERE/rootfs/usr/local/bin/claude" "$D/usr/local/bin/claude"
install -o root -g wheel -m 644 "$HERE/rootfs/etc/gitconfig" "$D/private/etc/gitconfig"

echo "Set up: setup done, user $USER_NAME (key only, sudo), Remote Login on, kvbox-agent and the integrations installed"
