#!/usr/bin/env bats
# Lifecycle helpers (start, stop, stop --all).

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  command -v yq >/dev/null 2>&1 || skip "yq not installed"

  # A throwaway base_dir + config for this test.
  BASE="$BATS_TEST_TMPDIR/root"
  CFG="$BATS_TEST_TMPDIR/wpsite.yml"
  cat > "$CFG" <<EOF
base_dir: $BASE
clients:
  acme:
    ssh: u@acme
    wp_root: /var/www/acme
  baker:
    ssh: u@baker
    wp_root: /var/www/html
EOF
  export WPSITE_CONFIG="$CFG"
  export MANDOS_BIN="$BATS_TEST_DIRNAME/fixtures/mandos-stub"   # client registry via stub
  export WPSITE_TEAM_CONFIG="${MANDOS_STUB_CONFIG:-$WPSITE_CONFIG}"   # wpsite registry = same fixture
  source "$REPO/lib/common.sh"
  source "$REPO/lib/cmd_build.sh"        # provides _ensure_wp_cli (start reinstalls it)
  source "$REPO/lib/cmd_lifecycle.sh"

  # Stub requirements/commands
  require()          { :; }
  _proxy_ensure()    { echo "proxy_ensure" >> "$CALLS"; }   # shared infra (cmd_proxy/cmd_mail)
  _mail_ensure()     { echo "mail_ensure" >> "$CALLS"; }

  CALLS="$BATS_TEST_TMPDIR/calls"
  : > "$CALLS"

  # Stub docker command to record calls. WP_RC drives the wp-cli presence check
  # (0 = already installed, so the reinstall is skipped).
  docker() {
    if [ "$1" = "compose" ]; then
      shift
      echo "compose $*" >> "$CALLS"
      return 0
    fi
    if [ "$1" = "cp" ]; then shift; echo "cp $*" >> "$CALLS"; return 0; fi
    if [ "$1" = "exec" ]; then
      case "$*" in
        *"-x /usr/local/bin/wp"*) return "${WP_RC:-0}" ;;
        *) return 0 ;;
      esac
    fi
    return 0
  }

  # Warm host wp-cli cache so a reinstall takes the offline `docker cp` path.
  mkdir -p "$BASE/.cache"; echo "phar" > "$BASE/.cache/wp-cli.phar"
}

@test "stop: stops single client" {
  # Mock docker-compose.yml file presence for acme
  local d
  d="$(client_docker_dir acme)"
  mkdir -p "$d"
  touch "$d/docker-compose.yml"
  
  run cmd_stop acme
  [ "$status" -eq 0 ]
  grep -q "compose -p wpsite_acme down --remove-orphans" "$CALLS"
  ! grep -q -- "-v" "$CALLS"                 # the DB volume survives
  [[ "$output" == *"Stopping 'acme' replica"* ]]
}

@test "stop: stops --all client replicas with compose files" {
  # Mock docker-compose.yml for acme, but NOT baker
  local d_acme d_baker
  d_acme="$(client_docker_dir acme)"
  d_baker="$(client_docker_dir baker)"
  mkdir -p "$d_acme" "$d_baker"
  touch "$d_acme/docker-compose.yml" # acme is built
  # baker is NOT built
  
  run cmd_stop --all
  [ "$status" -eq 0 ]
  grep -q "compose -p wpsite_acme down --remove-orphans" "$CALLS"
  ! grep -q "compose -p wpsite_baker" "$CALLS"
  [[ "$output" == *"Stopping 'acme'"* ]]
  [[ "$output" == *"Stopped all built sites"* ]]
}

@test "start: fails when no compose file exists" {
  local d
  d="$(client_docker_dir acme)"
  rm -f "$d/docker-compose.yml"
  
  run cmd_start acme
  [ "$status" -ne 0 ]
  [[ "$output" == *"Nothing built"* ]]
}

@test "start: runs docker compose up when compose file exists" {
  local d
  d="$(client_docker_dir acme)"
  mkdir -p "$d"
  touch "$d/docker-compose.yml"
  
  run cmd_start acme
  [ "$status" -eq 0 ]
  grep -q "compose -p wpsite_acme up -d" "$CALLS"
  [[ "$output" == *"Starting 'acme' replica"* ]]
}

# `up -d` recreates a removed container (or one whose compose config changed), which
# wipes the wp-cli phar from the container layer — start must put it back.

@test "start: reinstalls wp-cli when the container came back without it" {
  local d; d="$(client_docker_dir acme)"
  mkdir -p "$d"; touch "$d/docker-compose.yml"

  WP_RC=1 run cmd_start acme
  [ "$status" -eq 0 ]
  grep -qF "cp $BASE/.cache/wp-cli.phar wp_acme_app:/usr/local/bin/wp" "$CALLS"
  [[ "$output" == *"Started"* ]]
}

@test "start: skips the wp-cli install when it is already present" {
  local d; d="$(client_docker_dir acme)"
  mkdir -p "$d"; touch "$d/docker-compose.yml"

  WP_RC=0 run cmd_start acme
  [ "$status" -eq 0 ]
  ! grep -q "^cp " "$CALLS"
}

@test "start: warns but still succeeds when wp-cli cannot be installed" {
  local d; d="$(client_docker_dir acme)"
  mkdir -p "$d"; touch "$d/docker-compose.yml"

  rm -f "$BASE/.cache/wp-cli.phar"
  # Only curl is missing. A blanket `return 1` would also make `have "$MANDOS_BIN"`
  # false, short-circuiting _mandos and thus target_kind — unrelated to this case.
  have() { [ "$1" != curl ] && command -v "$1" >/dev/null 2>&1; }                    # no curl → cache stays empty
  docker() {
    if [ "$1" = compose ]; then shift; echo "compose $*" >> "$CALLS"; return 0; fi
    if [ "$1" = exec ]; then return 1; fi # presence check AND the php download fail
    return 0
  }
  run cmd_start acme
  [ "$status" -eq 0 ]
  [[ "$output" == *"wp-cli could not be (re)installed"* ]]
  [[ "$output" == *"Started"* ]]
}

# stop releases the network (compose down); start recreates the containers, so the
# shared infra must be up first and the container-layer extras must come back.

@test "start: brings up proxy + Mailpit before the replica" {
  local d; d="$(client_docker_dir acme)"
  mkdir -p "$d"; touch "$d/docker-compose.yml"
  run cmd_start acme
  [ "$status" -eq 0 ]
  [ "$(grep -n proxy_ensure "$CALLS" | cut -d: -f1)" -lt "$(grep -n 'compose -p wpsite_acme up' "$CALLS" | cut -d: -f1)" ]
  grep -q mail_ensure "$CALLS"
}

@test "start: reinstalls the sendmail->Mailpit shim (lost with the recreated container)" {
  local d; d="$(client_docker_dir acme)"
  mkdir -p "$d"; touch "$d/docker-compose.yml"
  docker() {
    case "$1" in
      compose) shift; echo "compose $*" >> "$CALLS" ;;
      exec) echo "exec $*" >> "$CALLS"; case "$*" in *"-x /usr/local/bin/wp"*) return 0 ;; esac ;;
    esac
    return 0
  }
  run cmd_start acme
  [ "$status" -eq 0 ]
  grep -q "exec -i wp_acme_app .*wpsite-sendmail" "$CALLS"
}

@test "stop: detaches Adminer from the site network so down can remove it" {
  local d; d="$(client_docker_dir acme)"
  mkdir -p "$d"; touch "$d/docker-compose.yml"
  WPSITE_ADMINER_CONTAINER=wpsite_adminer
  docker() { echo "$*" >> "$CALLS"; return 0; }
  run cmd_stop acme
  [ "$status" -eq 0 ]
  [ "$(grep -n 'network disconnect -f wpsite_acme_default wpsite_adminer' "$CALLS" | cut -d: -f1)" = 1 ]
  grep -q "compose -p wpsite_acme down" "$CALLS"
}

@test "stop: a failing compose down is reported, not swallowed" {
  local d; d="$(client_docker_dir acme)"
  mkdir -p "$d"; touch "$d/docker-compose.yml"
  docker() { [ "$1" = compose ] && return 1; return 0; }
  run cmd_stop acme
  [ "$status" -ne 0 ]
  [[ "$output" == *"Could not stop 'acme'"* ]]
}

@test "stop --all: one failing site -> the others still stop, overall failure" {
  local a b; a="$(client_docker_dir acme)"; b="$(client_docker_dir baker)"
  mkdir -p "$a" "$b"; touch "$a/docker-compose.yml" "$b/docker-compose.yml"
  docker() { [ "$1" = compose ] || return 0; echo "compose $*" >> "$CALLS"; case "$*" in *wpsite_acme*) return 1 ;; esac; return 0; }
  run cmd_stop --all
  [ "$status" -ne 0 ]
  grep -q "wpsite_baker down" "$CALLS"
  [[ "$output" == *"Stopped 'baker'"* ]]
}

# A failed `up` (e.g. Docker's address pools used up) explains itself.
@test "start: a failing up dies with the network-pool hint when the pool is nearly full" {
  local d; d="$(client_docker_dir acme)"
  mkdir -p "$d"; touch "$d/docker-compose.yml"
  docker() {
    case "$1 ${2:-}" in
      "compose "*) return 1 ;;
      "network ls") echo ids ;;
      "network inspect") for i in $(seq 1 28); do printf 'wpsite_s%s_default\t0\n' "$i"; done; printf 'bridge\t0\n' ;;
    esac
    return 0
  }
  run cmd_start acme
  [ "$status" -ne 0 ]
  [[ "$output" == *"Docker has 28 networks"* ]]
  [[ "$output" == *"28 belong to sites that aren't running"* ]]
  [[ "$output" == *"wpsite stop --all"* ]]
  [[ "$output" == *"Could not start the containers for 'acme'"* ]]
}

@test "start: a failing up with plenty of networks left -> no pool hint" {
  local d; d="$(client_docker_dir acme)"
  mkdir -p "$d"; touch "$d/docker-compose.yml"
  docker() {
    case "$1 ${2:-}" in
      "compose "*) return 1 ;; "network ls") echo ids ;;
      "network inspect") printf 'wpsite_proxy\t3\n' ;;
    esac
    return 0
  }
  run cmd_start acme
  [ "$status" -ne 0 ]
  [[ "$output" != *"address pools"* ]]
  [[ "$output" == *"Could not start the containers"* ]]
}
