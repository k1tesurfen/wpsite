# shellcheck shell=bash
# WP Staging Pro restore points — `wpsite backup <c> --wpstg` and the mandatory first
# step of `wpsite apply`.
#
# Why a SECOND backup format: wpsite's own backup (db.sql + wp-content.tar.gz) feeds the
# local replicas, but restoring production from it needs SSH + database work. A WP
# Staging backup restores from wp-admin alone — the way the team has always fixed a
# broken site. So before apply touches production, there must be one.
#
# The model (the user's rules, not tunables — Dec 2026):
#   * ONE copy, in the Drive: <project>/100_Backup/wp-staging/, newest only. NEVER on this
#     machine (only a transient download dir while it is verified). No reachable Drive
#     folder → no WP Staging backup at all (and so no apply): nothing on the server is
#     touched. The wp-staging/ subfolder is invisible to `backup sync`/prune — their
#     mirror scope is the YYYYMMDD_HHMMSS folder pattern only.
#   * NO .wpstg left on production afterwards. Hostings are small, so EVERY .wpstg in WP
#     Staging's backups folder — hand-made ones included — is deleted BEFORE a new one is
#     created (there may not be room for two). The new one is deleted once its copy is in
#     the Drive folder: `backup --wpstg` right away; apply only when the run ends LIVE and
#     every checked page is fine (_wpstg_remove_from_server from _apply_finish) — until
#     then it stays on the server for a one-click restore in wp-admin. A run that ends
#     broken keeps it there. Not waiting for Drive to finish uploading is deliberate.
#
# Mechanics (WP Staging Pro ≥ 6.x, verified on buymysite with 6.19.0):
#   `wp wpstg backupCreate storages=local-storage` only QUEUES a job and prints its id
#   ("Job ID …"); the plugin runs it in the background (a loopback request it fires itself,
#   with the `wpstg_queue_process` cron hook as its fallback). `wp wpstg status <id>`
#   reports running / finished (+ JSON) / failed. The finished file is
#   <domain>_<date>_<internal-id>.wpstg, the internal id being the JSON's "jobId".
#   Delete + probe go through the plugin's own classes (BackupsFinder, BackupDeleter —
#   which also remove multipart pieces and respect its transfer locks) via `wp eval`;
#   there is no CLI command for either.
#
# Two CLI generations (_WPSTG_CLI, detected by the probe):
#   new  (6.19 on buymysite, 6.15.1 on solid-unit): `wpstg backupCreate`, `wpstg status <id>`.
#        6.15.1 reads only POSITIONAL name=/storages= and its status exits 1 ("Could not
#        find any DTO…") while a chunk runs — so options go both ways, without --quiet,
#        and that error counts as "running" (see _wpstg_create / _wpstg_wait).
#   old  (6.7.2 on baulandentwicklung): `wpstg backup-create name=… storages=…` — options
#        are POSITIONAL key=value pairs, only --quiet is a flag — and `wpstg backup-status
#        <id>`. Its status prints the latest queue action's DTO, so `"isRunning": false`
#        also shows up whenever an intermediate step ends; only "This Backup has already
#        been finished." (printed for the FINAL step) means done. Same DTO fields, same
#        file naming, same BackupsFinder/BackupDeleter.
#
# Every function here returns non-zero instead of dying and checks each step itself:
# apply calls the orchestrator under `|| die`, which disables `set -e` inside.

WPSITE_WPSTG_SUBDIR="wp-staging"
WPSITE_WPSTG_TIMEOUT="${WPSITE_WPSTG_TIMEOUT:-3600}"   # max seconds for the server-side job
WPSITE_WPSTG_POLL="${WPSITE_WPSTG_POLL:-10}"           # seconds between status checks
WPSITE_WPSTG_STALL="${WPSITE_WPSTG_STALL:-120}"        # no progress this long → run the queue from WP-CLI
_WPSTG_INCOMING=""                                     # download in progress (cleaned by _backup_cleanup)
_WPSTG_RESULT=""                                       # where the downloaded copy ended up

_wpstg_local_dir() { printf '%s/%s' "$(client_base "$1")" "$WPSITE_WPSTG_SUBDIR"; }
_wpstg_cloud_dir() { # client — empty when the client has no cloud folder
  local c; c="$(client_cloud_dir "$1")"
  [ -n "$c" ] && printf '%s/%s' "$c" "$WPSITE_WPSTG_SUBDIR"
  return 0
}

# Why the backup can't go to the Drive (empty = it can). The copy lives ONLY there.
_wpstg_cloud_reason() { # client
  local c; c="$(client_cloud_dir "$1" 2>/dev/null || true)"
  if [ -z "$c" ]; then
    printf 'no Drive folder for this client (set its cloud_folder in mandos)'
  elif ! cloud_available "$1"; then
    printf 'Drive folder not reachable (%s) — is Google Drive mounted?' "$(client_project_dir "$1" 2>/dev/null || printf '%s' "$c")"
  fi
  return 0
}

# Remote PHP, one line each (newlines would reach the remote shell inside $'…' quoting).
_wpstg_php_probe() {
  tr '\n' ' ' <<'PHP'
if (!class_exists('WPStaging\Core\WPStaging') || !class_exists('WPStaging\Backup\Service\BackupsFinder')
  || !class_exists('WPStaging\Backup\BackupDeleter') || !class_exists('WPStaging\Pro\WpCli\Commands\BackupCreateCommand')) { echo "WPSTG NONE\n"; return; }
$r = WP_CLI::get_runner();
if (is_array($r->find_command_to_run(array('wpstg', 'backupCreate')))) { echo "WPSTG CLI new\n"; }
elseif (is_array($r->find_command_to_run(array('wpstg', 'backup-create')))) { echo "WPSTG CLI old\n"; }
else { echo "WPSTG NOCLI\n"; return; }
try { $d = WPStaging\Core\WPStaging::make('WPStaging\Backup\Service\BackupsFinder')->getBackupsDirectory(); }
catch (Throwable $e) { echo 'WPSTG ERR ' . $e->getMessage() . "\n"; return; }
$d = rtrim($d, '/') . '/'; $fs = glob($d . '*.wpstg'); if (!is_array($fs)) { $fs = array(); }
$tot = 0; $nw = 0; $nt = 0;
foreach ($fs as $f) { $s = (float) filesize($f); $tot += $s; if (filemtime($f) >= $nt) { $nt = filemtime($f); $nw = $s; } }
$fr = function_exists('disk_free_space') ? @disk_free_space($d) : false;
echo 'WPSTG OK ' . count($fs) . ' ' . sprintf('%.0f', $tot / 1024) . ' ' . sprintf('%.0f', $nw / 1024) . ' ' . ($fr === false ? '-' : sprintf('%.0f', $fr / 1024)) . "\n";
echo 'WPSTG DIR ' . $d . "\n";
foreach ($fs as $f) { echo 'WPSTG FILE ' . basename($f) . "\n"; }
PHP
}

# Plugin deleter first (multipart pieces, transfer locks, its index transient); whatever
# .wpstg is still there afterwards (an unreadable/orphaned file the plugin skips) is
# unlinked directly — the rule is "no other .wpstg on production".
_wpstg_php_delete_all() {
  tr '\n' ' ' <<'PHP'
try { $x = WPStaging\Core\WPStaging::make('WPStaging\Backup\BackupDeleter'); $x->deleteAllBackups();
  foreach ($x->getErrors() as $e) { echo 'WPSTG DELERR ' . $e . "\n"; } }
catch (Throwable $e) { echo 'WPSTG DELERR ' . $e->getMessage() . "\n"; }
if (defined('WPStaging\Framework\Utils\Cache\TransientCache::KEY_INVALID_BACKUP_FILE_INDEX')) { delete_transient(constant('WPStaging\Framework\Utils\Cache\TransientCache::KEY_INVALID_BACKUP_FILE_INDEX')); }
try { $d = rtrim(WPStaging\Core\WPStaging::make('WPStaging\Backup\Service\BackupsFinder')->getBackupsDirectory(), '/') . '/'; }
catch (Throwable $e) { echo 'WPSTG ERR ' . $e->getMessage() . "\n"; return; }
$fs = glob($d . '*.wpstg'); if (!is_array($fs)) { $fs = array(); }
foreach ($fs as $f) { @unlink($f); }
clearstatcache(); $fs = glob($d . '*.wpstg'); if (!is_array($fs)) { $fs = array(); }
foreach ($fs as $f) { echo 'WPSTG LEFT ' . basename($f) . "\n"; }
echo 'WPSTG DONE ' . count($fs) . "\n";
PHP
}

# The job's rows in WP Staging's own queue table (wpstg_queue — same schema in 6.7.2 and
# 6.19). Prints "WPSTG QUEUE <state>": failed (any row failed/canceled) > running (any
# ready/processing) > completed > unknown (no rows, or no table yet — WP Staging creates it
# on the first backup). The status COMMAND can't be trusted to say "failed": 6.7.2's
# backup-status has no such message, so a dead job would only end at the 1 h timeout.
# <job> is validated by the caller (^[A-Za-z0-9._-]+$) before it is embedded.
_wpstg_php_queue() { # job_id
  printf '%s' "global \$wpdb; \$j = '$1'; "
  tr '\n' ' ' <<'PHP'
$t = class_exists('WPStaging\Framework\BackgroundProcessing\Queue') ? WPStaging\Framework\BackgroundProcessing\Queue::getTableName() : $wpdb->prefix . 'wpstg_queue';
$wpdb->suppress_errors(true);
$st = $wpdb->get_col($wpdb->prepare("SELECT status FROM `$t` WHERE jobId = %s", $j));
if (!is_array($st) || !$st) { echo "WPSTG QUEUE unknown\n"; return; }
if (array_intersect($st, array('failed', 'canceled'))) { echo "WPSTG QUEUE failed\n"; return; }
if (array_intersect($st, array('ready', 'processing'))) { echo "WPSTG QUEUE running\n"; return; }
echo "WPSTG QUEUE completed\n";
PHP
}

# failed | running | completed | unknown (also when the check itself didn't answer).
_wpstg_queue_state() { # ssh_target wp_root job_id
  [[ "$3" =~ ^[A-Za-z0-9._-]+$ ]] || { printf unknown; return 0; }
  local st
  st="$(_prod_wp "$1" "$2" eval "$(_wpstg_php_queue "$3")" </dev/null 2>/dev/null | tr -d '\r' \
    | sed -n 's/^WPSTG QUEUE \([a-z]*\)$/\1/p' | head -1 || true)"
  printf '%s' "${st:-unknown}"
}

# Read WP Staging's state on the server into _WPSTG_* globals:
#   _WPSTG_STATE  ok | none (no Pro) | nocli (Pro without its WP-CLI commands) | err
#   _WPSTG_DIR, _WPSTG_COUNT, _WPSTG_KB (all .wpstg), _WPSTG_NEWEST_KB, _WPSTG_FREE_KB
#   (empty = unknown), _WPSTG_FILES (one name per line), _WPSTG_ERR,
#   _WPSTG_CLI (new | old — see the header).
_wpstg_probe() { # ssh_target wp_root
  local out ok
  _WPSTG_STATE=err; _WPSTG_DIR=""; _WPSTG_COUNT=0; _WPSTG_KB=0; _WPSTG_NEWEST_KB=0
  _WPSTG_FREE_KB=""; _WPSTG_FILES=""; _WPSTG_ERR=""; _WPSTG_CLI=new
  out="$(_prod_wp "$1" "$2" eval "$(_wpstg_php_probe)" </dev/null 2>&1 | tr -d '\r' || true)"
  if printf '%s\n' "$out" | grep -qx 'WPSTG NONE'; then _WPSTG_STATE=none; return 0; fi
  if printf '%s\n' "$out" | grep -qx 'WPSTG NOCLI'; then _WPSTG_STATE=nocli; return 0; fi
  ok="$(printf '%s\n' "$out" | grep -m1 '^WPSTG OK ' || true)"
  if [ -z "$ok" ]; then
    _WPSTG_ERR="$(printf '%s\n' "$out" | grep -m1 '^WPSTG ERR ' | sed 's/^WPSTG ERR //' || true)"
    [ -n "$_WPSTG_ERR" ] || _WPSTG_ERR="$(printf '%s\n' "$out" | grep -m1 -iE 'error|fatal' || true)"
    [ -n "$_WPSTG_ERR" ] || _WPSTG_ERR="no answer from wp-cli"
    return 0
  fi
  printf '%s\n' "$out" | grep -qx 'WPSTG CLI old' && _WPSTG_CLI=old
  read -r _ _ _WPSTG_COUNT _WPSTG_KB _WPSTG_NEWEST_KB _WPSTG_FREE_KB <<< "$ok"
  [ "$_WPSTG_FREE_KB" = "-" ] && _WPSTG_FREE_KB=""
  _WPSTG_DIR="$(printf '%s\n' "$out" | grep -m1 '^WPSTG DIR ' | sed 's/^WPSTG DIR //' || true)"
  _WPSTG_FILES="$(printf '%s\n' "$out" | sed -n 's/^WPSTG FILE //p' || true)"
  if [ -z "$_WPSTG_DIR" ]; then _WPSTG_STATE=err; _WPSTG_ERR="backups folder unknown"; return 0; fi
  _WPSTG_STATE=ok
  return 0
}

# Why a probed site can't get a WP Staging backup (empty = it can).
_wpstg_unavailable_reason() {
  case "$_WPSTG_STATE" in
    ok)    ;;
    none)  printf 'WP Staging Pro is not active on this site' ;;
    nocli) printf "WP Staging Pro is active but has no 'wp wpstg' commands (too old?)" ;;
    *)     printf 'could not read WP Staging on the server: %s' "${_WPSTG_ERR:-unknown error}" ;;
  esac
  return 0
}

# Size of the copy we already hold (the Drive folder; an older wpsite's local copy as a
# fallback), in KB; empty if none. It is the space estimate whenever the server has no
# .wpstg — the normal case now that it is deleted there. The file's SIZE, not `du`: a
# Drive file kept online-only occupies no blocks here, and du would say 0.
_wpstg_stored_kb() { # client
  local d f b
  for d in "$(_wpstg_cloud_dir "$1")" "$(_wpstg_local_dir "$1")"; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    for f in "$d"/*.wpstg; do
      [ -f "$f" ] || continue
      # shellcheck disable=SC2012  # one known file; ls only stats it (wc would open it,
      # which can make Drive download an online-only file)
      b="$(ls -ln "$f" 2>/dev/null | awk '{print $5}' || true)"
      [ -n "$b" ] && [ "$b" -gt 0 ] 2>/dev/null && { printf '%s' "$(( (b + 1023) / 1024 ))"; return 0; }
    done
  done
  return 0
}

# Is there room for the new backup once every existing .wpstg is gone? Needs a probe
# first. Prints a one-line explanation; non-zero only when the space is KNOWN to be short
# (unknown free space or no size estimate → 0, with the reason in the text).
# Estimate: the newest backup on the server, else our downloaded copy; ×1.2 for the
# plugin's temp files while it builds the archive.
_wpstg_space_check() { # client
  local need avail
  need="$_WPSTG_NEWEST_KB"; [ "${need:-0}" -gt 0 ] || need="$(_wpstg_stored_kb "$1")"
  if [ -z "$_WPSTG_FREE_KB" ]; then printf 'free space unknown (PHP cannot tell)'; return 0; fi
  avail=$(( _WPSTG_FREE_KB + _WPSTG_KB ))
  if [ -z "$need" ] || [ "$need" -le 0 ]; then
    printf '%s MB free after deleting the old backups (no size estimate yet)' "$((avail / 1024))"; return 0
  fi
  if [ "$avail" -lt $(( need * 12 / 10 )) ]; then
    printf 'only %s MB free after deleting the old backups, the last WP Staging backup was %s MB' "$((avail / 1024))" "$((need / 1024))"
    return 1
  fi
  printf '%s MB free after deleting the old backups (last backup %s MB)' "$((avail / 1024))" "$((need / 1024))"
  return 0
}

# apply's preflight line (read-only). Hard failure when no backup is possible.
_wpstg_preflight() { # client ssh_target wp_root
  local reason space
  reason="$(_wpstg_cloud_reason "$1")"
  if [ -n "$reason" ]; then
    _pf_fail "WP Staging backup impossible: $reason (apply without it: --no-wpstg)"; return 0
  fi
  _wpstg_probe "$2" "$3"
  reason="$(_wpstg_unavailable_reason)"
  if [ -n "$reason" ]; then
    _pf_fail "WP Staging backup impossible: $reason (apply without it: --no-wpstg)"; return 0
  fi
  if space="$(_wpstg_space_check "$1")"; then
    _pf_ok "WP Staging Pro backup possible — $_WPSTG_COUNT old .wpstg on the server will be deleted first; $space"
  else
    _pf_fail "WP Staging backup: $space"
  fi
  return 0
}

# Delete every .wpstg on production. Non-zero if any is left.
_wpstg_delete_all() { # ssh_target wp_root
  local out n
  out="$(_prod_wp "$1" "$2" eval "$(_wpstg_php_delete_all)" </dev/null 2>&1 | tr -d '\r' || true)"
  printf '%s\n' "$out" | sed -n 's/^WPSTG DELERR /  WP Staging: /p' | while IFS= read -r l; do log_warn "$l"; done
  n="$(printf '%s\n' "$out" | sed -n 's/^WPSTG DONE //p' | head -1 || true)"
  if [ "$n" = 0 ]; then return 0; fi
  if [ -n "$n" ]; then
    log_error "  could not delete on the server: $(printf '%s\n' "$out" | sed -n 's/^WPSTG LEFT //p' | tr '\n' ' ')"
  else
    log_error "  deleting the old WP Staging backups failed: $(printf '%s\n' "$out" | grep -m1 -iE 'WPSTG ERR|error|fatal' || echo 'no answer from wp-cli')"
  fi
  return 1
}

# Queue a backup; prints the job id. Local storage only — never the site's remote storages.
_wpstg_create() { # ssh_target wp_root name
  local out id
  if [ "${_WPSTG_CLI:-new}" = old ]; then
    # NO --quiet here: 6.7.2 checks for its own `quiet` option, but --quiet is a GLOBAL
    # wp-cli flag that wp-cli consumes first — so the plugin prints its Success line
    # ("Backup prepared with Job ID <id>"), which the global --quiet then SUPPRESSES.
    # The job ran and the id was lost (bauklimaneutral, Dec 2026). Read it from that line.
    out="$(_prod_wp "$1" "$2" wpstg backup-create "name=$3" storages=local-storage </dev/null 2>&1 | tr -d '\r' || true)"
  else
    # Options BOTH ways, and no --quiet (solid-unit, 6.15.1, Dec 2026): that version reads
    # name=/storages= only as POSITIONAL pairs (the --name= form was silently dropped, so the
    # job got the domain as its name) and tests --quiet in its own args, which wp-cli has
    # already consumed as the global flag — the Success line carrying the id was suppressed
    # and only a plugin [info] line came back. Commands without a synopsis accept both forms,
    # so whichever a version reads, it gets; without --quiet every version prints the id in
    # its "Job ID …" Success line.
    out="$(_prod_wp "$1" "$2" wpstg backupCreate "name=$3" storages=local-storage --name="$3" --storages=local-storage </dev/null 2>&1 | tr -d '\r' || true)"
  fi
  # The job id is "<name>_<uniqid>" — but a version that ignores the name uses the domain
  # instead, so the Success line is matched for ANY id; then any bare token line.
  id="$(printf '%s\n' "$out" | grep -E "^${3}_[A-Za-z0-9._-]+\$" | tail -1 || true)"
  [ -n "$id" ] || id="$(printf '%s\n' "$out" | grep -oE "Job ID [A-Za-z0-9._-]+" | sed 's/^Job ID //' | tail -1 || true)"
  [ -n "$id" ] || id="$(printf '%s\n' "$out" | grep -E '^[A-Za-z0-9._-]+$' | grep -vxE 'Success|Warning|Error' | tail -1 || true)"
  id="${id%.}"                                     # a sentence-final dot is not part of it
  if [ -z "$id" ]; then
    # Show WP Staging's answer, not a plugin's PHP notice (Greyd's textdomain notice used to
    # be the only thing shown, which looked like the cause).
    log_error "  WP Staging did not start a backup: $(printf '%s\n' "$out" | grep -vE '^[[:space:]]*$|^(PHP )?(Notice|Warning|Deprecated|Strict Standards):|^\[info\]' | grep -m1 . || echo 'no answer from wp-cli (only PHP notices)')"
    return 1
  fi
  printf '%s' "$id"
}

# One JSON field from `wp wpstg status` output (flat, pretty-printed by the plugin).
_wpstg_json_field() { # text field
  printf '%s\n' "$1" | sed -n "s/^ *\"$2\": *\"\{0,1\}\([^\",]*\)\"\{0,1\},\{0,1\} *$/\1/p" | head -1
  return 0
}

# Wait for the job. Sets _WPSTG_ID (the internal id in the file name) on success.
_wpstg_wait() { # ssh_target wp_root job_id
  local t="$1" root="$2" job="$3" out rc start now sig last_sig="" last_change errs=0 title pct
  local status_cmd=status done_re='"isRunning": *false'
  if [ "${_WPSTG_CLI:-new}" = old ]; then status_cmd=backup-status; done_re='already been finished'; fi
  _WPSTG_ID=""
  start="$(date +%s)"; last_change="$start"
  while :; do
    # Exit status straight from _prod_wp — through a pipe it depends on pipefail.
    rc=0; out="$(_prod_wp "$t" "$root" wpstg "$status_cmd" "$job" </dev/null 2>&1)" || rc=$?
    out="$(printf '%s\n' "$out" | tr -d '\r')"
    if printf '%s\n' "$out" | grep -qiE 'job (failed|was cancelled)'; then
      log_error "  WP Staging backup FAILED on the server: $(printf '%s\n' "$out" | grep -m1 -iE 'job (failed|was cancelled)')"
      printf '%s\n' "$out" | grep -E '"message"' | tail -3 | sed 's/^ */    /' >&2 || true
      return 1
    fi
    # 6.15.1 prints the latest action's DTO, and an intermediate step that has ended says
    # "isRunning": false too — "still being processed" next to it means NOT done.
    if printf '%s\n' "$out" | grep -qE '"isRunning": *false' && printf '%s\n' "$out" | grep -qE "$done_re" \
      && ! printf '%s\n' "$out" | grep -qi 'still being processed'; then
      if [ "$(_wpstg_json_field "$out" isGlitchInBackup)" = true ]; then
        log_error "  WP Staging flagged the backup as faulty: $(_wpstg_json_field "$out" glitchReason)"
        return 1
      fi
      _WPSTG_ID="$(_wpstg_json_field "$out" jobId)"
      [[ "$_WPSTG_ID" =~ ^[A-Za-z0-9._-]+$ ]] || { log_error "  WP Staging finished but reported no backup id"; _WPSTG_ID=""; return 1; }
      return 0
    fi
    # "Could not find any DTO associated to latest Action" (6.15.1, exit 1) = the newest
    # queue row is mid-chunk and has no result yet. On a slow host every chunk uses its whole
    # time slice, so nearly EVERY poll gets it: solid-unit's apply gave up after five of them
    # while the backup ran on to completion. It means running; the queue check below still
    # catches a real failure.
    if [ "$rc" != 0 ] && ! printf '%s\n' "$out" | grep -qiE 'still being processed|not started yet|Could not find any DTO associated to latest Action'; then
      errs=$((errs + 1))                               # SSH hiccup or a transient wp-cli error
      if [ "$errs" -ge 5 ]; then
        log_error "  lost track of the WP Staging backup: $(printf '%s\n' "$out" | grep -m1 . || echo 'no answer')"
        return 1
      fi
    else
      errs=0
    fi
    # Not finished: ask the queue table whether the job died (see _wpstg_php_queue).
    if [ "$(_wpstg_queue_state "$t" "$root" "$job")" = failed ]; then
      log_error "  WP Staging backup FAILED on the server: its queue marks job $job as failed/canceled"
      log_error "  details: WP Staging → Backups → logs in wp-admin"
      return 1
    fi
    now="$(date +%s)"
    title="$(_wpstg_json_field "$out" statusTitle)"; pct="$(_wpstg_json_field "$out" percentage)"
    sig="$title|$(_wpstg_json_field "$out" step)|$pct"
    if [ "$sig" != "$last_sig" ]; then
      last_sig="$sig"; last_change="$now"
      [ -n "$title" ] && log_info "  WP Staging: $title${pct:+ ($pct%)}"
    elif [ $((now - last_change)) -ge "$WPSITE_WPSTG_STALL" ]; then
      # The plugin's loopback request didn't come back (some hosts block it): run its
      # queue from WP-CLI instead — the same entry point its own cron fallback uses.
      log_info "  WP Staging: no progress for $((now - last_change))s — running its queue from WP-CLI"
      _prod_wp "$t" "$root" cron event run wpstg_queue_process </dev/null >/dev/null 2>&1 || true
      last_change="$now"
    fi
    if [ $((now - start)) -ge "$WPSITE_WPSTG_TIMEOUT" ]; then
      log_error "  WP Staging backup did not finish within ${WPSITE_WPSTG_TIMEOUT}s (job $job)"
      return 1
    fi
    sleep "$WPSITE_WPSTG_POLL"
  done
}

# Download the finished backup (all files carrying the id — multipart pieces too) into
# <dest> and verify size + MD5 against the server. Prints the file names.
_wpstg_download() { # ssh_target wp_root id dest
  local t="$1" root="$2" id="$3" dest="$4" names f line rsize rsum lsize lsum
  _wpstg_probe "$t" "$root"
  [ "$_WPSTG_STATE" = ok ] || { log_error "  could not list the server's WP Staging backups: $(_wpstg_unavailable_reason)"; return 1; }
  names="$(printf '%s\n' "$_WPSTG_FILES" | grep -F -- "$id" || true)"
  [ -n "$names" ] || { log_error "  the finished backup ($id) is not in $_WPSTG_DIR"; return 1; }
  while IFS= read -r f; do
    [[ "$f" =~ ^[A-Za-z0-9._-]+$ ]] || { log_error "  unexpected backup file name: $f"; return 1; }
    log_info "  downloading $f ..."
    if ! wpsite_ssh "$t" "cat '$_WPSTG_DIR$f'" </dev/null > "$dest/$f"; then
      log_error "  download of $f failed"; return 1
    fi
    # shellcheck disable=SC2016  # $f/$h are the REMOTE shell's
    line="$(wpsite_ssh "$t" "cd '$_WPSTG_DIR' && f='$f' && s=\$(wc -c < \"\$f\") && h=\$( (md5sum \"\$f\" 2>/dev/null || openssl md5 -r \"\$f\" 2>/dev/null) | awk '{print \$1}') && echo \"SUM \$s \$h\"" </dev/null 2>/dev/null | grep -m1 '^SUM ' || true)"
    read -r _ rsize rsum <<< "$line"
    lsize="$(wc -c < "$dest/$f" | tr -d ' ')"
    if [ -z "$rsize" ] || [ "$lsize" != "$rsize" ]; then
      log_error "  $f: downloaded $lsize bytes, the server has ${rsize:-?}"; return 1
    fi
    lsum="$(_md5_file "$dest/$f")"
    if [ -n "$rsum" ] && [ -n "$lsum" ]; then
      [ "$rsum" = "$lsum" ] || { log_error "  $f: checksum mismatch (server $rsum, local $lsum)"; return 1; }
    else
      log_warn "  $f: size verified, but no MD5 available on $([ -z "$rsum" ] && echo the server || echo this machine)"
    fi
  done <<< "$names"
  printf '%s\n' "$names"
}

# Put the verified download into the Drive folder and enforce "newest one only". The
# Drive is the ONLY place a copy is kept: no reachable folder → non-zero, nothing stored
# (callers check _wpstg_cloud_reason before anything on the server is touched, so this
# is the race where Drive went away mid-run). Sets _WPSTG_RESULT.
_wpstg_store() { # client incoming_dir names
  local client="$1" src="$2" names="$3" dest f old reason
  reason="$(_wpstg_cloud_reason "$client")"
  [ -z "$reason" ] || { log_error "  cannot store the WP Staging backup: $reason"; return 1; }
  dest="$(_wpstg_cloud_dir "$client")"
  mkdir -p "$dest" || { log_error "  cannot create $dest"; return 1; }
  while IFS= read -r f; do
    # Atomic on the Drive mount too: a half-copied file never carries the real name.
    if ! cp "$src/$f" "$dest/.$f.tmp.$$" || ! mv -f "$dest/.$f.tmp.$$" "$dest/$f"; then
      rm -f "$dest/.$f.tmp.$$"
      log_error "  could not store $f in $dest"; return 1
    fi
    # What landed in the Drive folder is what was verified against the server — the
    # server copy gets deleted on the strength of this file alone.
    if [ "$(wc -c < "$dest/$f" | tr -d ' ')" != "$(wc -c < "$src/$f" | tr -d ' ')" ]; then
      rm -f "$dest/$f"
      log_error "  $f: the copy in $dest has the wrong size"; return 1
    fi
  done <<< "$names"
  # Retention 1: every other .wpstg in the Drive folder goes, and any local copy an older
  # wpsite kept in <client>/wp-staging/ (that folder only ever held .wpstg files).
  for old in "$dest"/*.wpstg "$dest"/.*.wpstg.tmp.*; do
    [ -e "$old" ] || continue
    printf '%s\n' "$names" | grep -qxF -- "$(basename "$old")" && continue
    rm -f "$old"
  done
  rm -rf "$(_wpstg_local_dir "$client")"
  _WPSTG_RESULT="$dest/$(printf '%s\n' "$names" | head -1)"
  return 0
}

# Delete the WP Staging backup from production once its copy is in the Drive folder.
# Deletes EVERY .wpstg there (the plugin's deleter — multipart pieces too): the rule is
# "none left on production". Refuses when the Drive copy isn't there. Never fatal for the
# caller's run; non-zero + an error line with the manual way when it didn't work.
_wpstg_remove_from_server() { # ssh_target wp_root drive_copy
  local t="$1" root="$2" copy="$3"
  if [ -z "$copy" ] || [ ! -s "$copy" ]; then
    log_error "  WP Staging backup NOT deleted from the server: no copy in the Drive folder (${copy:-none})"
    return 1
  fi
  if _wpstg_delete_all "$t" "$root"; then
    log_ok "  WP Staging backup deleted from the server (the copy is in the Drive folder)"
    return 0
  fi
  log_error "  WP Staging backup NOT deleted from the server — delete it in wp-admin → WP Staging → Backups"
  return 1
}

# The whole run: Drive check → probe → space check → delete every old .wpstg → create →
# wait → download + verify → store in the Drive folder → (context backup) delete it from
# the server. apply deletes it itself at the end of a healthy run.
# Assumes ssh_setup_mux + _remote_wp_prepare were done.
# Non-zero on ANY failure (apply refuses to continue).
_wpstg_backup_client() { # client context(backup|apply)
  local client="$1" context="${2:-backup}" t root reason space job names name
  _WPSTG_RESULT=""
  _ssh_use_client "$client"
  t="$(client_get "$client" ssh)"; root="$(client_get "$client" wp_root)"
  [ -n "$t" ] && [ -n "$root" ] || { log_error "$client: no ssh / wp_root in mandos"; return 1; }
  # The copy goes ONLY to the Drive — without it, touch nothing on the server.
  reason="$(_wpstg_cloud_reason "$client")"
  [ -z "$reason" ] || { log_error "$client: no WP Staging backup — $reason."; return 1; }

  _wpstg_probe "$t" "$root"
  reason="$(_wpstg_unavailable_reason)"
  [ -z "$reason" ] || { log_error "$client: $reason — no WP Staging backup possible."; return 1; }
  if ! space="$(_wpstg_space_check "$client")"; then
    log_error "$client: not enough space for a WP Staging backup: $space"; return 1
  fi
  log_info "WP Staging backup on the server ($space)"

  if [ "$_WPSTG_COUNT" -gt 0 ]; then
    log_info "  deleting the $_WPSTG_COUNT old .wpstg file(s) on the server first (only one is kept):"
    printf '%s\n' "$_WPSTG_FILES" | sed 's/^/    - /' >&2
    _wpstg_delete_all "$t" "$root" || return 1
  fi

  name="wpsite-$context-$(date +%Y%m%d-%H%M%S)"
  job="$(_wpstg_create "$t" "$root" "$name")" || return 1
  log_info "  backup '$name' queued (job $job) — waiting for WP Staging..."
  _wpstg_wait "$t" "$root" "$job" || return 1
  log_ok "  WP Staging backup created on the server"

  _WPSTG_INCOMING="$(client_base "$client")/.wpstg-incoming.$$"   # transient: verified, then into the Drive
  rm -rf "$_WPSTG_INCOMING"; mkdir -p "$_WPSTG_INCOMING" || { log_error "  cannot create $_WPSTG_INCOMING"; return 1; }
  if ! names="$(_wpstg_download "$t" "$root" "$_WPSTG_ID" "$_WPSTG_INCOMING")"; then
    rm -rf "$_WPSTG_INCOMING"; _WPSTG_INCOMING=""
    log_error "  the backup stays on the server ($_WPSTG_DIR) — but no verified copy was downloaded"
    return 1
  fi
  if ! _wpstg_store "$client" "$_WPSTG_INCOMING" "$names"; then
    rm -rf "$_WPSTG_INCOMING"; _WPSTG_INCOMING=""
    return 1
  fi
  rm -rf "$_WPSTG_INCOMING"; _WPSTG_INCOMING=""
  log_ok "WP Staging backup saved in the Drive folder: $_WPSTG_RESULT"
  if [ "$context" = apply ]; then
    # apply deletes it from the server in _apply_finish — only once the run ends live.
    log_info "  (stays on the server until the apply ends live — restore in wp-admin → WP Staging → Backups)"
  else
    _wpstg_remove_from_server "$t" "$root" "$_WPSTG_RESULT" || return 1
  fi
  return 0
}
