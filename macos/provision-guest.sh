#!/bin/bash
# What provision.sh runs inside the image's VM while it is up for the one boot of its build (kvbox #266), as the
# user kvbox, who has sudo without a password. One step per call, so the host can say which one failed:
#   online     checks the VM reaches the internet, which the simulator's and Homebrew's downloads need
#   unpack     Xcode from the host, a `ditto -c` archive on stdin, into /Applications/Xcode.app
#   xcode      checks its signature, makes it the active developer directory, accepts the licence, installs the
#              first-launch components, sets the time zone to GMT, and links /Applications/Xcode_<version>.app to it (CI scripts look for
#              that name first)
#   simulator  the iOS simulator runtime of this Xcode, downloaded from Apple
#   homebrew   Homebrew in /opt/homebrew, on kvbox's PATH in every shell, with Xcode the developer directory
#              again (Homebrew's installer adds the Command Line Tools and switches to them)
#   integrations  gh (Homebrew's) and Claude Code (its own installer), behind the wrappers setup-disk.sh put in
#              /usr/local/bin, which hand them the owner's connected accounts (kvbox #274); checks that the wrappers
#              come first in every shell and that git asks kvbox's helper, and no keychain, for GitHub
#   report     what went in, one name=value per line, for image.json
#   clean      takes out what this boot left, so every box starts as a machine that never ran: see clean() below
# Runs under macOS's bash 3.2.
set -euo pipefail
XCODE=/Applications/Xcode.app
DEVELOPER=$XCODE/Contents/Developer
BREW=/opt/homebrew/bin/brew

online() {
  local try
  for try in 1 2 3 4 5 6; do
    if curl -fsI -m 10 -o /dev/null https://www.apple.com; then return 0; fi
    sleep 5
  done
  echo "this VM cannot reach the internet (asked https://www.apple.com for a minute)" >&2
  exit 1
}

unpack() {
  sudo rm -rf "$XCODE"
  # Compressed on disk as an installed Xcode is: a third of the room, and the signature holds.
  sudo ditto -x --hfsCompression - "$XCODE"
}

xcode() {
  # The App Store's receipt names the account that got Xcode on the host. It is no part of the signature.
  sudo rm -rf "$XCODE/Contents/_MASReceipt"
  codesign --verify --strict "$XCODE"
  sudo xcode-select -s "$DEVELOPER"
  sudo xcodebuild -license accept
  sudo xcodebuild -runFirstLaunch
  # macOS installs with the Pacific time zone. A box's is GMT, as a Linux box's is (systemsetup has no "UTC",
  # and says an error -99 that means nothing when no one is logged in).
  sudo systemsetup -settimezone GMT 2>&1 | grep -v 'Error:-99' || true
  [ "$(readlink /etc/localtime)" = /var/db/timezone/zoneinfo/GMT ]
  local version
  version=$(xcodebuild -version | awk '/^Xcode/ {print $2}')
  sudo ln -sfn Xcode.app "/Applications/Xcode_$version.app"
}

simulator() {
  # xcodebuild ends well also when Apple's list of downloads did not answer ("No downloadable was found"), so the
  # proof is the runtime being listed. Three tries at most: one that fails late has downloaded up to 17 GB.
  local try
  for try in 1 2 3; do
    if xcrun simctl list runtimes | grep -q '^iOS '; then return 0; fi
    xcodebuild -downloadPlatform iOS || true
    if xcrun simctl list runtimes | grep -q '^iOS '; then return 0; fi
    sleep 30
  done
  echo "Apple offered no iOS simulator runtime for this Xcode" >&2
  exit 1
}

homebrew() {
  local installer
  installer=$(mktemp)
  curl -fsSL --retry 3 -o "$installer" https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh
  NONINTERACTIVE=1 /bin/bash "$installer"
  rm -f "$installer"
  # zsh reads .zshenv for every shell, also the one of `ssh box 'brew …'`; a login shell then has /etc/zprofile
  # put the system's folders first again, so .zprofile says it once more.
  local line="[ -x $BREW ] && eval \"\$($BREW shellenv)\"" file
  for file in .zshenv .zprofile; do
    grep -qsF "$line" "$HOME/$file" || echo "$line" >> "$HOME/$file"
  done
  sudo xcode-select -s "$DEVELOPER"
  "$BREW" --version >/dev/null
}

integrations() {
  NONINTERACTIVE=1 "$BREW" install gh
  local installer
  installer=$(mktemp)
  curl -fsSL --retry 3 -o "$installer" https://claude.ai/install.sh
  /bin/bash "$installer"
  rm -f "$installer"
  # The wrappers win over Homebrew's gh and over ~/.local/bin/claude, which Claude Code updates in place: their
  # folder goes first, ~/.local/bin last. After the line homebrew() wrote, and in .zshrc too, after anything an
  # installer added there. -U: a folder is listed once, however many shells are inside each other.
  local line='typeset -U path; path=(/usr/local/bin $path $HOME/.local/bin)' file
  for file in .zshenv .zprofile .zshrc; do
    grep -qsF "$line" "$HOME/$file" || echo "$line" >> "$HOME/$file"
  done
  "$BREW" list --versions gh
  "$HOME/.local/bin/claude" --version
  # It runs, and says that nobody answers it: this VM's host is not a kvbox-server.
  local said
  said=$(/usr/local/bin/kvbox-credential github) || true
  [[ $said == *'"unavailable"'* ]] || { echo "kvbox-credential does not run here (it said '$said')" >&2; exit 1; }
  wrapper_first gh
  wrapper_first claude
  kvbox_helper_alone github.com
  kvbox_helper_alone gist.github.com
}

# The wrapper is what each kind of shell runs, started with the bare PATH sshd gives.
wrapper_first() {
  local how found
  for how in "zsh -c" "zsh -lc" "zsh -ic" "zsh -lic" "bash -lc"; do
    # $how is a shell and its flags, two words
    found=$(env -i HOME="$HOME" USER=kvbox PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/$how "command -v $1" 2>/dev/null < /dev/null | tail -1) || true
    [ "$found" = "/usr/local/bin/$1" ] || { echo "$how runs '$found' for $1, not kvbox's /usr/local/bin/$1" >&2; exit 1; }
  done
}

# Apple's git reads /etc/gitconfig, and asks kvbox's helper alone: one more (Xcode's config names osxkeychain) would
# be given the token to keep. Nobody answers the helper in this VM, so git tries every one it has.
kvbox_helper_alone() {
  local trace
  trace=$(printf 'protocol=https\nhost=%s\n\n' "$1" | GIT_TRACE=1 GIT_TERMINAL_PROMPT=0 /usr/bin/git credential fill 2>&1) || true
  if ! echo "$trace" | grep -q git-credential-kvbox || echo "$trace" | grep -q osxkeychain; then
    echo "$trace" >&2
    echo "git does not ask kvbox's credential helper alone for $1" >&2
    exit 1
  fi
}

report() {
  xcodebuild -version | awk '/^Xcode/ {print "xcode=" $2} /^Build version/ {print "xcodeBuild=" $3}'
  # "iOS 27.2 (27.2 - 24B8117) - com.apple…": the newest one listed
  xcrun simctl list runtimes | awk '/^iOS / {v=$2} END {if (v != "") print "iosSimulator=" v}'
  echo "homebrew=$("$BREW" --version | awk 'NR==1 {print $2}')"
}

# A box is a clone of this disk with another machine identity and network card. What stays here would be the same
# in every box, so nothing that names this boot may stay: the build's SSH key, the SSH host keys (sshd makes a
# box's own at its first connection), the names and network settings macOS gave this VM (made again at a boot),
# its DHCP lease and IPv6 keys, histories and logs. And what only takes room: the installers' downloads.
# The last thing done over SSH: a connection after it would make host keys again.
clean() {
  "$BREW" cleanup --prune=all -s >/dev/null 2>&1 || true
  rm -rf "$HOME/Library/Caches/Homebrew" "$HOME/Library/Logs/Homebrew"
  rm -rf "$HOME/Library/Caches/com.apple.dt.Xcode" "$HOME/Library/Caches/com.apple.dt.xcodebuild" "$HOME/Library/Developer/Xcode/DerivedData"
  rm -rf "$HOME"/Library/Logs/* "$HOME"/Library/Preferences/ByHost/*
  rm -f "$HOME/.ssh/authorized_keys" "$HOME/.ssh/known_hosts" "$HOME/.zsh_history" "$HOME/.bash_history" "$HOME/.lesshst" "$HOME/.viminfo"
  rm -rf "$HOME/.zsh_sessions" "$HOME/.bash_sessions"
  # What gh and Claude Code wrote about this machine when they were installed and asked their version (Claude Code
  # keeps an id of its own in .claude.json). The program itself is in .local/share/claude and stays.
  rm -f "$HOME"/.claude.json*
  rm -rf "$HOME/.claude" "$HOME/.cache/claude" "$HOME/.local/state/claude" "$HOME"/Library/Caches/claude*
  rm -rf "$HOME/.config/gh" "$HOME/.local/state/gh" "$HOME/.local/share/gh" "$HOME/.cache/gh"
  sudo /bin/bash -s <<'ROOT'
set -u
rm -rf /Library/Caches/com.apple.dt.Xcode /var/root/Library/Caches/com.apple.dt.Xcode /var/root/Library/Caches/com.apple.dt.xcodebuild
rm -f /var/root/.zsh_history /var/root/.bash_history /var/root/.lesshst /var/root/.viminfo
rm -rf /var/root/.zsh_sessions /var/root/.bash_sessions /var/root/Library/Preferences/ByHost/*
rm -f /Library/Preferences/SystemConfiguration/preferences.plist /Library/Preferences/SystemConfiguration/preferences.plist.old
rm -f /Library/Preferences/SystemConfiguration/NetworkInterfaces.plist
rm -f /Library/Preferences/SystemConfiguration/com.apple.network.identification.plist
rm -rf /var/db/dhcpclient/* /var/db/sudo/ts/*
rm -rf /Library/Logs/DiagnosticReports/* /var/log/asl/* /var/log/DiagnosticMessages/* /var/log/powermanagement/*
find /var/log /Library/Logs -type f \( -name '*.gz' -o -name '*.bz2' -o -name '*.[0-9]' \) -delete 2>/dev/null
find /var/log /Library/Logs -type f -exec sh -c ': > "$1"' _ {} \; 2>/dev/null
log erase --all >/dev/null 2>&1
rm -f /etc/ssh/ssh_host_*
rm -f /tmp/kvbox-provision.sh
sync
ROOT
}

case ${1:-} in
  online | unpack | xcode | simulator | homebrew | integrations | report | clean) "$1" ;;
  *) echo "usage: provision-guest.sh online|unpack|xcode|simulator|homebrew|integrations|report|clean" >&2; exit 2 ;;
esac
