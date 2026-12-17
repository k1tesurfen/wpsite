# shellcheck shell=bash
# wpsite start/stop <site> — pause and resume a built replica or dev site WITHOUT
# rebuilding. Both preserve the DB volume and the local files. <site> is any client
# or dev site.
#
# stop RELEASES the site's Docker resources: `compose down` WITHOUT -v removes the
# containers and the project network, the named DB volume and the bind-mounted
# wp-content stay. Docker hands every compose project its own subnet out of a small
# fixed pool (Docker Desktop: ~30), so a mere `compose stop` let every stopped replica
# keep its network forever, and after ~30 built sites `wpsite build` failed with "all
# predefined address pools have been fully subnetted". Now only RUNNING sites hold a
# network — the workflow is start one, test, stop it — and 30–60 sites per machine
# need no Docker daemon tuning.
#
# start recreates the containers from the compose file (`up -d`). Everything the
# compose file doesn't describe lives in the container LAYER and is gone after a
# recreate, so start puts it back: the wp-cli phar and the sendmail→Mailpit shim.

# Release a site's containers + network, keep its DB volume. The shared Adminer
# container joins a site's project network on demand (wpsite db) — detach it first,
# or the network can't be removed (same as _compose_down). Output stays visible; a
# failure is reported, not swallowed.
_site_release() { # project docker_dir
  local project="$1" dir="$2"
  if [ -n "${WPSITE_ADMINER_CONTAINER:-}" ]; then
    docker network disconnect -f "${project}_default" "$WPSITE_ADMINER_CONTAINER" >/dev/null 2>&1 || true
  fi
  if [ -f "$dir/docker-compose.yml" ]; then
    ( cd "$dir" && docker compose -p "$project" down --remove-orphans )
  else
    docker compose -p "$project" down --remove-orphans 2>/dev/null || true
  fi
}

cmd_start() {
  local client="${1:-}"
  config_require
  client="$(client_resolve "$client")" || exit 1
  require_target "$client"
  require docker

  local docker_dir stack project local_host app_c
  docker_dir="$(target_docker_dir "$client")"
  stack="$(target_stack "$client")"          # the names it was BUILT with
  project="wpsite_${stack}"
  local_host="$(target_local_host "$client")"
  app_c="wp_${stack}_app"

  [ -f "$docker_dir/docker-compose.yml" ] \
    || die "Nothing built for '$client'. Build a client with 'wpsite build $client', or create a dev site with 'wpsite new'."

  # The compose file joins the shared proxy network and mails go to Mailpit — both
  # must exist first (after a Docker restart or `wpsite proxy stop` they may not).
  _proxy_ensure
  _mail_ensure

  log_info "Starting '$client' replica..."
  # `up -d` (not `start`): stop removed the containers; this recreates them, reusing
  # the existing DB volume — never re-imports or rebuilds.
  ( cd "$docker_dir" && _compose_up "$project" "$client" ) || exit 1

  # Restore what lives in the container layer (see the header). Both are cheap when the
  # container survived, and best-effort: the site is up either way, so a failure warns.
  _install_sendmail_shim "$app_c"
  if ! _ensure_wp_cli "$app_c"; then
    log_warn "wp-cli could not be (re)installed in $app_c — 'docker exec ... wp' will fail."
  fi

  log_ok "Started: http://$local_host"
}

cmd_stop() {
  local client="${1:-}"
  config_require
  require docker

  if [ "$client" = "--all" ]; then
    log_info "Stopping ALL replicas + dev sites (data preserved, networks released)..."
    local c d project rc=0
    for c in $(config_all_targets); do
      d="$(target_docker_dir "$c")"
      project="wpsite_$(target_stack "$c")"
      if [ -f "$d/docker-compose.yml" ]; then
        log_info "Stopping '$c' (data preserved)..."
        if _site_release "$project" "$d"; then
          log_ok "Stopped '$c'."
        else
          log_warn "Could not stop '$c' cleanly (see above)."; rc=1
        fi
      fi
    done
    [ "$rc" = 0 ] || die "Some sites did not stop cleanly."
    log_ok "Stopped all built sites."
    return 0
  fi

  client="$(client_resolve "$client")" || exit 1
  require_target "$client"

  local docker_dir project
  docker_dir="$(target_docker_dir "$client")"
  project="wpsite_$(target_stack "$client")"

  log_info "Stopping '$client' replica (data preserved)..."
  _site_release "$project" "$docker_dir" || die "Could not stop '$client' (see above)."
  log_ok "Stopped '$client'. Resume with: wpsite start $client"
}
