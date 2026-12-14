#!/usr/bin/env bats
# Shared infra (Traefik proxy, Mailpit) runs on PINNED images. _proxy_ensure /
# _mail_ensure leave a running container on the pinned image alone and replace one
# on any other image (e.g. the old floating traefik:v3 / mailpit:latest).

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  source "$REPO/lib/common.sh"
  source "$REPO/lib/cmd_proxy.sh"
  source "$REPO/lib/cmd_mail.sh"
  require() { :; }
  export WPSITE_PROXY_DIR="$BATS_TEST_TMPDIR/proxy"
  CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
  RUNNING=true; IMAGE=""
  docker() {
    case "$1" in
      inspect)
        case "$*" in
          *State.Running*) echo "$RUNNING" ;;
          *Config.Image*)  echo "$IMAGE" ;;
        esac ;;
      network) return 0 ;;
      *) echo "$*" >> "$CALLS" ;;
    esac
    return 0
  }
}

@test "images are pinned to exact releases (no floating tags)" {
  [[ "$WPSITE_PROXY_IMAGE" =~ ^traefik:v[0-9]+\.[0-9]+\.[0-9]+$ ]]
  [[ "$WPSITE_MAIL_IMAGE" =~ ^axllent/mailpit:v[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

@test "proxy: running on the pinned image -> left alone" {
  IMAGE="$WPSITE_PROXY_IMAGE"
  _proxy_ensure
  ! grep -q '^run ' "$CALLS"
  ! grep -q '^rm ' "$CALLS"
}

@test "proxy: running on another image -> replaced with the pinned one" {
  IMAGE="traefik:v3"
  run _proxy_ensure
  [ "$status" -eq 0 ]
  [[ "$output" == *"Updating the reverse proxy"* ]]
  grep -q "^rm -f wpsite_proxy" "$CALLS"
  grep -q "^run .*$WPSITE_PROXY_IMAGE" "$CALLS"
}

@test "proxy: not running -> started on the pinned image" {
  RUNNING=false
  _proxy_ensure 2>/dev/null
  grep -q "^run .*$WPSITE_PROXY_IMAGE" "$CALLS"
}

@test "mail: running on the pinned image -> left alone; on another -> replaced" {
  IMAGE="$WPSITE_MAIL_IMAGE"
  _mail_ensure
  ! grep -q '^run ' "$CALLS"
  IMAGE="axllent/mailpit:latest"
  run _mail_ensure
  [[ "$output" == *"Updating Mailpit"* ]]
  grep -q "^run .*$WPSITE_MAIL_IMAGE" "$CALLS"
}
