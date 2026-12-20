# common.sh - small helpers every other file uses.
# Sourced by molnios.sh; never run on its own.

# Colours only when printing to terminal.
# shellcheck disable=SC2034 # BOLD etc. are used by molnios.sh
if [ -t 1 ]; then
  RED=$'\e[31m' GREEN=$'\e[32m' YELLOW=$'\e[33m' BLUE=$'\e[34m' BOLD=$'\e[1m' RESET=$'\e[0m'
else
  RED='' GREEN='' YELLOW='' BLUE='' BOLD='' RESET=''
fi

info() { printf '%s==>%s %s\n' "$BLUE" "$RESET" "$*"; }
ok() { printf '%s ok%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '%swarn%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
die() { printf '%serror%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }

exists() { command -v "$1" >/dev/null 2>&1; }

# run_cmd CMD... - runs command, or only prints it with --dry-run.
# Every command that changes system goes through run_cmd or as_root, so dry
# run shows exactly what real run would do.
run_cmd() {
  if [ "${DRY_RUN:-0}" = 1 ]; then
    printf '%s[dry-run]%s %s\n' "$YELLOW" "$RESET" "$*"
    return 0
  fi
  "$@"
}

# gc_quiet - nix-collect-garbage -d as the user (Home Manager generations live
# in ~/.local/state) and then as root (system generations), with the per-path
# output hidden so earlier errors stay on a TTY screen. Prints only the freed
# space, or the log on failure.
gc_quiet() {
  gc=$(command -v nix-collect-garbage) || { warn "nix-collect-garbage not found"; return 0; }
  if [ "${DRY_RUN:-0}" = 1 ]; then run_cmd "$gc" -d; as_root "$gc" -d; return 0; fi
  log=$(mktemp "${TMPDIR:-/tmp}/molnios-gc.XXXXXX")
  # Full path: sudo's secure_path may not include the nix profile.
  if "$gc" -d >"$log" 2>&1 && as_root "$gc" -d >>"$log" 2>&1; then
    ok "garbage collected: $(grep 'freed' "$log" | paste -sd ';' - | sed 's/;/; /g')"
    rm -f "$log"
  else
    rc=$?
    tail -n 15 "$log" >&2
    warn "nix-collect-garbage failed (exit $rc), full log: $log"
  fi
}

# as_root CMD... - same, with sudo/doas when we are not root already.
# Installer itself runs as normal user (nix and Home Manager must),
# and only escalates for package managers and system activation.
as_root() {
  if [ "$(id -u)" = 0 ]; then
    run_cmd "$@"
  elif exists sudo; then
    run_cmd sudo "$@"
  elif exists doas; then
    run_cmd doas "$@"
  else
    die "need root for: $* (install sudo or doas)"
  fi
}

# confirm "question" - yes/no prompt; --yes answers yes to everything.
confirm() {
  [ "${ASSUME_YES:-0}" = 1 ] && return 0
  if exists gum; then
    gum confirm "$1"
    return
  fi
  local reply
  read -r -p "$1 [y/N] " reply
  case "$reply" in [Yy]*) return 0 ;; *) return 1 ;; esac
}

# nix with flakes on, even before /etc/nix/nix.conf says so.
nixf() { nix --extra-experimental-features 'nix-command flakes' "$@"; }

# molnixos' flake.nix has a nixConfig (its binary caches). Nix applies it to
# every `<flake>#attr` command and asks y/N to trust each value - and as a user
# nix does not trust yet (fresh install) it then warns that they were ignored.
#
# flake_expr <flake> - the flake's outputs as a nix expression, for lookups:
#   builtins.getFlake never applies nixConfig, so no question, no warning.
#   Lookups download nothing from the caches, so they lose nothing.
flake_expr() { printf '(builtins.getFlake "%s")' "$(cd "$1" && pwd -P)"; }

# FLAKE_CFG - for flake lock/update and the switch: trust this flake's nixConfig for that one command,
#   no question. Only on our own commands - accept-flake-config in nix.conf
#   would let ANY flake pick your substituters. The caches are active either
#   way: root (nixos/darwin) is a trusted user, and on Arch/Debian/Alpine
#   caches_prepare already put them in nix.conf.
FLAKE_CFG=(--option accept-flake-config true)

# Lines of file, without blank lines or # comments.
lines() { [ -f "$1" ] && grep -v -e '^[[:space:]]*$' -e '^[[:space:]]*#' "$1" || true; }

# read_into <array name> - read stdin lines into an array, skipping blanks.
# (`mapfile` needs bash 4; macOS still ships bash 3.2.) The eval only ever
# sees array name, which is literal in our own code - values are
# referenced as "$_l", never pasted into the eval string.
read_into() {
  local _l
  eval "$1=()"
  # `|| [ -n "$_l" ]`: keep the last line even without a trailing newline
  # (`nix eval --raw` prints none - without this, the last package was lost).
  while IFS= read -r _l || [ -n "$_l" ]; do
    [ -n "$_l" ] && eval "$1+=(\"\$_l\")"
  done
  return 0
}
