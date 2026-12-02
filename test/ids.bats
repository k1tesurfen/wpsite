#!/usr/bin/env bats
# mandos ≥ 0.4.0 client ids: wpsite keys its SHARED registry and its local client
# folders by the mandos id, so a local rename in mandos loses nothing — and it works
# unchanged before the migration (legacy name keys) and without ids (dev box / old mandos).

ID_ACME=11111111-1111-4111-8111-111111111111
ID_NEWCO=22222222-2222-4222-8222-222222222222
ID_GONE=99999999-9999-4999-8999-999999999999

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  command -v yq >/dev/null 2>&1 || skip "yq not installed"
  BASE="$BATS_TEST_TMPDIR/root"
  CFG="$BATS_TEST_TMPDIR/wpsite.yml"
  MANDOS="$BATS_TEST_TMPDIR/drive/01_Global/mandos/mandos.team.yml"
  WTEAM="$BATS_TEST_TMPDIR/drive/01_Global/wpsite/wpsite.team.yml"
  mkdir -p "$(dirname "$MANDOS")" "$(dirname "$WTEAM")" "$BASE/clients"
  printf 'base_dir: %s\n' "$BASE" > "$CFG"
  printf '%s\n' "clients:" \
    "  acme:" "    id: $ID_ACME" "    ssh: u@acme" "    wp_root: /var/www/acme" \
    "  newco:" "    id: $ID_NEWCO" "    ssh: u@newco" "    wp_root: /var/www/newco" > "$MANDOS"
  printf '%s\n' "# shared comment" "clients:" \
    "  $ID_ACME:" "    name_hint: acme" "    registered: 2026-01-01" "    hold_plugins:" '      acf-pro: "licence"' \
    "  legacyco:" "    registered: 2026-01-01" > "$WTEAM"
  export WPSITE_CONFIG="$CFG"
  export MANDOS_BIN="$REPO/test/fixtures/mandos-stub" MANDOS_STUB_CONFIG="$MANDOS"
  unset WPSITE_TEAM_CONFIG MANDOS_STUB_TEAM_IDS
  source "$REPO/lib/common.sh"
  source "$REPO/lib/cmd_forget.sh"
  source "$REPO/lib/cmd_orphans.sh"
  source "$REPO/lib/cmd_migrate_ids.sh"
  require() { :; }
  _compose_down() { :; }; _proxy_remove_route() { :; }; docker() { :; }
}

rename_in_mandos() { yq -i ".clients.\"$2\" = .clients.\"$1\" | del(.clients.\"$1\")" "$MANDOS"; }

@test "registry: an id-keyed entry is found by the local name; the list shows names" {
  wclient_has acme
  [ "$(wclient_map_get acme hold_plugins acf-pro)" = "licence" ]
  run wclient_list
  [[ "$output" == *"acme"* ]]; [[ "$output" == *"legacyco"* ]]
  [[ "$output" != *"$ID_ACME"* ]]
}

@test "registry: a rename in mandos keeps the hold list (same id)" {
  rename_in_mandos acme acme-shop
  wclient_has acme-shop
  [ "$(wclient_map_get acme-shop hold_plugins acf-pro)" = "licence" ]
  [ "$(wclient_list | grep -c acme-shop)" = 1 ]
}

@test "registry: new entries are written under the id, with a name_hint" {
  wclient_register newco
  [ "$(I=$ID_NEWCO yq -r '.clients[strenv(I)].name_hint' "$WTEAM")" = newco ]
  [ "$(yq -r '.clients | has("newco")' "$WTEAM")" = false ]
  grep -q "# shared comment" "$WTEAM"
}

@test "registry: a legacy name-keyed entry is still used until migrate-ids" {
  yq -i '.clients.legacyco.id = "33333333-3333-4333-8333-333333333333" | .clients.legacyco.ssh = "u@l"' "$MANDOS"
  wclient_set legacyco login_path /x
  [ "$(yq -r '.clients.legacyco.login_path' "$WTEAM")" = /x ]
}

@test "registry: without ids (old mandos / dev box) names stay the keys" {
  yq -i 'del(.clients[].id)' "$MANDOS"
  wclient_register newco
  [ "$(yq -r '.clients | has("newco")' "$WTEAM")" = true ]
}

@test "folders: client_link makes clients/<name> a link to .ids/<id>, re-pointed on rename" {
  client_link acme
  [ -L "$BASE/clients/acme" ]; [ "$(readlink "$BASE/clients/acme")" = ".ids/$ID_ACME" ]
  touch "$BASE/clients/acme/marker"
  rename_in_mandos acme acme-shop
  client_link acme-shop
  [ ! -e "$BASE/clients/acme" ]
  [ -f "$BASE/clients/acme-shop/marker" ]
  [ "$(client_real_base acme-shop)" = "$(cd "$BASE/clients/.ids/$ID_ACME" && pwd -P)" ]
}

@test "folders: a legacy real folder is never moved by client_link" {
  mkdir -p "$BASE/clients/acme/backups"
  client_link acme
  [ -d "$BASE/clients/acme" ]; [ ! -L "$BASE/clients/acme" ]; [ ! -e "$BASE/clients/.ids/$ID_ACME" ]
}

@test "migrate-ids: dry run changes nothing; --apply re-keys + moves, idempotent" {
  yq -i '.clients.newco = {"registered": "2026-02-02"}' "$WTEAM"
  mkdir -p "$BASE/clients/newco/backups" "$BASE/clients/stranger"
  run cmd_migrate_ids
  [ "$status" -eq 0 ]; [[ "$output" == *"newco → $ID_NEWCO"* ]]; [[ "$output" == *"skipped folder: stranger"* ]]
  [ -d "$BASE/clients/newco" ] && [ ! -L "$BASE/clients/newco" ]
  run cmd_migrate_ids --apply
  [ "$status" -eq 0 ]
  [ "$(I=$ID_NEWCO yq -r '.clients[strenv(I)].registered' "$WTEAM")" = 2026-02-02 ]
  [ "$(I=$ID_NEWCO yq -r '.clients[strenv(I)].name_hint' "$WTEAM")" = newco ]
  [ "$(yq -r '.clients | has("legacyco")' "$WTEAM")" = true ]   # unknown to mandos: left alone
  [ -L "$BASE/clients/newco" ]; [ -d "$BASE/clients/.ids/$ID_NEWCO/backups" ]
  ls "$(dirname "$WTEAM")" | grep -q "pre-ids"
  run cmd_migrate_ids --apply
  [[ "$output" == *"Nothing to migrate"* ]]
}

@test "orphans: an id folder mandos no longer has; archive and delete never touch the registry" {
  client_link acme
  mkdir -p "$BASE/clients/.ids/$ID_GONE/backups"
  ln -s ".ids/$ID_GONE" "$BASE/clients/oldsite"
  run cmd_orphans --porcelain
  [ "$output" = "$ID_GONE"$'\t'"oldsite" ]
  run cmd_orphans --archive "$ID_GONE"
  [ "$status" -eq 0 ]
  [ ! -e "$BASE/clients/.ids/$ID_GONE" ]; [ ! -L "$BASE/clients/oldsite" ]
  ls "$BASE/clients/.archived" | grep -q '^oldsite--'
  [ -z "$(cmd_orphans --porcelain)" ]
  mkdir -p "$BASE/clients/.ids/$ID_GONE"
  run cmd_orphans --delete "$ID_GONE" --yes
  [ ! -e "$BASE/clients/.ids/$ID_GONE" ]
  wclient_has acme
}

@test "orphans: silent when mandos knows no clients (not imported yet)" {
  mkdir -p "$BASE/clients/.ids/$ID_GONE"
  printf 'clients: {}\n' > "$MANDOS"
  [ -z "$(client_orphans)" ]
}

@test "forget --purge: deletes the real data behind the link, and the link" {
  client_link acme
  touch "$BASE/clients/acme/marker"
  run cmd_forget acme --purge --yes
  [ "$status" -eq 0 ]
  [ ! -e "$BASE/clients/.ids/$ID_ACME" ]; [ ! -L "$BASE/clients/acme" ]
}

@test "forget: warns when the team registry still has the client" {
  export MANDOS_STUB_TEAM_IDS="$ID_ACME"
  run cmd_forget acme --yes
  [ "$status" -eq 0 ]; [[ "$output" == *"still in the TEAM registry"* ]]
}
