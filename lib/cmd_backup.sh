# shellcheck shell=bash
# wpsite backup <client> — snapshot a remote WordPress site to local artifacts.
#
# Produces, under <base_dir>/<client>/backups/<timestamp>/:
#   db.sql            full database export
#   wp-content.tar.gz wp-content WITHOUT uploads
#   media_map.txt     filepath|width|height for every upload (for placeholders)
#   meta.env          source siteurl/home + WP/PHP versions (consumed by `up`)

# EXIT-trap cleanup. Reads globals (not cmd_backup's locals, which are gone by
# the time the trap fires) and tolerates them being unset under `set -u`.
_backup_cleanup() {
  if [ -n "${_WPSITE_CLEAN_TMP:-}" ]; then
    log_debug "Cleaning up remote temp dir ${_WPSITE_CLEAN_TMP}..."
    wpsite_ssh "${_WPSITE_CLEAN_TARGET:-}" "rm -rf '${_WPSITE_CLEAN_TMP}'" 2>/dev/null || true
  fi
  # A WP Staging download interrupted mid-way (lib/wpstaging.sh) — never a half file left.
  if [ -n "${_WPSTG_INCOMING:-}" ]; then rm -rf "$_WPSTG_INCOMING"; fi
  ssh_close_mux
}

# The remote payload, piped to the server's `bash -s` over stdin. Single-quoted
# heredoc: expanded on the SERVER, not here. Required env (prepended by the
# caller as %q-quoted assignments): WP_ROOT, REMOTE_TMP.
_backup_remote_script() {
  cat <<'REMOTE_EOF'
    set -e
    # Host wp not usable as-is (see _remote_wp_prepare) — run a phar (the host's own or
    # the one wpsite uploaded) with the command-line PHP wpsite found (absolute paths; a
    # bare `php` is the CGI build on Strato). A FUNCTION, so every wp call below,
    # including the `command -v wp` check and the ones inside $(...), picks it up unchanged.
    if [ -n "${WPSITE_WP_PHAR:-}" ]; then
      wp() { "${WPSITE_WP_PHP:-php}" -d memory_limit=512M -d max_execution_time=300 "$WPSITE_WP_PHAR" "$@"; }
    fi
    # identify (ImageMagick) is only needed to measure media for placeholders.
    REQUIRED="wp tar"; [ -z "$FULL_BACKUP" ] && REQUIRED="$REQUIRED identify"
    for cmd in $REQUIRED; do
      command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: $cmd is not installed on the remote server." >&2; exit 1; }
    done

    cd "$WP_ROOT" || { echo "ERROR: cannot cd to $WP_ROOT" >&2; exit 1; }

    # Stale-staging sweep: only when staging on the webspace (SWEEP_BASE set, i.e.
    # NOT /tmp, which the OS reaps itself). A dropped SSH connection can orphan a
    # multi-GB staging dir against the client's disk quota — reap our own siblings
    # older than a day before creating this run's dir.
    if [ -n "${SWEEP_BASE:-}" ] && [ -d "$SWEEP_BASE" ]; then
      find "$SWEEP_BASE" -maxdepth 1 -type d -name "${SWEEP_PREFIX}*" -mtime +0 -exec rm -rf {} + 2>/dev/null || true
    fi

    mkdir -p "$REMOTE_TMP" && chmod 700 "$REMOTE_TMP" || { echo "ERROR: cannot create staging dir $REMOTE_TMP" >&2; exit 1; }

    echo "Capturing site metadata..."
    # A noisy plugin can print PHP diagnostics on STDOUT (after an empty line) — they must
    # never end up in meta.env / sites.csv. wpv = wp with those lines (and blanks) dropped.
    _nodiag() { grep -vE '^[[:space:]]*$|^(<br />)?[[:space:]]*(<b>)?(PHP )?(Warning|Notice|Deprecated|Strict Standards|Fatal error|Parse error)(</b>)?:' || true; }
    wpv() { wp "$@" 2>/dev/null | _nodiag; }
    IS_MS="$(wpv eval 'echo is_multisite() ? 1 : 0;' --allow-root | tr -d '[:space:]')"
    [ "$IS_MS" = "1" ] || IS_MS=0
    {
      echo "SOURCE_SITEURL=$(wpv option get siteurl --allow-root | head -1)"
      echo "SOURCE_HOME=$(wpv option get home --allow-root | head -1)"
      echo "WP_VERSION=$(wpv core version --allow-root | head -1)"
      echo "PHP_VERSION=$(wpv eval 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' --allow-root | head -1)"
      echo "BACKUP_MODE=${BACKUP_MODE:-placeholder}"
      echo "MULTISITE=$IS_MS"
      # Production table prefix (often customized on managed/hardened hosts, e.g.
      # 'hfm3_'). The replica's wp-config must match it or WP/wp-cli report the
      # install as missing and the URL rewrite silently does nothing.
      echo "TABLE_PREFIX=$(wpv config get table_prefix --allow-root | head -1)"
    } > "$REMOTE_TMP/meta.env"
    if [ "$IS_MS" = "1" ]; then
      echo "Multisite detected — recording the network (sites.csv)..."
      echo "SUBDOMAIN_INSTALL=$(wpv eval 'echo (defined("SUBDOMAIN_INSTALL") && SUBDOMAIN_INSTALL) ? 1 : 0;' --allow-root | tr -d '[:space:]')" >> "$REMOTE_TMP/meta.env"
      wpv site list --fields=blog_id,domain,path,url --format=csv --allow-root | tr -d '\r' > "$REMOTE_TMP/sites.csv"
    fi

    echo "Exporting database..."
    # Managed hosts (IONOS et al.) front their MySQL with a SELF-SIGNED certificate,
    # and MariaDB clients >= 11.4 verify the server cert by DEFAULT — so the dump
    # dies with "TLS/SSL error: Certificate verification failure" on a site that PHP
    # itself connects to happily (mysqli does not verify). Try the verifying export
    # first and only retry unverified when that is the actual failure, so a host with
    # a trustworthy cert keeps verifying.
    if ! wp db export "$REMOTE_TMP/db.sql" --allow-root 2>"$REMOTE_TMP/db_export.err"; then
      if grep -qiE 'certificate|TLS/SSL error' "$REMOTE_TMP/db_export.err"; then
        cat "$REMOTE_TMP/db_export.err" >&2
        echo "DB server certificate is not verifiable (self-signed host cert) — retrying without server-cert verification..."
        wp db export "$REMOTE_TMP/db.sql" --allow-root --ssl-verify-server-cert=0
      else
        cat "$REMOTE_TMP/db_export.err" >&2
        exit 1
      fi
    fi
    rm -f "$REMOTE_TMP/db_export.err"

    # Regenerable caches + other backup/staging plugins' archive output (WP Staging
    # .wpstg files, UpdraftPlus, All-in-One WP Migration, WPvivid …). These are
    # backups-of-the-site — huge and never wanted in a dev replica — so they're
    # dropped in BOTH modes. The */ variants also catch multisite
    # (wp-content/uploads/sites/<id>/...).
    PRUNE_DIRS="cache et-cache wphb-cache endurance-page-cache updraft ai1wm-backups wpvivid wp-staging"
    # In placeholder mode this list drives BOTH the dimension map and the tar
    # excludes, so they can't drift. In full mode media is kept, so neither runs.
    MEDIA_EXTS="jpg jpeg png gif webp mp4 mov webm pdf"

    if [ -n "$FULL_BACKUP" ]; then
      echo "Full backup: including all media files (no placeholders, no media map)."
    else
      echo "Mapping media file dimensions (images, videos, PDFs)..."
      : > "$REMOTE_TMP/media_map.txt"
      if [ -d "wp-content/uploads" ]; then
        # Build a case-insensitive find expression from MEDIA_EXTS. find recurses
        # into multisite sites/<id>/... automatically — no special-casing needed.
        find_expr=(); first=1
        for ext in $MEDIA_EXTS; do
          if [ "$first" = 1 ]; then find_expr+=( -iname "*.$ext" ); first=0
          else find_expr+=( -o -iname "*.$ext" ); fi
        done
        find wp-content/uploads -type f \( "${find_expr[@]}" \) -print0 |
        while IFS= read -r -d '' file; do
          ext_lower=$(printf '%s' "${file##*.}" | tr '[:upper:]' '[:lower:]')
          case "$ext_lower" in
            pdf) DIM="0|0" ;;   # PDFs become empty placeholders; no dimensions needed
            # [0] reads only the first video frame so this stays fast.
            *)   DIM=$(identify -format "%w|%h" "${file}[0]" 2>/dev/null || echo "800|600") ;;
          esac
          echo "$file|$DIM" >> "$REMOTE_TMP/media_map.txt"
        done
      fi
    fi

    echo "Archiving wp-content..."
    tar_excludes=()
    # Placeholder mode only: exclude media FILES by extension wherever they live
    # under uploads (tar's * matches /, so one pattern covers every depth incl.
    # multisite). Full mode keeps all media, so these excludes are skipped.
    if [ -z "$FULL_BACKUP" ]; then
      for ext in $MEDIA_EXTS; do
        ext_up=$(printf '%s' "$ext" | tr '[:lower:]' '[:upper:]')   # cover .JPG etc.
        tar_excludes+=( --exclude="wp-content/uploads/*.$ext" --exclude="wp-content/uploads/*.$ext_up" )
      done
    fi
    for d in $PRUNE_DIRS; do
      tar_excludes+=( --exclude="wp-content/uploads/$d" --exclude="wp-content/uploads/*/$d" )
    done
    # Top-level wp-content page caches + env-specific config: regenerable, often
    # huge (WP Rocket can be tens of MB), and full of HARDCODED absolute production
    # URLs that search-replace can't fix (they live in files, not the DB).
    for d in cache wp-rocket-config w3tc-config litespeed; do
      tar_excludes+=( --exclude="wp-content/$d" )
    done
    # Caching/DB drop-ins break a local clone (point at Redis / WP Rocket / etc.)
    # and are recreated by their plugins anyway — never ship them.
    for f in advanced-cache.php object-cache.php db.php; do
      tar_excludes+=( --exclude="wp-content/$f" )
    done
    tar -czf "$REMOTE_TMP/wp-content.tar.gz" "${tar_excludes[@]}" wp-content || [ $? -eq 1 ]
    echo "BACKUP_SUCCESSFUL"
REMOTE_EOF
}

# Explain a failed remote backup by ssh's exit status. 255 = the SSH CONNECTION failed
# (ssh's own code; the remote script never exits 255): a dropped link mid-run leaves no
# error output at all — ksk's 10 GB wp-content archive ran silent past the host's ~5 min
# idle cut, which used to be misreported as a full /tmp. Anything else came from the
# remote script, whose own error is in the streamed output above.
_backup_failure_hint() { # client rc
  if [ "$2" -eq 255 ]; then
    log_error "$1: remote backup failed — the SSH connection was lost (exit 255)."
    log_warn  "  The server or a firewall dropped the link mid-run; the backup steps themselves printed no error."
    log_warn  "  Check your network and retry. If it keeps happening at the same step (a long, silent"
    log_warn  "  step like archiving a large wp-content), the host may cut connections after a time limit."
  else
    log_error "$1: remote backup failed (exit $2, see output above)."
    log_warn  "  If the output shows a disk/space error, the host's /tmp is likely too small:"
    log_warn  "  set clients.$1.remote_tmp to a path on your webspace (e.g. ~/.wpsite_tmp) and retry."
    log_warn  "  If the output just stops without an error, the remote process was likely killed by the host."
  fi
  return 0
}

# The remote staging dir for backups: clients.<c>.remote_tmp (wpsite's registry), default
# /tmp. Shared hosts (Strato et al.) cap /tmp far below the webspace quota — point it at
# e.g. ~/.wpsite_tmp instead. A leading ~ is resolved on the REMOTE (no eval); the result
# is absolute. Also used by apply's preflight to check the dir before anything starts.
_remote_staging_base() { # client ssh_target
  local base; base="$(wclient_get "$1" remote_tmp)"
  [ -n "$base" ] || base="/tmp"
  # shellcheck disable=SC2088,SC2016  # ~ is a literal case pattern; $HOME is the REMOTE's
  case "$base" in
    "~"|"~/"*) base="$(wpsite_ssh "$2" 'printf %s "$HOME"' </dev/null || true)${base#\~}" ;;
  esac
  printf '%s' "$base"
}

# Back up a single client. Returns non-zero (without die-ing) so --all can carry
# on to the next client. Assumes ssh mux is already set up by the caller.
_backup_one_client() { # client full_flag persist_flag
  local client="$1" full="$2" persist="${3:-0}"

  access_has "$client" || { log_error "$client: no production access in mandos (mandos client add $client)"; return 1; }
  is_wordpress_client "$client" || { log_error "$client: not a WordPress client (no wp_root in mandos) — skipped"; return 1; }
  cloud_guard "$client" || { log_error "$client: not backed up (see above)"; return 1; }
  client_link "$client"        # a first backup must land in the id folder, not a real clients/<name>
  _ssh_use_client "$client"
  local ssh_target wp_root
  ssh_target="$(client_get "$client" ssh)"
  wp_root="$(client_get "$client" wp_root)"
  [ -n "$ssh_target" ] || { log_error "$client: no ssh target in mandos"; return 1; }
  [ -n "$wp_root" ]    || { log_error "$client: no wp_root in mandos"; return 1; }

  local timestamp run_id remote_base remote_tmp sweep_base dest mode="placeholder" full_flag=""
  timestamp="$(date +%Y%m%d_%H%M%S)"
  run_id="wpsite_${client}_${timestamp}"
  # Staging dir on the remote. Default /tmp; overridable per client via
  # clients.<c>.remote_tmp. Shared hosts (Strato et al.) cap /tmp far below the
  # webspace quota — point this at e.g. ~/.wpsite_tmp (above the docroot) instead.
  remote_base="$(_remote_staging_base "$client" "$ssh_target")"
  remote_tmp="${remote_base%/}/${run_id}"
  # Only sweep stale staging dirs when NOT on /tmp (the OS reaps /tmp itself).
  sweep_base=""
  [ "$remote_base" = "/tmp" ] || sweep_base="$remote_base"
  # A persistent backup carries a -permanent suffix in its folder name: visible in
  # Drive, exempt from rolling prune. The remote staging name stays the plain ts.
  local folder="$timestamp"; [ "$persist" = "1" ] && folder="${timestamp}-permanent"
  dest="$(client_backup_dir "$client")/$folder"
  [ "$full" = "1" ] && { mode="full"; full_flag="1"; }

  log_info "Client:       $(client_label "$client")"
  log_info "Remote:       $ssh_target:$wp_root"
  log_info "Local backup: $dest"
  log_info "Mode:         $mode$([ "$mode" = full ] && echo ' (real media, larger)' || echo ' (media → placeholders)')"
  [ "$persist" = "1" ] && log_info "Persist:      yes (exempt from rolling prune)"

  # Stash what the EXIT-trap safety net needs (locals are gone by the time it fires).
  _WPSITE_CLEAN_TARGET="$ssh_target"
  _WPSITE_CLEAN_TMP="$remote_tmp"

  mkdir -p "$dest"

  _remote_wp_prepare "$client"
  local wp_phar="" wp_php=""
  if [ "$_WPSITE_WP_MODE" != host ]; then wp_phar="$_WPSITE_REMOTE_PHAR"; wp_php="$_WPSITE_REMOTE_PHP"; fi

  # The remote script is piped to `bash -s` over stdin — no embedding in a command
  # argument (its quotes/heredocs stay safe), no tmux. Output streams live.
  log_info "Running remote backup (streaming output)..."
  local rb_rc=0
  {
    printf 'WP_ROOT=%q\nREMOTE_TMP=%q\nFULL_BACKUP=%q\nBACKUP_MODE=%q\nSWEEP_BASE=%q\nSWEEP_PREFIX=%q\nWPSITE_WP_PHAR=%q\nWPSITE_WP_PHP=%q\nexport WP_ROOT REMOTE_TMP FULL_BACKUP BACKUP_MODE SWEEP_BASE SWEEP_PREFIX WPSITE_WP_PHAR WPSITE_WP_PHP\n' \
      "$wp_root" "$remote_tmp" "$full_flag" "$mode" "$sweep_base" "wpsite_${client}_" "$wp_phar" "$wp_php"
    _backup_remote_script
  } | wpsite_ssh "$ssh_target" bash -s || rb_rc=$?
  if [ "$rb_rc" -ne 0 ]; then
    _backup_failure_hint "$client" "$rb_rc"
    wpsite_ssh "$ssh_target" "rm -rf '$remote_tmp'" 2>/dev/null || true
    return 1
  fi

  # Download via tar-over-SSH (not rsync): shared hosts like mittwald often lack
  # rsync, but always have tar (it just built wp-content.tar.gz). MUST be checked
  # explicitly — _backup_one_client runs inside an `if` (for --all), which disables
  # set -e, so an unchecked failure would silently report success.
  log_info "Downloading artifacts..."
  if ! wpsite_ssh "$ssh_target" "tar -czf - -C '$remote_tmp' ." | tar -xzf - -C "$dest"; then
    log_error "$client: download failed (is tar available on the server?)."
    wpsite_ssh "$ssh_target" "rm -rf '$remote_tmp'" 2>/dev/null || true
    return 1
  fi
  # Sanity-check the artifacts actually arrived (catches a partial transfer).
  if ! [ -s "$dest/db.sql" ] || ! [ -s "$dest/wp-content.tar.gz" ]; then
    log_error "$client: backup incomplete (db.sql / wp-content.tar.gz missing)."
    wpsite_ssh "$ssh_target" "rm -rf '$remote_tmp'" 2>/dev/null || true
    return 1
  fi

  wpsite_ssh "$ssh_target" "rm -rf '$remote_tmp'" 2>/dev/null || true   # explicit cleanup
  log_ok "Backup saved to $dest"

  # The ONE place (besides a passing `wpsite test`) a client joins wpsite: an ID mandos knows
  # but wpsite doesn't is registered after its first successful backup — BEFORE the push, so
  # this backup already lands in the server's own folder.
  if ! wclient_has "$client"; then
    wclient_register_new "$client" || { log_error "$client: the backup is saved locally, but the client could not be registered in wpsite (see above)"; return 1; }
    log_ok "Registered '$client' in wpsite ($(wpsite_team_file))."
  fi

  # Cloud: push this backup up, then enforce rolling retention. Both are warn-only
  # — a cloud hiccup must never turn a good local backup into a reported failure.
  _backup_post_cloud "$client" "$folder"
  return 0
}

# Keep the cloud mapping in sync with reality. A pinned cloud_folder covers the phase
# where a site lives on *.wird.cool and its backups belong under the FINAL client-domain
# folder. When the site later goes live (or rebrands) onto a DIFFERENT domain that has
# its OWN LIVE_WEB folder, follow it automatically so nobody has to remember to re-pin.
# Strictly gated — never guesses, never creates a folder, never writes for an unpinned
# client (derivation already tracks a live site there):
#   • only acts when clients.<c>.cloud_folder is already set;
#   • only when this backup's live domain differs from that pin;
#   • only when <cloud_base>/<new-domain> ALREADY exists as a project folder.
# A detected domain with no folder (the normal under-construction state) is left alone.
# A customer with SEVERAL servers is never followed: the folder is the customer's, and one
# server's new domain (a relaunch) must not move the others. An admin changes it by hand.
_backup_track_domain() { # client folder
  local client="$1" folder="$2" meta domain cbase current
  cbase="$(config_cloud_base)"; [ -n "$cbase" ] || return 0
  [ -d "$cbase" ] || return 0                       # Drive not mounted → skip
  current="$(client_get "$client" cloud_folder)"
  [ -n "$current" ] || return 0                     # only auto-remap an existing pin
  meta="$(client_backup_dir "$client")/$folder/meta.env"
  [ -f "$meta" ] || return 0
  domain="$(grep -m1 '^SOURCE_HOME=' "$meta" 2>/dev/null | cut -d= -f2- || true)"
  domain="${domain#*://}"; domain="${domain%%/*}"; domain="${domain%%:*}"; domain="${domain#www.}"
  [ -n "$domain" ] || return 0
  [ "$domain" = "$current" ] && return 0            # already tracking it
  [ -d "$cbase/$domain" ] || return 0               # new domain has no folder → leave the pin (still under construction)
  if [ "$(client_sibling_count "$client")" -gt 1 ]; then
    log_warn "  the site now runs on $domain, but its customer has several servers — the project folder stays $current."
    log_warn "  If the customer moves there: an admin changes the folder in mandos, and the server folders in $current/$WPSITE_CLOUD_BACKUP_SUBDIR move along by hand."
    return 0
  fi
  # The site now lives on a domain with its own project folder — follow it. mandos does
  # it (`mandos cloud follow`, newer than 0.5.0): for a team client in the TEAM file, so the next
  # import doesn't undo it — a local `client set` alone would flip back at every sync.
  # Older mandos / team file not writable: the local write as before. Guarded so an
  # unreachable registry can never abort the backup.
  if _mandos cloud follow "$client" "$domain" 2>/dev/null; then
    log_ok "  domain change detected → project folder now $domain (was $current)"
  elif _client_file >/dev/null && client_set "$client" cloud_folder "$domain"; then
    log_ok "  domain change detected → cloud_folder remapped on this Mac only: $current → $domain"
  fi
  _WPSITE_CLOUD_MAP=""
  return 0
}

# Auto-push the just-made backup + enforce rolling retention. Cloud problems warn.
_backup_post_cloud() { # client folder
  local client="$1" folder="$2" cdir cbase
  _backup_track_domain "$client" "$folder"   # follow a real domain change before pushing
  if cloud_available "$client"; then
    if _cloud_push_one "$client" "$folder"; then log_ok "  ↑ cloud: $folder"
    else log_warn "  cloud push of $folder skipped/failed."; fi
    _backup_autoprune "$client"
    return 0
  fi
  cdir="$(client_cloud_dir "$client")"
  [ -n "$cdir" ] || return 0   # cloud feature off, or no project folder derivable yet
  cbase="$(config_cloud_base)"
  if [ -n "$cbase" ] && [ -d "$cbase" ]; then
    # Drive IS mounted but the project folder doesn't exist — typically a *.wird.cool
    # site whose backups belong under the FINAL client-domain folder in LIVE_WEB.
    log_warn "  cloud skipped — project folder not found in Drive:"
    log_warn "    $(client_project_dir "$client")"
    log_warn "  Point it at the right LIVE_WEB folder: mandos client edit $client"
  else
    log_warn "  cloud not mounted — local only (run 'wpsite backup sync' when back online)."
  fi
  return 0
}

# Rolling retention after a backup: keep the newest <keep_backups> NON-permanent
# backups; delete the rest from local + cloud + manifest. Skipped (with a warning)
# when the cloud is unavailable — deleting locally only would just be re-downloaded
# by the next sync, since the cloud is the source of truth.
_backup_autoprune() { # client
  local client="$1" keep d id
  keep="$(client_keep_backups "$client")"
  if ! cloud_available "$client"; then
    log_warn "  cloud not mounted — skipping auto-prune (keeps will be enforced on next sync/prune)."
    return 0
  fi
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    id="$(basename "$d")"
    log_info "  prune (keep $keep): $id"
    _do_delete_backup "$client" "$id" both || true
  done < <(_prune_candidates "$client" "$keep" "")
  return 0
}

cmd_backup() {
  # Subcommands: `backup sync …` (cloud reconciliation) and `backup persist …`.
  case "${1:-}" in
    sync)    shift; _cmd_backup_sync "$@"; return ;;
    persist) shift; _cmd_backup_persist "$@"; return ;;
  esac

  # Full (real media) is the DEFAULT; --light opts into placeholder media. --full is
  # still accepted (now a no-op) so existing scripts/callers don't break.
  local all=0 full=1 persist=0 client="" wpstg=0 media_flag=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --all)     all=1; shift ;;
      --full)    full=1; media_flag=1; shift ;;
      --light)   full=0; media_flag=1; shift ;;
      --persist) persist=1; shift ;;
      --wpstg)   wpstg=1; shift ;;
      -*) die "Unknown flag: $1" ;;
      *) client="$1"; shift ;;
    esac
  done

  config_require_registry

  # --wpstg: a WP Staging Pro backup INSTEAD of our own (lib/wpstaging.sh) — one client,
  # an existing wpsite client (it never registers anyone; that stays our own backup's job).
  if [ "$wpstg" = 1 ]; then
    [ "$all" = 0 ] || die "--wpstg backs up one client at a time (no --all)."
    [ "$media_flag" = 0 ] && [ "$persist" = 0 ] || die "--wpstg makes a WP Staging backup — --light/--full/--persist don't apply."
    [ -n "$client" ] || die "Usage: wpsite backup <client> --wpstg"
    client="$(client_resolve "$client")" || exit 1
    require_client "$client"
    require_access "$client"
    cloud_guard "$client" || die "$client: no WP Staging backup made."
    ssh_setup_mux
    trap _backup_cleanup EXIT
    _remote_wp_prepare "$client"
    local wrc=0
    _wpstg_backup_client "$client" backup || wrc=$?
    _backup_cleanup
    trap - EXIT
    [ "$wrc" = 0 ] || die "$client: WP Staging backup failed."
    return 0
  fi

  # Determine the target client list (sequential — one remote server at a time).
  local clients=() c
  if [ "$all" = 1 ]; then
    [ -z "$client" ] || die "Use either a <client> or --all, not both."
    while IFS= read -r c; do [ -n "$c" ] && clients+=("$c"); done < <(config_clients)
    [ "${#clients[@]}" -gt 0 ] || die "No clients configured."
  else
    [ -n "$client" ] || die "Specify a <client>, or --all to back up every client."
    client="$(client_resolve "$client")" || exit 1
    if ! wclient_has "$client"; then
      access_has "$client" || die "Client '$client' not found (neither in wpsite nor in mandos)."
      is_wordpress_client "$client" || die "'$client' is not a WordPress client (no wp_root in mandos) — wpsite doesn't manage it."
      log_info "'$client' is new in wpsite — it is registered once this first backup succeeds."
    fi
    clients=("$client")
  fi

  ssh_setup_mux
  trap _backup_cleanup EXIT   # safety net: cleans the in-progress client + mux on abort

  local failed=() ok=0 total="${#clients[@]}"
  for c in "${clients[@]}"; do
    [ "$total" -gt 1 ] && log_info "━━ ($((ok + ${#failed[@]} + 1))/$total) $c ━━"
    if _backup_one_client "$c" "$full" "$persist"; then
      ok=$((ok + 1))
    else
      failed+=("$c")
    fi
  done

  ssh_close_mux
  trap - EXIT

  if [ "${#failed[@]}" -gt 0 ]; then
    [ "$total" -gt 1 ] && log_warn "Backed up $ok/$total; failed: ${failed[*]}"
    return 1
  fi
  [ "$total" -gt 1 ] && log_ok "Backed up all $ok client(s)."
  # (_backup_one_client registers a new client itself, before its first push.)
  if [ "$all" = 0 ] && ! wclient_has "$client"; then
    wclient_register_new "$client" || return 1
    log_ok "Registered '$client' in wpsite ($(wpsite_team_file))."
  fi
  return 0
}

# wpsite backup sync [<client>|--all] [--dry-run]
# Reconcile local backups with the cloud (cloud = source of truth). No arg / --all
# syncs every client; a <client> syncs just that one.
_cmd_backup_sync() {
  local all=0 dry=0 client=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --all)     all=1; shift ;;
      --dry-run) dry=1; shift ;;
      -*) die "Unknown flag: $1" ;;
      *) client="$1"; shift ;;
    esac
  done

  config_require_registry
  [ -n "$(config_cloud_base)" ] || log_warn "cloud_base not set — only clients with an explicit cloud_dir will sync."

  if [ -n "$client" ]; then
    [ "$all" = 1 ] && die "Use either a <client> or --all, not both."
    client="$(client_resolve "$client")" || exit 1
    require_client "$client"
    _cloud_sync_client "$client" "$dry"
  else
    _cloud_sync_all "$dry"
  fi
}

# wpsite backup persist <client> <backup-id> [--off]
# Promote (or, with --off, demote) an existing backup to permanent: renames its
# folder to add/remove the -permanent suffix locally + on the cloud, exempting it
# from rolling prune. Tolerates being given either the bare id or the suffixed one.
_cmd_backup_persist() {
  local off=0 client="" id=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --off) off=1; shift ;;
      -*) die "Unknown flag: $1" ;;
      *) if [ -z "$client" ]; then client="$1"; else id="$1"; fi; shift ;;
    esac
  done

  config_require_registry
  [ -n "$client" ] && [ -n "$id" ] || die "Usage: wpsite backup persist <client> <backup-id> [--off]"
  client="$(client_resolve "$client")" || exit 1
  require_client "$client"
  cloud_guard "$client" || die "Nothing renamed."

  local bd base oldid newid
  bd="$(client_backup_dir "$client")"
  base="${id%-permanent}"
  if   [ -d "$bd/$base-permanent" ]; then oldid="$base-permanent"
  elif [ -d "$bd/$base" ];           then oldid="$base"
  else die "No backup '$base' for $client (see: wpsite list $client)."; fi

  if [ "$off" = 1 ]; then newid="$base"; else newid="$base-permanent"; fi
  if [ "$oldid" = "$newid" ]; then
    log_ok "$client: $oldid is already $([ "$off" = 1 ] && echo 'non-' )permanent."
    return 0
  fi

  rm -rf "${bd:?}/${newid:?}"
  mv "$bd/$oldid" "$bd/$newid" || die "$client: rename $oldid → $newid failed."
  _cloud_rename "$client" "$oldid" "$newid"
  _audit_log "$client" "$([ "$off" = 1 ] && echo unpersist || echo persist)" "$newid"
  log_ok "$client: $oldid → $newid"
}
