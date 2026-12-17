# shellcheck shell=bash
# wpsite list [client] — without a client, list all clients + backup counts;
# with a client, list that client's individual backups (newest first).
# wpsite list --names — machine-readable: client names only, one per line, to
# stdout (wpsite's own client registry, via config_clients). Used by the GUI / scripting.
# wpsite list --unregistered — porcelain: IDs mandos has access to that are NOT in wpsite
# yet (their first `wpsite backup` registers them). The GUI lists these too, so a client
# added with `mandos client add` can get its first backup from the GUI.

cmd_list() {
  config_require
  # Porcelain: just the client names (stdout, one per line) from wpsite's registry.
  # Degrades to empty if Drive is unmounted, so a caller never crashes.
  if [ "${1:-}" = "--names" ]; then
    config_clients
    return 0
  fi
  if [ "${1:-}" = "--unregistered" ]; then
    # Non-WordPress clients (no wp_root in mandos) are never wpsite candidates.
    local reg; reg="$(config_clients)"
    access_clients | while IFS= read -r c; do
      [ -n "$c" ] || continue
      printf '%s\n' "$reg" | grep -qxF "$c" && continue
      is_wordpress_client "$c" && printf '%s\n' "$c"
    done
    return 0
  fi
  # Porcelain: just the dev-site names (stdout, one per line). Dev sites are LOCAL
  # (config_dev_sites reads the local config), so this never depends on Drive.
  if [ "${1:-}" = "--dev-names" ]; then
    config_dev_sites
    return 0
  fi
  # Porcelain: COMPLETE backup ids for one client, newest first (used by the GUI clone
  # picker so you can clone from an existing on-disk backup — no fresh backup / network).
  if [ "${1:-}" = "--backups" ]; then
    local bc="${2:-}" bdir d
    bc="$(client_resolve "$bc")" || exit 1
    # Registry-optional, like clone: gate on the backup DIRECTORY, not on the client
    # being registered, so a dev box with no registry can list the packets it holds.
    [ -n "$bc" ] || return 0
    bdir="$(client_backup_dir "$bc")"
    [ -d "$bdir" ] || return 0
    while IFS= read -r d; do
      [ -n "$d" ] || continue
      d="${d%/}"
      if _is_complete_backup "$d"; then basename "$d"; fi
    done < <(ls -td "$bdir"/*/ 2>/dev/null)
    return 0
  fi
  if [ -n "${1:-}" ]; then
    local site; site="$(client_resolve "$1")" || exit 1
    if config_has_dev "$site"; then
      _list_dev_site "$site"
    else
      require_client "$site"
      _list_client_backups "$site"
    fi
  else
    _list_all_clients
    _list_dev_sites
  fi
}

# Dev sites have no backups — show host + pinned versions + source (if a clone).
_list_dev_sites() {
  local name first=1 host wp php source
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ "$first" = 1 ]; then
      printf '\n%-16s %-22s %-10s %s\n' "DEV SITE" "HOST" "WP/PHP" "SOURCE" >&2
      first=0
    fi
    host="$(dev_get "$name" host)"; [ -n "$host" ] || host="$name.test"
    wp="$(dev_get "$name" wp_version)"; php="$(dev_get "$name" php)"
    source="$(dev_get "$name" source)"
    printf '%-16s %-22s %-10s %s\n' "$name" "$host" "${wp:-latest}/${php:-?}" "${source:--}"
  done < <(config_dev_sites)
  return 0
}

_list_dev_site() { # name
  local name="$1" host wp php source
  host="$(dev_get "$name" host)"; [ -n "$host" ] || host="$name.test"
  wp="$(dev_get "$name" wp_version)"; php="$(dev_get "$name" php)"
  source="$(dev_get "$name" source)"
  log_info "Dev site:  $name"
  log_info "  Host:    http://$host"
  log_info "  WP/PHP:  ${wp:-latest} / ${php:-?}"
  log_info "  Source:  ${source:-(none — blank site)}"
  return 0
}

_list_all_clients() {
  local client backup_dir count latest access acc_list servers label
  acc_list="$(access_clients)"; servers="$(client_servers)"
  printf '%-16s %-8s %-18s %s\n' "CLIENT" "BACKUPS" "LATEST" "ACCESS" >&2
  while IFS= read -r client; do
    [ -n "$client" ] || continue
    backup_dir="$(client_backup_dir "$client")"
    if [ -d "$backup_dir" ]; then
      count="$(find "$backup_dir" -maxdepth 1 -mindepth 1 -type d | grep -c . || true)"
      # shellcheck disable=SC2012  # timestamp dirs; mtime sort via ls is fine
      latest="$(ls -td "$backup_dir"/*/ 2>/dev/null | head -1)"
      latest="$(basename "${latest%/}" 2>/dev/null)"
    else
      count=0; latest="-"
    fi
    # Registries aren't linked: a client can outlive its mandos access (local-only).
    access="yes"
    printf '%s\n' "$acc_list" | grep -qxF "$client" || access="none (local only)"
    label="$(printf '%s\n' "$servers" | N="$client" awk -F'\t' '$2 == ENVIRON["N"] { if ($3 != "" && $3 != $2) print $2 " (" $3 ")"; exit }')"
    printf '%-16s %-8s %-18s %s\n' "${label:-$client}" "$count" "${latest:--}" "$access"
  done < <(config_clients)
}

# Per-backup detail, newest first. Mode comes from meta.env (or inferred from the
# presence of media_map.txt for pre-BACKUP_MODE backups).
_list_client_backups() { # client
  local client="$1" backup_dir d ts base mark mode size seen_perm=0
  backup_dir="$(client_backup_dir "$client")"
  [ -d "$backup_dir" ] && [ -n "$(ls -A "$backup_dir" 2>/dev/null)" ] \
    || { log_info "No backups for $client yet (run: wpsite backup $client)."; return 0; }

  printf '%-28s %-12s %-7s %s\n' "BACKUP" "MODE" "SIZE" "PASS TO --backup" >&2
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    ts="$(basename "$d")"; base="${ts%-permanent}"; mark=""
    if _is_persistent_backup "$ts"; then mark=" *"; seen_perm=1; fi
    # || true: grep finding no BACKUP_MODE (pre-field backups) must not trip set -e.
    mode="$(grep -m1 '^BACKUP_MODE=' "$d/meta.env" 2>/dev/null | cut -d= -f2- || true)"
    [ -n "$mode" ] || mode="$([ -f "$d/media_map.txt" ] && echo placeholder || echo full?)"
    size="$(du -sh "$d" 2>/dev/null | cut -f1 || true)"
    printf '%-28s %-12s %-7s %s\n' "$ts$mark" "$mode" "${size:-?}" "$base"
  done < <(ls -td "$backup_dir"/*/ 2>/dev/null)
  [ "$seen_perm" = 1 ] && log_info "* = permanent (exempt from rolling prune; delete with: wpsite prune $client <id>)"
  return 0
}
