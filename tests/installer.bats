#!/usr/bin/env bats
# Tests for molnios.sh's library functions. No root, no network, no nix:
#   nix run nixpkgs#bats -- tests/
# (tests/e2e.sh is slow end-to-end test that installs.)

setup() {
  ROOT="$BATS_TEST_DIRNAME/.."
  # shellcheck source=../lib/common.sh
  for f in common os nix repos host caches apply fallback; do . "$ROOT/lib/$f.sh"; done
  TMP=$(mktemp -d)
  export HOME="$TMP/home"
  mkdir -p "$HOME"
}

teardown() { rm -rf "$TMP"; }

osrelease() { printf '%s\n' "$@" >"$TMP/os-release"; export MOLNI_OS_RELEASE="$TMP/os-release"; }

# ── detect_os ────────────────────────────────────────────────────────────
@test "detect_os: Arch and derivatives" {
  osrelease 'ID=arch'
  [ "$(detect_os)" = arch ]
  osrelease 'ID=manjaro' 'ID_LIKE=arch'
  [ "$(detect_os)" = arch ]
  osrelease 'ID=endeavouros' 'ID_LIKE="arch"'
  [ "$(detect_os)" = arch ]
}

@test "detect_os: Debian and Ubuntu family" {
  osrelease 'ID=debian'
  [ "$(detect_os)" = debian ]
  osrelease 'ID=linuxmint' 'ID_LIKE="ubuntu debian"'
  [ "$(detect_os)" = debian ]
}

@test "detect_os: Alpine and NixOS" {
  osrelease 'ID=alpine'
  [ "$(detect_os)" = alpine ]
  osrelease 'ID=nixos'
  [ "$(detect_os)" = nixos ]
}

@test "detect_os: unsupported distro fails with a message" {
  osrelease 'ID=fedora' 'ID_LIKE="rhel centos"'
  run detect_os
  [ "$status" -ne 0 ]
  [[ "$output" == *"unsupported OS 'fedora'"* ]]
}

@test "detect_system: maps uname to nix systems" {
  uname() { case "$1" in -m) echo arm64 ;; -s) echo Darwin ;; esac; }
  [ "$(detect_system)" = aarch64-darwin ]
  uname() { case "$1" in -m) echo x86_64 ;; -s) echo Linux ;; esac; }
  [ "$(detect_system)" = x86_64-linux ]
  uname() { case "$1" in -m) echo riscv64 ;; -s) echo Linux ;; esac; }
  run detect_system
  [ "$status" -ne 0 ]
}

# ── helpers ──────────────────────────────────────────────────────────────
@test "read_into: keeps spaces, drops blank lines, bash-3.2 safe" {
  read_into arr < <(printf 'a b\n\nc\n')
  [ "${#arr[@]}" -eq 2 ]
  [ "${arr[0]}" = "a b" ]
  [ "${arr[1]}" = c ]
}

@test "read_into: keeps the last line without a trailing newline" {
  # Regression: `nix eval --raw` output has no final newline, and the last
  # native package (zsh) was silently dropped. Found by tests/e2e.sh.
  read_into arr < <(printf 'fish\nzsh')
  [ "${#arr[@]}" -eq 2 ]
  [ "${arr[1]}" = zsh ]
}

@test "read_into: empty input gives an empty array" {
  read_into arr < <(true)
  [ "${#arr[@]}" -eq 0 ]
}

@test "lines: skips comments and blanks, missing file is empty" {
  printf '# c\nfish\n\n  # x\nzsh\n' >"$TMP/l"
  [ "$(lines "$TMP/l" | tr '\n' ' ')" = "fish zsh " ]
  [ -z "$(lines "$TMP/missing")" ]
}

@test "run_cmd: --dry-run prints instead of running" {
  DRY_RUN=1 run run_cmd touch "$TMP/should-not-exist"
  [ ! -e "$TMP/should-not-exist" ]
  [[ "$output" == *"touch $TMP/should-not-exist"* ]]
}

@test "host_template: one template per OS" {
  [ "$(host_template nixos)" = nixOS-MolniPC ]
  [ "$(host_template darwin)" = ManiacPC ]
  [ "$(host_template arch)" = example-arch ]
  [ "$(host_template alpine)" = example-alpine ]
}

# ── host_ensure ──────────────────────────────────────────────────────────
@test "host_ensure: copies the template, fills system and users" {
  flake="$TMP/flake"
  mkdir -p "$flake/hosts/example-arch"
  cat >"$flake/hosts/example-arch/default.nix" <<'EOF'
# example-arch - template for Arch Linux machine.
{
  os = "arch";
  system = "x86_64-linux";
  preset = "nix";
}
EOF
  git -C "$flake" init -q
  host_ensure "$flake" mybox arch aarch64-linux alice
  f="$flake/hosts/mybox/default.nix"
  grep -q '^  users = \[ "alice" \];' "$f"
  grep -q '^  system = "aarch64-linux";' "$f"
  head -1 "$f" | grep -q '^# mybox - created by molnios.sh from hosts/example-arch.'
  [ ! -e "$f.bak" ] && [ ! -e "$f.tmp" ]
  git -C "$flake" diff --cached --name-only | grep -q '^hosts/mybox/default.nix$'
  # Template itself is untouched.
  ! grep -q users "$flake/hosts/example-arch/default.nix"
}

# ── hardware_ensure (NixOS) ──────────────────────────────────────────────
hw_flake() { # a molnixos-like repo that git-ignores hardware files, like the real one
  flake="$TMP/flake"
  mkdir -p "$flake/hosts/mybox"
  echo 'hosts/*/hardware-configuration.nix' >"$flake/.gitignore"
  git -C "$flake" init -q
  export MOLNI_HW_SOURCE="$TMP/etc-hw.nix"
  echo '{ fileSystems."/".device = "/dev/disk/by-uuid/1"; }' >"$MOLNI_HW_SOURCE"
}

@test "hardware_ensure: copies /etc/nixos's file and stages it although ignored" {
  hw_flake
  hardware_ensure "$flake" mybox
  cmp -s "$MOLNI_HW_SOURCE" "$flake/hosts/mybox/hardware-configuration.nix"
  git -C "$flake" diff --cached --name-only | grep -qx 'hosts/mybox/hardware-configuration.nix'
  # Staged only: nothing was committed.
  ! git -C "$flake" rev-parse -q --verify HEAD
}

@test "hardware_ensure: an existing file is kept, a different one only warns" {
  hw_flake
  echo '{ mine = true; }' >"$flake/hosts/mybox/hardware-configuration.nix"
  run hardware_ensure "$flake" mybox
  [ "$status" -eq 0 ]
  [[ "$output" == *"differs from"* ]]
  grep -q mine "$flake/hosts/mybox/hardware-configuration.nix"
  git -C "$flake" diff --cached --name-only | grep -qx 'hosts/mybox/hardware-configuration.nix'
}

@test "hardware_ensure: --dry-run changes nothing" {
  hw_flake
  DRY_RUN=1 run hardware_ensure "$flake" mybox
  [ ! -e "$flake/hosts/mybox/hardware-configuration.nix" ]
  [[ "$output" == *"[dry-run]"*"cp $MOLNI_HW_SOURCE"* ]]
  [[ "$output" == *"git -C $flake add -f -- hosts/mybox/hardware-configuration.nix"* ]]
}

@test "host_set: replaces an existing key, inserts a missing one after os" {
  printf '{\n  os = "arch";\n  preset = "nix";\n  system = "x";\n}\n' >"$TMP/h.nix"
  host_set "$TMP/h.nix" preset '"hybrid"'
  host_set "$TMP/h.nix" users '[ "bob" ]'
  [ "$(sed -n 2,4p "$TMP/h.nix" | tr -d ' ')" = "$(printf 'os="arch";\nusers=["bob"];\npreset="hybrid";')" ]
  [ "$(grep -c preset "$TMP/h.nix")" = 1 ]
}

@test "user_ensure: users/<login>.nix from the template, only once" {
  flake="$TMP/flake"
  mkdir -p "$flake/users"
  echo '{ profiles = [ "base" ]; }' >"$flake/users/_template.nix"
  git -C "$flake" init -q
  user_ensure "$flake" carol
  grep -q base "$flake/users/carol.nix"
  echo '{ mine = true; }' >"$flake/users/carol.nix"
  user_ensure "$flake" carol
  grep -q mine "$flake/users/carol.nix" # an existing user file is never replaced
}

@test "repo_url: MolniOS names, owner/repo and full URLs" {
  [ "$(repo_url molnixos)" = "https://github.com/al1h3n/molnixos" ]
  [ "$(repo_url bob/dots)" = "https://github.com/bob/dots" ]
  [ "$(repo_url https://example.org/x.git)" = "https://example.org/x.git" ]
  MOLNI_GIT_HOST=https://gitlab.com MOLNI_GIT_BASE=https://gitlab.com/al1h3n
  [ "$(repo_url molnixos)" = "https://gitlab.com/al1h3n/molnixos" ]
  [ "$(repo_url bob/dots)" = "https://gitlab.com/bob/dots" ]
}

@test "arch never does a partial upgrade (-Sy without -u)" {
  DRY_RUN=1 run pkg_install arch fish
  [[ "$output" == *"pacman -Syu --needed --noconfirm fish"* ]]
  DRY_RUN=1 run pkg_refresh arch
  [[ "$output" != *"pacman -Sy "* ]]
}

@test "system_upgrade: MOLNI_NO_SYSTEM_UPGRADE=1 skips it" {
  MOLNI_NO_SYSTEM_UPGRADE=1 DRY_RUN=1 run system_upgrade debian
  [ "$status" -eq 0 ]
  [[ "$output" != *apt-get* ]]
}

@test "system_upgrade: upgrades every distro package" {
  DRY_RUN=1 run system_upgrade arch
  [[ "$output" == *"pacman -Syu --noconfirm"* ]]
  DRY_RUN=1 run system_upgrade debian
  [[ "$output" == *"apt-get update"* && "$output" == *"apt-get upgrade -y"* && "$output" == *"force-confold"* ]]
  DRY_RUN=1 run system_upgrade alpine
  [[ "$output" == *"apk upgrade"* ]]
}

@test "host_ensure: an existing host is left alone" {
  flake="$TMP/flake"
  mkdir -p "$flake/hosts/mybox"
  echo '{ user = "kept"; }' >"$flake/hosts/mybox/default.nix"
  host_ensure "$flake" mybox arch x86_64-linux alice
  grep -q kept "$flake/hosts/mybox/default.nix"
}

# ── links (no-nix preset) ────────────────────────────────────────────
@test "links_apply: links, backs up real files, replaces old links" {
  shared="$TMP/shared"
  mkdir -p "$shared/config/kitty" "$shared/config/fish" "$HOME/.config/fish" "$HOME/.config/kitty"
  echo conf >"$shared/config/kitty/kitty.conf"
  echo fish >"$shared/config/fish/config.fish"
  echo mine >"$HOME/.config/fish/config.fish"         # real file -> backup
  ln -s /nowhere "$HOME/.config/kitty/kitty.conf"      # old link -> replaced
  printf '.config/kitty/kitty.conf\tconfig/kitty/kitty.conf\n.config/fish/config.fish\tconfig/fish/config.fish\n.config/x\tconfig/missing\n' >"$TMP/links.tsv"

  run links_apply "$TMP/links.tsv" "$shared"
  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/.config/kitty/kitty.conf")" = "$shared/config/kitty/kitty.conf" ]
  [ "$(readlink "$HOME/.config/fish/config.fish")" = "$shared/config/fish/config.fish" ]
  [ "$(cat "$HOME/.config/fish/config.fish.backup")" = mine ]
  [ ! -e "$HOME/.config/x" ]
  [[ "$output" == *"link source missing"* ]]
}

@test "links_apply: BACKUPS=1 replaces old backup (dir), not nested" {
  shared="$TMP/shared"
  mkdir -p "$shared/config/niri" "$HOME/.config/niri" "$HOME/.config/niri.backup"
  echo new >"$shared/config/niri/niri.kdl"
  echo cur >"$HOME/.config/niri/niri.kdl"
  echo old >"$HOME/.config/niri.backup/niri.kdl"
  printf '.config/niri\tconfig/niri\n' >"$TMP/links.tsv"
  BACKUPS=1 run links_apply "$TMP/links.tsv" "$shared"
  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/.config/niri")" = "$shared/config/niri" ]
  [ "$(cat "$HOME/.config/niri.backup/niri.kdl")" = cur ]
  [ ! -e "$HOME/.config/niri.backup/niri" ]
  [ ! -e "$HOME/.config/niri.backup.1" ]
}

@test "backup_rotate: BACKUPS=3 keeps newest three, 0 keeps none" {
  f="$HOME/a"
  for v in 1 2 3 4; do echo "$v" >"$f"; BACKUPS=3 backup_rotate "$f"; done
  [ "$(cat "$f.backup")" = 4 ] && [ "$(cat "$f.backup.1")" = 3 ] && [ "$(cat "$f.backup.2")" = 2 ]
  [ ! -e "$f.backup.3" ]
  echo x >"$HOME/b"; BACKUPS=0 backup_rotate "$HOME/b"
  [ ! -e "$HOME/b" ] && [ ! -e "$HOME/b.backup" ]
}

@test "links_remove: removes only our links and restores backups" {
  shared="$TMP/shared"
  mkdir -p "$shared/config" "$HOME/.config"
  echo a >"$shared/config/a"
  echo mine >"$HOME/.config/a"
  ln -s /elsewhere "$HOME/.config/b"
  printf '.config/a\tconfig/a\n.config/b\tconfig/b\n' >"$TMP/links.tsv"
  links_apply "$TMP/links.tsv" "$shared" >/dev/null 2>&1
  links_remove "$TMP/links.tsv" "$shared"
  [ "$(cat "$HOME/.config/a")" = mine ]           # backup restored
  [ "$(readlink "$HOME/.config/b")" = /elsewhere ] # not ours: untouched
}

@test "templates_apply: placeholders become this user's paths" {
  shared="$TMP/shared"
  mkdir -p "$shared/config"
  printf 'theme=@HOME@/.config/t.qbtheme\nuser=@USER@ dots=@SHARED@\n' >"$shared/config/q.ini.in"
  ln -s /old "$HOME/q.conf" # a link from before it was a template
  printf 'q.conf\tconfig/q.ini.in\n@SHARED@/out.css\tconfig/q.ini.in\n' >"$TMP/templates.tsv"
  templates_apply "$TMP/templates.tsv" "$shared"
  [ ! -L "$HOME/q.conf" ]
  grep -qx "theme=$HOME/.config/t.qbtheme" "$HOME/q.conf"
  grep -qx "user=$(id -un) dots=$shared" "$HOME/q.conf"
  [ -f "$shared/out.css" ]
}

@test "links_apply: @HOME@ and @SHARED@ in exported lists" {
  shared="$TMP/shared"
  mkdir -p "$shared/config"
  echo x >"$shared/config/a"
  printf '@HOME@/.config/a\t@SHARED@/config/a\n' >"$TMP/links.tsv"
  links_apply "$TMP/links.tsv" "$shared" >/dev/null
  [ "$(readlink "$HOME/.config/a")" = "$shared/config/a" ]
}

# ── media ────────────────────────────────────────────────────────────────
@test "media_sync: each repo in its own folder, top-level dirs linked" {
  # Fake remote repos, so no network is needed.
  for r in molnios-media-static molnios-media-dynamic; do
    mkdir -p "$TMP/remote/$r"
    git -C "$TMP/remote/$r" init -q
  done
  mkdir -p "$TMP/remote/molnios-media-static/static" "$TMP/remote/molnios-media-dynamic/video"
  touch "$TMP/remote/molnios-media-static/static/a.png" "$TMP/remote/molnios-media-dynamic/video/b.mp4"
  for r in molnios-media-static molnios-media-dynamic; do
    git -C "$TMP/remote/$r" add -A
    git -C "$TMP/remote/$r" -c user.email=t@t -c user.name=t commit -qm init
  done
  MOLNI_GIT_BASE="file://$TMP/remote"
  media="$TMP/m/wallpapers"
  media_sync "$media" molnios-media-static molnios-media-dynamic >/dev/null
  [ -e "$media/static/a.png" ]
  [ -e "$media/video/b.mp4" ] # v1 bug: the second repo never arrived
}

@test "repo_sync: local checkout without upstream is used as is" {
  # tests/e2e.sh copies repos without remotes: no pull, no warning.
  git -C "$TMP" init -q local
  run repo_sync molnixos "$TMP/local"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no upstream branch"* ]]
  [[ "$output" != *"could not fast-forward"* ]]
}

@test "self_update: checkout without commits or upstream is skipped" {
  # molnios.sh runs main when sourced: load only this function.
  eval "$(sed -n '/^self_update() {/,/^}/p' "$ROOT/molnios.sh")"
  git -C "$TMP" init -q inst
  SCRIPT_DIR="$TMP/inst" INSTALLER_BRANCH=""
  run self_update # no commits: HEAD does not exist
  [ "$status" -eq 0 ]
  git -C "$TMP/inst" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  run self_update # commits, no upstream
  [ "$status" -eq 0 ]
  [[ "$output" != *"could not fast-forward"* ]]
}

# ── argument parsing (whole script) ──────────────────────────────────────
@test "molnios.sh: rejects unknown options and bad presets" {
  run bash "$ROOT/molnios.sh" --bogus
  [ "$status" -ne 0 ]
  run bash "$ROOT/molnios.sh" --preset maybe
  [ "$status" -ne 0 ]
  [[ "$output" == *"--preset must be nix, hybrid or native"* ]]
}

@test "molnios.sh: --help works" {
  run bash "$ROOT/molnios.sh" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--preset native"* ]]
  [[ "$output" == *"--flake-update"* ]]
}

# ── binary caches (lib/caches.sh) ────────────────────────────────────────
@test "nixconf_merge: comments-only file is emptied, caches written" {
  printf '# my notes\n\n# more\n' >"$TMP/nix.conf"
  run nixconf_merge "$TMP/nix.conf" "https://a https://b" "a:1 b:2"
  [ "$status" -eq 0 ]
  [[ "$output" != *"my notes"* ]]
  [[ "$output" == *"extra-substituters = https://a https://b"* ]]
  [[ "$output" == *"extra-trusted-public-keys = a:1 b:2"* ]]
}

@test "nixconf_merge: settings kept, block appended once" {
  printf 'build-users-group = nixbld\nexperimental-features = nix-command flakes\n' >"$TMP/nix.conf"
  nixconf_merge "$TMP/nix.conf" "https://a" "a:1" >"$TMP/new"
  grep -qx 'build-users-group = nixbld' "$TMP/new"
  grep -qx 'extra-substituters = https://a' "$TMP/new"
  [ "$(grep -c 'molnios binary caches - begin' "$TMP/new")" = 1 ]
}

@test "nixconf_merge: own mirrors kept, only missing caches added" {
  printf 'substituters = https://mirror https://a\ntrusted-public-keys = m:0 a:1\n' >"$TMP/nix.conf"
  nixconf_merge "$TMP/nix.conf" "https://a https://b" "a:1 b:2" >"$TMP/new"
  grep -qx 'substituters = https://mirror https://a' "$TMP/new"
  grep -qx 'extra-substituters = https://b' "$TMP/new"
  grep -qx 'extra-trusted-public-keys = b:2' "$TMP/new"
}

@test "nixconf_merge: second run merges into the same block, then skips" {
  printf 'build-users-group = nixbld\n' >"$TMP/nix.conf"
  nixconf_merge "$TMP/nix.conf" "https://a" "a:1" >"$TMP/one"
  nixconf_merge "$TMP/one" "https://a https://b" "a:1 b:2" >"$TMP/two"
  [ "$(grep -c '^extra-substituters' "$TMP/two")" = 1 ]
  grep -qx 'extra-substituters = https://a https://b' "$TMP/two"
  run nixconf_merge "$TMP/two" "https://a https://b" "a:1 b:2"
  [ "$status" -eq 1 ]
}

@test "nixconf_merge: missing file gives just the block" {
  run nixconf_merge "$TMP/none.conf" "https://a" "a:1"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$NIXCONF_BEGIN" ]
}

@test "nixconf_own_mirrors: only mirrors outside the molnios block count" {
  printf 'build-users-group = nixbld\n' >"$TMP/plain"
  nixconf_merge "$TMP/plain" "https://a" "a:1" >"$TMP/ours"
  run nixconf_own_mirrors "$TMP/ours"
  [ "$status" -ne 0 ]
  printf 'extra-substituters = https://mine\n' >>"$TMP/ours"
  nixconf_own_mirrors "$TMP/ours"
}

@test "caches_reachable: probes in parallel, keeps order, drops dead ones" {
  curl() { case "$*" in *dead*) return 1 ;; *slow*) sleep 1 ;; esac; }
  run caches_reachable https://slow https://dead https://ok
  [ "${lines[0]}" = https://slow ]
  [[ "$output" == *"https://dead does not answer"* ]]
  [ "${lines[${#lines[@]}-1]}" = https://ok ]
}

@test "caches_prepare: plain nix.conf gets caches, second run skips" {
  export MOLNI_NIX_CONF="$TMP/nix.conf" NIX_CONF="$TMP/nix.conf"
  printf 'build-users-group = nixbld\n' >"$NIX_CONF"
  caches_wanted() { printf 'https://a\na:1\n'; }
  caches_reachable() { printf '%s\n' "$@"; }
  nix_missing() { shift; printf '%s\n' "$@"; }
  as_root() { "$@"; }
  nix_daemon_reload() { :; }
  caches_prepare flake host arch
  grep -qx 'extra-substituters = https://a' "$NIX_CONF"
  run caches_prepare flake host arch
  [[ "$output" == *"already in"* ]]
}

@test "caches_prepare: NixOS passes --option, never edits nix.conf" {
  caches_wanted() { printf 'https://a https://b\na:1 b:2\n'; }
  caches_reachable() { printf '%s\n' "$@"; }
  nix_missing() { shift; printf '%s\n' "$@"; }
  NIX_CONF="$TMP/untouched"
  caches_prepare flake host nixos
  [ ! -e "$TMP/untouched" ]
  [ "${CACHE_OPTS[*]}" = "--option extra-substituters https://a https://b --option extra-trusted-public-keys a:1 b:2" ]
}

@test "caches_prepare: --no-caches does nothing" {
  CACHES=0
  caches_wanted() { echo "should not run"; exit 9; }
  caches_prepare flake host arch
  [ ${#CACHE_OPTS[@]} -eq 0 ]
}

@test "caches_finish (temp): own mirrors restored, plain file keeps caches" {
  export NIX_CONF="$TMP/nix.conf"
  as_root() { "$@"; }
  nix_daemon_reload() { :; }
  caches_wanted() { printf 'https://a\na:1\n'; }
  caches_reachable() { printf '%s\n' "$@"; }
  nix_missing() { shift; printf '%s\n' "$@"; }
  NIX_CONF_MODE=temp
  printf 'substituters = https://mirror\n' >"$NIX_CONF"
  caches_prepare flake host debian
  grep -q 'https://a' "$NIX_CONF"
  caches_finish
  [ "$(cat "$NIX_CONF")" = "substituters = https://mirror" ]

  printf 'build-users-group = nixbld\n' >"$NIX_CONF"
  caches_prepare flake host debian
  caches_finish
  grep -q 'https://a' "$NIX_CONF"
}

# ── host_for_name ────────────────────────────────────────────────────────
@test "host_for_name: folder named like the machine wins, no nix needed" {
  mkdir -p "$TMP/flake/hosts/box"; : >"$TMP/flake/hosts/box/default.nix"
  nixf() { echo "nix should not run"; return 1; }
  [ "$(host_for_name "$TMP/flake" box)" = box ]
}

@test "host_for_name: renamed machine maps to its folder via machineName" {
  mkdir -p "$TMP/flake/hosts"
  nixf() { [[ "$*" == *'== "MolniPC"'* ]] && printf 'nixOS-MolniPC'; }
  [ "$(host_for_name "$TMP/flake" MolniPC)" = nixOS-MolniPC ]
}

@test "host_for_name: unknown name or failing eval gives the name back" {
  mkdir -p "$TMP/flake/hosts"
  nixf() { return 1; }
  [ "$(host_for_name "$TMP/flake" newbox)" = newbox ]
}

# ── bundled short flags ──────────────────────────────────────────────────
@test "split_flags: longest match, value flag last" {
  . "$ROOT/molnios.sh"
  [ "$(split_flags -udpcgH | tr '\n' ' ')" = "-u -dp -cg -H " ]
  [ "$(split_flags -np | tr '\n' ' ')" = "-np " ]
  [ "$(split_flags -ufudv | tr '\n' ' ')" = "-u -fu -dv " ]
  run split_flags -Hu
  [ "$status" -eq 2 ]
  run split_flags -uq
  [ "$status" -eq 1 ]
}

@test "molnios.sh: bad bundles fail with a clear message" {
  run bash "$ROOT/molnios.sh" -uq
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown option: -uq"* ]]
  run bash "$ROOT/molnios.sh" -Hu x
  [ "$status" -ne 0 ]
  [[ "$output" == *"must end the bundle"* ]]
}

@test "parse_args: -udpcgH host sets the same as separate flags" {
  . "$ROOT/molnios.sh"
  parse_args -udpcgH nixOS-MolniPC -nc
  [ "$UPDATE" = 1 ] && [ "$PHOTOS" = 1 ] && [ "$GC" = 1 ] && [ "$HOST" = nixOS-MolniPC ] && [ "$CACHES" = 0 ]
}

# ── gc_quiet ─────────────────────────────────────────────────────────────
fake_gc() {
  mkdir -p "$TMP/bin"
  printf '#!/bin/sh\n%s\n' "$1" >"$TMP/bin/nix-collect-garbage"
  as_root() { "$@"; } # no sudo in tests
  chmod +x "$TMP/bin/nix-collect-garbage"
  export PATH="$TMP/bin:$PATH" TMPDIR="$TMP"
}

@test "gc_quiet: hides per-path output, prints freed space" {
  fake_gc 'echo "deleting /nix/store/aaa-x"; echo "deleting /nix/store/bbb-y"; echo "2 store paths deleted, 1.50 MiB freed"'
  run gc_quiet
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 store paths deleted, 1.50 MiB freed; 2 store paths deleted, 1.50 MiB freed"* ]]
  [[ "$output" != *"/nix/store"* ]]
  [ -z "$(ls "$TMP" | grep molnios-gc)" ]
}

@test "gc_quiet: failure shows exit code and keeps log" {
  fake_gc 'echo "deleting /nix/store/aaa-x"; echo "error: permission denied" >&2; exit 3'
  run gc_quiet
  [ "$status" -eq 0 ]
  [[ "$output" == *"error: permission denied"* ]]
  [[ "$output" == *"exit 3"* ]]
  [ -n "$(ls "$TMP" | grep molnios-gc)" ]
}
