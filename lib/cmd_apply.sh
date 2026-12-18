# shellcheck shell=bash
# wpsite apply <client> — run the (locally-rehearsed) upgrade ON PRODUCTION, in place.
# NEVER copies replica data back; it re-runs the same WP-CLI updates against the live
# site, after taking a WP Staging Pro backup as the rollback point (restorable from
# wp-admin; a verified copy goes to the Drive folder — ONLY there — and the server's copy
# is deleted when the run ends live and healthy). Our OWN full backup runs only with
# --no-wpstg — the user's decision (Dec 2026): the .wpstg covers DB + all files incl.
# media, and the rehearsal cycle already holds a recent own backup for diagnosis.
# Heavily guarded: typed confirmation, a terminal, one client at a time. Rollback is
# intentionally MANUAL (an untested automated prod-rollback would be its own footgun) —
# apply points you at the backup and the steps.
#
# IMPORTANT: this command performs real, irreversible changes on a production server.

# Typed-name confirmation, read from the terminal (works even if stdin is piped).
# Returns 0 only if the user types the exact client name.
_confirm_prod() { # client — its own or the team's name both confirm
  printf 'Type the client name (%s) to proceed: ' "$(client_label "$1")" >&2
  local ans=""
  read -r ans 2>/dev/null < /dev/tty || read -r ans 2>/dev/null || ans=""
  [ -n "$ans" ] && { [ "$ans" = "$1" ] || [ "$ans" = "$(client_team_name "$1")" ]; }
}

# Run a wp-cli command on the production server over SSH (in the WP root).
_prod_wp() { # ssh_target wp_root wp-args...
  local t="$1" root="$2"; shift 2
  # Safely shell-escape all remaining arguments to preserve quoting/spaces over SSH
  local escaped_args
  escaped_args="$(printf '%q ' "$@")"
  # WHICH wp-cli runs is decided once by _remote_wp_prepare: the host's wp AS-IS (never
  # wrapped in `php …` — on Strato the shell's php is the CGI build), else a found CLI PHP
  # running the host's or wpsite's phar. See the block comment in common.sh.
  # stdout is DATA: PHP diagnostics from noisy plugins are moved to stderr (_wp_filtered).
  _wp_filtered wpsite_ssh "$t" "cd '$root' && $(_remote_wp_cmd) $escaped_args --allow-root"
}

# --- Maintenance mode that survives WordPress's own updater --------------------------
# WordPress's upgrader writes AND DELETES `.maintenance` around every single update
# (Core_Upgrader / WP_Upgrader::maintenance_mode(false)), so a lock set once at the start
# is gone after the first plugin — seen on arbeitsplatz-erde, where the site was live and
# unprotected for most of the run. So we hold TWO locks:
#   1. our own flag  wp-content/.wpsite-maintenance  ("<until-epoch> <token>") + a tiny
#      mu-plugin that serves the 503 page while it exists. WordPress never touches it.
#   2. `.maintenance`, re-written after EVERY update step (covers core mid-update, before
#      mu-plugins load).
# Dead-man switch: both carry a short expiry (WPSITE_MAINT_TTL), refreshed per step — if
# wpsite dies or SSH drops, the site comes back by itself. `hold` makes both permanent
# (the site is broken: a clean 503 beats a fatal). The token lets wpsite look at the REAL
# site through the gate (X-Wpsite-Bypass header) before lifting it.
WPSITE_MAINT_TTL="${WPSITE_MAINT_TTL:-900}"
WPSITE_MAINT_MARKER="wpsite-maintenance-page"

# The 503 page (German, neutral — no agency name). Served by WP's own .maintenance
# handling (it requires wp-content/maintenance.php) AND by our mu-plugin gate.
_maintenance_page() {
  cat <<'EOF'
<?php
// wpsite-maintenance-page — installed by `wpsite apply`, removed when it finishes.
if ( ! headers_sent() ) {
	header( 'HTTP/1.1 503 Service Temporarily Unavailable' );
	header( 'Status: 503 Service Temporarily Unavailable' );
	header( 'Retry-After: 600' );
	header( 'Cache-Control: no-store' );
}
?><!DOCTYPE html>
<html lang="de">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>Wartungsarbeiten</title>
<style>
  body { margin: 0; min-height: 100vh; display: flex; align-items: center; justify-content: center;
         font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
         background: #f5f6f7; color: #2b2f33; text-align: center; padding: 24px; box-sizing: border-box; }
  h1 { font-size: 1.6rem; font-weight: 600; margin: 0 0 12px; }
  p  { margin: 0; line-height: 1.6; color: #555b61; }
</style>
</head>
<body>
<main>
  <h1>Wir führen gerade Wartungsarbeiten durch</h1>
  <p>Diese Website ist in wenigen Minuten wieder erreichbar.<br>Vielen Dank für Ihre Geduld.</p>
</main>
</body>
</html>
EOF
}

# The gate. Never active under WP-CLI (our own calls must work); honours the dead-man
# expiry and the bypass token.
_maintenance_muplugin() {
  cat <<'EOF'
<?php
/**
 * wpsite maintenance gate — installed by `wpsite apply`, removed when it finishes.
 * Keeps visitors on the 503 page for the WHOLE update run (WordPress's updater deletes
 * .maintenance after every single update). Inactive under WP-CLI.
 */
if ( defined( 'WP_CLI' ) && WP_CLI ) { return; }
$wpsite_flag = WP_CONTENT_DIR . '/.wpsite-maintenance';
if ( ! is_readable( $wpsite_flag ) ) { return; }
$wpsite_parts = preg_split( '/\s+/', trim( (string) @file_get_contents( $wpsite_flag ) ) );
$wpsite_until = isset( $wpsite_parts[0] ) ? (int) $wpsite_parts[0] : 0;
$wpsite_token = isset( $wpsite_parts[1] ) ? (string) $wpsite_parts[1] : '';
if ( $wpsite_until > 0 && time() > $wpsite_until ) { return; } // dead-man switch
// Multisite: an optional list of blog IDs — only THOSE sites stay behind the 503 (the
// rest of the network is live). No list = every site.
$wpsite_only = isset( $wpsite_parts[2] ) ? array_filter( array_map( 'intval', explode( ',', $wpsite_parts[2] ) ) ) : array();
if ( $wpsite_only && function_exists( 'get_current_blog_id' ) && ! in_array( get_current_blog_id(), $wpsite_only, true ) ) { return; }
if ( $wpsite_token !== '' && isset( $_SERVER['HTTP_X_WPSITE_BYPASS'] )
	&& hash_equals( $wpsite_token, (string) $_SERVER['HTTP_X_WPSITE_BYPASS'] ) ) { return; }
if ( is_readable( WP_CONTENT_DIR . '/maintenance.php' ) ) { require WP_CONTENT_DIR . '/maintenance.php'; }
exit;
EOF
}

# A fresh random token for the bypass header (no pipe-to-head: SIGPIPE under pipefail).
_maintenance_token() { od -An -tx1 -N16 /dev/urandom | tr -d ' \n'; }

# Install page + gate, then arm both locks. Non-zero if anything could not be written.
_prod_maintenance_on() { # ssh_target wp_root token
  local t="$1" root="$2" token="$3"
  _maintenance_page | wpsite_ssh "$t" "cat > '$root/wp-content/maintenance.php'" || return 1
  _maintenance_muplugin | wpsite_ssh "$t" "mkdir -p '$root/wp-content/mu-plugins' && cat > '$root/wp-content/mu-plugins/wpsite-maintenance.php'" || return 1
  _WPSITE_MAINT_TOKEN="$token"   # the refresh/hold writers read it
  _prod_maintenance_refresh "$t" "$root"
}

# Re-arm both locks with a fresh expiry (the dead-man switch). Times come from the
# SERVER's clock, so a skewed laptop clock can't make the lock expire early or never.
_prod_maintenance_refresh() { # ssh_target wp_root
  local t="$1" root="$2"
  # shellcheck disable=SC2016  # $(date …) runs on the REMOTE
  wpsite_ssh "$t" "now=\$(date +%s); printf '%s %s\n' \"\$((now + $WPSITE_MAINT_TTL))\" '${_WPSITE_MAINT_TOKEN:-}' > '$root/wp-content/.wpsite-maintenance' && printf '<?php \$upgrading = %s; ?>' \"\$now\" > '$root/.maintenance'"
}

# PERMANENT lock (site broken): no expiry on either. `$upgrading = time()` is evaluated
# per request, so WordPress never considers it stale. With blog IDs (multisite), ONLY
# those sites stay behind the 503: the flag lists them and WordPress's network-wide
# .maintenance is removed — the rest of the network goes live.
_prod_maintenance_hold() { # ssh_target wp_root [blog_ids e.g. "3,5"]
  local t="$1" root="$2" ids="${3:-}"
  if [ -n "$ids" ]; then
    wpsite_ssh "$t" "printf '0 %s %s\n' '${_WPSITE_MAINT_TOKEN:-}' '$ids' > '$root/wp-content/.wpsite-maintenance' && rm -f '$root/.maintenance'"
    return
  fi
  wpsite_ssh "$t" "printf '0 %s\n' '${_WPSITE_MAINT_TOKEN:-}' > '$root/wp-content/.wpsite-maintenance' && printf '<?php \$upgrading = time(); ?>' > '$root/.maintenance'"
}

# Remove only WordPress's .maintenance (our gate stays) — lets the final check look at the
# real site through the bypass token before anything is lifted for visitors.
_prod_maintenance_lift_wp() { # ssh_target wp_root
  wpsite_ssh "$1" "rm -f '$2/.maintenance'"
}

# Everything off: both locks, the gate and the page (the page used to be left behind on
# every site since June).
_prod_maintenance_off() { # ssh_target wp_root
  local t="$1" root="$2"
  wpsite_ssh "$t" "rm -f '$root/.maintenance' '$root/wp-content/.wpsite-maintenance' '$root/wp-content/mu-plugins/wpsite-maintenance.php' '$root/wp-content/maintenance.php'"
}

# The exact commands to lift maintenance by hand (printed when wpsite can't).
_maintenance_manual_cmd() { # ssh_target wp_root
  printf "ssh %s \"rm -f '%s/.maintenance' '%s/wp-content/.wpsite-maintenance' '%s/wp-content/mu-plugins/wpsite-maintenance.php' '%s/wp-content/maintenance.php'\"" "$1" "$2" "$2" "$2" "$2"
}

# --- Live verification (on EVERY exit of apply) --------------------------------------

# One URL: "<code>\t<verdict>" where verdict ∈ ok|fatal|maintenance|down. With a token,
# looks through our maintenance gate. Follows redirects (http→https, apex→www).
_site_probe() { # url [bypass_token]
  local url="$1" token="${2:-}" body code verdict
  body="$(mktemp)"
  local args=(-sS -L --max-redirs 5 --max-time 30 -o "$body" -w '%{http_code}')
  [ -n "$token" ] && args+=(-H "X-Wpsite-Bypass: $token")
  code="$(curl "${args[@]}" "$url" 2>/dev/null || true)"
  code="${code:-000}"
  if grep -q "$WPSITE_MAINT_MARKER" "$body" 2>/dev/null || [ "$code" = 503 ]; then verdict=maintenance
  elif grep -qiE 'Fatal error|Parse error|critical error on (this|your) website|kritischer Fehler' "$body" 2>/dev/null; then verdict=fatal
  elif [ "$code" = 200 ]; then verdict=ok
  else verdict=down
  fi
  rm -f "$body"
  printf '%s\t%s\n' "$code" "$verdict"
  return 0
}

# The URLs the final check looks at: home, login, and a few published pages. Collected
# BEFORE maintenance goes on, while the site is known to be healthy.
_apply_collect_verify_urls() { # ssh_target wp_root outfile [client]
  local t="$1" root="$2" out="$3" client="${4:-}" home lp="" u sites="${3%/*}/verify.sites"
  home="$(_prod_wp "$t" "$root" option get home 2>/dev/null | tr -d '\r' | grep -E '^https?://' | head -1 || true)"
  : > "$out"; : > "$sites"
  [ -n "$home" ] || return 0
  # The login page: the client's custom login_path (wpsite's registry) when set — many
  # sites hide wp-login.php on purpose (buymysite: it 302s to /404).
  [ -n "$client" ] && lp="$(wclient_get "$client" login_path)"
  case "$lp" in ''|/*) ;; *) lp="/$lp" ;; esac
  if [ -n "$_WPSITE_SITE_URLS" ]; then
    # Multisite: EVERY site — its home page and one sample page (never a legal page).
    # verify.sites maps each site's home to its blog ID for the per-site hold.
    _ms_site_map _prod_wp "$t" "$root" > "$sites"
    printf '%s\n%s%s\n' "$home" "${home%/}" "${lp:-/wp-login.php}" > "$out"
    while IFS= read -r u; do
      [ -n "$u" ] || continue
      [ "${u%/}" = "${home%/}" ] || printf '%s\n' "$u" >> "$out"
      _sample_pages 1 "$u" _prod_wp "$t" "$root" >> "$out"
    done <<< "$_WPSITE_SITE_URLS"
  else
    printf '1\t%s\n' "$home" > "$sites"
    printf '%s\n%s%s\n' "$home" "${home%/}" "${lp:-/wp-login.php}" > "$out"
    _sample_pages 4 "$home" _prod_wp "$t" "$root" >> "$out"
  fi
  awk '!seen[$0]++' "$out" > "$out.tmp" && mv "$out.tmp" "$out"
  return 0
}

# Sites to HOLD behind the 503 after the updates (blog IDs, comma-separated; "all" = the
# main site itself is broken). A site is held when it doesn't boot or its HOME page is
# hard-broken (fatal / 5xx / no answer / still a maintenance page) through the gate.
_apply_sites_to_hold() { # sites_file gate_probe_file runner...
  local sites="$1" gate="$2"; shift 2
  local id url first=1 held="" broken
  while IFS="$(printf '\t')" read -r id url; do
    [ -n "$id" ] && [ -n "$url" ] || continue
    broken=0
    if ! "$@" eval 'echo "WPSITE_BOOT_OK";' --url="$url" 2>/dev/null < /dev/null | grep -q WPSITE_BOOT_OK; then
      broken=1
    elif awk -F'\t' -v u="$url" 'BEGIN { r = 1 } { x = $3; sub(/\/$/, "", x); y = u; sub(/\/$/, "", y) }
           x == y { r = !($1 == "fatal" || $1 == "maintenance" || $2 ~ /^(5|0)/); exit } END { exit r }' "$gate"; then
      broken=1
    fi
    if [ "$broken" = 1 ]; then
      [ "$first" = 1 ] && { printf 'all'; return 0; }
      held="${held:+$held,}$id"
    fi
    first=0
  done < "$sites"
  printf '%s' "$held"
  return 0
}

# The site URL (from verify.sites) of each held blog ID, one per line.
_apply_held_urls() { # sites_file ids
  local ids=",$2,"
  awk -F'\t' -v ids="$ids" 'index(ids, "," $1 ",") { print $2 }' "$1"
}

# Compare a probe result with the BASELINE taken before maintenance went on. Writes
# "<change>\t<before>\t<after>\t<url>" per URL (before/after = "verdict/code"), where change:
#   ok         ok before, ok now
#   unchanged  already not ok BEFORE the apply (e.g. a login page hidden on purpose — it
#              404s every day) — the apply didn't cause it, so it isn't a failure
#   broken     ok before, not ok now — a regression the run must report
#   fixed      not ok before, ok now
# No baseline entry counts as "ok before" (strict). Returns 0 iff nothing is broken.
_verify_compare() { # before_file after_file out_file
  awk -F'\t' -v OFS='\t' '
    NR == FNR { b[$3] = $1 "/" $2; bv[$3] = $1; next }
    { was = ($3 in bv) ? bv[$3] : "ok"; wasl = ($3 in b) ? b[$3] : "ok/?"
      if ($1 == "ok") ch = (was == "ok") ? "ok" : "fixed"
      else            ch = (was == "ok") ? "broken" : "unchanged"
      if (ch == "broken") bad = 1
      print ch, wasl, $1 "/" $2, $3 }
    END { exit bad }' "$1" "$2" > "$3"
}

# Is the HOME page (the first URL) really broken — a PHP fatal, a 5xx, no answer, or still
# a maintenance page? Only that (or a site that doesn't boot) keeps maintenance ON: a
# single subpage going 404 must not hide a working site behind a 503.
_home_hard_broken() { # probe_file
  awk -F'\t' 'NR == 1 { exit !($1 == "fatal" || $1 == "maintenance" || $2 ~ /^(5|0)/) } END { if (NR == 0) exit 1 }' "$1"
}

# Human lines for the regressions / pre-existing problems in a compare file.
_verify_explain() { # compare_file
  awk -F'\t' '
    $1 == "broken"    { printf "    ✗ %s — was %s, now %s\n", $4, $2, $3 }
    $1 == "unchanged" { printf "    · %s — %s, the same as before the apply (not caused by it)\n", $4, $3 }' "$1"
}

# Probe every collected URL; writes "<verdict>\t<code>\t<url>" lines, returns 0 iff all ok.
_apply_probe_all() { # urls_file outfile [bypass_token]
  local urls="$1" out="$2" token="${3:-}" u r bad=0
  : > "$out"
  [ -s "$urls" ] || { printf 'down\t000\t(no URLs — home unknown)\n' > "$out"; return 1; }
  while IFS= read -r u; do
    [ -n "$u" ] || continue
    r="$(_site_probe "$u" "$token")"
    printf '%s\t%s\t%s\n' "$(printf '%s' "$r" | cut -f2)" "$(printf '%s' "$r" | cut -f1)" "$u" >> "$out"
    [ "$(printf '%s' "$r" | cut -f2)" = ok ] || bad=1
  done < "$urls"
  [ "$bad" = 0 ]
}

# Test mail through the site's REAL mailer (wp_mail → its SMTP plugin), always to OUR
# inbox (settings.test_mail_to), never the customer's admin_email.
WPSITE_TEST_MAIL_DEFAULT="admin@artismedia.de"
_apply_test_mail() { # ssh_target wp_root client [site_url]
  local t="$1" root="$2" client="$3" site="${4:-}" to where="$3" urlarg=()
  if [ -n "$site" ]; then where="${site#*://}"; where="${where%%/*}"; urlarg=(--url="$site"); fi
  to="$(wsetting_get test_mail_to)"; to="${to:-$WPSITE_TEST_MAIL_DEFAULT}"
  _APPLY_MAIL_TO="$to"
  # The PHP runs on the SERVER, so values are embedded — only after validating that they
  # can't break out of a single-quoted PHP string (client IDs are DNS labels anyway).
  [[ "$to" =~ ^[^@\'\"\\[:space:]]+@[^@\'\"\\[:space:]]+$ ]] || { log_warn "  settings.test_mail_to is not a plain address: $to"; return 1; }
  _valid_site_name "$client" || return 1
  case "$where" in *[!A-Za-z0-9.-]*) where="$client" ;; esac   # a host name, safe to embed
  _prod_wp "$t" "$root" eval ${urlarg[@]+"${urlarg[@]}"} "\$ok = wp_mail('$to', '[wpsite] Mail-Test nach Wartung: $where', 'Automatischer Test von wpsite nach dem Wartungslauf auf ' . home_url() . '. Wenn diese Mail ankommt, versendet die Website E-Mails (Double-Opt-in, Formular-Antworten, ...).'); exit(\$ok ? 0 : 1);" >/dev/null 2>&1 < /dev/null
}

# Capture name,version,update for plugins+themes from prod into the given dir.
_prod_versions() { # ssh_target wp_root dir suffix
  local t="$1" root="$2" dir="$3" sfx="$4"
  _prod_wp "$t" "$root" plugin list --fields="$WPSITE_PLUGIN_FIELDS" --format=csv 2>/dev/null | tr -d '\r' > "$dir/plugins.$sfx.csv"
  _prod_wp "$t" "$root" theme  list --fields=name,version,update --format=csv 2>/dev/null | tr -d '\r' > "$dir/themes.$sfx.csv"
}

# --- Preflight gate (HARDENING-PLAN.md Phase 3) ---------------------------------------
# Runs BEFORE the backup and the typed confirmation. Everything that could otherwise only
# fail once maintenance is on is checked here; any hard failure aborts with production
# untouched. Read-only except for creating + deleting one probe file per directory.
# `wpsite apply <c> --check` runs only this (e.g. across all clients before a round).
_PF_FAIL=0
_pf_ok()   { log_ok   "  $*"; }
_pf_info() { log_info "  $*"; }
_pf_fail() { log_error "  $*"; _PF_FAIL=1; }

# Minimum free space (KB) on the WordPress filesystem for downloading + unpacking updates.
WPSITE_PF_MIN_FREE_KB="${WPSITE_PF_MIN_FREE_KB:-204800}"

# Free KB of <path> on the server via PHP's disk_free_space() — the fallback when `df` is
# blocked for the SSH user (Mittwald: "df unavailable"). Empty when PHP can't tell either
# (function disabled, open_basedir). Note it reports the FILESYSTEM, not a hosting quota.
_pf_php_free_kb() { # ssh_target wp_root path
  case "$3" in *"'"*|*\\*) return 0 ;; esac          # embedded in a PHP string below
  _prod_wp "$1" "$2" eval "\$f = function_exists('disk_free_space') ? @disk_free_space('$3') : false; echo 'FREEB ' . (\$f === false ? '' : sprintf('%.0f', \$f)) . PHP_EOL;" \
    </dev/null 2>/dev/null | tr -d '\r' | awk '/^FREEB [0-9]+/ { printf "%d\n", $2 / 1024; exit }' || true
  return 0
}

_apply_preflight() { # client ssh_target wp_root [wpstg 1|0]
  local client="$1" t="$2" root="$3" wpstg="${4:-1}" out line
  _PF_FAIL=0
  log_info "Preflight for '$client' ($t:$root) — nothing is changed yet"

  # SSH + wp-cli + boot with every plugin.
  if wpsite_ssh "$t" "echo WPSITE_SSH_OK" </dev/null 2>/dev/null | grep -q WPSITE_SSH_OK; then _pf_ok "SSH works"
  else _pf_fail "SSH to $t fails"; return 1; fi
  [ "${_WPSITE_WP_BUNDLED:-0}" = 1 ] && _pf_info "using wpsite's bundled wp-cli (the host's wp is unusable)"
  local site_urls="$_WPSITE_SITE_URLS"
  _WPSITE_SITE_URLS=""                                # the main site first, on its own
  if _prod_wp "$t" "$root" core is-installed </dev/null >/dev/null 2>&1 && _site_boots _prod_wp "$t" "$root"; then
    _pf_ok "WP-CLI works and WordPress boots with all plugins"
  else
    _WPSITE_SITE_URLS="$site_urls"
    _pf_fail "WP-CLI can't boot WordPress on production (see: wpsite test $client)"; return 1
  fi
  _WPSITE_SITE_URLS="$site_urls"
  # Multisite: every other site of the network. A subsite that is ALREADY broken only
  # warns — the final check compares with this state, so it isn't blamed on the apply.
  if [ -n "$site_urls" ]; then
    local su n=0 bad=""
    while IFS= read -r su; do
      [ -n "$su" ] || continue; n=$((n + 1)); [ "$n" = 1 ] && continue
      if ! _prod_wp "$t" "$root" eval 'echo "WPSITE_BOOT_OK";' --url="$su" </dev/null 2>/dev/null | grep -q WPSITE_BOOT_OK; then
        bad="$bad ${su#*://}"
      elif [ "$(_site_probe "$su" | cut -f2)" != ok ]; then
        bad="$bad ${su#*://}(HTTP $(_site_probe "$su" | cut -f1))"
      fi
    done <<< "$site_urls"
    if [ -n "$bad" ]; then _pf_info "multisite: $n sites — ALREADY not working before the apply:$bad"
    else _pf_ok "multisite: all $n sites boot and answer"; fi
  fi

  # The site must be healthy NOW — otherwise we couldn't tell later whether the updates
  # broke it or it was broken before.
  local home probe
  home="$(_prod_wp "$t" "$root" option get home </dev/null 2>/dev/null | tr -d '\r' || true)"
  if [ -z "$home" ]; then _pf_fail "could not read the site's home URL"
  else
    probe="$(_site_probe "$home")"
    case "$(printf '%s' "$probe" | cut -f2)" in
      ok) _pf_ok "site is live: $home (HTTP $(printf '%s' "$probe" | cut -f1))" ;;
      *)  _pf_fail "site is NOT healthy right now: $home → HTTP $(printf '%s' "$probe" | cut -f1), $(printf '%s' "$probe" | cut -f2) — fix it first" ;;
    esac
  fi

  # Writable: every directory an update (and our maintenance gate) writes to.
  out="$(wpsite_ssh "$t" "cd '$root' || { echo 'NOROOT'; exit 0; }
    for d in . wp-content wp-content/plugins wp-content/themes wp-content/upgrade wp-content/languages wp-content/mu-plugins; do
      if [ -d \"\$d\" ]; then p=\"\$d\"; note=''; else p=\$(dirname \"\$d\"); note=' (absent; parent must allow creating it)'; fi
      f=\"\$p/.wpsite-probe-\$\$\"
      if ( : > \"\$f\" ) 2>/dev/null && rm -f \"\$f\"; then echo \"OK \$d\$note\"; else echo \"FAIL \$d\$note\"; fi
    done
    df -Pk . 2>/dev/null | awk 'NR==2 {print \"FREE \" \$4}'" </dev/null 2>/dev/null || true)"
  if [ -z "$out" ] || printf '%s\n' "$out" | grep -q '^NOROOT'; then
    _pf_fail "could not check write access in $root"
  else
    local bad; bad="$(printf '%s\n' "$out" | grep '^FAIL' | sed 's/^FAIL //' | tr '\n' ',' | sed 's/,$//; s/,/, /g' || true)"
    if [ -n "$bad" ]; then _pf_fail "not writable: $bad"; else _pf_ok "write access: WP root, wp-content, plugins, themes, upgrade, languages, mu-plugins"; fi
    local free via=""; free="$(printf '%s\n' "$out" | awk '/^FREE / {print $2}' || true)"
    if [ -z "$free" ]; then free="$(_pf_php_free_kb "$t" "$root" "$root")"; [ -n "$free" ] && via=" (via PHP)"; fi
    if [ -z "$free" ]; then _pf_info "free space on the WordPress filesystem unknown (neither df nor PHP can tell)"
    elif [ "$free" -lt "$WPSITE_PF_MIN_FREE_KB" ]; then _pf_fail "only $((free / 1024)) MB free on the WordPress filesystem$via (need ≥ $((WPSITE_PF_MIN_FREE_KB / 1024)) MB)"
    else _pf_ok "free space: $((free / 1024)) MB$via"; fi
  fi

  # The server must be able to download updates (from PHP, as the updater does).
  # shellcheck disable=SC2016  # PHP source
  line="$(_prod_wp "$t" "$root" eval '$r = wp_remote_head("https://downloads.wordpress.org/", array("timeout" => 15)); echo is_wp_error($r) ? "ERR " . $r->get_error_message() : "HTTP " . wp_remote_retrieve_response_code($r);' </dev/null 2>/dev/null | tr -d '\r' | grep -E '^(HTTP|ERR) ' | head -1 || true)"
  case "$line" in
    HTTP*) _pf_ok "server can reach downloads.wordpress.org (${line})" ;;
    ERR*)  _pf_fail "server can NOT download updates: ${line#ERR }" ;;
    *)     _pf_fail "could not check whether the server can download updates" ;;
  esac

  # Backup staging dir — only when apply takes its own backup (--no-wpstg).
  if [ "$wpstg" != 1 ]; then
    local stage need=""
    stage="$(_remote_staging_base "$client" "$t")"
    local latest; latest="$(latest_backup_dir "$client" 2>/dev/null || true)"
    [ -n "$latest" ] && need="$(du -sk "$latest" 2>/dev/null | cut -f1 || true)"
    out="$(wpsite_ssh "$t" "mkdir -p '$stage' 2>/dev/null; f='$stage/.wpsite-probe-'\$\$; if ( : > \"\$f\" ) 2>/dev/null && rm -f \"\$f\"; then echo OK; else echo FAIL; fi; df -Pk '$stage' 2>/dev/null | awk 'NR==2 {print \"FREE \" \$4}'" </dev/null 2>/dev/null || true)"
    if ! printf '%s\n' "$out" | grep -qx OK; then
      _pf_fail "backup staging dir not writable: $stage (set remote_tmp for $client in wpsite's registry)"
    else
      local sfree svia=""; sfree="$(printf '%s\n' "$out" | awk '/^FREE / {print $2}' || true)"
      if [ -z "$sfree" ]; then sfree="$(_pf_php_free_kb "$t" "$root" "$stage")"; [ -n "$sfree" ] && svia=", via PHP"; fi
      if [ -n "$sfree" ] && [ -n "$need" ] && [ "$sfree" -lt $((need * 12 / 10)) ]; then
        _pf_fail "backup staging dir $stage has $((sfree / 1024)) MB free$svia, the last backup was $((need / 1024)) MB"
      else
        _pf_ok "backup staging dir: $stage${sfree:+ ($((sfree / 1024)) MB free$svia)}"
      fi
    fi
  fi

  # The WP Staging Pro restore point apply takes first (lib/wpstaging.sh). Read-only here.
  if [ "$wpstg" = 1 ]; then _wpstg_preflight "$client" "$t" "$root"
  else _pf_info "WP Staging backup: SKIPPED (--no-wpstg) — no wp-admin restore point"; fi

  # --- Shown, never blocking ---
  _apply_preflight_plan "$client" "$t" "$root"
  local mailers to
  mailers="$(_prod_wp "$t" "$root" plugin list --status=active --field=name </dev/null 2>/dev/null | tr -d '\r' \
    | grep -iE 'smtp|mail|wpo365|sendgrid|mailgun|postmark' | tr '\n' ' ' | sed 's/ *$//' || true)"
  to="$(wsetting_get test_mail_to)"; to="${to:-$WPSITE_TEST_MAIL_DEFAULT}"
  _pf_info "mail: ${mailers:-no SMTP/mail plugin active (PHP mail())} — test mail goes to $to"

  if [ "$_PF_FAIL" = 1 ]; then log_error "Preflight FAILED — production untouched."; return 1; fi
  log_ok "Preflight passed."
  return 0
}

# What the update run will do, per plugin with an update — before anything runs.
_apply_preflight_plan() { # client ssh_target wp_root
  local t="$2" root="$3" csv name ver upd newv pkg skip n=0
  csv="$(_prod_wp "$t" "$root" plugin list --fields=name,version,update,update_version,update_package --format=csv </dev/null 2>/dev/null | tr -d '\r' || true)"
  _pf_info "update plan (plugins with an update available):"
  while IFS=, read -r name ver upd newv pkg; do
    [ "$upd" = available ] || continue
    name="${name//\"/}"; n=$((n + 1))
    skip="$(_update_skip_reason plugin "$name")"
    if [ -n "$skip" ]; then _pf_info "    - $name $ver — skipped ($skip)"
    elif [ -z "$pkg" ]; then _pf_info "    ! $name $ver → $newv — NO download package (licence/pro?) — won't update"
    else _pf_info "    ✓ $name $ver → $newv"; fi
  done < <(printf '%s\n' "$csv" | tail -n +2)
  [ "$n" -gt 0 ] || _pf_info "    (none — core/themes may still have updates)"
  return 0
}

# --- The critical-section guard ---------------------------------------------------------
# From the typed confirmation on, apply keeps its state in _AP_* globals and arms
# EXIT/INT/TERM traps. On ANY exit — normal end, error, Ctrl-C, a silent `set -e` abort
# (the stub repro that left maintenance ON after one failing `plugin list`) — the same
# _apply_finish runs exactly once: decide the end state, verify the live site, send the
# test mail, write whatever reports exist, and say clearly what happened.
_AP_FINISHED=0; _AP_MAINT=0; _AP_UPDATES_DONE=0; _AP_OK=1; _AP_RC=1; _AP_HELD=""; _APPLY_MAIL_NOTE=""
_AP_CLIENT=""; _AP_T=""; _AP_ROOT=""; _AP_DIR=""; _AP_STAMP=""; _AP_BACKUP=""; _AP_CORE_BEFORE=""
_AP_WPSTG=""; _AP_WPSTG_SERVER=""                     # Drive copy; server copy: kept|deleted|NOT deleted

_apply_step_hook() { _prod_maintenance_refresh "$_AP_T" "$_AP_ROOT" >/dev/null 2>&1 || true; }

_apply_exit_trap() {
  local rc=$?
  if [ "$_AP_FINISHED" != 1 ]; then
    [ "$rc" = 0 ] && rc=1
    _apply_finish abort || true
  fi
  _backup_cleanup
  trap - EXIT INT TERM
  exit "$rc"
}
_apply_signal_trap() {
  log_error "Interrupted — finishing safely (maintenance, verification, report)..."
  _apply_finish abort || true
  _backup_cleanup
  trap - EXIT INT TERM
  exit 130
}

_apply_arm() { # client ssh_target wp_root
  _AP_CLIENT="$1"; _AP_T="$2"; _AP_ROOT="$3"
  _AP_FINISHED=0; _AP_MAINT=0; _AP_UPDATES_DONE=0; _AP_OK=1; _AP_RC=1
  _AP_DIR=""; _AP_STAMP=""; _AP_BACKUP=""; _AP_CORE_BEFORE=""; _AP_HELD=""; _APPLY_MAIL_NOTE=""
  _AP_WPSTG=""; _AP_WPSTG_SERVER=""
  trap _apply_exit_trap EXIT
  trap _apply_signal_trap INT TERM
}

# Runs exactly once per apply (normal path and every abort path). Never uses `set -e`.
# Sets _AP_RC: 0 only when the site is live, every check passed and the updates were ok.
_apply_finish() { # normal|abort
  local mode="$1"
  [ "$_AP_FINISHED" = 1 ] && return "$_AP_RC"
  _AP_FINISHED=1
  set +e
  _WPSITE_STEP_HOOK=""
  local t="$_AP_T" root="$_AP_ROOT" dir="$_AP_DIR" state="untouched" live="skipped" mail="skipped" boots=0
  local urls=""; [ -n "$dir" ] && urls="$dir/verify.urls"

  # "boots" = the MAIN site boots (the whole network then isn't down); subsites are judged
  # one by one in _apply_sites_to_hold.
  local all_sites="$_WPSITE_SITE_URLS"; _WPSITE_SITE_URLS=""
  _site_boots _prod_wp "$t" "$root" && boots=1
  _WPSITE_SITE_URLS="$all_sites"

  # 1) End state. Only relevant once maintenance was switched on.
  if [ "$_AP_MAINT" = 1 ]; then
    log_info "[5/6] Deciding the end state (maintenance is still ON)..."
    # Maintenance stays ON only when the site is really broken: WordPress doesn't boot, or
    # the HOME page (seen through our gate) is a fatal / 5xx / no answer. Everything else is
    # compared with the baseline and reported — a hidden login page that 404s every day
    # (buymysite) once kept a perfectly working site behind the 503.
    # Multisite: decided PER SITE — a broken subsite stays behind the 503 on its own
    # (_apply_sites_to_hold), the rest of the network goes live.
    local real_ok=0
    if [ "$boots" = 1 ]; then
      _prod_maintenance_lift_wp "$t" "$root"          # our gate stays up for visitors
      if [ -n "$urls" ] && [ -s "$urls" ]; then
        _apply_probe_all "$urls" "$dir/verify.gate.txt" "$_WPSITE_MAINT_TOKEN"
        if [ -s "$dir/verify.sites" ]; then
          _AP_HELD="$(_apply_sites_to_hold "$dir/verify.sites" "$dir/verify.gate.txt" _prod_wp "$t" "$root")"
        elif _home_hard_broken "$dir/verify.gate.txt"; then
          _AP_HELD="all"
        fi
        [ "$_AP_HELD" = all ] || real_ok=1
        if [ -f "$dir/verify.before.txt" ] && ! _verify_compare "$dir/verify.before.txt" "$dir/verify.gate.txt" "$dir/verify.gate.compare.txt"; then
          log_warn "  Pages that worked before the apply and don't now:"
          _verify_explain "$dir/verify.gate.compare.txt" | grep '✗' >&2 || true
        fi
      else
        real_ok=1                                     # no URLs to look at: boot check only
      fi
    fi
    if [ "$real_ok" = 1 ] && [ -n "$_AP_HELD" ]; then
      # Part of a network is broken: hold exactly those sites, the rest goes live.
      if _prod_maintenance_hold "$t" "$root" "$_AP_HELD"; then
        state="partial"
        log_error "  Held behind the 503 (they don't boot or their home page is broken):"
        _apply_held_urls "$dir/verify.sites" "$_AP_HELD" | sed 's/^/    ✗ /' >&2
        log_ok "  The rest of the network is live."
        log_error "  Lift the hold once fixed:  wpsite maintenance $_AP_CLIENT off"
      else
        state="stuck"
        log_error "  Could not set the per-site hold — maintenance may still be on everywhere:  wpsite maintenance $_AP_CLIENT status"
      fi
    elif [ "$real_ok" = 1 ]; then
      if _prod_maintenance_off "$t" "$root"; then
        state="live"; log_ok "  Site boots and renders — maintenance OFF."
      else
        state="stuck"
        log_error "  Could not switch maintenance off! Do it NOW:  wpsite maintenance $_AP_CLIENT off"
        log_error "    (or by hand: $(_maintenance_manual_cmd "$t" "$root"))"
      fi
    else
      _prod_maintenance_hold "$t" "$root"
      state="held"
      log_error "  $([ "$boots" = 1 ] && echo "The HOME page is broken ($(head -1 "$dir/verify.gate.txt" | cut -f1,2 | tr '\t' ' '))" || echo "WordPress does NOT boot") — maintenance stays ON (permanent) so visitors see a clean 503."
      [ -n "$dir" ] && [ -s "$dir/verify.gate.txt" ] && log_error "  What the site returned: $dir/verify.gate.txt"
      log_error "  Lift it once fixed:  wpsite maintenance $_AP_CLIENT off"
    fi
  fi

  # 2) What does a VISITOR see now? (skipped while we deliberately hold maintenance)
  if [ "$state" != "held" ] && [ -n "$urls" ] && [ -s "$urls" ]; then
    log_info "[6/6] Verifying the live site..."
    local vurls="$urls" hu
    if [ -n "$_AP_HELD" ] && [ "$_AP_HELD" != all ]; then
      # Pages of held sites show the 503 on purpose — only the live ones are verified.
      vurls="$dir/verify.visitor.urls"; cp "$urls" "$vurls"
      while IFS= read -r hu; do
        [ -n "$hu" ] || continue
        awk -v p="${hu%/}" 'index($0, p) != 1' "$vurls" > "$vurls.tmp" && mv "$vurls.tmp" "$vurls"
      done < <(_apply_held_urls "$dir/verify.sites" "$_AP_HELD")
    fi
    _apply_probe_all "$vurls" "$dir/verify.txt"
    if [ -f "$dir/verify.before.txt" ]; then
      if _verify_compare "$dir/verify.before.txt" "$dir/verify.txt" "$dir/verify.compare.txt"; then live="ok"; else live="problems"; fi
      _verify_explain "$dir/verify.compare.txt" >&2
    elif grep -qv '^ok' "$dir/verify.txt"; then live="problems"; else live="ok"; fi
  elif [ "$state" != "held" ] && [ -z "$dir" ]; then
    live="skipped"                                    # stopped before anything was collected
  fi

  # 3) Test mail through the site's real mailer (needs a booting site). Multisite: one per
  # live site — each site can have its own mailer settings (WP Mail SMTP is per site).
  if [ "$boots" = 1 ]; then
    if [ -s "${dir:-/nonexistent}/verify.sites" ] && [ "$(grep -c . "$dir/verify.sites")" -gt 1 ]; then
      local sid surl sent=0 total=0 failed_sites=""
      while IFS="$(printf '\t')" read -r sid surl; do
        [ -n "$sid" ] || continue
        case ",$_AP_HELD," in *",$sid,"*) continue ;; esac
        total=$((total + 1))
        if _apply_test_mail "$t" "$root" "$_AP_CLIENT" "$surl"; then sent=$((sent + 1))
        else failed_sites="$failed_sites ${surl#*://}"; fi
      done < "$dir/verify.sites"
      if [ "$sent" = "$total" ]; then mail="sent"; _APPLY_MAIL_NOTE=" ($sent/$total sites)"
      else mail="FAILED"; _APPLY_MAIL_NOTE=" ($sent/$total sites; failed:$failed_sites)"; fi
    else
      if _apply_test_mail "$t" "$root" "$_AP_CLIENT"; then mail="sent"; else mail="FAILED"; fi
    fi
  else
    mail="skipped (site does not boot)"
  fi

  # 3b) The WP Staging backup on the server: its copy is in the Drive folder, so it is
  # deleted — but only when the run ends LIVE with every checked page fine (or production
  # was never touched). Otherwise it stays there: the one-click restore in wp-admin.
  case "${_AP_WPSTG:-}" in
    /*)
      if { [ "$state" = live ] && [ "$live" = ok ]; } || [ "$state" = untouched ]; then
        if _wpstg_remove_from_server "$t" "$root" "$_AP_WPSTG"; then _AP_WPSTG_SERVER="deleted"
        else _AP_WPSTG_SERVER="NOT deleted (see above)"; fi
      else
        _AP_WPSTG_SERVER="kept"
        log_warn "  The WP Staging backup stays on the server (the run did not end live and healthy) — restore it in wp-admin → WP Staging → Backups if needed; the next apply replaces it."
      fi ;;
  esac

  # 4) Reports from whatever exists.
  if [ -n "$dir" ] && [ -f "$dir/plugins.before.csv" ]; then
    if [ ! -s "$dir/plugins.after.csv" ] && [ "$boots" = 1 ]; then
      _prod_versions "$t" "$root" "$dir" after
    fi
    local core_after; core_after="$(_prod_wp "$t" "$root" core version 2>/dev/null | tr -d '\r')"
    [ -s "$dir/updates.outcome.tsv" ] || _classify_updates "$dir" "$_AP_CLIENT"
    _upgrade_report "$_AP_CLIENT (PRODUCTION)" "$_AP_STAMP" "$_AP_CORE_BEFORE" "$core_after" "$dir" > "$dir/report.txt" 2>/dev/null
    _compare_with_rehearsal "$dir" "$_AP_CLIENT" | tee -a "$dir/report.txt" >&2
    _update_briefing "$dir" "$_AP_CLIENT" 0
    # The customer report only describes a COMPLETED run — never a half-applied one.
    if [ "$_AP_UPDATES_DONE" = 1 ] && [ "$state" = "live" ]; then
      _write_client_report_de "$_AP_CLIENT" "$_AP_STAMP" "$_AP_CORE_BEFORE" "$core_after" "$dir" domain
    fi
  fi

  # 5) Summary — the last thing printed, and part of the report.
  local end_txt live_txt
  case "$state" in
    live)      end_txt="live (maintenance off)" ;;
    held)      end_txt="MAINTENANCE KEPT ON — the site does not work (clean 503 for visitors)" ;;
    partial)   end_txt="PARTLY LIVE — held behind the 503: $(_apply_held_urls "$dir/verify.sites" "$_AP_HELD" | sed 's#^[a-z]*://##; s#/$##' | tr '\n' ' ' | sed 's/ *$//'); the rest is live" ;;
    stuck)     end_txt="MAINTENANCE STILL ON — could not be switched off (see command above)" ;;
    untouched) end_txt="production not modified (stopped before maintenance mode)" ;;
  esac
  case "$live" in
    ok)       live_txt="$(grep -c '^ok' "$dir/verify.compare.txt" 2>/dev/null || grep -c . "$urls") page(s) OK$( n="$(grep -c '^unchanged' "$dir/verify.compare.txt" 2>/dev/null || true)"; [ "${n:-0}" -gt 0 ] && echo ", $n unchanged from before (not caused by the apply)")" ;;
    problems) live_txt="PROBLEMS — $(grep -c '^broken' "$dir/verify.compare.txt" 2>/dev/null || grep -vc '^ok' "$dir/verify.txt") page(s) worked before and don't now (see verify.compare.txt)" ;;
    *)        live_txt="$live" ;;
  esac
  local wpstg_txt=""
  case "$_AP_WPSTG_SERVER" in
    deleted) wpstg_txt=" — deleted from the server" ;;
    kept)    wpstg_txt=" — also still on the server (restore in wp-admin)" ;;
    ?*)      wpstg_txt=" — server copy $_AP_WPSTG_SERVER" ;;
  esac
  local summary rollback="${_AP_BACKUP:-}"
  # No own backup (the default since Dec 2026) → the WP Staging backup is the rollback.
  if [ -z "$rollback" ]; then
    case "${_AP_WPSTG:-}" in /*) rollback="the WP Staging backup (below)" ;; *) rollback="(none taken)" ;; esac
  fi
  summary="$(printf '\nFinal check (%s):\n  End state:   %s\n  Live check:  %s\n  Test mail:   %s%s\n  Updates:     %s\n  Rollback:    %s\n  WP Staging:  %s\n' \
    "$([ "$mode" = normal ] && echo "run completed" || echo "APPLY INCOMPLETE — aborted")" \
    "$end_txt" "$live_txt" "$mail" "${_APPLY_MAIL_NOTE:-}$([ -n "${_APPLY_MAIL_TO:-}" ] && [ "$mail" != skipped ] && echo " → $_APPLY_MAIL_TO")" \
    "$([ "$_AP_UPDATES_DONE" = 1 ] && { [ "$_AP_OK" = 1 ] && echo ok || echo "with problems (see update.log)"; } || echo "not completed")" \
    "$rollback" "${_AP_WPSTG:-(none taken)}$wpstg_txt")"
  printf '%s\n' "$summary" >&2
  [ -n "$dir" ] && printf '%s\n' "$summary" >> "$dir/report.txt"
  [ -n "$dir" ] && log_info "Report: $dir/report.txt   WP-CLI log: $dir/update.log"

  if [ "$mode" = normal ] && [ "$state" = live ] && [ "$live" = ok ] && [ "$mail" = sent ] && [ "$_AP_OK" = 1 ]; then
    log_ok "Production upgraded and verified."
    _AP_RC=0
  else
    [ "$mode" = abort ] && log_error "APPLY INCOMPLETE — see the final check above."
    [ "$mode" = normal ] && log_error "Production apply finished WITH PROBLEMS — see the final check above."
    [ -s "$dir/plugins.reconcile.txt" ] && log_error "Plugin activation problems: $dir/plugins.reconcile.txt"
    case "$_AP_WPSTG" in /*)
      if [ "$_AP_WPSTG_SERVER" = deleted ]; then
        log_error "Rollback if needed: upload $_AP_WPSTG in wp-admin → WP Staging → Backups, then restore it."
      else
        log_error "Fastest rollback: restore the WP Staging backup in wp-admin → WP Staging → Backups (copy: $_AP_WPSTG)."
      fi ;;
    esac
    [ -n "$_AP_BACKUP" ] && log_error "Manual rollback: restore $_AP_BACKUP (db.sql + prior versions from plugins.before.csv)."
    _AP_RC=1
  fi
  return "$_AP_RC"
}

cmd_apply() {
  local client="" check_only=0 wpstg=1
  while [ $# -gt 0 ]; do
    case "$1" in
      --check) check_only=1; shift ;;
      --no-wpstg) wpstg=0; shift ;;
      -*) die "Unknown flag: $1 (usage: wpsite apply <client> [--check] [--no-wpstg])" ;;
      *) [ -z "$client" ] || die "Unexpected argument: $1"; client="$1"; shift ;;
    esac
  done
  config_require_registry
  client="$(client_resolve "$client")" || exit 1
  require_client "$client"
  require_access "$client"
  log_info "Production server: $(client_label "$client")"
  # The restore point (and, with --no-wpstg, the backup) goes to the Drive.
  cloud_guard "$client" || die "Not applying to '$client' — fix its Drive backup folder first (see above)."

  local ssh_target wp_root
  ssh_target="$(client_get "$client" ssh)"
  wp_root="$(client_get "$client" wp_root)"
  [ -n "$ssh_target" ] && [ -n "$wp_root" ] || die "No ssh / wp_root for '$client' in mandos."

  # Soft rehearsal check — did they run the local upgrade first?
  if [ -z "$(_latest_upgrade_dir "$client")" ]; then
    log_warn "No local upgrade rehearsal found for $client."
    log_warn "Strongly recommended first: wpsite upgrade $client"
  fi

  ssh_setup_mux
  trap _backup_cleanup EXIT
  _remote_wp_prepare "$client"

  _WPSITE_RUN_CLIENT="$client"          # its hold list applies (preflight plan + updates)

  # Multisite: every check below covers EVERY site of the network (boot checks, the
  # sample pages, the per-site hold, a test mail per site).
  local is_ms=0
  _WPSITE_SITE_URLS=""
  if [ "$(_prod_wp "$ssh_target" "$wp_root" eval 'echo is_multisite() ? 1 : 0;' </dev/null 2>/dev/null | tr -d '[:space:]' || true)" = "1" ]; then
    is_ms=1
    _WPSITE_SITE_URLS="$(_ms_site_urls _prod_wp "$ssh_target" "$wp_root")"
    log_info "Multisite network: $(printf '%s\n' "$_WPSITE_SITE_URLS" | grep -c .) site(s) — each is checked; update-db runs --network."
  fi

  # Preflight: everything checked BEFORE the backup, the confirmation, anything.
  if ! _apply_preflight "$client" "$ssh_target" "$wp_root" "$wpstg"; then
    die "Not applying to '$client' — fix the preflight failures above first."
  fi
  if [ "$check_only" = 1 ]; then
    ssh_close_mux; trap - EXIT
    return 0
  fi

  # Hard confirmation: type the client name. No --yes bypass.
  log_warn "This UPGRADES PRODUCTION for '$(client_label "$client")' ($ssh_target:$wp_root)."
  log_warn "It is irreversible."
  if [ "$wpstg" = 1 ]; then
    log_warn "First a WP Staging backup (the rollback point): EVERY existing .wpstg on the server is deleted, the new one goes to the Drive folder — and is deleted from the server once the run ends live and healthy."
  else
    log_warn "WITHOUT a WP Staging backup (--no-wpstg) — no wp-admin restore point; a full own backup is taken instead."
  fi
  _confirm_prod "$client" || die "Aborted (confirmation did not match)."

  # From here on, every exit goes through _apply_finish.
  _apply_arm "$client" "$ssh_target" "$wp_root"

  # 1) WP Staging Pro backup = the restore point that works from wp-admin alone. Can't be
  # made → no apply (--no-wpstg is the explicit opt-out). Before our own backup and long
  # before maintenance, so a failure leaves the site exactly as it was.
  if [ "$wpstg" = 1 ]; then
    log_info "[1/6] WP Staging backup (restore point in wp-admin)..."
    _wpstg_backup_client "$client" apply \
      || die "WP Staging backup failed — refusing to upgrade production without it (override: --no-wpstg)."
    _AP_WPSTG="$_WPSTG_RESULT"
  else
    log_info "[1/6] WP Staging backup SKIPPED (--no-wpstg)."
    _AP_WPSTG="skipped (--no-wpstg)"
  fi

  # 2) Our own backup — ONLY without WP Staging (--no-wpstg), then it is the rollback
  # point: FULL mode (real media; light mode would need ImageMagick on the server and
  # restore no media). No backup -> we do not touch production.
  if [ "$wpstg" = 1 ]; then
    log_info "[2/6] Own production backup: not needed — the WP Staging backup is the rollback point."
  else
    log_info "[2/6] Fresh production backup (rollback point, full)..."
    _backup_one_client "$client" 1 \
      || die "Backup failed — refusing to upgrade production without a rollback point."
    # shellcheck disable=SC2012  # timestamp dirs; mtime sort via ls is fine
    _AP_BACKUP="$(ls -td "$(client_backup_dir "$client")"/*/ 2>/dev/null | head -1 || true)"
    _AP_BACKUP="${_AP_BACKUP%/}"
  fi

  _AP_STAMP="$(date +%Y%m%d_%H%M%S)"
  _AP_DIR="$(client_base "$client")/applies/$_AP_STAMP"
  local dir="$_AP_DIR"
  mkdir -p "$dir"
  _AP_CORE_BEFORE="$(_prod_wp "$ssh_target" "$wp_root" core version 2>/dev/null | tr -d '\r' || true)"
  # Fresh update data first, so the before-snapshot (and thus the plan) isn't stale.
  _refresh_update_cache "$dir/update.log" _prod_wp "$ssh_target" "$wp_root"
  _prod_versions "$ssh_target" "$wp_root" "$dir" before
  _apply_collect_verify_urls "$ssh_target" "$wp_root" "$dir/verify.urls" "$client"
  # Baseline: what every check page answers BEFORE anything changes — so the final check
  # can tell "broken by the apply" from "always like that" (a hidden login page).
  _apply_probe_all "$dir/verify.urls" "$dir/verify.before.txt" || true

  [ "$is_ms" = 1 ] && _ms_active_snapshot "$dir" before _prod_wp "$ssh_target" "$wp_root"

  # 2) Maintenance mode on — and refuse to update production unprotected.
  log_info "[3/6] Maintenance mode ON..."
  _WPSITE_MAINT_TOKEN="$(_maintenance_token)"
  # Mark maintenance as (possibly) on BEFORE switching it on: a half-successful "on" (page
  # uploaded, gate or lock failed) must be cleaned up by _apply_finish like any other exit —
  # the fault-injection harness caught exactly that leaving files behind.
  _AP_MAINT=1
  _prod_maintenance_on "$ssh_target" "$wp_root" "$_WPSITE_MAINT_TOKEN" \
    || die "Could not enable maintenance mode — refusing to update production unprotected."
  _WPSITE_STEP_HOOK=_apply_step_hook

  # 3) The critical section: no `set -e` here — every step is checked explicitly and the
  # run always proceeds to _apply_finish (the traps are only the safety net).
  set +e
  log_info "[4/6] Updating core/plugins/themes on PRODUCTION..."
  _run_updates "$dir" "$is_ms" _prod_wp "$ssh_target" "$wp_root" || _AP_OK=0
  _prod_wp "$ssh_target" "$wp_root" cache flush >/dev/null 2>&1
  _apply_step_hook

  # Restore plugins the update knocked out, while the site is still behind the gate —
  # a reactivation that fatals must not be visible to visitors.
  _prod_versions "$ssh_target" "$wp_root" "$dir" after
  _report_missed_updates "$dir"
  _classify_updates "$dir" "$client"
  _reconcile_active_plugins "$dir/plugins.before.csv" "$dir/plugins.after.csv" \
    "$dir/update.log" "$dir/plugins.reconcile.txt" _prod_wp "$ssh_target" "$wp_root" || _AP_OK=0
  if [ "$is_ms" = 1 ]; then
    _ms_active_snapshot "$dir" after _prod_wp "$ssh_target" "$wp_root"
    _ms_reconcile_subsites "$dir" "$dir/update.log" "$dir/plugins.reconcile.txt" _prod_wp "$ssh_target" "$wp_root" || _AP_OK=0
  fi
  _AP_UPDATES_DONE=1

  _apply_finish normal
  local rc=$?
  set -e
  ssh_close_mux
  trap - EXIT INT TERM
  return "$rc"
}
