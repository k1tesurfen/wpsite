#!/usr/bin/env bats
# Docker address pools: wpsite doctor's network report (_doctor_networks) and the
# helpers behind it (_docker_networks). docker is stubbed: `network inspect` answers
# with NETS ("name<TAB>running containers" lines).

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  source "$REPO/lib/common.sh"
  source "$REPO/lib/cmd_doctor.sh"
  NETS=""
  docker() {
    case "$1 ${2:-}" in
      "network ls")      [ -n "$NETS" ] && echo id1 id2; return 0 ;;
      "network inspect") printf '%b' "$NETS"; return 0 ;;
    esac
    return 0
  }
}

@test "_docker_networks: lists user networks, drops Docker's default bridge" {
  NETS='bridge\t0\nwpsite_proxy\t3\nwpsite_acme_default\t2\n'
  run _docker_networks
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "wpsite_proxy"$'\t'"3" ]
  [ "${#lines[@]}" -eq 2 ]
}

@test "_docker_networks: Docker down / no networks -> empty, no failure" {
  run _docker_networks
  [ "$status" -eq 0 ]; [ -z "$output" ]
}

@test "doctor networks: few in use -> ok line, no hints" {
  NETS='wpsite_proxy\t3\nwpsite_acme_default\t2\n'
  run _doctor_networks
  [ "$status" -eq 0 ]
  [[ "$output" == *"docker networks: 2 of about 30"* ]]
  [[ "$output" != *"stop --all"* ]]
  [[ "$output" != *"prune"* ]]
}

@test "doctor networks: idle site networks and foreign leftovers get their own fix" {
  NETS='wpsite_proxy\t0\nwpsite_acme_default\t0\nwpsite_baker_default\t2\naule_default\t0\n'
  run _doctor_networks
  [[ "$output" == *"1 held by sites that aren't running"*"wpsite stop --all"* ]]
  [[ "$output" == *"1 not wpsite's and unused"*"docker network prune"* ]]
}

@test "doctor networks: near the pool limit -> warning" {
  NETS="$(for i in $(seq 1 26); do printf 'wpsite_s%s_default\\t1\\n' "$i"; done)"
  run _doctor_networks
  [[ "$output" == *"26 of about 30 possible — new sites may fail"* ]]
}
