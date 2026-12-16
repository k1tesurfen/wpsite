#!/usr/bin/env bats
# WP Staging Pro restore points (lib/wpstaging.sh): `backup --wpstg` and apply's first
# step. A local directory stands in for WP Staging's backups folder on the server;
# wpsite_ssh runs there and _prod_wp emulates the plugin's WP-CLI surface (the probe /
# delete `wp eval`s, backupCreate, status, the queue cron hook). Nothing reaches a server.
#
# The rules under test (the user's, Dec 2026): ONE .wpstg on production — every old one
# (hand-made too) is deleted BEFORE a new one is created; ONE downloaded copy — in the
# Drive project folder's 100_Backup/wp-staging/ when the cloud folder is there (nothing
# local then), else <client>/wp-staging/; any failure → non-zero (apply aborts).

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  command -v yq >/dev/null 2>&1 || skip "yq not installed"
  CFG="$BATS_TEST_TMPDIR/wpsite.yml"
  printf 'base_dir: %s/root\nclients:\n  acme:\n    ssh: u@acme\n    wp_root: /srv/acme\n    registered: true\n' "$BATS_TEST_TMPDIR" > "$CFG"
  export WPSITE_CONFIG="$CFG" WPSITE_TEAM_CONFIG="$CFG" MANDOS_STUB_CONFIG="$CFG"
  export MANDOS_BIN="$REPO/test/fixtures/mandos-stub"
  source "$REPO/lib/common.sh"
  source "$REPO/lib/cloud.sh"
  source "$REPO/lib/wpstaging.sh"
  for f in cmd_backup.sh cmd_build.sh cmd_upgrade.sh cmd_apply.sh; do source "$REPO/lib/$f"; done
  ssh_setup_mux() { :; }; ssh_close_mux() { :; }; _remote_wp_prepare() { :; }

  SRV="$BATS_TEST_TMPDIR/server/wp-staging/backups"; mkdir -p "$SRV"
  LOCAL="$BATS_TEST_TMPDIR/root/clients/acme/wp-staging"
  CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
  POLLS="$BATS_TEST_TMPDIR/polls"; : > "$POLLS"
  export WPSITE_WPSTG_POLL=0
  PRO=1; OLD_CLI=0; QUEUE_STATE=running; FREE_KB=10000000; JOB_RESULT=finish; RUNNING_POLLS=1; NEW_KB=40; KEEP_UNDELETABLE=""
  V6151=0                                          # 1 → behave like WP Staging Pro 6.15.1 (solid-unit)
  CLOUD=""                                         # set → client_cloud_dir answers it
  client_cloud_dir() { [ -n "$CLOUD" ] && printf '%s' "$CLOUD"; return 0; }

  wpsite_ssh() { shift; bash -c "$1"; }
  _prod_wp() {
    shift 2
    case "$*" in
      *find_command_to_run*)  echo "probe" >> "$CALLS"; _fake_probe ;;
      *"WPSTG QUEUE"*)        echo "queue" >> "$CALLS"; echo "WPSTG QUEUE $QUEUE_STATE" ;;
      *deleteAllBackups*)     echo "delete" >> "$CALLS"; _fake_delete ;;
      *"wpstg backupCreate"*) [ "$OLD_CLI" = 1 ] && { echo "Error: 'backupCreate' is not a registered subcommand"; return 1; }
                              echo "create $*" >> "$CALLS"; _fake_create "$@" ;;
      *"wpstg status"*)       [ "$OLD_CLI" = 1 ] && { echo "Error: 'status' is not a registered subcommand"; return 1; }
                              if [ "$V6151" = 1 ]; then _fake_status_6151; else _fake_status; fi ;;
      *"wpstg backup-create"*) [ "$OLD_CLI" = 1 ] || return 1; echo "create $*" >> "$CALLS"; _fake_create "$@" ;;
      *"wpstg backup-status"*) [ "$OLD_CLI" = 1 ] || return 1; _fake_status_old ;;
      *"cron event run wpstg_queue_process"*) echo "nudge" >> "$CALLS" ;;
      *) echo "UNEXPECTED $*" >> "$CALLS"; return 1 ;;
    esac
  }
}

_fake_probe() {
  [ "$PRO" = 1 ] || { echo "WPSTG NONE"; return 0; }
  local f n=0 kb=0 newest=0
  for f in "$SRV"/*.wpstg; do [ -f "$f" ] || continue; n=$((n + 1)); newest=$(( $(wc -c < "$f") / 1024 )); kb=$((kb + newest)); done
  if [ "$OLD_CLI" = 1 ]; then echo "WPSTG CLI old"; else echo "WPSTG CLI new"; fi
  echo "WPSTG OK $n $kb $newest $FREE_KB"
  echo "WPSTG DIR $SRV/"
  for f in "$SRV"/*.wpstg; do [ -f "$f" ] && echo "WPSTG FILE $(basename "$f")"; done
  return 0
}
_fake_delete() {
  local f n=0
  for f in "$SRV"/*.wpstg; do
    [ -f "$f" ] || continue
    if [ "$(basename "$f")" = "$KEEP_UNDELETABLE" ]; then echo "WPSTG LEFT $(basename "$f")"; n=$((n + 1)); else rm -f "$f"; fi
  done
  echo "WPSTG DONE $n"
}
_fake_create() {
  local name="" quiet=0; for a in "$@"; do case "$a" in --name=*) name="${a#--name=}" ;; name=*) name="${a#name=}" ;; --quiet) quiet=1 ;; esac; done
  if [ "$OLD_CLI" = 1 ]; then
    # 6.7.2 as on bauklimaneutral: a plugin's notice first; the id ONLY in the Success line,
    # which wp-cli's global --quiet suppresses.
    echo "Notice: Function _load_textdomain_just_in_time was called <strong>incorrectly</strong>. greyd_hub in /html/wordpress/wp-includes/functions.php on line 6260"
    [ "$quiet" = 1 ] && return 0
    printf 'Success: Backup prepared with Job ID %s_6b1f9bfa6f8177.45967584\nUse the "wp wpstg backup-status %s_6b1f9bfa6f8177.45967584" command to check its status.\n' "$name" "$name"
    return 0
  fi
  if [ "$V6151" = 1 ]; then
    # 6.15.1 as on solid-unit: the plugin's own [info] line on every boot; the name only
    # from a POSITIONAL name= (else the domain); --quiet is consumed by wp-cli as the global
    # flag, which then suppresses the Success line — the only place the id is printed.
    name=""; for a in "$@"; do case "$a" in name=*) name="${a#name=}" ;; esac; done
    echo "[info] WP Staging - Queue Table Upgrade Error: Duplicate column name 'available_at'"
    [ "$quiet" = 1 ] && return 0
    printf 'Success: Backup prepared with Job ID %s_6b225a68032692.38106789\nUse the "wp wpstg backup-status '"'"'%s_6b225a68032692.38106789'"'"'" command to check its status.\n' "${name:-www.acme.example}" "${name:-www.acme.example}"
    return 0
  fi
  if [ "$quiet" = 1 ]; then echo "${name}_6b1be1ab457008.86981194"; return 0; fi
  printf 'Success: Backup prepared with Job ID %s_6b1be1ab457008.86981194\n' "$name"
}
_new_file() { printf '%s/acme.example_20261213-120000_deadbeef.wpstg' "$SRV"; }
_fake_status() {
  echo x >> "$POLLS"
  local n; n="$(grep -c . "$POLLS")"
  if [ "$n" -le "$RUNNING_POLLS" ]; then
    printf 'This job is still being processed.\n{\n    "isRunning": true,\n    "percentage": 10,\n    "step": 1,\n    "statusTitle": "Backup Database",\n    "jobId": "deadbeef"\n}\n'
    return 0
  fi
  case "$JOB_RESULT" in
    fail) echo "Error: This job failed."; return 1 ;;
    glitch) printf 'Success: This Backup has already been finished.\n{\n    "isGlitchInBackup": true,\n    "glitchReason": "unreadable files",\n    "isRunning": false,\n    "jobId": "deadbeef"\n}\n' ;;
    finish)
      [ -f "$(_new_file)" ] || head -c $((NEW_KB * 1024)) /dev/urandom > "$(_new_file)"
      printf 'Success: This Backup has already been finished.\n{\n    "backupSize": %s,\n    "isGlitchInBackup": false,\n    "glitchReason": "",\n    "isRunning": false,\n    "statusTitle": "Finalizing Backup",\n    "jobId": "deadbeef",\n    "job_done": true\n}\n' "$((NEW_KB * 1024))" ;;
  esac
}
# WP Staging Pro 6.15.1's status (solid-unit): the newest queue row decides. Mid-chunk it
# has no result yet → exit 1 "Could not find any DTO…"; between chunks an ended step says
# "isRunning": false next to "still being processed"; only the final step is "finished".
_fake_status_6151() {
  echo x >> "$POLLS"
  local n; n="$(grep -c . "$POLLS")"
  if [ "$n" -le "$RUNNING_POLLS" ]; then
    if [ "$n" = 7 ]; then                          # one ended step; 6 "no DTO" errors in a row before it
      printf 'This job is still being processed.\n{\n    "isRunning": false,\n    "percentage": 74,\n    "step": %s,\n    "statusTitle": "Backup Uploads",\n    "jobId": "deadbeef"\n}\n' "$n"
      return 0
    fi
    echo "Error: Could not find any DTO associated to latest Action for the Job ID www.acme.example_6b225a68032692.38106789. Dto: "
    return 1
  fi
  [ -f "$(_new_file)" ] || head -c $((NEW_KB * 1024)) /dev/urandom > "$(_new_file)"
  printf 'Success: This Backup has already been finished.\n{\n    "isGlitchInBackup": false,\n    "isRunning": false,\n    "jobId": "deadbeef"\n}\n'
}
# WP Staging Pro 6.7.2's backup-status: the latest action's DTO. An intermediate step that
# has ended ALSO says "isRunning": false — only the final step says "already been finished".
_fake_status_old() {
  echo x >> "$POLLS"
  local n; n="$(grep -c . "$POLLS")"
  if [ "$n" -le "$RUNNING_POLLS" ]; then
    printf 'This Backup is still being processed.\n{\n    "isRunning": false,\n    "percentage": 100,\n    "step": %s,\n    "statusTitle": "Backup Database",\n    "jobId": "deadbeef"\n}\n' "$n"
    return 0
  fi
  [ -f "$(_new_file)" ] || head -c $((NEW_KB * 1024)) /dev/urandom > "$(_new_file)"
  printf 'Success: This Backup has already been finished.\n{\n    "isGlitchInBackup": false,\n    "isRunning": false,\n    "jobId": "deadbeef"\n}\n'
}
_old_server_backups() { head -c 20480 /dev/urandom > "$SRV/handmade_20260923.wpstg"; head -c 10240 /dev/urandom > "$SRV/handmade_20261030.wpstg"; }

@test "no cloud folder: old server backups deleted first, new one downloaded + verified into <client>/wp-staging, older local copy replaced" {
  _old_server_backups
  mkdir -p "$LOCAL"; echo old > "$LOCAL/previous.wpstg"
  run _wpstg_backup_client acme apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # server: exactly the new backup is left
  [ "$(ls "$SRV")" = "acme.example_20261213-120000_deadbeef.wpstg" ]
  # delete happened BEFORE create
  [ "$(grep -nE '^(delete|create)' "$CALLS" | cut -d: -f2 | cut -c1-6 | tr '\n' ' ')" = "delete create " ]
  grep -q -- '--storages=local-storage' "$CALLS"
  grep -q -- '--name=wpsite-apply-' "$CALLS"
  # local: only the new, byte-identical copy; no half-download left behind
  [ "$(ls -A "$LOCAL")" = "acme.example_20261213-120000_deadbeef.wpstg" ]
  cmp "$LOCAL/acme.example_20261213-120000_deadbeef.wpstg" "$(_new_file)"
}

@test "cloud folder available: stored ONLY in <project>/100_Backup/wp-staging (retention 1), local copy removed" {
  mkdir -p "$BATS_TEST_TMPDIR/drive/acme.example/100_Backup/wp-staging"
  CLOUD="$BATS_TEST_TMPDIR/drive/acme.example/100_Backup"
  echo old > "$CLOUD/wp-staging/older.wpstg"
  echo keep > "$CLOUD/wp-staging/notes.txt"                 # not ours — never touched
  mkdir -p "$LOCAL"; echo old > "$LOCAL/previous.wpstg"
  _wpstg_backup_client acme backup
  [ "$(cd "$CLOUD/wp-staging" && ls -A | tr '\n' ' ')" = "acme.example_20261213-120000_deadbeef.wpstg notes.txt " ]
  [ ! -e "$LOCAL" ]
  [ "$_WPSTG_RESULT" = "$CLOUD/wp-staging/acme.example_20261213-120000_deadbeef.wpstg" ]
}

@test "cloud folder configured but Drive not mounted: falls back to local with a warning" {
  CLOUD="$BATS_TEST_TMPDIR/not-mounted/acme.example/100_Backup"
  run _wpstg_backup_client acme backup
  [ "$status" -eq 0 ]
  [[ "$output" == *"cloud folder not reachable"* ]]
  [ -f "$LOCAL/acme.example_20261213-120000_deadbeef.wpstg" ]
}

@test "WP Staging Pro not active: fails and deletes NOTHING on the server" {
  _old_server_backups; PRO=0
  run _wpstg_backup_client acme apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"WP Staging Pro is not active"* ]]
  [ "$(ls "$SRV" | wc -l | tr -d ' ')" = 2 ]
  ! grep -qE '^(delete|create)' "$CALLS"
}

@test "not enough space even after deleting the old backups: fails before deleting anything" {
  # 100 KB backup + 0 KB free: after deleting it there are 100 KB, the new one needs ~120.
  FREE_KB=0; head -c 102400 /dev/urandom > "$SRV/only.wpstg"
  run _wpstg_backup_client acme apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"not enough space"* ]]
  ! grep -q '^delete' "$CALLS"
}

@test "a .wpstg the server refuses to delete: fails before creating a new one" {
  _old_server_backups; KEEP_UNDELETABLE="handmade_20261030.wpstg"
  run _wpstg_backup_client acme apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not delete"*"handmade_20261030.wpstg"* ]]
  ! grep -q '^create' "$CALLS"
}

@test "job failed on the server: non-zero, the previous downloaded copy is kept" {
  mkdir -p "$LOCAL"; echo old > "$LOCAL/previous.wpstg"; JOB_RESULT=fail
  run _wpstg_backup_client acme apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAILED on the server"* ]]
  [ -f "$LOCAL/previous.wpstg" ]
}

@test "WP Staging flags the backup as faulty: treated as a failure" {
  JOB_RESULT=glitch
  run _wpstg_backup_client acme apply
  [ "$status" -ne 0 ]; [[ "$output" == *"unreadable files"* ]]
}

@test "corrupted download (checksum mismatch): non-zero, nothing stored, no partial file left" {
  mkdir -p "$LOCAL"; echo old > "$LOCAL/previous.wpstg"
  wpsite_ssh() { shift; case "$1" in "cat "*) bash -c "$1" | tr 'a-f' 'b-g' ;; *) bash -c "$1" ;; esac; }
  NEW_KB=1
  run _wpstg_backup_client acme apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"checksum mismatch"* || "$output" == *"bytes, the server has"* ]]
  [ "$(ls -A "$LOCAL")" = "previous.wpstg" ]
}

@test "no progress (loopback blocked): the queue is run from WP-CLI" {
  export WPSITE_WPSTG_STALL=0; RUNNING_POLLS=3
  run _wpstg_backup_client acme apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^nudge' "$CALLS"
}

@test "never finishes: times out with a failure" {
  export WPSITE_WPSTG_TIMEOUT=0; RUNNING_POLLS=99
  run _wpstg_backup_client acme apply
  [ "$status" -ne 0 ]; [[ "$output" == *"did not finish within"* ]]
}

@test "preflight: possible → ok line with the number of old backups to delete" {
  _old_server_backups; _PF_FAIL=0
  run _wpstg_preflight acme u@h /srv/acme
  [[ "$output" == *"WP Staging Pro backup possible — 2 old .wpstg"* ]]
  ! grep -q '^delete' "$CALLS"                       # read-only
}

@test "preflight: no Pro → hard failure that names --no-wpstg" {
  PRO=0; _PF_FAIL=0
  _wpstg_preflight acme u@h /srv/acme 2>/dev/null
  [ "$_PF_FAIL" = 1 ]
  run _wpstg_preflight acme u@h /srv/acme
  [[ "$output" == *"--no-wpstg"* ]]
}

@test "backup --wpstg: WP Staging only (no own backup), and its flag guards" {
  _backup_one_client() { echo OWN_BACKUP >> "$CALLS"; return 0; }
  run cmd_backup acme --wpstg
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q OWN_BACKUP "$CALLS"
  grep -q -- '--name=wpsite-backup-' "$CALLS"
  run cmd_backup --all --wpstg;        [ "$status" -ne 0 ]; [[ "$output" == *"one client at a time"* ]]
  run cmd_backup acme --wpstg --light; [ "$status" -ne 0 ]; [[ "$output" == *"don't apply"* ]]
}

@test "backup --wpstg: a failed WP Staging backup is a non-zero exit" {
  PRO=0
  run cmd_backup acme --wpstg
  [ "$status" -ne 0 ]; [[ "$output" == *"WP Staging backup failed"* ]]
}

@test "WP Staging Pro 6.7.2 (old CLI): backup-create with positional options, backup-status, waits past intermediate steps" {
  OLD_CLI=1; RUNNING_POLLS=3
  _old_server_backups
  run _wpstg_backup_client acme apply
  [ "$status" -eq 0 ] || { echo "$output"; cat "$CALLS"; return 1; }
  grep -q '^create wpstg backup-create name=wpsite-apply-[0-9-]* storages=local-storage$' "$CALLS"   # no --quiet (it hides the id)
  [[ "$output" == *"(job wpsite-apply-"*"_6b1f9bfa6f8177.45967584)"* ]]
  [ "$(grep -c . "$POLLS")" -eq 4 ]                # 3 intermediate "isRunning": false polls were NOT taken as done
  [ -f "$LOCAL/$(basename "$(_new_file)")" ]
  ! grep -q UNEXPECTED "$CALLS"
}

@test "queue table says failed (old CLI has no failure message): fails at once, not at the timeout" {
  OLD_CLI=1; RUNNING_POLLS=99; QUEUE_STATE=failed
  mkdir -p "$LOCAL"; echo old > "$LOCAL/previous.wpstg"
  run _wpstg_backup_client acme apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"queue marks job"*"failed/canceled"* ]]
  [[ "$output" != *"did not finish within"* ]]
  [ "$(grep -c . "$POLLS")" -eq 1 ]                # caught on the first poll
  [ -f "$LOCAL/previous.wpstg" ]
}

@test "queue table unknown (no table yet / check didn't answer): keeps waiting, finishes normally" {
  OLD_CLI=1; RUNNING_POLLS=2; QUEUE_STATE=unknown
  run _wpstg_backup_client acme apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^queue' "$CALLS"
}

@test "_wpstg_queue_state: an unsafe job id is never embedded in PHP" {
  run _wpstg_queue_state u@acme /srv/acme "x'; system('id'); '"
  [ "$output" = unknown ]
  ! grep -q '^queue' "$CALLS"
}

@test "_wpstg_create: when no job id comes back, the error shows WP Staging's answer, not a plugin notice" {
  _prod_wp() { printf 'Notice: Function _load_textdomain_just_in_time was called incorrectly (greyd_hub)\n\nError: No valid storage found.\n'; }
  run _wpstg_create u@acme /srv/acme wpsite-apply-x
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not start a backup: Error: No valid storage found."* ]]
}

@test "preflight: Pro with the old CLI counts as possible (not 'no wp wpstg commands')" {
  OLD_CLI=1
  _wpstg_probe u@acme /srv/acme
  [ "$_WPSTG_STATE" = ok ]; [ "$_WPSTG_CLI" = old ]
  [ -z "$(_wpstg_unavailable_reason)" ]
}

@test "_md5_file: digest of a known string" {
  printf abc > "$BATS_TEST_TMPDIR/abc"
  [ "$(_md5_file "$BATS_TEST_TMPDIR/abc")" = 900150983cd24fb0d6963f7d28e17f72 ]
}

@test "_wpstg_json_field: strings, numbers, booleans, empty" {
  j=$'{\n    "backupSize": 797191508,\n    "isGlitchInBackup": false,\n    "glitchReason": "",\n    "statusTitle": "Finalizing Backup",\n    "jobId": "32d3d9a4"\n}'
  [ "$(_wpstg_json_field "$j" backupSize)" = 797191508 ]
  [ "$(_wpstg_json_field "$j" isGlitchInBackup)" = false ]
  [ "$(_wpstg_json_field "$j" glitchReason)" = "" ]
  [ "$(_wpstg_json_field "$j" statusTitle)" = "Finalizing Backup" ]
  [ "$(_wpstg_json_field "$j" jobId)" = 32d3d9a4 ]
}

@test "WP Staging Pro 6.15.1 (solid-unit): positional options, id without --quiet, mid-chunk status errors mean running" {
  V6151=1; RUNNING_POLLS=12                        # 12 polls: 11 "no DTO" errors (5 in a row used to abort), 1 ended step
  run _wpstg_backup_client acme apply
  [ "$status" -eq 0 ] || { echo "$output"; cat "$CALLS"; return 1; }
  grep -q '^create wpstg backupCreate name=wpsite-apply-[0-9-]* storages=local-storage ' "$CALLS"
  ! grep -q -- '--quiet' "$CALLS"
  [[ "$output" == *"(job wpsite-apply-"*"_6b225a68032692.38106789)"* ]]
  [[ "$output" != *"lost track"* ]]
  [ "$(grep -c . "$POLLS")" -eq 13 ]               # the intermediate "isRunning": false step was NOT taken as done
  [ -f "$LOCAL/$(basename "$(_new_file)")" ]
  ! grep -q UNEXPECTED "$CALLS"
}

@test "_wpstg_create: a version that ignores the name still yields the job id (domain-named)" {
  _prod_wp() { printf "[info] WP Staging - Queue Table Upgrade Error: Duplicate column name 'available_at'\nSuccess: Backup prepared with Job ID www.acme.example_6b225a68032692.38106789\n"; }
  run _wpstg_create u@acme /srv/acme wpsite-apply-x
  [ "$status" -eq 0 ]
  [ "$output" = "www.acme.example_6b225a68032692.38106789" ]
}

@test "_wpstg_create: no id → the error skips WP Staging's [info] noise" {
  _prod_wp() { printf "[info] WP Staging - Queue Table Upgrade Error: Duplicate column name 'available_at'\nError: No valid storage found.\n"; }
  run _wpstg_create u@acme /srv/acme wpsite-apply-x
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not start a backup: Error: No valid storage found."* ]]
}

@test "a real status error still gives up after five in a row" {
  _fake_status() { echo x >> "$POLLS"; echo "Error: Could not find any Action associated to the Job ID."; return 1; }
  run _wpstg_backup_client acme apply
  [ "$status" -ne 0 ]; [[ "$output" == *"lost track"* ]]
  [ "$(grep -c . "$POLLS")" -eq 5 ]
}
