#!/usr/bin/env bats
# The remote backup payload: media map + tar excludes in light vs full mode.
# We run _backup_remote_script locally against a fixture "site" with stubbed
# wp/identify, exactly as the server would.

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  source "$REPO/lib/cmd_backup.sh"

  ROOT="$BATS_TEST_TMPDIR/site"
  OUT="$BATS_TEST_TMPDIR/out"
  STUB="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$ROOT"/wp-content/uploads/2026/02 \
           "$ROOT"/wp-content/uploads/fonts \
           "$ROOT"/wp-content/uploads/wp-staging/backups \
           "$ROOT"/wp-content/uploads/sites/2/wp-staging/backups \
           "$ROOT"/wp-content/cache \
           "$ROOT"/wp-content/plugins/elementor/css \
           "$STUB"
  printf '\xff\xd8\xff' > "$ROOT/wp-content/uploads/2026/02/photo.jpg"
  echo woff       > "$ROOT/wp-content/uploads/fonts/Brand-Regular.woff2"
  echo body       > "$ROOT/wp-content/plugins/elementor/css/post-9.css"
  echo archive    > "$ROOT/wp-content/uploads/wp-staging/backups/site.wpstg"
  echo ms-archive > "$ROOT/wp-content/uploads/sites/2/wp-staging/backups/ms.wpstg"
  echo stale      > "$ROOT/wp-content/cache/page.html"
  : > "$ROOT/wp-content/advanced-cache.php"

  cat > "$STUB/wp" <<'EOF'
#!/bin/bash
if [[ "$*" == *"db export"* ]]; then
  # STUB_DB_FAIL: 'tls'  -> self-signed-cert failure unless verification is off
  #               'other' -> always fail with an unrelated error
  case "${STUB_DB_FAIL:-}" in
    tls)
      if [[ "$*" != *"--ssl-verify-server-cert=0"* ]]; then
        echo 'mariadb-dump: Got error: 2026: "TLS/SSL error: Certificate verification failure: The certificate is NOT trusted." when trying to connect' >&2
        exit 1
      fi ;;
    other)
      echo "mysqldump: Got error: 1045: Access denied" >&2; exit 1 ;;
  esac
  for a in "$@"; do case "$a" in /*) echo "-- dump" > "$a";; esac; done; exit 0
fi
# STUB_NOISY: a plugin printing a PHP warning on STDOUT before every answer (weinwege).
if [ -n "${STUB_NOISY:-}" ]; then printf '\nWarning: Undefined array key "HTTP_HOST" in /x/multidomainmapping.php on line 81\n'; fi
case "$*" in
  *is_multisite*)        echo "${STUB_MULTISITE:-0}" ;;
  *SUBDOMAIN_INSTALL*)   echo 1 ;;
  *PHP_MAJOR*)           echo "8.3" ;;
  *"site list"*)         printf 'blog_id,domain,path,url\n1,x.de,/,https://x.de/\n2,shop.x.de,/,https://shop.x.de/\n' ;;
  *siteurl*) echo "https://x.de";; *home*) echo "https://x.de";;
  *"core version"*) echo "6.4";;
  *"config get table_prefix"*) echo "hfm3_";;
esac
EOF
  cat > "$STUB/identify" <<'EOF'
#!/bin/bash
echo "640|480"
EOF
  chmod +x "$STUB/wp" "$STUB/identify"
}

# run the remote payload with FULL_BACKUP=$1 ("" or "1"); mode mirrors cmd_backup.
# STUB_MULTISITE (env) drives the stubbed is_multisite().
run_backup() {
  local mode="placeholder"; [ "$1" = "1" ] && mode="full"
  { printf 'WP_ROOT=%q\nREMOTE_TMP=%q\nFULL_BACKUP=%q\nBACKUP_MODE=%q\nSWEEP_BASE=%q\nSWEEP_PREFIX=%q\nexport WP_ROOT REMOTE_TMP FULL_BACKUP BACKUP_MODE SWEEP_BASE SWEEP_PREFIX\n' \
      "$ROOT" "$OUT" "$1" "$mode" "${SWEEP_BASE:-}" "${SWEEP_PREFIX:-wpsite_acme_}"
    _backup_remote_script
  } | env STUB_MULTISITE="${STUB_MULTISITE:-0}" STUB_DB_FAIL="${STUB_DB_FAIL:-}" STUB_NOISY="${STUB_NOISY:-}" PATH="$STUB:$PATH" bash -s
}
in_tar() { tar -tzf "$OUT/wp-content.tar.gz" | grep -c "$1"; }

@test "single-site: meta says MULTISITE=0, no sites.csv" {
  STUB_MULTISITE=0 run_backup ""
  grep -q '^MULTISITE=0' "$OUT/meta.env"
  [ ! -f "$OUT/sites.csv" ]
}

@test "multisite: records MULTISITE + SUBDOMAIN_INSTALL + the network sites.csv" {
  STUB_MULTISITE=1 run_backup ""
  grep -q '^MULTISITE=1' "$OUT/meta.env"
  grep -q '^SUBDOMAIN_INSTALL=1' "$OUT/meta.env"
  [ -f "$OUT/sites.csv" ]
  grep -q 'shop.x.de' "$OUT/sites.csv"      # a subsite domain was captured
  [ "$(grep -c ',' "$OUT/sites.csv")" -ge 2 ]   # header + >=2 sites
}

@test "light: produces all four artifacts incl. media_map" {
  run_backup ""
  [ -f "$OUT/db.sql" ]
  [ -f "$OUT/wp-content.tar.gz" ]
  [ -f "$OUT/media_map.txt" ]
  grep -q "BACKUP_MODE=placeholder" "$OUT/meta.env"
  grep -q "TABLE_PREFIX=hfm3_" "$OUT/meta.env"
}

@test "light: media excluded from tar, mapped instead" {
  run_backup ""
  [ "$(in_tar 'uploads/2026/02/photo.jpg')" = "0" ]
  grep -q "uploads/2026/02/photo.jpg" "$OUT/media_map.txt"
}

@test "light: non-media (fonts, plugin css) kept" {
  run_backup ""
  [ "$(in_tar 'uploads/fonts/Brand-Regular.woff2')" -ge "1" ]
  [ "$(in_tar 'plugins/elementor/css/post-9.css')" -ge "1" ]
}

@test "full: no media_map, BACKUP_MODE=full, real media kept" {
  run_backup "1"
  [ ! -f "$OUT/media_map.txt" ]
  grep -q "BACKUP_MODE=full" "$OUT/meta.env"
  [ "$(in_tar 'uploads/2026/02/photo.jpg')" -ge "1" ]
}

@test "wp-staging .wpstg pruned in BOTH modes (incl. multisite)" {
  run_backup ""
  [ "$(in_tar '\.wpstg$')" = "0" ]
  [ "$(in_tar 'sites/2/wp-staging')" = "0" ]
  rm -rf "$OUT"
  run_backup "1"
  [ "$(in_tar '\.wpstg$')" = "0" ]
}

@test "top-level cache + advanced-cache.php drop-in pruned" {
  run_backup ""
  [ "$(in_tar 'wp-content/cache/')" = "0" ]
  [ "$(in_tar 'advanced-cache.php')" = "0" ]
}

@test "staging dir is created with 0700 perms" {
  run_backup ""
  [ -d "$OUT" ]
  [ "$(stat -f '%Lp' "$OUT" 2>/dev/null || stat -c '%a' "$OUT")" = "700" ]
}

@test "no sweep when SWEEP_BASE unset (default /tmp behaviour)" {
  local base="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$base/wpsite_acme_19990101_000000"   # an old sibling
  touch -t 199901010000 "$base/wpsite_acme_19990101_000000"
  OUT="$base/wpsite_acme_run" run_backup ""
  [ -d "$base/wpsite_acme_19990101_000000" ]      # untouched: no sweep
}

@test "sweep reaps stale siblings when SWEEP_BASE set, spares fresh ones" {
  local base="$BATS_TEST_TMPDIR/stage"
  mkdir -p "$base/wpsite_acme_19990101_000000" \
           "$base/wpsite_acme_fresh" \
           "$base/keepme_19990101_000000"
  touch -t 199901010000 "$base/wpsite_acme_19990101_000000"
  touch -t 199901010000 "$base/keepme_19990101_000000"   # old but wrong prefix
  SWEEP_BASE="$base" SWEEP_PREFIX="wpsite_acme_" OUT="$base/wpsite_acme_run" run_backup ""
  [ ! -d "$base/wpsite_acme_19990101_000000" ]   # reaped: stale + our prefix
  [ -d "$base/wpsite_acme_fresh" ]               # spared: too new
  [ -d "$base/keepme_19990101_000000" ]          # spared: not our prefix
}

# --- _backup_track_domain: auto-remap cloud_folder on a real domain change ---
# Self-contained (needs common.sh + a writable config + fake cloud folders).

_td_setup() {
  command -v yq >/dev/null 2>&1 || skip "yq not installed"
  source "$REPO/lib/common.sh"
  CB="$BATS_TEST_TMPDIR/cloud"; mkdir -p "$CB"
  CFG="$BATS_TEST_TMPDIR/td.yml"
  cat > "$CFG" <<YAML
base_dir: $BATS_TEST_TMPDIR/root
cloud_base: $CB
clients:
  acme:
    ssh: u@h
    wp_root: /v
YAML
  export WPSITE_CONFIG="$CFG"
  export MANDOS_BIN="$BATS_TEST_DIRNAME/fixtures/mandos-stub"   # client registry via stub
  export WPSITE_TEAM_CONFIG="${MANDOS_STUB_CONFIG:-$WPSITE_CONFIG}"   # wpsite registry = same fixture
}

# Write a backup meta.env for acme with the given SOURCE_HOME.
_td_meta() { # folder domain-url
  local d; d="$(client_backup_dir acme)/$1"; mkdir -p "$d"
  printf 'SOURCE_HOME=%s\n' "$2" > "$d/meta.env"
}

@test "track_domain: pinned + site moved to a domain WITH a folder -> remaps" {
  _td_setup
  client_set acme cloud_folder old-domain.de
  mkdir -p "$CB/new-domain.de"                 # the new domain's project folder exists
  _td_meta 20260101_120000 https://www.new-domain.de/
  _backup_track_domain acme 20260101_120000
  run client_get acme cloud_folder
  [ "$output" = "new-domain.de" ]
}

@test "track_domain: goes through mandos cloud follow (team clients change in the team file)" {
  _td_setup
  export MANDOS_STUB_FOLLOWLOG="$BATS_TEST_TMPDIR/follow.log"
  client_set acme cloud_folder old-domain.de
  mkdir -p "$CB/new-domain.de"
  _td_meta 20260101_120000 https://www.new-domain.de/
  _backup_track_domain acme 20260101_120000
  [ "$(cat "$MANDOS_STUB_FOLLOWLOG")" = "acme new-domain.de" ]
  run client_get acme domain
  [ "$output" = "new-domain.de" ]
}

@test "track_domain: pinned + site still on *.wird.cool (no folder) -> keeps pin" {
  _td_setup
  client_set acme cloud_folder schatz-gruppe.de
  _td_meta 20260101_120000 https://schatzgruppe-site.wird.cool/
  _backup_track_domain acme 20260101_120000
  run client_get acme cloud_folder
  [ "$output" = "schatz-gruppe.de" ]           # unchanged (no wird.cool folder)
}

@test "track_domain: NOT pinned -> never writes cloud_folder (derivation handles live)" {
  _td_setup
  mkdir -p "$CB/live.de"
  _td_meta 20260101_120000 https://live.de/
  _backup_track_domain acme 20260101_120000
  run client_get acme cloud_folder
  [ -z "$output" ]                             # stays unset
}

@test "track_domain: pinned + domain already matches -> no-op" {
  _td_setup
  client_set acme cloud_folder live.de
  mkdir -p "$CB/live.de"
  _td_meta 20260101_120000 https://www.live.de/
  run _backup_track_domain acme 20260101_120000
  [ "$status" -eq 0 ]
  run client_get acme cloud_folder
  [ "$output" = "live.de" ]
}

# Managed hosts (IONOS) present a self-signed DB cert and MariaDB clients >= 11.4
# verify by default — the export must retry with verification off, not abort.
@test "db export: retries without server-cert verification on a self-signed DB cert" {
  STUB_DB_FAIL=tls run_backup ""
  [ -f "$OUT/db.sql" ]
  [ ! -f "$OUT/db_export.err" ]
  [ -f "$OUT/wp-content.tar.gz" ]      # the run carried on to completion
}

@test "db export: a non-TLS failure still aborts the backup" {
  local status=0
  STUB_DB_FAIL=other run_backup "" || status=$?
  [ "$status" -ne 0 ]
  [ ! -f "$OUT/wp-content.tar.gz" ]
}

# clients.<c>.wp_cli: bundled (gerfin, checkdomain/Plesk chroot): the host's `wp` is a
# WP-Toolkit wrapper that fatals, so the payload must route EVERY wp call through
# `php $HOME/<phar>` — including the ones inside $(...) and the `command -v wp` check.
@test "bundled wp-cli: every wp call runs via the found CLI php + the uploaded phar" {
  PHPLOG="$BATS_TEST_TMPDIR/php.log"; : > "$PHPLOG"
  printf '#!/bin/bash\necho "$*" >> %q\nwhile [ $# -gt 0 ]; do case "$1" in *wp-cli.phar) shift; break;; *) shift;; esac; done\nexec %q "$@"\n' \
    "$PHPLOG" "$STUB/wp" > "$STUB/php-cli"
  chmod +x "$STUB/php-cli"
  printf '#!/bin/sh\necho "Status: 404 Not Found"; exit 1\n' > "$STUB/php"   # Strato's CGI php
  chmod +x "$STUB/php"
  { printf 'WP_ROOT=%q\nREMOTE_TMP=%q\nFULL_BACKUP=1\nBACKUP_MODE=full\nSWEEP_BASE=\nSWEEP_PREFIX=x\nWPSITE_WP_PHAR=%q\nWPSITE_WP_PHP=%q\nHOME=%q\nexport WP_ROOT REMOTE_TMP FULL_BACKUP BACKUP_MODE SWEEP_BASE SWEEP_PREFIX WPSITE_WP_PHAR WPSITE_WP_PHP HOME\n' \
      "$ROOT" "$OUT" "$BATS_TEST_TMPDIR/home/.wpsite/wp-cli.phar" "$STUB/php-cli" "$BATS_TEST_TMPDIR/home"
    _backup_remote_script
  } | env PATH="$STUB:$PATH" bash -s
  grep -q "$BATS_TEST_TMPDIR/home/.wpsite/wp-cli.phar db export" "$PHPLOG"
  grep -q "wp-cli.phar core version" "$PHPLOG"            # a call inside $(...)
  grep -q '^TABLE_PREFIX=hfm3_' "$OUT/meta.env"           # and its output still lands
}

# weinwege: a noisy plugin prints PHP warnings on stdout — they must never reach meta.env
# or sites.csv (a polluted SOURCE_HOME would break the URL rewrite of every build).
@test "noisy plugin: meta.env and sites.csv stay clean" {
  STUB_NOISY=1 STUB_MULTISITE=1 run_backup ""
  ! grep -q 'Warning' "$OUT/meta.env"
  grep -qx 'SOURCE_HOME=https://x.de' "$OUT/meta.env"
  grep -qx 'TABLE_PREFIX=hfm3_' "$OUT/meta.env"
  grep -qx 'MULTISITE=1' "$OUT/meta.env"
  ! grep -q 'Warning' "$OUT/sites.csv"
  head -1 "$OUT/sites.csv" | grep -q '^blog_id,'
}
