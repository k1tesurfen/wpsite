#!/usr/bin/env bats
# Bundled wp-cli fallback: when the host's `wp` cannot boot the site from our SSH login,
# wpsite uploads its own wp-cli.phar to a writable remote folder and runs `php <phar>` instead.
# Seen on gerfin (checkdomain/Plesk): /usr/local/bin/wp is WP-Toolkit's wrapper and
# fatals inside the chrooted SSH shell. All SSH is stubbed; a local file stands in for
# the remote phar. HOST_WP_OK / PHAR_OK drive whether each wp-cli boots.

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  source "$REPO/lib/common.sh"
  source "$REPO/lib/cmd_build.sh"
  source "$REPO/lib/cmd_apply.sh"
  CACHE="$BATS_TEST_TMPDIR/cache.phar"; echo "phar-v1" > "$CACHE"
  REMOTE="$BATS_TEST_TMPDIR/remote.phar"
  CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
  HOST_WP_OK=1; PHAR_OK=1; HOST_ARGS_OK=1; PHAR_ARGS_OK=1
  client_get() { case "$2" in ssh) echo u@h ;; wp_root) echo /var/www/x ;; esac; }
  _wp_cli_cache()      { printf '%s' "$CACHE"; }
  _wp_cli_cache_warm() { [ -s "$CACHE" ]; }
  wpsite_ssh() {
    shift; printf '%s\n' "$*" >> "$CALLS"
    case "$*" in
      *WPSITE_PHAR_DIR*)           [ "${NO_DIR:-0}" = 1 ] && return 1; echo "WPSITE_DIR /home/u/.wpsite" ;;
      *WPSITE_PHP_PROBE*)          printf '%s\n' "${PROBE_OUT-PHP 0 /usr/bin/php-cli 8.3.1}" ;;
      cksum*)                      if [ -f "$REMOTE" ]; then cksum < "$REMOTE"; fi ;;
      *"cat >"*)                   cat > "$REMOTE" ;;
      *"wp-cli.phar\" core version"*) [ "$PHAR_OK" = 1 ] ;;
      *"&& wp core version"*)      [ "$HOST_WP_OK" = 1 ] ;;
      # The argument probe: a splitting wrapper answers with wp-cli's error instead.
      *"wp-cli.phar\" eval --skip-wordpress"*)
        if [ "$PHAR_ARGS_OK" = 1 ]; then echo "WPSITE ARGS OK"; else echo "Error: Too many positional arguments"; fi ;;
      *"&& wp eval --skip-wordpress"*)
        if [ "$HOST_ARGS_OK" = 1 ]; then echo "WPSITE ARGS OK"; else echo "Error: Too many positional arguments"; return 1; fi ;;
      *)                           echo "ran: $*" ;;
    esac
  }
}

@test "prepare: host wp boots -> host wp, nothing uploaded" {
  _remote_wp_prepare acme
  [ "$_WPSITE_WP_BUNDLED" = 0 ]
  [ "$(_remote_wp_cmd)" = wp ]
  [ ! -e "$REMOTE" ]
}

@test "prepare: host wp broken -> uploads the phar, verifies it, switches to it (loudly)" {
  HOST_WP_OK=0
  run _remote_wp_prepare acme
  [[ "$output" == *"using bundled wp-cli"* ]]
  _WPSITE_WP_PREPARED=""; _remote_wp_prepare acme 2>/dev/null
  [ "$_WPSITE_WP_BUNDLED" = 1 ]
  cmp -s "$CACHE" "$REMOTE"
}

@test "prepare: host wp runs but SPLITS arguments (ksk's wrapper) -> bundled phar, says why" {
  HOST_ARGS_OK=0
  run _remote_wp_prepare acme
  [[ "$output" == *"splits arguments at spaces"* ]]
  [[ "$output" == *"using bundled wp-cli"* ]]
  _WPSITE_WP_PREPARED=""; _remote_wp_prepare acme 2>/dev/null
  [ "$_WPSITE_WP_BUNDLED" = 1 ]
  [ "$(_remote_wp_cmd)" != wp ]
  cmp -s "$CACHE" "$REMOTE"
}

@test "prepare: bundled phar that ALSO fails the argument probe is not used" {
  HOST_ARGS_OK=0; PHAR_ARGS_OK=0
  _remote_wp_prepare acme 2>/dev/null
  [ "$_WPSITE_WP_BUNDLED" = 0 ]
}

@test "_remote_wp_args_ok: an echo of the command line itself never counts as the marker" {
  wpsite_ssh() { shift; printf 'ran: %s\n' "$*"; }
  run _remote_wp_args_ok u@h /r wp
  [ "$status" -ne 0 ]
}

@test "prepare: re-uploads only when the phar changed; repeat calls are free" {
  HOST_WP_OK=0
  _remote_wp_prepare acme 2>/dev/null
  : > "$CALLS"
  _remote_wp_prepare acme 2>/dev/null
  [ ! -s "$CALLS" ]                               # same client, same process → no probe
  _WPSITE_WP_PREPARED=""; _remote_wp_prepare acme 2>/dev/null
  ! grep -q 'cat >' "$CALLS"                      # unchanged → no re-upload
  echo "phar-v2" > "$CACHE"
  _WPSITE_WP_PREPARED=""; _remote_wp_prepare acme 2>/dev/null
  grep -q 'cat >' "$CALLS"                        # cache changed → re-upload
  cmp -s "$CACHE" "$REMOTE"
}

@test "prepare: neither wp-cli boots -> stays on host wp (real error surfaces later)" {
  HOST_WP_OK=0; PHAR_OK=0
  _remote_wp_prepare acme 2>/dev/null
  [ "$_WPSITE_WP_BUNDLED" = 0 ]
}

@test "prepare: no local phar -> stays on host wp, hints prefetch" {
  HOST_WP_OK=0; rm -f "$CACHE"
  run _remote_wp_prepare acme
  [ "$status" -eq 0 ]
  [[ "$output" == *"wpsite prefetch"* ]]
}

@test "prepare: survives set -euo pipefail on first upload (no remote phar, cksum fails)" {
  run env REPO="$REPO" CACHE="$CACHE" REMOTE="$REMOTE" bash -c '
    set -euo pipefail
    source "$REPO/lib/common.sh"; source "$REPO/lib/cmd_build.sh"
    client_get() { case "$2" in ssh) echo u@h ;; wp_root) echo /r ;; esac; }
    _wp_cli_cache() { printf "%s" "$CACHE"; }; _wp_cli_cache_warm() { [ -s "$CACHE" ]; }
    wpsite_ssh() { shift; case "$*" in
      *WPSITE_PHAR_DIR*) echo "WPSITE_DIR /home/u/.wpsite" ;;
      *WPSITE_PHP_PROBE*) echo "PHP 0 /usr/bin/php-cli 8.3.1" ;;
      cksum*) return 1 ;; *"cat >"*) cat > "$REMOTE" ;;
      *"wp-cli.phar\" core version"*) return 0 ;;
      *"wp-cli.phar\" eval --skip-wordpress"*) echo "WPSITE ARGS OK" ;; *) return 255 ;; esac; }
    _remote_wp_prepare acme; echo "bundled=$_WPSITE_WP_BUNDLED"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"bundled=1"* ]]
}

@test "_prod_wp: bundled runs the found CLI php + the phar, host wp otherwise" {
  _WPSITE_WP_MODE=bundled; _WPSITE_REMOTE_PHAR=/home/u/.wpsite/wp-cli.phar; _WPSITE_REMOTE_PHP=/opt/RZphp84/bin/php-cli
  _prod_wp u@h /var/www/x option get home >/dev/null
  grep -q "cd '/var/www/x' && \"/opt/RZphp84/bin/php-cli\" -d .*\"/home/u/.wpsite/wp-cli.phar\" option get home  *--allow-root" "$CALLS"
  : > "$CALLS"; _WPSITE_WP_MODE=host
  _prod_wp u@h /var/www/x option get home >/dev/null
  ! grep -q 'wp-cli.phar' "$CALLS"
}

# Regression (hoerrgmbh, Strato): no `which`, and the shell's `php` is the CGI build. The
# host's /bin/wp (a phar with a php-cli shebang) works when run AS-IS — _prod_wp used to
# wrap it in `php -d … $(which wp || echo wp)` and got "Status: 404 Not Found" back.
@test "_prod_wp: host mode runs wp as-is — no which, no php wrapper" {
  _WPSITE_WP_MODE=host
  _prod_wp u@h /var/www/x option get home >/dev/null
  grep -qx "cd '/var/www/x' && wp option get home  --allow-root" "$CALLS"
  ! grep -qE 'which|php ' "$CALLS"
}

@test "prepare: host wp phar not runnable by itself -> runs THAT phar with the found CLI php (no upload)" {
  wpsite_ssh() {
    shift; printf '%s\n' "$*" >> "$CALLS"
    case "$*" in
      *WPSITE_PHP_PROBE*) printf 'HOSTWP phar /usr/bin/wp\nPHP 1 /opt/RZphp84/bin/php-cli 8.4.28\n' ;;
      *'"/usr/bin/wp" core version'*) return 0 ;;
      *'"/usr/bin/wp" eval --skip-wordpress'*) echo "WPSITE ARGS OK" ;;
      *) return 1 ;;                                   # host wp as-is fails, nothing else
    esac
  }
  run _remote_wp_prepare acme
  [[ "$output" == *"using the host's wp-cli (/usr/bin/wp) via /opt/RZphp84/bin/php-cli"* ]]
  _WPSITE_WP_PREPARED=""; _remote_wp_prepare acme 2>/dev/null
  [ "$_WPSITE_WP_MODE" = host-php ]
  [ "$_WPSITE_WP_BUNDLED" = 0 ]
  [ "$(_remote_wp_cmd)" = '"/opt/RZphp84/bin/php-cli" -d memory_limit=512M -d max_execution_time=300 "/usr/bin/wp"' ]
  ! grep -q 'cat >' "$CALLS"                          # nothing uploaded
}

@test "prepare: no CLI php on the server -> stays on host wp, uploads nothing, says so" {
  HOST_WP_OK=0; PROBE_OUT=""
  run _remote_wp_prepare acme
  [ "$status" -eq 0 ]
  [[ "$output" == *"no command-line PHP"* ]]
  [ ! -e "$REMOTE" ]
}

@test "_remote_php_pick: same series first, else the host's own choice, else the newest" {
  out=$'HOSTWP phar /bin/wp\nPHP 0 /opt/RZphp84/bin/php-cli 8.4.28\nPHP 1 /opt/RZphp82/bin/php-cli 8.2.36\nPHP 1 /opt/RZphp85/bin/php-cli 8.5.13'
  [ "$(_remote_php_pick "$out" 8.2)" = "/opt/RZphp82/bin/php-cli 8.2.36" ]
  [ "$(_remote_php_pick "$out" 7.4)" = "/opt/RZphp84/bin/php-cli 8.4.28" ]
  out=$'PHP 1 /opt/RZphp56/bin/php-cli 5.6.40\nPHP 1 /opt/RZphp810/bin/php-cli 8.10.1\nPHP 1 /opt/RZphp85/bin/php-cli 8.5.13'
  [ "$(_remote_php_pick "$out" "")" = "/opt/RZphp810/bin/php-cli 8.10.1" ]
  [ -z "$(_remote_php_pick "PHP 0 relative/php 8.4.1" "")" ]   # never an unsafe path
}

# The probe script itself, run by a real local shell against a fake server: no `which`,
# a CGI `php` on PATH (Strato), CLI builds under a hoster folder, wp a phar whose shebang
# names one of them.
@test "_remote_php_probe: finds CLI builds, ignores the CGI php, classifies the host wp" {
  F="$BATS_TEST_TMPDIR/srv"; mkdir -p "$F/bin" "$F/opt/RZphp82/bin" "$F/opt/RZphp84/bin"
  for v in 8.2 8.4; do printf '#!/bin/sh\necho "PHP %s.9 (cli) (built: x)"\n' "$v" > "$F/opt/RZphp${v/./}/bin/php-cli"; done
  printf '#!/bin/sh\necho "PHP 8.4.28 (cgi-fcgi) (built: x)"\n' > "$F/bin/php"
  printf '#!%s\n<?php\n' "$F/opt/RZphp84/bin/php-cli" > "$F/bin/wp"
  chmod +x "$F"/bin/* "$F"/opt/*/bin/*
  wpsite_ssh() { shift; PATH="$F/bin:/usr/bin:/bin" bash -c "$*"; }
  WPSITE_REMOTE_PHP_GLOBS="$F/opt/RZphp*/bin/php-cli"
  out="$(_remote_php_probe u@h 8.2)"
  grep -qx "HOSTWP phar $F/bin/wp" <<<"$out"
  grep -qx "PHP 0 $F/opt/RZphp84/bin/php-cli 8.4.9" <<<"$out"      # the shebang's php
  grep -qx "PHP 1 $F/opt/RZphp82/bin/php-cli 8.2.9" <<<"$out"
  ! grep -q "$F/bin/php " <<<"$out"                                # CGI never offered
  [ "$(_remote_php_pick "$out" 8.2)" = "$F/opt/RZphp82/bin/php-cli 8.2.9" ]
  # Plesk/CloudLinux: phpdbg-style neighbours must never be executed (php83dbg hung gerfin).
  printf '#!/bin/sh\ntouch "%s/ran-dbg"; sleep 30\n' "$F" > "$F/opt/RZphp84/bin/php84dbg"; chmod +x "$F/opt/RZphp84/bin/php84dbg"
  WPSITE_REMOTE_PHP_GLOBS="$F/opt/RZphp84/bin/php*"
  _remote_php_probe u@h >/dev/null
  [ ! -e "$F/ran-dbg" ]
  printf '#!/bin/bash\nexec php wp-cli.phar "$@"\n' > "$F/bin/wp"            # a wrapper
  grep -qx "HOSTWP shell $F/bin/wp" <<<"$(_remote_php_probe u@h)"
}

@test "lint: no remote 'which', and wp-cli is wrapped in php only by _remote_wp_cmd" {
  ! grep -nE '(^|[^a-z_])which (wp|php)' "$REPO"/lib/*.sh
  [ "$(grep -n 'memory_limit=512M' "$REPO"/lib/*.sh | grep -v 'docker exec' | grep -vc '^\S*common.sh:.*printf\|WPSITE_WP_PHP')" -eq 0 ]
}

@test "prepare: uploads to the folder the server offers (Mittwald: \$HOME not writable) and runs it from there" {
  HOST_ARGS_OK=0
  wpsite_ssh_orig="$(declare -f wpsite_ssh)"
  eval "${wpsite_ssh_orig/WPSITE_DIR \/home\/u\/.wpsite/WPSITE_DIR /tmp/wpsite-1000}"
  _remote_wp_prepare acme 2>/dev/null
  [ "$_WPSITE_WP_BUNDLED" = 1 ]
  [ "$_WPSITE_REMOTE_PHAR" = /tmp/wpsite-1000/wp-cli.phar ]
  grep -q "cat > '/tmp/wpsite-1000/wp-cli.phar.tmp'" "$CALLS"
  [[ "$(_remote_wp_cmd)" == *'"/tmp/wpsite-1000/wp-cli.phar"' ]]
}

@test "prepare: no writable folder anywhere -> stays on host wp, says how to fix it" {
  HOST_ARGS_OK=0; NO_DIR=1
  run _remote_wp_prepare acme
  [ "$status" -eq 0 ]
  [[ "$output" == *"no writable folder"* ]]
  [[ "$output" == *"remote_tmp"* ]]
  ! grep -q 'cat >' "$CALLS"
  _WPSITE_WP_PREPARED=""; _remote_wp_prepare acme 2>/dev/null
  [ "$_WPSITE_WP_BUNDLED" = 0 ]
}

@test "_remote_phar_dir: the remote script picks \$HOME, else remote_tmp, else a private /tmp dir" {
  T="$BATS_TEST_TMPDIR/tmp"; mkdir -p "$T" "$BATS_TEST_TMPDIR/st"
  H="$BATS_TEST_TMPDIR/home"; mkdir -p "$H"
  wpsite_ssh() { shift; HOME="$H" TMPDIR="$T" bash -c "$*"; }
  wclient_get() { echo ""; }
  [ "$(_remote_phar_dir u@h acme)" = "$H/.wpsite" ]
  H="$BATS_TEST_TMPDIR/ro-home"; mkdir -p "$H"; chmod 500 "$H"   # Mittwald: home not writable
  wclient_get() { echo "$BATS_TEST_TMPDIR/st"; }
  [ "$(_remote_phar_dir u@h acme)" = "$BATS_TEST_TMPDIR/st/.wpsite" ]
  wclient_get() { echo "~/stage"; }                              # can't be created either
  out="$(_remote_phar_dir u@h acme)"; chmod 700 "$H"
  [ "$out" = "$T/wpsite-$(id -u)" ]
  [ "$(stat -c %a "$out" 2>/dev/null || stat -f %Lp "$out")" = 700 ]
}
