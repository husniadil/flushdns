#!/usr/bin/env bash
#
# install-flushdns.sh
#
# Sets up passwordless DNS cache flushing by installing a narrowly scoped
# sudoers NOPASSWD rule, then (optionally) adds a `flushdns` shell alias.
# Auto-detects the platform and the DNS-cache mechanism in use:
#
#   macOS  -> dscacheutil -flushcache  &&  killall -HUP mDNSResponder
#   Linux  -> systemd-resolved | nscd | dnsmasq   (whichever is detected)
#
# The NOPASSWD grant is limited to exactly the detected command(s) with their
# exact arguments — nothing broader.
#
# Idempotent: safe to re-run. Requires sudo (run from a real terminal).
#
# Run as your normal user (NOT with sudo — the script calls sudo itself).
#
# Usage:
#   ./install-flushdns.sh            # install sudoers rule + alias
#   ./install-flushdns.sh --no-alias # sudoers rule only
#   ./install-flushdns.sh --print    # dry run: show what would be installed
#   ./install-flushdns.sh --uninstall
#   ./install-flushdns.sh --help
#
set -euo pipefail

SUDOERS_FILE="/etc/sudoers.d/flushdns"
ALIAS_START="# >>> flushdns alias (managed by install-flushdns.sh) >>>"
ALIAS_END="# <<< flushdns alias <<<"

# Populated by detect_platform():
OS=""              # macos | linux
SUDO_GROUP=""      # wheel (macOS) | root (Linux)
RESOLVER_DESC=""   # human-readable description of what was detected
FLUSH_CMDS=()      # array of "absolute_path arg arg" strings
ALIAS_LINE=""      # generated alias definition

err()  { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; }
ok()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m! %s\033[0m\n' "$*" >&2; }
info() { printf '  %s\n' "$*"; }

# --- temp file tracking (cleaned up on any exit) --------------------------
# mktmp sets $_LAST_TMP and registers it for cleanup. It must NOT be called via
# command substitution `$(mktmp)` — that runs in a subshell, so the append to
# TMPFILES would be lost and the file would leak. Callers do: mktmp; x="$_LAST_TMP"
TMPFILES=()
_LAST_TMP=""
cleanup() { (( ${#TMPFILES[@]} )) && rm -f "${TMPFILES[@]}" || true; }
trap cleanup EXIT
mktmp() { _LAST_TMP="$(mktemp)"; TMPFILES+=("$_LAST_TMP"); }

# --- platform / resolver detection ----------------------------------------
detect_linux_resolver() {
  local bin
  if bin="$(command -v resolvectl 2>/dev/null)" && [[ -n "$bin" ]] \
     && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
    FLUSH_CMDS=( "$bin flush-caches" )
    RESOLVER_DESC="systemd-resolved ($bin flush-caches)"
  elif bin="$(command -v systemd-resolve 2>/dev/null)" && [[ -n "$bin" ]]; then
    FLUSH_CMDS=( "$bin --flush-caches" )
    RESOLVER_DESC="systemd-resolved legacy ($bin --flush-caches)"
  elif bin="$(command -v nscd 2>/dev/null)" && [[ -n "$bin" ]]; then
    FLUSH_CMDS=( "$bin -i hosts" )
    RESOLVER_DESC="nscd ($bin -i hosts)"
  elif bin="$(command -v systemctl 2>/dev/null)" && [[ -n "$bin" ]] \
       && systemctl list-unit-files 2>/dev/null | grep -q '^dnsmasq\.service'; then
    FLUSH_CMDS=( "$bin restart dnsmasq" )
    RESOLVER_DESC="dnsmasq ($bin restart dnsmasq)"
  else
    err "No supported DNS cache resolver detected."
    err "Looked for: active systemd-resolved, systemd-resolve, nscd, dnsmasq.service."
    err "Your distro may not cache DNS, or uses a resolver this script doesn't know."
    exit 1
  fi
}

detect_platform() {
  case "$(uname)" in
    Darwin)
      OS="macos"; SUDO_GROUP="wheel"
      local dscacheutil killall
      dscacheutil="$(command -v dscacheutil 2>/dev/null || true)"
      killall="$(command -v killall 2>/dev/null || true)"
      [[ -x "$dscacheutil" && -x "$killall" ]] \
        || { err "Required macOS tools not found (dscacheutil/killall)."; exit 1; }
      FLUSH_CMDS=( "$dscacheutil -flushcache" "$killall -HUP mDNSResponder" )
      RESOLVER_DESC="macOS DNS cache ($dscacheutil + mDNSResponder)"
      ;;
    Linux)
      OS="linux"; SUDO_GROUP="root"
      detect_linux_resolver
      ;;
    *)
      err "Unsupported OS: $(uname). This script supports macOS and Linux."
      exit 1
      ;;
  esac

  # Build the alias from the detected commands: each piece runs under sudo,
  # chained with &&. Absolute paths guarantee they match the sudoers rule.
  local joined="" c
  for c in "${FLUSH_CMDS[@]}"; do
    [[ -n "$joined" ]] && joined+=" && "
    joined+="sudo $c"
  done
  ALIAS_LINE="alias flushdns='$joined'"
}

sudoers_rule() {
  local user; user="$(id -un)"
  local joined="" c
  for c in "${FLUSH_CMDS[@]}"; do
    [[ -n "$joined" ]] && joined+=", "
    joined+="$c"
  done
  printf '%s ALL=(root) NOPASSWD: %s' "$user" "$joined"
}

# --- shell rc helpers -----------------------------------------------------
# Identify the user's *interactive* shell — that's where the alias should live.
# Primary signal: $SHELL (the configured login shell). This is the right target
# even if the installer is launched from a different sub-shell, because $SHELL
# reflects your daily-driver shell, not whatever process happens to exec this
# script (which is always bash via the shebang).
# Fallback: if $SHELL is empty, inspect the parent process. Login shells report
# as "-zsh"/"-bash" (leading dash) and may carry a path, so strip both.
detect_shell() {
  local s="${SHELL##*/}"
  if [[ -z "$s" ]]; then
    s="$(ps -p "${PPID:-0}" -o comm= 2>/dev/null | sed 's#^-##; s#.*/##')"
  fi
  printf '%s' "$s"
}

shell_rc() {
  case "$(detect_shell)" in
    zsh)
      printf '%s' "$HOME/.zshrc"
      ;;
    bash)
      # macOS Terminal opens *login* shells, which read ~/.bash_profile, not
      # ~/.bashrc. On Linux, interactive non-login shells read ~/.bashrc.
      if [[ "$(uname)" == "Darwin" ]]; then
        printf '%s' "$HOME/.bash_profile"
      else
        printf '%s' "$HOME/.bashrc"
      fi
      ;;
    *)
      # Unknown shell (fish, etc.): ~/.profile is a best-effort target. The
      # bash/zsh `alias name='...'` syntax may not apply — caller warns.
      printf '%s' "$HOME/.profile"
      ;;
  esac
}

# Strip the managed alias block from an rc file. Fixed-string exact-line
# matching via awk ($0==s) — independent of the alias text, so it stays
# correct even if ALIAS_LINE changes. No-op if the block isn't present.
remove_alias_block() {
  local rc="$1"
  [[ -f "$rc" ]] || return 0
  grep -qF "$ALIAS_START" "$rc" || return 0
  local tmp; mktmp; tmp="$_LAST_TMP"
  awk -v s="$ALIAS_START" -v e="$ALIAS_END" '
    $0==s { skip=1; next }
    $0==e { skip=0; next }
    !skip { print }
  ' "$rc" > "$tmp"
  cat "$tmp" > "$rc"   # rewrite in place — preserves the rc file's perms/inode
}

# --- actions --------------------------------------------------------------
install_sudoers() {
  local rule; rule="$(sudoers_rule)"
  local tmp; mktmp; tmp="$_LAST_TMP"
  printf '%s\n' "$rule" > "$tmp"

  # Validate syntax BEFORE touching /etc so a typo can't brick sudo.
  if ! sudo visudo -cf "$tmp" >/dev/null; then
    err "sudoers syntax validation failed; aborting."
    exit 1
  fi

  sudo install -m 440 -o root -g "$SUDO_GROUP" "$tmp" "$SUDOERS_FILE"

  # Re-validate the installed file; roll back if anything is off.
  if ! sudo visudo -cf "$SUDOERS_FILE" >/dev/null; then
    err "Installed sudoers file failed validation; rolling back."
    sudo rm -f "$SUDOERS_FILE"
    exit 1
  fi

  ok "Installed $SUDOERS_FILE (owner root:$SUDO_GROUP, mode 440)"
  info "Detected: $RESOLVER_DESC"
  info "Rule: $rule"
}

install_alias() {
  local sh; sh="$(detect_shell)"
  local rc; rc="$(shell_rc)"
  if [[ "$sh" != zsh && "$sh" != bash ]]; then
    warn "Detected shell '${sh:-unknown}' is not zsh/bash — the alias uses"
    warn "bash/zsh syntax and may not be picked up. Writing to $rc anyway;"
    warn "for fish, add manually to ~/.config/fish/config.fish instead."
  fi
  touch "$rc"
  # Remove any existing managed block first, then append a fresh one. This
  # converges to exactly one block with the current alias text — idempotent
  # and self-healing if the alias definition ever changes.
  remove_alias_block "$rc"
  {
    printf '%s\n' "$ALIAS_START"
    printf '%s\n' "$ALIAS_LINE"
    printf '%s\n' "$ALIAS_END"
  } >> "$rc"
  ok "Installed flushdns alias in $rc (shell: ${sh:-unknown})"
  info "Run: source $rc   (or open a new shell)"
}

print_plan() {
  ok "Detected: $RESOLVER_DESC"
  info "OS: $OS | sudoers group: $SUDO_GROUP"
  printf '\n'
  info "Would write $SUDOERS_FILE (mode 440, owner root:$SUDO_GROUP):"
  printf '    %s\n\n' "$(sudoers_rule)"
  info "Would add to $(shell_rc) (detected shell: $(detect_shell)):"
  printf '    %s\n    %s\n    %s\n' "$ALIAS_START" "$ALIAS_LINE" "$ALIAS_END"
  printf '\n'
  info "Dry run — nothing was written."
}

uninstall() {
  if [[ -f "$SUDOERS_FILE" ]]; then
    sudo rm -f "$SUDOERS_FILE"
    ok "Removed $SUDOERS_FILE"
  else
    info "No sudoers file to remove."
  fi
  local rc; rc="$(shell_rc)"
  if [[ -f "$rc" ]] && grep -qF "$ALIAS_START" "$rc"; then
    remove_alias_block "$rc"
    ok "Removed flushdns alias from $rc"
  else
    info "No alias block to remove."
  fi
  ok "Uninstalled."
}

usage() {
  cat <<EOF
install-flushdns.sh — passwordless DNS cache flush setup (macOS + Linux)

Usage:
  $0              install sudoers rule + flushdns alias
  $0 --no-alias   install sudoers rule only
  $0 --print      show what would be installed, write nothing (no sudo needed)
  $0 --uninstall  remove the rule and the alias
  $0 --help       show this help

Detected DNS-cache mechanism:
  macOS  dscacheutil + mDNSResponder
  Linux  systemd-resolved | nscd | dnsmasq (auto-detected)
EOF
}

# --- main -----------------------------------------------------------------
# --help is informational and safe at any privilege; everything else must run
# as the normal user so $USER/$HOME resolve correctly (the script calls sudo
# itself for the privileged bits).
if [[ "${1:-}" != "--help" && "${1:-}" != "-h" ]] && (( EUID == 0 )); then
  err "Run as your normal user, not with sudo — the script calls sudo itself."
  err "As root the rule would target 'root' and the alias land in root's rc."
  exit 1
fi

case "${1:-}" in
  --uninstall)   uninstall; exit 0 ;;
  --help|-h)     usage; exit 0 ;;
  --print|-n)    detect_platform; print_plan; exit 0 ;;
  --no-alias)    detect_platform; install_sudoers; ok "Done (sudoers only)."; exit 0 ;;
  "")            detect_platform; install_sudoers; install_alias; ok "Done." ;;
  *)             err "Unknown arg: $1"; usage >&2; exit 1 ;;
esac
