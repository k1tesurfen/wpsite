#!/usr/bin/env bats
# Customers with several servers: each server has its own backup folder in the customer's
# 100_Backup, its own replica address and containers; names (local, team, customer) are
# translated once. `wpsite move-backups` moves what was there before. All against a temp
# "Drive" and the mandos stub.

ID_A=11111111-1111-4111-8111-111111111111   # ksk-2022
ID_B=22222222-2222-4222-8222-222222222222   # ksk-2026
ID_C=33333333-3333-4333-8333-333333333333   # solo
CUST_K=aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa
CUST_S=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  command -v yq >/dev/null 2>&1 || skip "yq not installed"
  BASE="$BATS_TEST_TMPDIR/root"; CFG="$BATS_TEST_TMPDIR/wpsite.yml"
  DRIVE="$BATS_TEST_TMPDIR/drive/LIVE WEB"                     # a space, like a real mount
  MANDOS="$BATS_TEST_TMPDIR/drive/01_Global/mandos/mandos.team.yml"
  WTEAM="$BATS_TEST_TMPDIR/drive/01_Global/wpsite/wpsite.team.yml"
  mkdir -p "$(dirname "$MANDOS")" "$(dirname "$WTEAM")" "$BASE/clients" "$DRIVE/ksk.de" "$DRIVE/solo.de"
  printf 'base_dir: %s\n' "$BASE" > "$CFG"
  cat > "$MANDOS" <<EOF
cloud_base: $DRIVE
customers:
  Sparkasse: {id: $CUST_K, team_name: ksk}
  solo: {id: $CUST_S, team_name: solo}
clients:
  ksk-2022: {id: $ID_A, origin: team, team_name: ksk-2022, customer: $CUST_K, ssh: u@a, wp_root: /a, cloud_folder: ksk.de}
  web: {id: $ID_B, origin: team, team_name: ksk-2026, customer: $CUST_K, ssh: u@b, wp_root: /b, cloud_folder: ksk.de}
  solo: {id: $ID_C, origin: team, team_name: solo-2020, customer: $CUST_S, ssh: u@c, wp_root: /c, cloud_folder: solo.de}
EOF
  TEAMIDS="$BATS_TEST_TMPDIR/team-ids"
  printf '%s\t%s\n' "$ID_A" ksk-2022 "$ID_B" ksk-2026 "$ID_C" solo-2020 > "$TEAMIDS"
  printf '%s\n' "clients:" "  $ID_A: {registered: 2026-01-01, name_hint: ksk-2022}" "  $ID_C: {registered: 2026-01-01, name_hint: solo}" > "$WTEAM"
  export WPSITE_CONFIG="$CFG" MANDOS_BIN="$REPO/test/fixtures/mandos-stub" MANDOS_STUB_CONFIG="$MANDOS" MANDOS_STUB_TEAM_FILE="$TEAMIDS"
  export WPSITE_PROXY_DIR="$BATS_TEST_TMPDIR/proxy"
  unset WPSITE_TEAM_CONFIG MANDOS_STUB_TEAM_IDS MANDOS_STUB_OLD
  for f in common.sh cloud.sh wpstaging.sh cmd_backup.sh cmd_prune.sh cmd_proxy.sh cmd_db.sh cmd_build.sh cmd_build_multisite.sh \
           cmd_lifecycle.sh cmd_destroy.sh cmd_status.sh cmd_list.sh cmd_move_backups.sh cmd_apply.sh; do source "$REPO/lib/$f"; done
  require() { :; }
}

mkbk() { # dir id [content]
  mkdir -p "$1/$2"; echo "db ${3:-$2}" > "$1/$2/db.sql"; echo wc > "$1/$2/wp-content.tar.gz"; echo "SOURCE_HOME=https://ksk.de" > "$1/$2/meta.env"
}
both() { client_link "$1"; mkbk "$(client_cloud_root "$1")" "$2"; mkbk "$(client_backup_dir "$1")" "$2"; _manifest_add "$1" "$2"; }   # old layout, synced
folder() { I="$1" yq -r '.clients[strenv(I)].backup_folder // ""' "$WTEAM"; }
K() { printf '%s/ksk.de/100_Backup' "$DRIVE"; }

# --- names ---------------------------------------------------------------------------

@test "names: local, team and single-server customer names all resolve; unknown passes through" {
  [ "$(client_resolve web)" = web ]
  [ "$(client_resolve ksk-2026)" = web ]
  [ "$(client_resolve solo-2020)" = solo ]
  [ "$(client_resolve nobody)" = nobody ]
  [ "$(client_label web)" = "web (ksk-2026)" ]; [ "$(client_label ksk-2022)" = ksk-2022 ]
}

@test "names: a customer with several servers is never guessed — lists them, fails" {
  run client_resolve ksk
  [ "$status" -ne 0 ]; [[ "$output" == *"ksk-2022"* ]]; [[ "$output" == *"web (ksk-2026)"* ]]
  run client_resolve sparkasse
  [ "$status" -ne 0 ]
}

@test "names: a dev site keeps its name even when a team name is the same" {
  yq -i '.dev.ksk-2026.host = "ksk-2026.test"' "$CFG"
  [ "$(client_resolve ksk-2026)" = ksk-2026 ]
}

@test "names: with mandos 0.5.1 nothing is translated and nothing breaks" {
  export MANDOS_STUB_OLD=1
  [ "$(client_resolve web)" = web ]; [ "$(client_resolve ksk-2026)" = ksk-2026 ]
  [ -z "$(client_servers)" ]; [ "$(client_sibling_count web)" = 1 ]
}

@test "names: backup by team name uses the local client; apply confirms with either name" {
  cloud_guard() { :; }; _prune_single() { echo "prune $1 $2"; }; wclient_register web
  run cmd_prune ksk-2026 20260101_120000 --yes
  [[ "$output" == *"prune web 20260101_120000"* ]]
  for n in web ksk-2026; do run _confirm_prod web <<< "$n"; [ "$status" -eq 0 ]; [[ "$output" == *"web (ksk-2026)"* ]]; done
  run _confirm_prod ksk-2022 <<< ""; [ "$status" -ne 0 ]
}

# --- backup folder ---------------------------------------------------------------------

@test "backup folder: unset = old place; set = own folder incl. wp-staging; cloud_dir stays verbatim" {
  [ "$(client_cloud_dir ksk-2022)" = "$(K)" ]
  wclient_set ksk-2022 backup_folder ksk-2022
  [ "$(client_cloud_dir ksk-2022)" = "$(K)/ksk-2022" ]
  [ "$(_wpstg_cloud_dir ksk-2022)" = "$(K)/ksk-2022/wp-staging" ]
  wclient_set ksk-2022 cloud_dir /x/y
  [ "$(client_cloud_dir ksk-2022)" = /x/y ]
}

@test "backup folder: cloud_available checks the PROJECT folder, not 100_Backup" {
  wclient_set ksk-2022 backup_folder ksk-2022
  cloud_available ksk-2022                       # 100_Backup doesn't exist yet: fine
  rm -rf "$DRIVE/ksk.de"
  run cloud_available ksk-2022; [ "$status" -ne 0 ]
}

@test "backup folder: an unusable value never falls back to the old place" {
  wclient_set ksk-2022 backup_folder "../other"
  [ -z "$(client_cloud_dir ksk-2022)" ]
  run cloud_guard ksk-2022; [ "$status" -ne 0 ]
}

@test "register: a new server gets the team's name as folder, not the personal one" {
  wclient_register_new web
  [ "$(folder $ID_B)" = ksk-2026 ]
  wclient_register_new ksk-2022                  # already there: keeps the old place
  [ -z "$(folder $ID_A)" ]
}

@test "register: a private client uses its own name; a team client needs the team file" {
  yq -i '.clients.mine = {"id": "44444444-4444-4444-8444-444444444444", "ssh": "u@m", "wp_root": "/m", "cloud_folder": "solo.de"}' "$MANDOS"
  wclient_register_new mine
  [ "$(folder 44444444-4444-4444-8444-444444444444)" = mine ]
  yq -i 'del(.clients.web.team_name)' "$MANDOS"; rm "$TEAMIDS"
  run wclient_register_new web
  [ "$status" -ne 0 ]; ! wclient_has web
}

@test "register: the archive of a removed server with the same name is never reused" {
  mkbk "$(K)/ksk-2026" 20250101_120000
  run wclient_register_new web
  [ "$status" -eq 0 ]; [ "$(folder $ID_B)" = ksk-2026-2 ]
  wclient_forget web
  mkbk "$(client_backup_dir web)" 20250101_120000   # our own backups in it (forgotten, back again)
  wclient_register_new web
  [ "$(folder $ID_B)" = ksk-2026 ]
}

@test "backup: the first backup registers BEFORE the push, so it lands in the own folder" {
  _ssh_use_client() { :; }; _remote_staging_base() { printf /tmp; }; _remote_wp_prepare() { :; }
  _backup_remote_script() { :; }
  wpsite_ssh() { case "$2" in *"tar -czf"*) tar -czf - -C "$BATS_TEST_TMPDIR/art" . ;; *) cat >/dev/null 2>&1 || true ;; esac; }
  mkbk "$BATS_TEST_TMPDIR" art
  ssh_setup_mux() { :; }; ssh_close_mux() { :; }; _backup_cleanup() { :; }
  run cmd_backup ksk-2026 < /dev/null
  [ "$status" -eq 0 ]
  [ "$(folder $ID_B)" = ksk-2026 ]
  [ "$(ls "$(K)")" = ksk-2026 ]; [ "$(ls "$(K)/ksk-2026" | wc -l | tr -d ' ')" = 1 ]
  [ -L "$BASE/clients/web" ]
}

@test "two servers, one project: sync, prune and build never see each other's backups" {
  wclient_set ksk-2022 backup_folder ksk-2022; wclient_register_new web
  local i
  for i in 1 2 3 4 5 6 7; do mkbk "$(client_backup_dir ksk-2022)" 2026010${i}_120000; done
  for i in 1 2 3; do mkbk "$(client_backup_dir web)" 2026020${i}_120000; done
  _cloud_sync_client ksk-2022; _cloud_sync_client web
  [ "$(ls "$(K)/ksk-2022" | wc -l | tr -d ' ')" = 7 ]; [ "$(ls "$(K)/ksk-2026" | wc -l | tr -d ' ')" = 3 ]
  _backup_autoprune ksk-2022; _cloud_sync_client ksk-2022; _cloud_sync_client web
  [ "$(_local_backup_ids ksk-2022 | wc -l | tr -d ' ')" = 5 ]
  [ "$(_local_backup_ids web | wc -l | tr -d ' ')" = 3 ]
  [ "$(_cloud_backup_ids web | head -1)" = 20260201_120000 ]
  [ "$(basename "$(latest_backup_dir ksk-2022)")" = 20260107_120000 ]
}

@test "sync: the server's own folder vanished on the Drive → stops, deletes nothing locally" {
  wclient_set ksk-2022 backup_folder ksk-2022
  mkbk "$(client_backup_dir ksk-2022)" 20260101_120000; _cloud_sync_client ksk-2022
  mv "$(K)/ksk-2022" "$(K)/renamed-by-hand"
  run _cloud_sync_client ksk-2022
  [ "$status" -ne 0 ]; [[ "$output" == *"missing on the Drive"* ]]
  [ -d "$(client_backup_dir ksk-2022)/20260101_120000" ]
}

# --- guard -------------------------------------------------------------------------------

@test "guard: two servers in one folder — sync, prune, persist, backup, wpstg and apply refuse, naming both" {
  wclient_register web                           # both without a folder: the old place
  both ksk-2022 20260101_120000
  ssh_setup_mux() { :; }; ssh_close_mux() { :; }; _backup_cleanup() { :; }; require_access() { :; }; _remote_wp_prepare() { echo REACHED; }
  for c in "cmd_backup sync web" "cmd_prune web --yes" "cmd_prune ksk-2022 20260101_120000 --yes" "cmd_backup persist ksk-2022 20260101_120000" \
           "cmd_backup web" "cmd_backup web --wpstg" "cmd_apply web"; do
    _WPSITE_CLOUD_MAP=""
    run $c
    [ "$status" -ne 0 ] || { echo "$c"; false; }
    [[ "$output" == *ksk-2022* && "$output" == *web* && "$output" == *"SAME backup folder"* ]] || { echo "$c: $output"; false; }
    [[ "$output" != *REACHED* ]]
  done
  [ -d "$(K)/20260101_120000" ]
}

@test "guard: prune --all and sync --all skip the clashing ones, do the others, and fail" {
  wclient_register web
  local i; for i in 1 2 3 4 5 6; do both solo 2026010${i}_120000; done
  run cmd_prune --all --yes
  [ "$status" -ne 0 ]; [ "$(_local_backup_ids solo | wc -l | tr -d ' ')" = 5 ]
  run _cloud_sync_all; [ "$status" -ne 0 ]; [[ "$output" == *"solo: already in sync"* ]]
}

@test "guard: case doesn't matter (Drive and macOS ignore it); different folders are fine" {
  wclient_register web; yq -i '.clients.web.cloud_folder = "KSK.de"' "$MANDOS"
  run cloud_guard web; [ "$status" -ne 0 ]
  _WPSITE_CLOUD_MAP=""; wclient_set web backup_folder ksk-2026
  cloud_guard web; cloud_guard ksk-2022; cloud_guard solo
}

# --- move-backups -------------------------------------------------------------------------

@test "move: dry run shows the plan and changes nothing" {
  both ksk-2022 20260101_120000; mkdir -p "$(K)/wp-staging"; echo w > "$(K)/wp-staging/a.wpstg"
  local before; before="$(cd "$BATS_TEST_TMPDIR" && find drive -type f | sort)"
  run cmd_move_backups ksk-2022
  [ "$status" -eq 0 ]; [[ "$output" == *20260101_120000* && "$output" == *wp-staging* && "$output" == *"Dry run"* ]]
  [ "$(cd "$BATS_TEST_TMPDIR" && find drive -type f | sort)" = "$before" ]; [ -z "$(folder $ID_A)" ]
}

@test "move: --apply moves timestamp folders + wp-staging, leaves foreign files, writes registry copy + log" {
  both ksk-2022 20260101_120000; both ksk-2022 20260102_120000-permanent
  mkdir -p "$(K)/wp-staging" "$(K)/Altbestand"; echo w > "$(K)/wp-staging/a.wpstg"; echo n > "$(K)/notes.txt"
  run cmd_move_backups ksk-2022 --apply
  [ "$status" -eq 0 ]
  [ "$(ls "$(K)" | tr '\n' ' ')" = "Altbestand ksk-2022 notes.txt " ]
  [ "$(ls "$(K)/ksk-2022" | tr '\n' ' ')" = "20260101_120000 20260102_120000-permanent wp-staging " ]
  [ "$(folder $ID_A)" = ksk-2022 ]
  ls "$(dirname "$WTEAM")" | grep -q pre-move
  grep -q 20260101_120000 "$BASE/clients/.move-backups/$ID_A/log"
  run _cloud_sync_client ksk-2022; [[ "$output" == *"already in sync"* ]]
  run cmd_move_backups ksk-2022 --apply; [ "$status" -eq 0 ]; [[ "$output" == *"already in"* ]]
}

@test "move: refuses when a Drive backup isn't on this Mac, or differs" {
  mkbk "$(K)" 20260101_120000
  run cmd_move_backups ksk-2022 --apply
  [ "$status" -ne 0 ]; [[ "$output" == *"backup sync ksk-2022"* ]]; [ -d "$(K)/20260101_120000" ]
  mkbk "$(client_backup_dir ksk-2022)" 20260101_120000 "another, longer dump"
  run cmd_move_backups ksk-2022 --apply
  [ "$status" -ne 0 ]; [[ "$output" == *"db.sql differs"* ]]; [ -d "$(K)/20260101_120000" ]; [ -z "$(folder $ID_A)" ]
}

@test "move: Drive not mounted → refused" {
  both ksk-2022 20260101_120000; mv "$DRIVE/ksk.de" "$BATS_TEST_TMPDIR/away"
  run cmd_move_backups ksk-2022 --apply
  [ "$status" -ne 0 ]; [[ "$output" == *"mounted"* ]]
}

@test "move: interrupted in the middle → other Drive commands refuse; re-run finishes" {
  both ksk-2022 20260101_120000; both ksk-2022 20260102_120000; both ksk-2022 20260103_120000
  run bash -c 'set -euo pipefail; REPO="'"$REPO"'"; for f in common.sh cloud.sh wpstaging.sh cmd_move_backups.sh; do source "$REPO/lib/$f"; done
    require() { :; }; MOVES=0; _mb_mv() { MOVES=$((MOVES+1)); [ "$MOVES" -lt 2 ] || kill -9 $$; mv "$1" "$2"; }; cmd_move_backups ksk-2022 --apply'
  [ "$status" -ne 0 ]
  [ "$(ls "$(K)/ksk-2022")" = 20260101_120000 ]; [ -d "$(K)/20260103_120000" ]; [ -z "$(folder $ID_A)" ]
  run _cloud_sync_client ksk-2022
  [ "$status" -ne 0 ]; [[ "$output" == *interrupted* ]]
  [ "$(_local_backup_ids ksk-2022 | wc -l | tr -d ' ')" = 3 ]          # nothing deleted locally
  run cmd_move_backups ksk-2022 --apply
  [ "$status" -eq 0 ]; [ "$(ls "$(K)/ksk-2022" | wc -l | tr -d ' ')" = 3 ]; [ "$(folder $ID_A)" = ksk-2022 ]
  cloud_guard ksk-2022
}

@test "move: interrupted, then --undo puts everything back" {
  both ksk-2022 20260101_120000; both ksk-2022 20260102_120000
  run bash -c 'set -euo pipefail; REPO="'"$REPO"'"; for f in common.sh cloud.sh wpstaging.sh cmd_move_backups.sh; do source "$REPO/lib/$f"; done
    require() { :; }; MOVES=0; _mb_mv() { MOVES=$((MOVES+1)); [ "$MOVES" -lt 2 ] || kill -9 $$; mv "$1" "$2"; }; cmd_move_backups ksk-2022 --apply'
  [ -d "$(K)/ksk-2022/20260101_120000" ]
  run cmd_move_backups ksk-2022 --undo
  [ "$status" -eq 0 ]; [ "$(ls "$(K)" | tr '\n' ' ')" = "20260101_120000 20260102_120000 " ]; [ -z "$(folder $ID_A)" ]
  cloud_guard ksk-2022
}

@test "move: a size mismatch afterwards → moved back, reported, the run stops" {
  both ksk-2022 20260101_120000; both solo 20260101_120000
  _mb_mv() { mv "$1" "$2"; case "$2" in */ksk-2022/*) : > "$2/db.sql" ;; *) echo "db 20260101_120000" > "$2/db.sql" ;; esac; }
  run cmd_move_backups --all --apply
  [ "$status" -ne 0 ]; [[ "$output" == *"files differ"* && "$output" == *"Stopped at"* ]]
  [ -d "$(K)/20260101_120000" ]; [ ! -e "$(K)/ksk-2022" ]; [ -z "$(folder $ID_A)" ]; [ -z "$(folder $ID_C)" ]
  [ -d "$DRIVE/solo.de/100_Backup/20260101_120000" ]                   # not touched
  [ -z "$(_move_open_file ksk-2022)" ]
}

@test "move: --undo takes it back, incl. backups made since, and unsets the folder" {
  both ksk-2022 20260101_120000
  cmd_move_backups ksk-2022 --apply
  mkbk "$(client_backup_dir ksk-2022)" 20260105_120000; _cloud_push_one ksk-2022 20260105_120000
  run cmd_move_backups ksk-2022 --undo
  [ "$status" -eq 0 ]; [ "$(ls "$(K)" | tr '\n' ' ')" = "20260101_120000 20260105_120000 " ]; [ -z "$(folder $ID_A)" ]
  run cmd_move_backups ksk-2022 --undo; [ "$status" -eq 0 ]; [[ "$output" == *"no move to take back"* ]]
}

@test "move: --undo is refused when another server uses the old place by now" {
  both ksk-2022 20260101_120000; cmd_move_backups ksk-2022 --apply
  wclient_register web
  run cmd_move_backups ksk-2022 --undo
  [ "$status" -ne 0 ]; [[ "$output" == *"used by 'web'"* ]]; [ -d "$(K)/ksk-2022/20260101_120000" ]
}

@test "move: after an admin rename the folder is renamed; a rename alone changes nothing" {
  both ksk-2022 20260101_120000; cmd_move_backups ksk-2022 --apply
  sed -i.bak 's/ksk-2022$/ksk-alt/' "$TEAMIDS"; yq -i '.clients.ksk-alt = .clients.ksk-2022 | .clients.ksk-alt.team_name = "ksk-alt" | del(.clients.ksk-2022)' "$MANDOS"
  [ "$(client_cloud_dir ksk-alt)" = "$(K)/ksk-2022" ]
  run cmd_move_backups ksk-alt --apply
  [ "$status" -eq 0 ]; [ "$(ls "$(K)")" = ksk-alt ]; [ "$(folder $ID_A)" = ksk-alt ]
  run cmd_move_backups ksk-alt --undo; [ "$(ls "$(K)")" = ksk-2022 ]; [ "$(folder $ID_A)" = ksk-2022 ]
}

@test "move --all: every registered server; two in the same folder are refused, the rest is done" {
  both ksk-2022 20260101_120000; both solo 20260101_120000; wclient_register web
  run cmd_move_backups --all --apply
  [ "$status" -ne 0 ]; [ "$(folder $ID_C)" = solo-2020 ]; [ -z "$(folder $ID_A)" ]; [ -d "$(K)/20260101_120000" ]
  wclient_set web backup_folder ksk-2026
  run cmd_move_backups --all --apply
  [ "$status" -eq 0 ]; [ "$(folder $ID_A)" = ksk-2022 ]
}

# --- Drive folder switch ---------------------------------------------------------------------

@test "domain change: a customer with several servers is never followed — only a hint" {
  mkdir -p "$DRIVE/neu.de" "$(client_backup_dir web)/20260101_120000"
  echo "SOURCE_HOME=https://neu.de" > "$(client_backup_dir web)/20260101_120000/meta.env"
  run _backup_track_domain web 20260101_120000
  [ "$status" -eq 0 ]; [[ "$output" == *"several servers"* ]]
  [ "$(client_get web cloud_folder)" = ksk.de ]
  mkdir -p "$(client_backup_dir solo)/20260101_120000"; echo "SOURCE_HOME=https://neu.de" > "$(client_backup_dir solo)/20260101_120000/meta.env"
  _backup_track_domain solo 20260101_120000
  [ "$(client_get solo cloud_folder)" = neu.de ]
}

# --- replica: names and address fixed at build ----------------------------------------------

built() { # site stack [host]
  local d; client_link "$1"; d="$(client_docker_dir "$1")"; mkdir -p "$d"
  _render_compose "wp_$2_db" "wp_$2_app" img "$1" h.test "" > "$d/docker-compose.yml"
  [ -z "${3:-}" ] || echo "$3" > "$d/.wpsite-host"
}

@test "replica: a renamed client still starts, stops and is listed under what it was built as" {
  built ksk-2022 ksk-2022 ksk-2022.test
  yq -i '.clients.umbau = .clients.ksk-2022 | del(.clients.ksk-2022)' "$MANDOS"      # renamed, nobody named it yet
  CALLS="$BATS_TEST_TMPDIR/calls"; docker() { echo "docker $*" >> "$CALLS"; }
  run cmd_status
  [[ "$output" == *"umbau"*"http://ksk-2022.test"* ]]
  [ -L "$BASE/clients/umbau" ]; [ ! -e "$BASE/clients/ksk-2022" ]
  run cmd_stop ksk-2022; [ "$status" -eq 0 ]; grep -q -- "-p wpsite_ksk-2022 down" "$CALLS"
  mkdir -p "$WPSITE_PROXY_DIR/dynamic"; touch "$WPSITE_PROXY_DIR/dynamic/ksk-2022.yml"
  run cmd_destroy umbau; [ "$status" -eq 0 ]; [ ! -e "$WPSITE_PROXY_DIR/dynamic/ksk-2022.yml" ]
}

@test "replica: swapped names — links follow, and a build never takes a running site's containers" {
  built ksk-2022 ksk-2022; built web web
  touch "$(client_base ksk-2022)/is-a" "$(client_base web)/is-b"
  yq -i '.clients = {"web": .clients.ksk-2022, "ksk-2022": .clients.web, "solo": .clients.solo}' "$MANDOS"
  wclient_register web; wclient_list >/dev/null
  [ -f "$BASE/clients/web/is-a" ]; [ -f "$BASE/clients/ksk-2022/is-b" ]
  [ "$(target_stack web)" = ksk-2022 ]
  [ "$(new_stack web)" = "web-11111111" ]
  [ "$(new_stack solo)" = solo ]
}

@test "replica address: team name for the next build; local_host wins; recorded one until rebuilt" {
  [ "$(client_build_host web)" = ksk-2026.test ]; [ "$(client_local_host web)" = ksk-2026.test ]
  wclient_set web local_host eigen.test; [ "$(client_build_host web)" = eigen.test ]
  built web web alt.test; [ "$(target_local_host web)" = alt.test ]
}

@test "multisite addresses: subsites under the replica's full host, never the dev suffix" {
  export WPSITE_DEV_SUFFIX=dev.test
  [ "$(_ms_local_host ksk.de ksk.de ksk-2026.test)" = ksk-2026.test ]
  [ "$(_ms_local_host shop.ksk.de ksk.de ksk-2026.test)" = shop.ksk-2026.test ]
  [ "$(_ms_local_host anders.org ksk.de ksk-2026.test)" = anders-org.ksk-2026.test ]
  [ "$(_ms_local_host ksk.de ksk.de klon)" = klon.dev.test ]
}

@test "build: two servers of one customer get different hosts, containers and routes; a rebuild clears the old name" {
  CALLS="$BATS_TEST_TMPDIR/calls"; docker() { echo "docker $*" >> "$CALLS"; }
  for f in _strip_dropins _inject_mailpit_muplugin _inject_wpsite_compat_muplugin _rebuild_media _ensure_local_dns _ms_ensure_dns _proxy_ensure _mail_ensure \
           _content_snapshot _install_sendmail_shim _strip_image_extras _ensure_wp_cli _pin_core_version _rewrite_urls _sanitize_plugins _set_known_admin \
           _silence_wordfence _warn_if_core_older _ms_rewrite_content _ms_join_all_sites; do eval "$f() { :; }"; done
  _resolve_wp_image() { echo img; }; _wp_image_tag() { echo img; }; _wp_image_for_host() { echo img; }
  wclient_register_new web
  local c id; for c in ksk-2022 web; do
    client_link "$c"; id=20260101_120000; mkbk "$(client_backup_dir "$c")" $id
    ( cd "$BATS_TEST_TMPDIR" && mkdir -p wp-content && tar -czf "$(client_backup_dir "$c")/$id/wp-content.tar.gz" wp-content )
    run cmd_build "$c"; [ "$status" -eq 0 ] || { echo "$output"; false; }
  done
  [ "$(client_local_host ksk-2022)" = ksk-2022.test ]; [ "$(client_local_host web)" = ksk-2026.test ]
  grep -q 'Host(`ksk-2026.test`)' "$WPSITE_PROXY_DIR/dynamic/web.yml"; grep -q 'wp_ksk-2022_app' "$WPSITE_PROXY_DIR/dynamic/ksk-2022.yml"
  yq -i '.clients.relaunch = .clients.web | del(.clients.web)' "$MANDOS"; : > "$CALLS"
  run cmd_build relaunch; [ "$status" -eq 0 ]
  grep -q -- "-p wpsite_web down -v" "$CALLS"; [ ! -e "$WPSITE_PROXY_DIR/dynamic/web.yml" ]; [ "$(target_stack relaunch)" = relaunch ]
  # A multisite backup of the same client lands under the team name too.
  printf 'MULTISITE=1\nSUBDOMAIN_INSTALL=1\n' >> "$(client_backup_dir relaunch)/20260101_120000/meta.env"
  printf 'blog_id,domain\n1,ksk.de\n2,shop.ksk.de\n' > "$(client_backup_dir relaunch)/20260101_120000/sites.csv"
  run cmd_build relaunch; [ "$status" -eq 0 ]
  grep -q 'Host(`ksk-2026.test`) || Host(`shop.ksk-2026.test`)' "$WPSITE_PROXY_DIR/dynamic/relaunch.yml"
}
