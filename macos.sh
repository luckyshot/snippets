#!/usr/bin/env bash
#
# macos.sh: idempotent bootstrap for a fresh Apple Silicon Mac.
# Safe to re-run any time: every step checks state before changing it.
#
# Usage (on a fresh Mac, from Terminal):
#   bash <(curl -fsSL https://raw.githubusercontent.com/luckyshot/snippets/main/macos.sh)
# Not "curl | bash": the script asks for input (sudo, SSH passphrase, git identity).
#
# Script questions come first. macOS may still ask for permission or confirmation
# during setup, and an optional walkthrough follows at the end.
#
# ---------------------------------------------------------------------------
# NOTES FOR MAINTAINERS (humans and AI assistants): read before changing anything
# ---------------------------------------------------------------------------
# Goal: one script that turns a freshly formatted Mac into the owner's setup, and
# that can be re-run at any time (after an update, months later) with no harm.
#
# Idempotency rules (the most important part):
#   - Check, then act. Every step either detects "already done" and prints a
#     green ✓, or makes the change. A second run should change nothing.
#   - "defaults write", "git config", "pmset", "scutil --set" are naturally
#     idempotent: writing the same value twice is fine, no check needed.
#   - Appending to a file: only after `grep -qxF "$line" file` says it's missing.
#   - Generated files (LaunchAgents, profiles): compare and rewrite only when the
#     content changed (see write_if_changed).
#   - Never overwrite the user's own data: SSH keys are created once and never
#     touched again; ~/.ssh/config is append-only.
#   - Installs: check what's installed first, then install only what's missing.
#   - Replacing something (e.g. Ice -> Thaw): uninstall the old one if present,
#     so machines set up with an older version of this script converge too.
#
# Robustness rules:
#   - Target: Apple Silicon, macOS 26+, run by the bash 3.2 that ships with
#     macOS (the script runs before Homebrew exists). So: no mapfile, no
#     associative arrays, no ${var,,}; guard "${arr[@]}" on possibly empty arrays
#     with set -u.
#   - Use `grep -q pattern <<<"$(cmd)"`, never `cmd | grep -q`: with pipefail,
#     grep -q exiting early can SIGPIPE cmd and turn a match into "no match".
#   - Failure policy: tools later steps depend on (FORMULAE) must install or the
#     script stops (die). Everything optional uses warn, which is collected and
#     repeated at the end. A function called as `f || true` runs with set -e
#     disabled inside, so it must check each step itself (see install_github_dmg).
#   - Every user prompt lives in section 1. Don't add questions later on: the
#     owner starts the script and walks away. The one exception is the optional
#     guided walkthrough of manual steps at the very end (see step()), for what
#     macOS doesn't let a script change. New manual steps go there, as a step.
#
# Verifying changes:
#   - macOS settings keys change between releases and many are undocumented.
#     Before adding a `defaults` key, check it still works on the current macOS
#     (search for recent sources). If it can't be confirmed, make it best-effort
#     with a warn fallback and say so in a comment.
#   - Run `shellcheck` and `bash -n` after every change. The real test is a run on
#     a Mac, ideally twice in a row (the second run must be all ✓).
#
# This file is public: never hardcode names, emails, hostnames, keys or internal
# tool names. Ask for personal values at runtime (see "Git identity").
# The owner is the sole author: don't add AI co-author or attribution lines.
#
# Deliberate decisions (don't "fix" these without asking the owner):
#   - No step may require Full Disk Access for Terminal (it's easy to forget to
#     revoke). That's why Spotlight folder exclusions were removed.
#   - Never disable SIP or Gatekeeper; never touch swap (macOS manages it).
#   - Ice was replaced by Thaw (Ice is unmaintained and broken on macOS 26+).
#     The Thaw cask is chosen by macOS version (see THAW_V3_MIN_MACOS).
#   - Siri and Apple Intelligence are off. Bluetooth is off. Natural scrolling is
#     off. The top row stays media keys. Firefox is the default browser.
#   - The Dock is exactly the DOCK_APPS list; the wallpaper is plain black.
#   - Battery charge limit (80%) is a manual step: macOS 26.4+ has it built in, but
#     with no documented CLI. Third-party limiters (batt, AlDente) were rejected:
#     a root daemon isn't worth it for a one-time setting.
#   - Login shell stays zsh for now (switching to Homebrew bash 5 was discussed,
#     not decided).
#   - Apps from GITHUB_DMG_APPS only update when this script is re-run; Homebrew
#     packages update weekly through the LaunchAgent in section 11.
# ---------------------------------------------------------------------------

set -euo pipefail

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

# Required by later steps: a failure here stops the script.
FORMULAE=(
  node            # required by pi.dev
  defaultbrowser  # sets the default browser from the CLI
  dockutil        # rebuilds the Dock
  jq              # parses GitHub release JSON
  blueutil        # Bluetooth on/off from the CLI
  duti            # sets default apps for file types
  htop            # process viewer
  btop            # resource monitor
)

# Nice to have: a failure is reported at the end and the script carries on.
CASKS=(
  firefox
  google-chrome
  vlc
  loop            # window manager (MrKai77/Loop)
  macshot         # screenshots and screen recording (sw33tLie/macshot)
  vscodium
  handy           # handy.computer (community-maintained cask)
  syncthing-app   # renamed from "syncthing"; the plain formula is the CLI-only daemon
  claude
  chatgpt
  rustdesk
  netbirdio/tap/netbird-ui   # official NetBird tap: UI + daemon
  lulu            # outbound firewall (Objective-See)
  maccy           # clipboard history
  stats           # CPU/RAM/network in the menu bar
)
# Thaw (menu bar manager) is handled separately: the right cask depends on the macOS version.

# Apps only published as a .dmg on GitHub Releases: "owner/repo|App Name"
GITHUB_DMG_APPS=(
  "luckyshot/disk-analyzer-lite|Disk Analyzer Lite"
  "luckyshot/youget|YouGet"
  "luckyshot/teext|Teext"
  "luckyshot/screeen|Screeen"
)

# Chrome Web Store extension IDs (the last part of the store URL).
CHROME_EXTENSIONS=(
  nngceckbapebfimnlniiiahkandclblb   # Bitwarden
  ddkjiahejlhfcafbddmgiahcphecmpfh   # uBlock Origin Lite
  mdjildafknihdffpkfmmpnpoiajfjnjd   # Consent-O-Matic
)

PI_NPM_PACKAGE="@earendil-works/pi-coding-agent"

# Thaw 3 is the rewrite for macOS 27's single-window menu bar; Thaw 2 only covers up to macOS 26.
THAW_V3_MIN_MACOS=27

DEFAULT_BROWSER="firefox"
DEFAULT_BROWSER_APP="/Applications/Firefox.app"

# Plain text and Markdown open in Teext.
TEXT_EDITOR_ID="io.github.luckyshot.teext"
TEXT_EDITOR_APP="/Applications/Teext.app"
TEXT_EXTENSIONS=(md txt)

# Finder is always first and can't be removed, so it's not listed here.
DOCK_APPS=(
  /Applications/Firefox.app
  /Applications/VSCodium.app
  /System/Applications/Utilities/Terminal.app
)

SSH_KEY="$HOME/.ssh/id_ed25519"
WALLPAPER="$HOME/Pictures/black.png"
SCREENSHOTS_DIR="$HOME/Pictures/Screenshots"
NO_AI_PROFILE_ID="local.no-apple-intelligence"

# Keyboard repeat: lower is faster. macOS UI minimum is 2 / 15.
KEY_REPEAT=2
INITIAL_KEY_REPEAT=15

# Pointer size: 1.0 is normal, 4.0 is the maximum.
CURSOR_SIZE=1.5

# Weekly Homebrew update + upgrade + cleanup (launchd runs it on wake if the Mac was asleep).
BREW_MAINT_LABEL="local.brew-maintenance"
BREW_MAINT_SCRIPT="$HOME/.local/bin/brew-maintenance"
BREW_MAINT_PLIST="$HOME/Library/LaunchAgents/$BREW_MAINT_LABEL.plist"
BREW_MAINT_LOG="$HOME/Library/Logs/brew-maintenance.log"
BREW_MAINT_WEEKDAY=1   # 0 = Sunday, 1 = Monday...
BREW_MAINT_HOUR=13
BREW_CLEANUP_DAYS=30   # keep downloads/old versions this long, in case an upgrade breaks something

BREW_PREFIX="/opt/homebrew"
FIREWALL="/usr/libexec/ApplicationFirewall/socketfilterfw"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

WARNINGS=()
log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*" >&2; WARNINGS+=("$*"); }
die()  { printf '\033[1;31m  ✗\033[0m %s\n' "$*" >&2; exit 1; }

# Rename on the same filesystem without treating an existing directory as a
# destination to move into.
rename_path() {
  /usr/bin/perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\n"' "$1" "$2"
}

# Returns 0 on change, 1 if unchanged, and 2 on failure.
write_if_changed() {
  local file="$1" content="$2" tmp existing
  if [[ -f "$file" ]]; then
    existing=$(cat "$file") || return 2
    [[ "$existing" != "$content" ]] || return 1
  fi
  mkdir -p "${file%/*}" || return 2
  tmp=$(mktemp "$file.XXXXXX") || return 2
  if ! printf '%s\n' "$content" > "$tmp" || ! rename_path "$tmp" "$file"; then
    rm -f "$tmp"
    return 2
  fi
}

# Note on style: "grep -q <<<$(cmd)" instead of "cmd | grep -q". With pipefail,
# grep -q exiting early can SIGPIPE the writer and turn a match into a false "no match".

[[ "$(uname -s)" == "Darwin" ]] || die "This script only runs on macOS."
[[ "$(uname -m)" == "arm64" ]]  || die "This script assumes Apple Silicon (Homebrew in /opt/homebrew)."
[[ "$EUID" -ne 0 ]]             || die "Run as your normal user, not root. It will ask for sudo."

MACOS_MAJOR=$(sw_vers -productVersion | cut -d. -f1)

# Ask for sudo once and keep it alive until the script exits, so long brew
# installs don't stall waiting for a password halfway through.
sudo -v
while kill -0 "$$" 2>/dev/null; do sudo -n -v || exit; sleep 50; done &
SUDO_KEEPALIVE_PID=$!
trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT

# ---------------------------------------------------------------------------
# 1. Questions first, so the rest can run unattended
# ---------------------------------------------------------------------------

log "FileVault"
FV_STATUS=$(fdesetup status)
if grep -q "FileVault is On" <<<"$FV_STATUS"; then
  ok "enabled"
elif grep -q "Encryption in progress" <<<"$FV_STATUS"; then
  ok "encryption in progress"
else
  printf '  FileVault is off. Enabling it: it asks for your login password and prints a recovery key.\n'
  sudo fdesetup enable -user "$USER"
  warn "FileVault enabled: make sure the recovery key it printed is in your password manager"
fi

log "Computer name"
# The default ("Firstname's MacBook Air") is broadcast on every Wi-Fi network you
# join, so a neutral name is a cheap privacy win. Enter keeps the current one.
CURRENT_NAME=$(scutil --get ComputerName)
read -rp "  Computer name [$CURRENT_NAME]: " NEW_NAME
if [[ -z "$NEW_NAME" ]]; then
  ok "$CURRENT_NAME"
else
  # A local hostname is a single DNS label.
  NEW_HOSTNAME=$(printf '%s' "$NEW_NAME" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -cs 'a-z0-9-' '-' | sed 's/^-*//; s/-*$//')
  [[ -n "$NEW_HOSTNAME" && ${#NEW_HOSTNAME} -le 63 ]] ||
    die "Choose a computer name that yields a hostname of 1–63 ASCII letters, digits or hyphens."
  sudo scutil --set HostName "$NEW_HOSTNAME"
  sudo scutil --set LocalHostName "$NEW_HOSTNAME"
  sudo scutil --set ComputerName "$NEW_NAME"
  ok "renamed to $NEW_NAME ($NEW_HOSTNAME.local)"
fi

log "Git identity"
# Asked, never hardcoded, so this script stays safe to publish. Only read the
# current values if the Command Line Tools exist: on a fresh Mac, /usr/bin/git is
# a stub that pops up an installer dialog.
GIT_NAME="" GIT_EMAIL=""
if xcode-select -p &>/dev/null; then
  GIT_NAME=$(git config --global user.name || true)
  GIT_EMAIL=$(git config --global user.email || true)
fi
while [[ -z "$GIT_NAME" ]];  do read -rp "  Git name: " GIT_NAME; done
while [[ -z "$GIT_EMAIL" ]]; do read -rp "  Git email: " GIT_EMAIL; done
ok "$GIT_NAME <$GIT_EMAIL>"

log "SSH key"
mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
if [[ -f "$SSH_KEY" ]]; then
  ok "$SSH_KEY exists, not touching it"
else
  [[ ! -e "$SSH_KEY.pub" && ! -L "$SSH_KEY.pub" ]] ||
    die "$SSH_KEY.pub exists without its private key. Restore the private key or move the public key aside."
  printf '  Generating an ed25519 key. Use a passphrase: the Keychain remembers it.\n'
  ssh-keygen -t ed25519 -a 100 -C "$USER@$(scutil --get LocalHostName)" -f "$SSH_KEY"
fi
# Git signing and the final summary need the public half; rebuild it if it went missing.
if [[ ! -s "$SSH_KEY.pub" ]]; then
  SSH_PUBLIC_KEY=$(ssh-keygen -y -f "$SSH_KEY") || die "Couldn't read $SSH_KEY"
  write_if_changed "$SSH_KEY.pub" "$SSH_PUBLIC_KEY" || die "Couldn't restore $SSH_KEY.pub"
fi

SSH_CONFIG="$HOME/.ssh/config"
touch "$SSH_CONFIG" && chmod 600 "$SSH_CONFIG"
if ! grep -q "UseKeychain yes" "$SSH_CONFIG"; then
  cat >> "$SSH_CONFIG" <<EOF

Host *
  AddKeysToAgent yes
  UseKeychain yes
  IdentityFile $SSH_KEY
EOF
  ok "Keychain integration added to ~/.ssh/config"
fi
ssh-add --apple-use-keychain "$SSH_KEY" 2>/dev/null || warn "couldn't add the SSH key to the agent (fine if it has no passphrase)"

log "Screen lock"
# Require the password immediately after sleep / screensaver. The old
# com.apple.screensaver defaults stopped working in Ventura; sysadminctl is the
# supported way and asks for your password.
if grep -q "immediate" <<<"$(sysadminctl -screenLock status 2>&1)"; then
  ok "already immediate"
else
  sysadminctl -screenLock immediate -password - || warn "screen lock not set: System Settings > Lock Screen"
fi

printf '\n  Setup will continue. macOS may ask for permissions or confirmation.\n'

# ---------------------------------------------------------------------------
# 2. Homebrew
# ---------------------------------------------------------------------------

log "Homebrew"
if [[ -x "$BREW_PREFIX/bin/brew" ]]; then
  ok "installed"
else
  # Installs the Xcode Command Line Tools too if missing.
  BREW_INSTALLER=$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh) ||
    die "Couldn't download the Homebrew installer."
  NONINTERACTIVE=1 /bin/bash -c "$BREW_INSTALLER"
  unset BREW_INSTALLER
fi

[[ -x "$BREW_PREFIX/bin/brew" ]] || die "Homebrew was not installed at $BREW_PREFIX."
BREW_SHELLENV=$("$BREW_PREFIX/bin/brew" shellenv) || die "Couldn't initialize Homebrew."
eval "$BREW_SHELLENV"
SHELLENV_LINE="eval \"\$($BREW_PREFIX/bin/brew shellenv)\""
grep -qxF "$SHELLENV_LINE" "$HOME/.zprofile" 2>/dev/null || echo "$SHELLENV_LINE" >> "$HOME/.zprofile"

brew analytics off
brew update --quiet
# One update is enough; stop every later "brew install" from updating again.
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1

# ---------------------------------------------------------------------------
# 3. Software
# ---------------------------------------------------------------------------

log "CLI packages"
INSTALLED=$(brew list --formula -1)
MISSING=()
for f in "${FORMULAE[@]}"; do
  if grep -qxF "$f" <<<"$INSTALLED"; then ok "$f"; else MISSING+=("$f"); fi
done
if (( ${#MISSING[@]} )); then brew install "${MISSING[@]}"; fi

log "Apps"
INSTALLED=$(brew list --cask -1)
MISSING=()
for c in "${CASKS[@]}"; do
  # brew list shows the bare token, not "tap/name".
  if grep -qxF "${c##*/}" <<<"$INSTALLED"; then ok "$c"; else MISSING+=("$c"); fi
done
if (( ${#MISSING[@]} )); then
  # --adopt takes over apps you already dragged into /Applications by hand.
  brew install --cask --adopt "${MISSING[@]}" || warn "some apps failed to install, see output above: ${MISSING[*]}"
fi

log "Thaw (menu bar manager)"
# Ice is unmaintained and broken on macOS 26+; replace it if an earlier run installed it.
# Use the stable cask unless this Mac needs Thaw 3 and stable is still on 2.x;
# once Thaw 3 becomes stable, the next run switches back to the stable cask by itself.
if THAW_STABLE_VERSION=$(brew info --cask --json=v2 thaw | jq -er '.casks[0].version'); then
  if (( MACOS_MAJOR >= THAW_V3_MIN_MACOS )) && [[ "$THAW_STABLE_VERSION" == 2.* ]]; then
    THAW_CASK="thaw@beta"; THAW_OTHER="thaw"
  else
    THAW_CASK="thaw"; THAW_OTHER="thaw@beta"
  fi
  if grep -qxF "$THAW_OTHER" <<<"$INSTALLED" && ! brew uninstall --cask "$THAW_OTHER"; then
    warn "couldn't switch from $THAW_OTHER to $THAW_CASK"
  elif grep -qxF "$THAW_CASK" <<<"$INSTALLED" || brew install --cask "$THAW_CASK"; then
    ok "$THAW_CASK"
    if grep -qxF "jordanbaird-ice" <<<"$INSTALLED"; then
      if brew uninstall --cask jordanbaird-ice; then
        ok "removed Ice"
      else
        warn "couldn't remove Ice"
      fi
    fi
  else
    warn "failed to install $THAW_CASK"
  fi
else
  warn "couldn't determine which Thaw version to install"
fi

log "GitHub release apps"
# Installs or updates an app shipped as a .dmg on GitHub Releases, verified
# against the SHA-256 digest GitHub publishes for each release asset.
# Called with "|| true", which turns off set -e inside, so every step checks itself.
install_github_dmg() {
  local repo="$1" app="$2"
  local target="/Applications/$app.app"
  local release latest installed asset url digest tmp copied=false

  release=$(curl -fsSL "https://api.github.com/repos/$repo/releases/latest") || { warn "$app: can't reach GitHub"; return 1; }
  latest=$(jq -er '.tag_name | select(type == "string" and length > 0) | ltrimstr("v")' <<<"$release") ||
    { warn "$app: no valid release found"; return 1; }

  installed=$(defaults read "$target/Contents/Info" CFBundleShortVersionString 2>/dev/null || true)
  if [[ "$installed" == "$latest" ]]; then ok "$app $installed"; return 0; fi

  asset=$(jq -ec '[.assets[] | select(.name | endswith(".dmg"))][0]' <<<"$release") ||
    { warn "$app: no .dmg in release $latest"; return 1; }
  url=$(jq -er '.browser_download_url | select(startswith("https://"))' <<<"$asset") ||
    { warn "$app: invalid download URL"; return 1; }
  digest=$(jq -er '.digest | select(test("^sha256:[0-9a-fA-F]{64}$")) | ltrimstr("sha256:")' <<<"$asset") ||
    { warn "$app: no valid SHA-256 checksum published"; return 1; }

  # Stage next to the destination so both moves are on the same filesystem.
  tmp=$(mktemp -d "/Applications/.macos-bootstrap.XXXXXX") ||
    { warn "$app: couldn't stage an update in /Applications"; return 1; }
  if ! curl -fsSL -o "$tmp/app.dmg" "$url"; then
    warn "$app: download failed"; rm -rf "$tmp"; return 1
  fi
  if ! shasum -a 256 -c - >/dev/null <<<"$digest  $tmp/app.dmg"; then
    warn "$app: checksum mismatch, not installing"; rm -rf "$tmp"; return 1
  fi

  if ! hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$tmp/mount" "$tmp/app.dmg" >/dev/null; then
    warn "$app: couldn't mount the disk image"
    rm -f "$tmp/app.dmg"
    rmdir "$tmp/mount" 2>/dev/null || true
    rmdir "$tmp" || warn "$app: staging directory remains at $tmp"
    return 1
  fi
  [[ -d "$tmp/mount/$app.app" ]] && ditto "$tmp/mount/$app.app" "$tmp/new.app" && copied=true
  if ! hdiutil detach -quiet "$tmp/mount"; then
    warn "$app: couldn't detach the disk image at $tmp/mount"
    return 1
  fi

  if [[ "$copied" != true ]]; then
    warn "$app: couldn't copy the application from the disk image"
    rm -rf "$tmp"
    return 1
  fi
  if [[ -e "$target" || -L "$target" ]] && ! rename_path "$target" "$tmp/previous.app"; then
    warn "$app: couldn't move the existing application aside"
    rm -rf "$tmp"
    return 1
  fi
  if ! rename_path "$tmp/new.app" "$target"; then
    if [[ -e "$tmp/previous.app" || -L "$tmp/previous.app" ]]; then
      if [[ -e "$target" || -L "$target" ]] || ! rename_path "$tmp/previous.app" "$target"; then
        warn "$app: update and rollback failed; previous app is at $tmp/previous.app"
        return 1
      fi
    fi
    warn "$app: couldn't install the update"
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$tmp"
  ok "$app ${installed:+$installed -> }$latest"
}
for entry in "${GITHUB_DMG_APPS[@]}"; do
  install_github_dmg "${entry%%|*}" "${entry#*|}" || true
done

log "Chrome extensions"
# Chrome's "external extensions" mechanism: one JSON file per extension pointing at
# the Web Store. On its next launch Chrome asks to enable each one. No policy or
# profile, so Chrome doesn't show "Managed by your organization" and they can be
# removed normally.
CHROME_EXT_DIR="$HOME/Library/Application Support/Google/Chrome/External Extensions"
for id in "${CHROME_EXTENSIONS[@]}"; do
  if write_if_changed "$CHROME_EXT_DIR/$id.json" \
    '{ "external_update_url": "https://clients2.google.com/service/update2/crx" }'; then
    ok "$id added: enable it in Chrome on its next launch"
  elif [[ $? -eq 1 ]]; then
    ok "$id"
  else
    warn "$id: couldn't write Chrome extension configuration"
  fi
done

log "pi.dev"
if npm ls -g --depth=0 "$PI_NPM_PACKAGE" &>/dev/null; then
  ok "installed"
else
  # --ignore-scripts is what pi's own docs recommend: it doesn't need install hooks.
  npm install -g --ignore-scripts "$PI_NPM_PACKAGE" || warn "pi.dev failed to install"
fi

# ---------------------------------------------------------------------------
# 4. Default apps
# ---------------------------------------------------------------------------

log "Default browser: $DEFAULT_BROWSER"
if grep -qE "^\* ${DEFAULT_BROWSER}$" <<<"$(defaultbrowser)"; then
  ok "already default"
elif [[ -d "$DEFAULT_BROWSER_APP" ]]; then
  # Make sure LaunchServices knows about the freshly installed app.
  "$LSREGISTER" -f "$DEFAULT_BROWSER_APP" || true
  defaultbrowser "$DEFAULT_BROWSER"
  ok "requested: confirm the macOS dialog"
else
  warn "$DEFAULT_BROWSER_APP not installed, default browser unchanged"
fi

log "Text files open in Teext"
if [[ -d "$TEXT_EDITOR_APP" ]]; then
  "$LSREGISTER" -f "$TEXT_EDITOR_APP" || true
  for ext in "${TEXT_EXTENSIONS[@]}"; do
    # duti -x prints the app name, its path and its bundle ID, one per line.
    if [[ "$(duti -x "$ext" 2>/dev/null | sed -n 3p)" == "$TEXT_EDITOR_ID" ]]; then
      ok ".$ext"
    elif duti -s "$TEXT_EDITOR_ID" ".$ext" all; then
      ok ".$ext set"
    else
      warn "couldn't make Teext the default for .$ext: Finder > Get Info > Open with > Change All"
    fi
  done
else
  warn "$TEXT_EDITOR_APP not installed, text file defaults unchanged"
fi

# ---------------------------------------------------------------------------
# 5. Git
# ---------------------------------------------------------------------------

log "Git"
git config --global user.name "$GIT_NAME"
git config --global user.email "$GIT_EMAIL"

# Sign commits and tags with the SSH key (no GPG needed).
ALLOWED_SIGNERS="$HOME/.config/git/allowed_signers"
mkdir -p "$(dirname "$ALLOWED_SIGNERS")"
SIGNER_LINE="$GIT_EMAIL $(cut -d' ' -f1,2 "$SSH_KEY.pub")"
grep -qxF "$SIGNER_LINE" "$ALLOWED_SIGNERS" 2>/dev/null || echo "$SIGNER_LINE" >> "$ALLOWED_SIGNERS"

git config --global gpg.format ssh
git config --global user.signingkey "$SSH_KEY.pub"
git config --global gpg.ssh.allowedSignersFile "$ALLOWED_SIGNERS"
git config --global commit.gpgsign true
git config --global tag.gpgsign true

git config --global init.defaultBranch main
git config --global pull.rebase true
git config --global rebase.autoStash true
git config --global rebase.updateRefs true
git config --global push.autoSetupRemote true    # no more "--set-upstream origin" on first push
git config --global push.followTags true
git config --global fetch.prune true             # drop local refs to deleted remote branches
git config --global fetch.pruneTags true
git config --global rerere.enabled true          # remember conflict resolutions
git config --global merge.conflictStyle zdiff3   # show the common ancestor in conflicts
git config --global diff.algorithm histogram
git config --global diff.colorMoved plain
git config --global diff.renames true
git config --global branch.sort -committerdate
git config --global tag.sort version:refname
git config --global column.ui auto
git config --global help.autocorrect prompt
git config --global commit.verbose true          # show the diff in the commit message editor
git config --global core.autocrlf input

# Global ignore. Git reads ~/.config/git/ignore by default, no core.excludesFile needed.
GIT_IGNORE="$HOME/.config/git/ignore"
for pattern in .DS_Store '._*' .Spotlight-V100 .Trashes .AppleDouble .env.local '*.swp' .idea/; do
  grep -qxF "$pattern" "$GIT_IGNORE" 2>/dev/null || echo "$pattern" >> "$GIT_IGNORE"
done
ok "configured, commits signed with $SSH_KEY.pub"

# ---------------------------------------------------------------------------
# 6. Security
# ---------------------------------------------------------------------------

log "Security"

sudo "$FIREWALL" --setglobalstate on >/dev/null
sudo "$FIREWALL" --setstealthmode on >/dev/null   # don't answer pings / port probes
ok "firewall + stealth mode on"

if grep -q "enabled" <<<"$(spctl --status 2>&1)"; then
  ok "Gatekeeper enabled"
else
  warn "Gatekeeper is DISABLED. Re-enable in System Settings > Privacy & Security."
fi

if grep -q "enabled" <<<"$(csrutil status 2>&1)"; then
  ok "System Integrity Protection enabled"
else
  warn "SIP is DISABLED. Re-enable from Recovery (csrutil enable)."
fi

# Automatic updates, including background security responses (XProtect, RSR).
SU_PLIST="/Library/Preferences/com.apple.SoftwareUpdate"
sudo defaults write "$SU_PLIST" AutomaticCheckEnabled -bool true
sudo defaults write "$SU_PLIST" AutomaticDownload -bool true
sudo defaults write "$SU_PLIST" ConfigDataInstall -bool true
sudo defaults write "$SU_PLIST" CriticalUpdateInstall -bool true
sudo defaults write /Library/Preferences/com.apple.commerce AutoUpdate -bool true
ok "automatic updates on"

# Touch ID for sudo. sudo_local survives OS updates (unlike editing /etc/pam.d/sudo).
SUDO_LOCAL="/etc/pam.d/sudo_local"
if grep -qs "^auth.*pam_tid.so" "$SUDO_LOCAL"; then
  ok "Touch ID for sudo already on"
else
  echo "auth       sufficient     pam_tid.so" | sudo tee -a "$SUDO_LOCAL" >/dev/null
  ok "Touch ID for sudo enabled"
fi

# Show all file extensions: avoids "invoice.pdf.app" style tricks.
defaults write NSGlobalDomain AppleShowAllExtensions -bool true

# ---------------------------------------------------------------------------
# 7. Privacy
# ---------------------------------------------------------------------------

log "Privacy"

# Don't send diagnostics / crash data to Apple or app developers
DIAG_PLIST="/Library/Application Support/CrashReporter/DiagnosticMessagesHistory.plist"
sudo defaults write "$DIAG_PLIST" AutoSubmit -bool false
sudo defaults write "$DIAG_PLIST" ThirdPartyDataSubmit -bool false
defaults write com.apple.AdLib allowApplePersonalizedAdvertising -bool false
ok "analytics sharing and personalised ads off"

# No guest account, and the login screen asks for a username instead of listing users
sudo sysadminctl -guestAccount off 2>/dev/null || warn "couldn't disable the guest account"
sudo defaults write /Library/Preferences/com.apple.loginwindow SHOWFULLNAME -bool true
ok "guest account off, login screen hides user list"

# Stop advertising this Mac's services over Bonjour on every network.
# Discovering other devices (printers, AirPlay targets) still works.
sudo defaults write /Library/Preferences/com.apple.mDNSResponder.plist NoMulticastAdvertisements -bool true
ok "Bonjour advertising off"

# Look Up / Spotlight suggestions send what you type to Apple (this also removes
# Siri Suggestions from Spotlight results)
defaults write com.apple.lookup.shared LookupSuggestionsDisabled -bool true
ok "Look Up / Spotlight suggestions off"

# Firefox: system-wide policies survive Firefox updates and profile resets.
FF_PLIST="/Library/Preferences/org.mozilla.firefox"
sudo defaults write "$FF_PLIST" EnterprisePoliciesEnabled -bool true
sudo defaults write "$FF_PLIST" DisableTelemetry -bool true
sudo defaults write "$FF_PLIST" DisableFirefoxStudies -bool true
sudo defaults write "$FF_PLIST" DisablePocket -bool true
sudo defaults write "$FF_PLIST" DisableFeedbackCommands -bool true
sudo defaults write "$FF_PLIST" FirefoxHome__SponsoredTopSites -bool false
sudo defaults write "$FF_PLIST" FirefoxHome__SponsoredPocket -bool false
sudo defaults write "$FF_PLIST" FirefoxSuggest__SponsoredSuggestions -bool false
sudo defaults write "$FF_PLIST" FirefoxSuggest__ImproveSuggest -bool false
sudo defaults write "$FF_PLIST" OfferToSaveLogins -bool false   # use a dedicated password manager instead
ok "Firefox telemetry, studies, Pocket and sponsored content off (check about:policies)"

# Siri off: assistant, "Hey Siri", menu bar icon, and sharing recordings with Apple
defaults write com.apple.assistant.support "Assistant Enabled" -bool false
defaults write com.apple.assistant.support "Siri Data Sharing Opt-In Status" -int 2
defaults write com.apple.Siri VoiceTriggerUserEnabled -bool false
defaults write com.apple.Siri StatusMenuVisible -bool false
defaults write com.apple.Siri UserHasDeclinedEnable -bool true
ok "Siri off"

# Apple Intelligence. Two layers, because Apple keeps moving the switch:
# 1) the user opt-in flag (works on macOS 15; harmless if ignored on later versions)
defaults write com.apple.CloudSubscriptionFeatures.optIn "545129924" -bool false
# 2) a configuration profile with Apple's documented restrictions, plus a block on
#    re-downloading the ~12 GB of models. Without MDM, macOS won't install a profile
#    silently: the script opens it and you approve it in System Settings.
if grep -qF "$NO_AI_PROFILE_ID" <<<"$(sudo profiles show -type configuration 2>/dev/null || true)"; then
  ok "Apple Intelligence profile installed"
else
  NO_AI_PROFILE="$HOME/Downloads/no-apple-intelligence.mobileconfig"
  BLOCKED_URL="https://127.0.0.1:9/blocked/"   # closed local port: model downloads fail
  cat > "$NO_AI_PROFILE" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>PayloadDisplayName</key><string>No Apple Intelligence</string>
  <key>PayloadDescription</key><string>Turns off Apple Intelligence features and blocks model downloads. Remove to undo.</string>
  <key>PayloadIdentifier</key><string>$NO_AI_PROFILE_ID</string>
  <key>PayloadUUID</key><string>6F1C2B0E-3D4A-4E8B-9C11-0A7E5D2F9B31</string>
  <key>PayloadType</key><string>Configuration</string>
  <key>PayloadScope</key><string>System</string>
  <key>PayloadVersion</key><integer>1</integer>
  <key>PayloadContent</key>
  <array>
    <dict>
      <key>PayloadDisplayName</key><string>Apple Intelligence restrictions</string>
      <key>PayloadIdentifier</key><string>$NO_AI_PROFILE_ID.restrictions</string>
      <key>PayloadUUID</key><string>8A3E7C21-5B9F-4D06-A2E4-1F6B0C8D7E52</string>
      <key>PayloadType</key><string>com.apple.applicationaccess</string>
      <key>PayloadVersion</key><integer>1</integer>
      <key>allowAppleIntelligenceReport</key><false/>
      <key>allowExternalIntelligenceIntegrations</key><false/>
      <key>allowExternalIntelligenceIntegrationsSignIn</key><false/>
      <key>allowGenmoji</key><false/>
      <key>allowImagePlayground</key><false/>
      <key>allowImageWand</key><false/>
      <key>allowMailSmartReplies</key><false/>
      <key>allowMailSummary</key><false/>
      <key>allowNotesTranscriptionSummary</key><false/>
      <key>allowSafariSummary</key><false/>
      <key>allowWritingTools</key><false/>
    </dict>
    <dict>
      <key>PayloadDisplayName</key><string>No inline predictions</string>
      <key>PayloadIdentifier</key><string>$NO_AI_PROFILE_ID.globalprefs</string>
      <key>PayloadUUID</key><string>C4D92E7A-1B3F-4A85-9E60-7D2A8F4B1C93</string>
      <key>PayloadType</key><string>com.apple.ManagedClient.preferences</string>
      <key>PayloadVersion</key><integer>1</integer>
      <key>PayloadContent</key>
      <dict><key>.GlobalPreferences</key><dict><key>Forced</key><array><dict>
        <key>mcx_preference_settings</key>
        <dict><key>NSAutomaticInlinePredictionEnabled</key><false/></dict>
      </dict></array></dict></dict>
    </dict>
    <dict>
      <key>PayloadDisplayName</key><string>Block Apple Intelligence model downloads</string>
      <key>PayloadIdentifier</key><string>$NO_AI_PROFILE_ID.models</string>
      <key>PayloadUUID</key><string>E7B05F3C-9A2D-4C61-8F14-3B6E9D0A2C75</string>
      <key>PayloadType</key><string>com.apple.ManagedClient.preferences</string>
      <key>PayloadVersion</key><integer>1</integer>
      <key>PayloadContent</key>
      <dict><key>com.apple.MobileAsset</key><dict><key>Forced</key><array><dict>
        <key>mcx_preference_settings</key>
        <dict>
          <key>DownloadServerBaseURLOverride-com.apple.MobileAsset.UAF.FM.GenerativeModels</key><string>$BLOCKED_URL</string>
          <key>DownloadServerBaseURLOverride-com.apple.MobileAsset.UAF.FM.Visual</key><string>$BLOCKED_URL</string>
          <key>DownloadServerBaseURLOverride-com.apple.MobileAsset.UAF.FM.CodeLM</key><string>$BLOCKED_URL</string>
          <key>DownloadServerBaseURLOverride-com.apple.MobileAsset.UAF.Photos.MagicCleanup</key><string>$BLOCKED_URL</string>
        </dict>
      </dict></array></dict></dict>
    </dict>
  </array>
</dict>
</plist>
EOF
  open "$NO_AI_PROFILE"
  warn "approve 'No Apple Intelligence' in System Settings > General > Device Management, then re-run"
fi

# ---------------------------------------------------------------------------
# 8. Preferences
# ---------------------------------------------------------------------------

log "Preferences"

# Keyboard
defaults write NSGlobalDomain KeyRepeat -int "$KEY_REPEAT"
defaults write NSGlobalDomain InitialKeyRepeat -int "$INITIAL_KEY_REPEAT"
defaults write NSGlobalDomain ApplePressAndHoldEnabled -bool false   # key repeat instead of accent popup
defaults write NSGlobalDomain com.apple.keyboard.fnState -bool false # top row = media keys; fn for F1-F12
# Smart punctuation breaks code and shell commands pasted from notes.
defaults write NSGlobalDomain NSAutomaticQuoteSubstitutionEnabled -bool false
defaults write NSGlobalDomain NSAutomaticDashSubstitutionEnabled -bool false
defaults write NSGlobalDomain NSAutomaticSpellingCorrectionEnabled -bool false

# Trackpad: tap to click off, natural scrolling off (needs logout)
defaults write com.apple.AppleMultitouchTrackpad Clicking -bool false
defaults -currentHost write NSGlobalDomain com.apple.mouse.tapBehavior -int 0
defaults write NSGlobalDomain com.apple.swipescrolldirection -bool false

# Pointer a bit bigger. Best-effort: Apple doesn't document this key, it may not
# apply until you log out, and on some macOS versions writing it is blocked.
if defaults write com.apple.universalaccess mouseDriverCursorSize -float "$CURSOR_SIZE" 2>/dev/null; then
  ok "pointer size $CURSOR_SIZE (applies after logout)"
else
  warn "pointer size not set: System Settings > Accessibility > Display > Pointer size"
fi

# Night Shift 21:00-07:00. macOS has no defaults key for it (it lives in the
# private CoreBrightness framework), so this uses the third-party "nightlight"
# CLI. Best-effort: on failure it falls back to a warning.
NIGHT_SHIFT_FROM="21:00" NIGHT_SHIFT_TO="7:00"
if ! command -v nightlight &>/dev/null; then
  brew install smudge/smudge/nightlight &>/dev/null || true
fi
if command -v nightlight &>/dev/null && nightlight schedule "$NIGHT_SHIFT_FROM" "$NIGHT_SHIFT_TO" &>/dev/null; then
  ok "Night Shift $NIGHT_SHIFT_FROM-$NIGHT_SHIFT_TO"
else
  warn "Night Shift not set: System Settings > Displays > Night Shift, $NIGHT_SHIFT_FROM to $NIGHT_SHIFT_TO"
fi

# Battery percentage in the menu bar
defaults -currentHost write com.apple.controlcenter BatteryShowPercentage -bool true

# Tighter menu bar icons, so more fit beside the notch. Undo with
# "defaults -currentHost delete -globalDomain <key>". Applies after logout.
defaults -currentHost write -globalDomain NSStatusItemSpacing -int 8
defaults -currentHost write -globalDomain NSStatusItemSelectionPadding -int 6

# Finder
defaults write com.apple.finder AppleShowAllFiles -bool true                 # dotfiles (toggle: Cmd+Shift+.)
defaults write com.apple.finder ShowPathbar -bool true
defaults write com.apple.finder ShowStatusBar -bool true
defaults write com.apple.finder _FXShowPosixPathInTitle -bool true           # full path in title bar
defaults write com.apple.finder FXPreferredViewStyle -string "Nlsv"          # list view
defaults write com.apple.finder _FXSortFoldersFirst -bool true
defaults write com.apple.finder FXDefaultSearchScope -string "SCcf"          # search current folder
defaults write com.apple.finder FXEnableExtensionChangeWarning -bool false
defaults write com.apple.finder NewWindowTarget -string "PfHm"               # new windows open $HOME
defaults write com.apple.desktopservices DSDontWriteNetworkStores -bool true  # no .DS_Store on SMB
defaults write com.apple.desktopservices DSDontWriteUSBStores -bool true     # ...or USB drives
chflags nohidden "$HOME/Library"

# Finder right-click menu: "New Terminal at Folder" and "Copy Name". The full path
# is built in: hold Option for "Copy as Pathname" (Opt+Cmd+C).
defaults write pbs NSServicesStatus -dict-add \
  '"com.apple.Terminal - New Terminal at Folder - newTerminalAtFolder"' \
  '{ "enabled_context_menu" = 1; "enabled_services_menu" = 1; "presentation_modes" = { ContextMenu = 1; ServicesMenu = 1; }; }'

# "Copy Name" is an Automator Quick Action, generated here.
COPY_NAME_DIR="$HOME/Library/Services/Copy Name.workflow/Contents"
COPY_NAME_INFO=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Copy Name</string></dict>
      <key>NSMessage</key><string>runWorkflowAsService</string>
      <key>NSRequiredContext</key><dict><key>NSApplicationIdentifier</key><string>com.apple.finder</string></dict>
      <key>NSSendFileTypes</key><array><string>public.item</string></array>
    </dict>
  </array>
</dict>
</plist>
EOF
)
COPY_NAME_FLOW=$(cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>AMApplicationBuild</key><string>523</string>
  <key>AMApplicationVersion</key><string>2.10</string>
  <key>AMDocumentVersion</key><string>2</string>
  <key>actions</key>
  <array>
    <dict>
      <key>action</key>
      <dict>
        <key>AMAccepts</key>
        <dict>
          <key>Container</key><string>List</string>
          <key>Optional</key><true/>
          <key>Types</key><array><string>com.apple.cocoa.string</string></array>
        </dict>
        <key>AMActionVersion</key><string>2.0.3</string>
        <key>AMProvides</key>
        <dict>
          <key>Container</key><string>List</string>
          <key>Types</key><array><string>com.apple.cocoa.string</string></array>
        </dict>
        <key>ActionBundlePath</key><string>/System/Library/Automator/Run Shell Script.action</string>
        <key>ActionName</key><string>Run Shell Script</string>
        <key>ActionParameters</key>
        <dict>
          <key>COMMAND_STRING</key>
          <string>names=$(for f in "$@"; do basename "$f"; done)
printf '%s' "$names" | LANG=en_US.UTF-8 pbcopy</string>
          <key>CheckedForUserDefaultShell</key><true/>
          <key>inputMethod</key><integer>1</integer>
          <key>shell</key><string>/bin/bash</string>
          <key>source</key><string></string>
        </dict>
        <key>BundleIdentifier</key><string>com.apple.RunShellScript</string>
        <key>Class Name</key><string>RunShellScriptAction</string>
      </dict>
    </dict>
  </array>
  <key>connectors</key><dict/>
  <key>workflowMetaData</key>
  <dict>
    <key>serviceInputTypeIdentifier</key><string>com.apple.Automator.fileSystemObject</string>
    <key>serviceApplicationBundleID</key><string>com.apple.finder</string>
    <key>workflowTypeIdentifier</key><string>com.apple.Automator.servicesMenu</string>
  </dict>
</dict>
</plist>
EOF
)
for pair in "Info.plist|$COPY_NAME_INFO" "document.wflow|$COPY_NAME_FLOW"; do
  if write_if_changed "$COPY_NAME_DIR/${pair%%|*}" "${pair#*|}"; then
    :
  elif [[ $? -ne 1 ]]; then
    warn "couldn't write the Copy Name Quick Action"
  fi
done
/System/Library/CoreServices/pbs -update || true   # reload the Services menu

# Save and print dialogs: expanded by default; new documents saved locally, not to iCloud
defaults write NSGlobalDomain NSNavPanelExpandedStateForSaveMode -bool true
defaults write NSGlobalDomain NSNavPanelExpandedStateForSaveMode2 -bool true
defaults write NSGlobalDomain PMPrintingExpandedStateForPrint -bool true
defaults write NSGlobalDomain PMPrintingExpandedStateForPrint2 -bool true
defaults write NSGlobalDomain NSDocumentSaveNewDocumentsToCloud -bool false

# Snappier UI
defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
defaults write NSGlobalDomain NSWindowResizeTime -float 0.001

# Dock: autohide with no delay, no recent apps, don't reshuffle Spaces
defaults write com.apple.dock autohide -bool true
defaults write com.apple.dock autohide-delay -float 0
defaults write com.apple.dock autohide-time-modifier -float 0.2
defaults write com.apple.dock expose-animation-duration -float 0.1
defaults write com.apple.dock minimize-to-application -bool true
defaults write com.apple.dock show-recents -bool false
defaults write com.apple.dock mru-spaces -bool false

# Screenshots into their own folder, PNG, no shadow
mkdir -p "$SCREENSHOTS_DIR"
defaults write com.apple.screencapture location -string "$SCREENSHOTS_DIR"
defaults write com.apple.screencapture type -string "png"
defaults write com.apple.screencapture disable-shadow -bool true

# Stop macOS killing "inactive" background apps (terminals, Syncthing UI, etc.)
defaults write NSGlobalDomain NSDisableAutomaticTermination -bool true

# Apps
defaults write com.apple.TextEdit RichText -int 0                             # plain text
defaults write com.apple.ActivityMonitor ShowCategory -int 0                  # all processes
defaults write com.apple.ActivityMonitor SortColumn -string "CPUUsage"
defaults write com.apple.ActivityMonitor SortDirection -int 0

# VLC subtitles: "Small" text. VLC 3 keeps its settings in a text file, not in
# defaults. freetype-rel-fontsize: 0 auto, 20 smaller, 18 small, 16 normal,
# 12 large, 6 larger. VLC only creates vlcrc on first launch; a file holding just
# this setting is fine, VLC fills in the rest.
VLCRC="$HOME/Library/Preferences/org.videolan.vlc/vlcrc"
VLC_SUB_SIZE=18
if grep -qxF "freetype-rel-fontsize=$VLC_SUB_SIZE" "$VLCRC" 2>/dev/null; then
  :
elif grep -qE '^#?freetype-rel-fontsize=' "$VLCRC" 2>/dev/null; then
  sed -i '' -E "s/^#?freetype-rel-fontsize=.*/freetype-rel-fontsize=$VLC_SUB_SIZE/" "$VLCRC" ||
    warn "VLC subtitle size not set: VLC > Settings > Subtitles/OSD > Size: Small"
else
  { mkdir -p "${VLCRC%/*}" && printf '\n[freetype]\nfreetype-rel-fontsize=%s\n' "$VLC_SUB_SIZE" >> "$VLCRC"; } ||
    warn "VLC subtitle size not set: VLC > Settings > Subtitles/OSD > Size: Small"
fi

# VSCodium: wrap long lines. settings.json may hold comments (JSONC), which jq
# can't parse: then the existing value is edited in place, or it's left to you.
CODIUM_SETTINGS="$HOME/Library/Application Support/VSCodium/User/settings.json"
CODIUM_WRAP_FIX="VSCodium word wrap not set: Settings > Editor: Word Wrap > on"
if [[ ! -s "$CODIUM_SETTINGS" ]]; then
  write_if_changed "$CODIUM_SETTINGS" '{
  "editor.wordWrap": "on"
}' || warn "$CODIUM_WRAP_FIX"
elif grep -qE '"editor\.wordWrap"[[:space:]]*:[[:space:]]*"on"' "$CODIUM_SETTINGS"; then
  :
elif grep -qE '"editor\.wordWrap"[[:space:]]*:' "$CODIUM_SETTINGS"; then
  sed -i '' -E 's/("editor\.wordWrap"[[:space:]]*:[[:space:]]*)"[^"]*"/\1"on"/' "$CODIUM_SETTINGS" ||
    warn "$CODIUM_WRAP_FIX"
elif CODIUM_JSON=$(jq --indent 2 '. + {"editor.wordWrap": "on"}' "$CODIUM_SETTINGS" 2>/dev/null); then
  write_if_changed "$CODIUM_SETTINGS" "$CODIUM_JSON" || warn "$CODIUM_WRAP_FIX"
else
  warn "$CODIUM_WRAP_FIX (settings.json has comments, not edited)"
fi

# Don't open Photos on every phone/SD card plug, don't nag about Time Machine on new disks
defaults -currentHost write com.apple.ImageCapture disableHotPlug -bool true
defaults write com.apple.TimeMachine DoNotOfferNewDisksForBackup -bool true
ok "applied"

# ---------------------------------------------------------------------------
# 9. Services you probably don't use
# ---------------------------------------------------------------------------

log "Background services"

# Bluetooth off. Turn it back on with: blueutil -p 1 (or Control Center).
# Also disables AirDrop, Handoff, Universal Clipboard, Apple Watch unlock and AirPods.
if [[ "$(blueutil -p 2>/dev/null)" == "0" ]]; then
  ok "Bluetooth already off"
elif blueutil -p 0; then
  ok "Bluetooth off"
else
  warn "couldn't turn Bluetooth off (allow Terminal's Bluetooth access and re-run)"
fi

# AirPlay Receiver listens on ports 5000 and 7000, which clash with dev servers
# (Flask, many Node/PHP setups). Apple's key really is spelled "Reciever".
defaults -currentHost write com.apple.controlcenter AirplayRecieverEnabled -bool false
ok "AirPlay Receiver off (frees ports 5000/7000)"

# Power Nap wakes the Mac while asleep to sync mail/iCloud/backups.
sudo pmset -a powernap 0
ok "Power Nap off"

# ---------------------------------------------------------------------------
# 10. Wallpaper and Dock
# ---------------------------------------------------------------------------

log "Open at login"
# Screeen's own "Open at Login" menu item uses SMAppService, which only the app can
# call for itself. A System Events login item does the same job from a script
# (that menu item won't show a check for it). Uses the same Automation permission
# as the wallpaper below.
for app in Screeen; do
  if [[ ! -d "/Applications/$app.app" ]]; then
    warn "$app not installed, not added to login items"
  elif grep -qxF "$app" <<<"$(osascript -e 'tell application "System Events" to get the name of every login item' 2>/dev/null | tr ',' '\n' | sed 's/^ *//')"; then
    ok "$app"
  elif osascript -e "tell application \"System Events\" to make login item at end with properties {path:\"/Applications/$app.app\", hidden:false}" >/dev/null; then
    ok "$app added"
  else
    warn "$app not added to login items: System Settings > General > Login Items"
  fi
done

log "Wallpaper"
# Plain black, generated locally (1x1 PNG, macOS scales it) so we don't depend on
# Apple's Solid Colors folder, which moves between releases.
BLACK_PNG_B64="iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC"
[[ -f "$WALLPAPER" ]] || base64 -D <<<"$BLACK_PNG_B64" > "$WALLPAPER"
# The first run triggers an Automation permission prompt for your terminal.
if grep -qF "$WALLPAPER" <<<"$(osascript -e 'tell application "System Events" to get picture of every desktop' 2>/dev/null || true)"; then
  ok "already black"
elif osascript -e "tell application \"System Events\" to tell every desktop to set picture to POSIX file \"$WALLPAPER\""; then
  ok "set to black"
else
  warn "wallpaper not set (allow Terminal to control System Events and re-run)"
fi

log "Dock"
# Exactly Finder + DOCK_APPS, nothing else (also drops the Downloads stack and Apps icon).
DOCK_FOUND=()
for a in "${DOCK_APPS[@]}"; do
  if [[ -d "$a" ]]; then DOCK_FOUND+=("$a"); else warn "Dock: $a not installed, skipped"; fi
done
WANTED_DOCK=$(for a in ${DOCK_FOUND[@]+"${DOCK_FOUND[@]}"}; do basename "$a" .app; done | paste -sd, -)
CURRENT_DOCK=$(dockutil --list | cut -f1 | paste -sd, -)
if [[ "$CURRENT_DOCK" == "$WANTED_DOCK" ]]; then
  ok "already set"
else
  dockutil --remove all --no-restart
  for a in ${DOCK_FOUND[@]+"${DOCK_FOUND[@]}"}; do dockutil --add "$a" --no-restart; done
  ok "Finder,$WANTED_DOCK"
fi

killall Dock Finder SystemUIServer ControlCenter 2>/dev/null || true

# ---------------------------------------------------------------------------
# 11. Weekly Homebrew maintenance
# ---------------------------------------------------------------------------

log "Homebrew maintenance (weekly)"
# A LaunchAgent rather than cron: launchd runs a missed job when the Mac wakes up,
# cron just skips it. Apps that update themselves (Firefox, Chrome, Claude...) are
# left alone by "brew upgrade". Casks whose upgrade needs a password fail here
# and trigger a notification: run "brew upgrade" by hand when that happens.
BREW_MAINT_CONTENT=$(cat <<EOF
#!/bin/bash
# Generated by macos.sh: edit it there, not here (a re-run overwrites this file).
export PATH="$BREW_PREFIX/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOMEBREW_NO_ENV_HINTS=1
echo "=== \$(date '+%d/%m/%Y %H:%M')"
if brew update && brew upgrade && brew cleanup --prune=$BREW_CLEANUP_DAYS; then
  echo "OK"
else
  osascript -e 'display notification "See ~/Library/Logs/brew-maintenance.log" with title "Homebrew maintenance failed"'
  exit 1
fi
EOF
)

xml_escape() {
  sed 's/\&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' <<<"$1"
}
BREW_MAINT_SCRIPT_XML=$(xml_escape "$BREW_MAINT_SCRIPT")
BREW_MAINT_LOG_XML=$(xml_escape "$BREW_MAINT_LOG")
BREW_MAINT_PLIST_CONTENT=$(cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$BREW_MAINT_LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$BREW_MAINT_SCRIPT_XML</string></array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Weekday</key><integer>$BREW_MAINT_WEEKDAY</integer>
    <key>Hour</key><integer>$BREW_MAINT_HOUR</integer>
    <key>Minute</key><integer>0</integer>
  </dict>
  <key>StandardOutPath</key><string>$BREW_MAINT_LOG_XML</string>
  <key>StandardErrorPath</key><string>$BREW_MAINT_LOG_XML</string>
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityIO</key><true/>
</dict>
</plist>
EOF
)
schedule_brew_maintenance() {
  local plist_changed=false domain service
  if write_if_changed "$BREW_MAINT_SCRIPT" "$BREW_MAINT_CONTENT"; then
    :
  elif [[ $? -ne 1 ]]; then
    warn "couldn't write $BREW_MAINT_SCRIPT"
    return
  fi
  if [[ ! -x "$BREW_MAINT_SCRIPT" ]] && ! chmod u+x "$BREW_MAINT_SCRIPT"; then
    warn "couldn't make $BREW_MAINT_SCRIPT executable"
    return
  fi
  if write_if_changed "$BREW_MAINT_PLIST" "$BREW_MAINT_PLIST_CONTENT"; then
    plist_changed=true
  elif [[ $? -ne 1 ]]; then
    warn "couldn't write $BREW_MAINT_PLIST"
    return
  fi

  domain="gui/$(id -u)"
  service="$domain/$BREW_MAINT_LABEL"
  if launchctl print "$service" &>/dev/null; then
    if [[ "$plist_changed" == false ]]; then
      ok "scheduled (log: $BREW_MAINT_LOG)"
      return
    fi
    if ! launchctl bootout "$service"; then
      warn "couldn't unload the old schedule; log out and back in to load the updated job"
      return
    fi
  fi
  if launchctl bootstrap "$domain" "$BREW_MAINT_PLIST"; then
    ok "scheduled: run it now with 'launchctl kickstart $service'"
  else
    warn "couldn't load the Homebrew maintenance job: re-run the script"
  fi
}
schedule_brew_maintenance

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------

log "Done in $((SECONDS / 60))m $((SECONDS % 60))s"

if (( ${#WARNINGS[@]} )); then
  log "Warnings (${#WARNINGS[@]}):"
  for w in "${WARNINGS[@]}"; do printf '\033[1;33m  !\033[0m %s\n' "$w"; done
fi

# ---------------------------------------------------------------------------
# Manual steps: things macOS doesn't let a script change. Optional guided mode
# opens the right System Settings pane (or app) for each one and waits.
# Pane links are undocumented "x-apple.systempreferences:" URLs; if Apple
# renames a sub-section, the link still opens the top of the right pane.
# ---------------------------------------------------------------------------

SETTINGS="x-apple.systempreferences:com.apple"
GUIDED=false
log "Manual steps"
read -rp "  Walk through them now, opening each settings pane for you? [Y/n] " answer || answer=n
[[ "$answer" =~ ^[Nn] ]] || GUIDED=true

# step "Title" "action" "detail line"...
# action: a Settings URL, "apps:App1,App2" to open apps, "copy:file" to copy a
# file to the clipboard, or "" for nothing.
STEP=0
step() {
  local title="$1" action="$2" app apps; shift 2
  STEP=$((STEP + 1))
  printf '\n  \033[1m%d. %s\033[0m\n' "$STEP" "$title"
  if (( $# )); then printf '     %s\n' "$@"; fi
  [[ "$GUIDED" == true ]] || return 0
  case "$action" in
    x-apple.*) open "$action" ;;
    apps:*)    IFS=, read -ra apps <<<"${action#apps:}"
               for app in "${apps[@]}"; do open -a "$app" 2>/dev/null || printf '     (%s not installed)\n' "$app"; done ;;
    copy:*)    pbcopy < "${action#copy:}"; printf '     (copied to the clipboard)\n' ;;
  esac
  read -rp "     Enter when done: " _ || true
}

step "SSH key: add it to your Git host (auth AND signing key) and servers" \
  "copy:$SSH_KEY.pub" "$(cat "$SSH_KEY.pub")" \
  "GitHub:    https://github.com/settings/ssh/new" \
  "Bitbucket: https://bitbucket.org/account/settings/ssh-keys/"
step "NetBird: join your network" "" \
  "netbird up --management-url https://<your-netbird-host>"
if ! grep -qF "$NO_AI_PROFILE_ID" <<<"$(sudo profiles show -type configuration 2>/dev/null || true)"; then
  step "Approve the 'No Apple Intelligence' profile" "$SETTINGS.Profiles-Settings.extension" \
    "Double-click it under Downloaded, then Install. If it's not listed, re-run the script."
fi
step "Apple Intelligence & Siri: check both are off" "$SETTINGS.Siri-Settings.extension"
step "Battery: set the charge limit" "$SETTINGS.Battery-Settings.extension" \
  "(i) next to Charging > Charge Limit 80%." \
  "Drag it to 100% the night before a long day away from power."
step "Spotlight: keep only what you use" "$SETTINGS.Spotlight-Settings.extension" \
  "Search results: untick everything except Applications, System Settings and Calculator."
step "LuLu: allow its system extension and network filter" "apps:LuLu"
step "Apps: grant the permissions each one asks for" \
  "apps:Thaw,Handy,Claude,ChatGPT,RustDesk,Syncthing" \
  "Microphone / Accessibility / Screen Recording, as each app asks."
step "Disk Analyzer Lite: Full Disk Access (for complete scans)" \
  "$SETTINGS.settings.PrivacySecurity.extension?Privacy_AllFiles" \
  "Turn on Disk Analyzer Lite in the list (+ to add it if it's missing)."
step "Find My Mac: turn it on" "$SETTINGS.systempreferences.AppleIDSettings?iCloud" \
  "iCloud > Find My Mac."
step "Log out and back in" "" \
  "Keyboard, trackpad and pointer settings fully apply after that." \
  "Pointer still normal size? System Settings > Accessibility > Display > Pointer size."
