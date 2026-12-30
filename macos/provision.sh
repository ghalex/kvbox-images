#!/bin/bash
# The step of make-image.sh after the root one (kvbox #266, decision "The macOS base image carries Xcode and
# Homebrew…"): boots the image's VM once on this Mac, with no window and no sudo, and installs into it what every
# box then has from its first second: this Mac's Xcode (copied, never downloaded), its licence accepted and its
# first-launch components, the iOS simulator runtime, Homebrew, gh and Claude Code. Then it takes out what that boot left
# (provision-guest.sh clean), powers the VM off and writes what went in into the image's image.json.
#   ./provision.sh <work dir> <Xcode.app of this Mac>
#       <work dir> holds vm/ (set up by setup-disk.sh) and kvbox-image (build.sh)
# The guest is reached as a box is: its kvbox-agent, over vsock, is given an SSH key made for this build, and the
# rest is SSH to the address this Mac's DHCP gave the VM's network card. About 10 minutes on a fast line: most of
# it is the simulator's 17 GB download. What the installers say goes to <work dir>/provision.log, which is kept
# when a step fails (make-image.sh then moves it to $KVBOX_BUILD_LOG).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ $# -eq 2 ] || { echo "usage: provision.sh <work dir> <Xcode.app of this Mac>" >&2; exit 2; }
XCODE=$2
cd "$1"   # every path below is short: a Unix socket's cannot pass 104 bytes
LOG=provision.log
: > "$LOG"

doing="starting"
vm_pid=""
exec 3>&1 4>&2
finish() {
  local status=$?
  set +e           # nothing below may end this before the VM is off: a log with no line in it fails its grep
  exec 1>&3 2>&4   # a step that failed had both going to the log
  if [ $status -ne 0 ]; then
    echo "Setting up the image stopped while $doing. The last the step said (all of it is in ${KVBOX_BUILD_LOG:-$PWD/$LOG}):" >&2
    tr '\r' '\n' < "$LOG" | grep -v '^[[:space:]]*$' | tail -3 | sed 's/^/  /' >&2
  fi
  if [ -n "$vm_pid" ] && kill -0 "$vm_pid" 2>/dev/null; then
    echo "Powering the image's VM off"
    ./kvbox-image agent agent.sock '{"op":"poweroff"}' >/dev/null 2>&1 || kill -TERM "$vm_pid" 2>/dev/null || true
    wait_for_end || { kill -TERM "$vm_pid" 2>/dev/null || true; wait_for_end || true; }
  fi
  rm -f build-key build-key.pub agent.sock
  exit $status
}
trap finish EXIT
trap 'exit 130' INT TERM

# The VM's end, for up to two minutes: a guest takes about ten seconds to shut down.
wait_for_end() {
  local i
  for i in $(seq 1 120); do
    kill -0 "$vm_pid" 2>/dev/null || return 0
    sleep 1
  done
  return 1
}

agent() { ./kvbox-image agent agent.sock "$1" >> "$LOG" 2>&1; }

guest_ip=""
# Nothing of the operator's own SSH settings: -F /dev/null.
guest() {
  ssh -F /dev/null -i build-key -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no \
    -o LogLevel=ERROR -o ConnectTimeout=5 -o ServerAliveInterval=30 "kvbox@$guest_ip" "$@"
}
# One step of provision-guest.sh; what it says goes to the log.
step() { guest "/tmp/kvbox-provision.sh $1" < /dev/null >> "$LOG" 2>&1; }

# The address this Mac's DHCP server gave the card: /var/db/dhcpd_leases writes a MAC's bytes without leading zeros.
# No such file yet (a Mac that never ran a VM) is "no address yet": the caller asks again.
lease_of() {
  local short
  [ -r /var/db/dhcpd_leases ] || return 0
  short=$(echo "$1" | sed -e 's/^0//' -e 's/:0/:/g')
  awk -F= -v hw="1,$short" '$1 ~ /ip_address/ {ip=$2} $1 ~ /hw_address/ && $2 == hw {print ip; exit}' /var/db/dhcpd_leases 2>/dev/null || true
}

xcode_version=$(plutil -extract CFBundleShortVersionString raw "$XCODE/Contents/version.plist")
cpus=$(sysctl -n hw.ncpu)
[ "$cpus" -le 4 ] || cpus=4
memory_mib=$(($(sysctl -n hw.memsize) / 2097152))   # half of this Mac's, 8 GB at most
[ "$memory_mib" -le 8192 ] || memory_mib=8192
mac=$(od -An -N5 -tx1 /dev/urandom | awk 'NF {printf "06:%s:%s:%s:%s:%s", $1, $2, $3, $4, $5}')

doing="starting the image's VM"
echo "Starting the image's VM, to install Xcode and Homebrew into it (about a minute)"
ssh-keygen -q -t ed25519 -N '' -C kvbox-image-build -f build-key
./kvbox-image run vm --vsock agent.sock --mac "$mac" --cpus "$cpus" --memory-mib "$memory_mib" >> "$LOG" 2>&1 &
vm_pid=$!
up=""
for _ in $(seq 1 150); do
  if ! kill -0 "$vm_pid" 2>/dev/null; then
    grep '^kvbox-image:' "$LOG" | tail -1 >&2
    vm_pid=""
    exit 1
  fi
  if [ -S agent.sock ] && ./kvbox-image agent agent.sock '{"op":"ping"}' >/dev/null 2>&1; then up=1; break; fi
  sleep 2
done
[ -n "$up" ] || { echo "kvbox-agent in the VM did not answer within 5 minutes" >&2; exit 1; }

doing="reaching the VM over SSH"
agent "{\"op\":\"authorizedKeys\",\"lines\":[\"$(cat build-key.pub)\"]}"
for _ in $(seq 1 60); do
  guest_ip=$(lease_of "$mac")
  if [ -n "$guest_ip" ] && guest true < /dev/null 2>> "$LOG"; then break; fi
  guest_ip=""
  sleep 2
done
[ -n "$guest_ip" ] || { echo "the VM did not answer over SSH within 2 minutes" >&2; exit 1; }
guest 'cat > /tmp/kvbox-provision.sh && chmod 755 /tmp/kvbox-provision.sh' < "$HERE/provision-guest.sh"

doing="checking that the VM reaches the internet"
step online

doing="copying Xcode into the image"
echo "Copying Xcode $xcode_version from $XCODE into the image (about a minute)"
ditto -c "$XCODE" - 2>> "$LOG" | guest '/tmp/kvbox-provision.sh unpack' >> "$LOG" 2>&1

doing="accepting Xcode's licence and installing its first-launch components"
echo "Accepting Xcode's licence and installing its first-launch components (about a minute)"
step xcode

doing="downloading the iOS simulator runtime"
echo "Downloading the iOS simulator runtime from Apple (about 17 GB: 4 minutes on a fast line, an hour on a slow one)"
step simulator

doing="installing Homebrew"
echo "Installing Homebrew, with the Command Line Tools it asks for (about 2 minutes)"
step homebrew

doing="installing gh and Claude Code, and checking that they and git ask kvbox for their logins"
echo "Installing gh and Claude Code (about a minute)"
step integrations

doing="reading what was installed"
facts=$(guest '/tmp/kvbox-provision.sh report' < /dev/null 2>> "$LOG")
fact() { echo "$facts" | awk -F= -v k="$1" '$1 == k {print $2}'; }
for key in xcode xcodeBuild iosSimulator homebrew; do
  [ -n "$(fact "$key")" ] || { echo "the image does not say its $key" >&2; exit 1; }
  plutil -replace "$key" -string "$(fact "$key")" vm/image.json
done
plutil -replace diskGib -integer $(($(stat -f %z vm/disk.img) >> 30)) vm/image.json
plutil -convert json -r vm/image.json

doing="cleaning what the boot left in the image"
echo "Cleaning what this boot left in the image, and powering it off (about a minute)"
step clean
doing="powering the VM off"
agent '{"op":"poweroff"}'
wait_for_end || { echo "the VM did not power off within 2 minutes" >&2; exit 1; }
wait "$vm_pid" || { echo "the VM did not end cleanly" >&2; vm_pid=""; exit 1; }
vm_pid=""
rm -f "$LOG"
echo "Installed: Xcode $(fact xcode) ($(fact xcodeBuild)), the iOS $(fact iosSimulator) simulator, Homebrew $(fact homebrew), gh, Claude Code"
