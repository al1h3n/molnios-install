# apply.sh - install native packages, then switch nix configurations.
#
# Order matters on other distros: native packages first (e.g. Hyprland from
# pacman must exist before Home Manager writes session that starts it), then
# system-manager (root: /etc/nix/nix.conf, services), then Home Manager (user).

# native_sync <flake> <host> <os> - packages + services whose source is "native".
native_sync() {
  local flake=$1 host=$2 os=$3
  [ "$os" = nixos ] && return 0
  [ "$os" = darwin ] && return 0 # nix-darwin's homebrew module does it declaratively

  local pm
  case "$os" in
    arch) pm=pacman ;;
    debian) pm=apt ;;
    alpine) pm=apk ;;
  esac

  read_into NATIVE_PKGS < <(host_list "$flake" "$host" native "$pm")
  read_into NATIVE_AUR < <(host_list "$flake" "$host" native aur)
  native_install "$os"

  local units=()
  case "$os" in
    alpine) read_into units < <(host_list "$flake" "$host" services openrc) ;;
    *) read_into units < <(host_list "$flake" "$host" services systemd) ;;
  esac
  [ ${#units[@]} -eq 0 ] || service_enable "$os" "${units[@]}"
}

# native_install <os> - installs the globals NATIVE_PKGS (repo packages) and
# NATIVE_AUR (Arch only). Shared by nix presets and no-nix preset.
NATIVE_PKGS=()
NATIVE_AUR=()
native_install() {
  local os=$1
  if [ ${#NATIVE_PKGS[@]} -eq 0 ] && [ ${#NATIVE_AUR[@]} -eq 0 ]; then
    ok "no native packages needed"
    return 0
  fi
  info "native packages ($os): ${NATIVE_PKGS[*]:-} ${NATIVE_AUR[*]:-}"

  if [ "$os" = arch ] && printf '%s\n' "${NATIVE_PKGS[@]:-}" | grep -qx -e steam -e 'lib32-.*'; then
    arch_enable_multilib
  fi
  pkg_refresh "$os"
  [ ${#NATIVE_PKGS[@]} -eq 0 ] || pkg_install "$os" "${NATIVE_PKGS[@]}" || true
  [ ${#NATIVE_AUR[@]} -eq 0 ] || aur_install "${NATIVE_AUR[@]}" || true
}

# Steam and lib32-* live in [multilib], which Arch ships commented out.
arch_enable_multilib() {
  grep -q '^\[multilib\]' /etc/pacman.conf && return 0
  info "enabling [multilib] in /etc/pacman.conf"
  as_root sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' /etc/pacman.conf
}

# nh_path <flake> - nh: one compact build view (rom) + package diff instead of
# thousands of nix log lines. On PATH after the first switch (nix-tools app);
# before that, the flake's own pinned copy.
nh_path() {
  if exists nh; then
    command -v nh
  else
    printf '%s/bin/nh\n' "$(nixf build --no-link --print-out-paths "$1#nh" "${FLAKE_CFG[@]}")"
  fi
}

# apply_nix <flake> <host> <os> <user> - build and activate everything.
apply_nix() {
  local flake=$1 host=$2 os=$3 user=$4 nh kind
  nh=$(nh_path "$flake") || die "could not get nh from $flake"
  case "$os" in
    nixos | darwin)
      kind=$os
      [ "$os" = nixos ] && kind=os
      info "nh $kind switch (#$host)"
      # As root (-R): only root's build may use CACHE_OPTS (untrusted users'
      # substituters are ignored). PATH: sudo resets it, nh calls nix by name.
      as_root env "PATH=$PATH" "$nh" "$kind" switch -R "$flake" -H "$host" --accept-flake-config \
        -- ${CACHE_OPTS[@]+"${CACHE_OPTS[@]}"}
      ;;
    arch | debian | alpine)
      # system-manager talks to systemd; skip it where systemd is not PID 1
      # (containers, WSL1) instead of failing halfway.
      if [ "$os" != alpine ] && [ ! -d /run/systemd/system ]; then
        warn "systemd is not running - skipping system-manager (nix.conf, sweeper timer)"
      elif [ "$os" != alpine ]; then
        info "system-manager switch (#$host)"
        # --sudo: builds as you, activates /etc and systemd units as root.
        # NIX_CONFIG, not FLAKE_CFG: the nix these tools run themselves reads
        # the flake again, and only the environment reaches it.
        NIX_CONFIG="${NIX_CONFIG:+$NIX_CONFIG$'\n'}accept-flake-config = true" run_cmd nixf run "$flake#system-manager" -- switch --flake "$flake#$host" --sudo
      fi
      info "nh home switch (#$user@$host)"
      # -b backup: fallback only; molnixos sets home.backupCommand (host `backups`).
      run_cmd "$nh" home switch "$flake" -c "$user@$host" -b backup --accept-flake-config
      gpu_setup "$flake" "$host" "$user"
      ;;
  esac
}

# Home Manager's non-NixOS GPU module needs a one-time root step that links
# nix GPU drivers to /run/opengl-driver. Re-running it is harmless.
gpu_setup() {
  local flake=$1 host=$2 user=$3 pkg
  if [ "${DRY_RUN:-0}" = 1 ]; then
    run_cmd non-nixos-gpu-setup "(from homeConfigurations.\"$user@$host\")"
    return 0
  fi
  pkg=$(nixf build --no-link --print-out-paths --impure --expr \
    "$(flake_expr "$flake").homeConfigurations.\"$user@$host\".config.targets.genericLinux.gpu.setupPackage" 2>/dev/null) || return 0
  [ -x "$pkg/bin/non-nixos-gpu-setup" ] || return 0
  info "linking nix GPU drivers (non-nixos-gpu-setup)"
  as_root "$pkg/bin/non-nixos-gpu-setup" || warn "GPU setup failed - nix GUI apps may not start"
}

# Offer configured login shell: DISTRO's fish/zsh (registry: native).
# `command -v` is not enough - Home Manager's nix copy comes first in PATH,
# and login shell must never live in ~/.nix-profile.
login_shell() {
  local want dir path current
  current=$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f7) || current=${SHELL:-}
  for want in fish zsh; do
    for dir in /usr/bin /bin /opt/homebrew/bin /usr/local/bin; do
      [ -x "$dir/$want" ] || continue
      path="$dir/$want"
      [ "$current" = "$path" ] && return 0
      if confirm "Use $path as your login shell?"; then
        grep -qx "$path" /etc/shells || as_root sh -c "echo '$path' >> /etc/shells"
        # usermod (shadow) skips PAM: chsh asks for a password even via sudo
        # on some distros (CI user has none). macOS / bare Alpine: chsh.
        if exists usermod; then
          as_root usermod -s "$path" "$(id -un)"
        else
          as_root chsh -s "$path" "$(id -un)"
        fi
      fi
      return 0
    done
  done
}
