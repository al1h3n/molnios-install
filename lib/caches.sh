# caches.sh - make the FIRST switch already use molnixos' binary caches.
#
# The caches themselves are declarative: molnixos lib/caches.nix is the one
# list, and modules/nix-caches.nix writes it into /etc/nix/nix.conf on NixOS,
# macOS (nix-darwin) and Arch/Debian (system-manager). But that file is only
# written AFTER the build, so the build that brings in a cache (e.g. the
# CachyOS kernel) would compile everything locally. This file bridges it:
#
#   NixOS, macOS  nix.conf belongs to nix (store symlink / nix-darwin checks
#                 its contents), so it is never edited: the root switch gets
#                 `--option extra-substituters ...` instead (CACHE_OPTS).
#   Arch, Debian, Alpine
#                 builds run as you, and nix ignores substituters an untrusted
#                 user passes on the command line, so the caches are written
#                 into nix.conf itself and nix-daemon is restarted.
#
# --nix-conf merge (default): add only missing caches to nix.conf, in one
#   marked block; nothing is written when all of them are there already.
# --nix-conf temp: same for this run, then put the old file back afterwards
#   if it had mirrors of its own (it differed from a default nix.conf).
# --no-caches: none of this, and `caches = false;` in the host file.

NIX_CONF=${MOLNI_NIX_CONF:-/etc/nix/nix.conf}
NIXCONF_BEGIN='# molnios binary caches - begin (written by molnios.sh, list: molnixos lib/caches.nix)'
NIXCONF_END='# molnios binary caches - end'
CACHE_OPTS=()     # extra nix build arguments for nh os/darwin switch (root)
NIXCONF_BACKUP="" # temp mode: copy of nix.conf before this run
NIXCONF_WRITTEN="" # temp mode: what this run wrote, to spot a later takeover

# caches_wanted <flake> <host> - two lines: substituters, then keys (space
# separated). Nothing when the host has caches = false (or an old molnixos).
caches_wanted() {
  # shellcheck disable=SC2016 # a nix expression, not shell
  host_value "$1" "$2" 'h: let c = h.caches or { enable = false; }; in
    if c.enable then builtins.concatStringsSep " " c.substituters + "\n" + builtins.concatStringsSep " " c.keys else ""' 2>/dev/null || true
}

# caches_reachable URL... - the URLs that answer, in order. All are probed at
# once, so a dead cache costs one 5 s timeout, not one per cache.
caches_reachable() {
  local dir i=0 u
  dir=$(mktemp -d)
  for u in "$@"; do
    { curl -fsS -m 5 -o /dev/null "$u/nix-cache-info" 2>/dev/null && : >"$dir/$i"; } &
    i=$((i + 1))
  done
  wait
  i=0
  for u in "$@"; do
    if [ -e "$dir/$i" ]; then
      printf '%s\n' "$u"
    else
      warn "binary cache $u does not answer - left out this run"
    fi
    i=$((i + 1))
  done
  rm -rf "$dir"
}

# nix_missing <setting> VALUE... - values the running nix does not use yet.
nix_missing() {
  local setting=$1 have v
  shift
  have=" $(nixf config show "$setting" 2>/dev/null | tr '\n' ' ') "
  for v in "$@"; do
    case "$have" in *" $v "*) ;; *) printf '%s\n' "$v" ;; esac
  done
}

# nixconf_merge <file> <substituters> <keys> - prints nix.conf with the given
# values (space separated) added in one marked block; exits 1 when the file
# already has all of them. A file with only comments is replaced whole.
nixconf_merge() {
  local file=$1 subs=$2 keys=$3
  [ -f "$file" ] || file=/dev/null
  awk -v subs="$subs" -v keys="$keys" -v begin="$NIXCONF_BEGIN" -v end="$NIXCONF_END" '
    function add(list, v,   n, a, i) {   # v appended to list unless already in it
      n = split(list, a, " ")
      for (i = 1; i <= n; i++) if (a[i] == v) return list
      return list == "" ? v : list " " v
    }
    function value(line) { sub(/^[^=]*=[ \t]*/, "", line); return line }
    $0 == begin { inblock = 1; next }
    $0 == end   { inblock = 0; next }
    {
      if (/^[ \t]*(extra-)?substituters[ \t]*=/) {
        n = split(value($0), a, " "); for (i = 1; i <= n; i++) seen_s[a[i]] = 1
        if (inblock) { n = split(value($0), a, " "); for (i = 1; i <= n; i++) bs = add(bs, a[i]) }
      }
      if (/^[ \t]*(extra-)?trusted-public-keys[ \t]*=/) {
        n = split(value($0), a, " "); for (i = 1; i <= n; i++) seen_k[a[i]] = 1
        if (inblock) { n = split(value($0), a, " "); for (i = 1; i <= n; i++) bk = add(bk, a[i]) }
      }
      if (inblock) next
      kept[++lines] = $0
      if ($0 !~ /^[ \t]*(#|$)/) settings = 1
    }
    END {
      n = split(subs, a, " "); for (i = 1; i <= n; i++) if (!(a[i] in seen_s)) { bs = add(bs, a[i]); new = 1 }
      n = split(keys, a, " "); for (i = 1; i <= n; i++) if (!(a[i] in seen_k)) { bk = add(bk, a[i]); new = 1 }
      if (!new) exit 1
      if (settings) {                      # keep the file, drop trailing blanks
        while (lines > 0 && kept[lines] ~ /^[ \t]*$/) lines--
        for (i = 1; i <= lines; i++) print kept[i]
        if (lines) print ""
      }                                    # else: comments only - emptied
      print begin
      if (bs != "") print "extra-substituters = " bs
      if (bk != "") print "extra-trusted-public-keys = " bk
      print end
    }' "$file"
}

# nixconf_own_mirrors <file> - true when the file sets mirrors itself,
# outside our block (so it differs from a default nix.conf).
nixconf_own_mirrors() {
  [ -f "$1" ] || return 1
  awk -v begin="$NIXCONF_BEGIN" -v end="$NIXCONF_END" '
    $0 == begin { b = 1; next } $0 == end { b = 0; next }
    !b && /^[ \t]*(extra-)?(substituters|trusted-public-keys)[ \t]*=/ { found = 1 }
    END { exit !found }' "$1"
}

# Restart nix-daemon so it reads the new nix.conf (single-user nix: nothing to do).
nix_daemon_reload() {
  if [ -d /run/systemd/system ] && systemctl cat nix-daemon.service >/dev/null 2>&1; then
    as_root systemctl restart nix-daemon.service
  elif exists rc-service && [ -e /etc/init.d/nix-daemon ]; then
    as_root rc-service nix-daemon restart
  fi
}

# nixconf_install <new file> - put it in place as root, then reload nix.
nixconf_install() {
  as_root mkdir -p "$(dirname "$NIX_CONF")"
  as_root cp "$1" "$NIX_CONF"
  as_root chmod 0644 "$NIX_CONF"
  nix_daemon_reload
}

# caches_prepare <flake> <host> <os> - see top of file.
caches_prepare() {
  local flake=$1 host=$2 os=$3 wanted subs keys reach missing_s missing_k
  CACHE_OPTS=()
  if [ "${CACHES:-}" = 0 ]; then
    info "binary caches off (--no-caches): cache.nixos.org only"
    return 0
  fi
  wanted=$(caches_wanted "$flake" "$host")
  subs=$(printf '%s\n' "$wanted" | sed -n 1p)
  keys=$(printf '%s\n' "$wanted" | sed -n 2p)
  if [ -z "$subs" ]; then
    info "binary caches: none for $host (caches = false, or none apply)"
    return 0
  fi

  # Words of trusted molnixos data, so plain word splitting is fine here.
  # shellcheck disable=SC2086
  read_into reach < <(caches_reachable $subs)
  [ ${#reach[@]} -gt 0 ] || { warn "no binary cache answers - building without them"; return 0; }
  read_into missing_s < <(nix_missing substituters "${reach[@]}")
  # shellcheck disable=SC2086
  read_into missing_k < <(nix_missing trusted-public-keys $keys)
  if [ ${#missing_s[@]} -eq 0 ] && [ ${#missing_k[@]} -eq 0 ]; then
    ok "binary caches already active: ${reach[*]}"
    return 0
  fi

  case "$os" in
    nixos | darwin)
      info "binary caches for this switch: ${reach[*]}"
      # shellcheck disable=SC2034 # read by apply_nix (lib/apply.sh)
      CACHE_OPTS=(--option extra-substituters "${reach[*]}" --option extra-trusted-public-keys "$keys")
      ;;
    *)
      local new mode=${NIX_CONF_MODE:-merge}
      new=$(mktemp)
      if ! nixconf_merge "$NIX_CONF" "${reach[*]}" "$keys" >"$new"; then
        rm -f "$new"
        ok "binary caches already in $NIX_CONF"
        return 0
      fi
      if [ "$mode" = temp ] && [ "${DRY_RUN:-0}" != 1 ]; then
        NIXCONF_BACKUP=$(mktemp)
        [ -f "$NIX_CONF" ] && cp "$NIX_CONF" "$NIXCONF_BACKUP"
        NIXCONF_WRITTEN=$new
        trap caches_finish EXIT # put it back even when the switch fails
      fi
      info "adding binary caches to $NIX_CONF ($mode): ${reach[*]}"
      nixconf_install "$new"
      [ -n "$NIXCONF_WRITTEN" ] || rm -f "$new"
      ;;
  esac
}

# caches_finish - temp mode: put the old nix.conf back when it had mirrors of
# its own and nothing else (system-manager) has taken the file over since.
caches_finish() {
  [ -n "$NIXCONF_BACKUP" ] || return 0
  trap - EXIT
  local backup=$NIXCONF_BACKUP written=$NIXCONF_WRITTEN
  NIXCONF_BACKUP="" NIXCONF_WRITTEN=""
  if ! nixconf_own_mirrors "$backup"; then
    ok "old $NIX_CONF had no mirrors of its own - keeping the caches"
  elif [ -L "$NIX_CONF" ] || ! cmp -s "$NIX_CONF" "$written"; then
    ok "$NIX_CONF is now managed declaratively - not restoring the old one"
  else
    info "restoring your own $NIX_CONF (--nix-conf temp)"
    nixconf_install "$backup"
  fi
  rm -f "$backup" "$written"
}
