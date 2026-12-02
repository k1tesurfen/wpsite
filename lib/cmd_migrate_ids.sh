# shellcheck shell=bash
# wpsite migrate-ids [--apply] — switch to mandos client ids (mandos ≥ 0.4.0).
#
#   1. SHARED registry: re-keys every entry still keyed by a client NAME to that
#      client's mandos id (+ name_hint). Run it once, by one person, right after the team
#      import (names then still match the team's); the file is copied to
#      <file>.pre-ids-<stamp> first. Entries mandos doesn't know are left as they are.
#   2. THIS machine's folders: moves base_dir/clients/<name>/ to clients/.ids/<id>/ and
#      leaves clients/<name> as a symlink to it. STOP the replicas first (wpsite stop
#      --all): running containers keep the old mounts.
# Default is a DRY RUN. Idempotent.

cmd_migrate_ids() {
  local apply=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --apply) apply=1; shift ;;
      *) die "Usage: wpsite migrate-ids [--apply]" ;;
    esac
  done
  config_require
  require "$MANDOS_BIN"
  [ -n "$(_mandos client list --ids 2>/dev/null)" ] || die "mandos knows no clients yet — import them first: mandos client import"

  local f k id rekeys=() moves=() skipped=()
  f="$(wpsite_team_file)"
  if [ -n "$f" ] && [ -r "$f" ]; then
    while IFS= read -r k; do
      [ -n "$k" ] || continue
      _is_id "$k" && continue
      id="$(client_id "$k")"
      if [ -z "$id" ]; then skipped+=("registry: $k (not in your mandos)"); continue; fi
      rekeys+=("$k"$'\t'"$id")
    done < <(_wq '(.clients // {}) | keys | .[]')
  fi
  local root d n; root="$(config_base_dir)/clients"
  if [ -d "$root" ]; then
    for d in "$root"/*; do
      [ -d "$d" ] && [ ! -L "$d" ] || continue
      n="$(basename "$d")"
      id="$(client_id "$n")"
      if [ -z "$id" ]; then skipped+=("folder: $n (not in your mandos)"); continue; fi
      if [ -e "$root/.ids/$id" ]; then skipped+=("folder: $n (.ids/$id exists too — merge by hand)"); continue; fi
      moves+=("$n"$'\t'"$id")
    done
  fi

  local m s
  [ "${#rekeys[@]}" -gt 0 ] && { log_info "Re-key in the shared registry (${#rekeys[@]}):"; for m in "${rekeys[@]}"; do log_info "  ${m%%$'\t'*} → ${m#*$'\t'}"; done; }
  [ "${#moves[@]}" -gt 0 ] && { log_info "Move local folders (${#moves[@]}):"; for m in "${moves[@]}"; do log_info "  clients/${m%%$'\t'*} → clients/.ids/${m#*$'\t'} (+ link)"; done; }
  for s in "${skipped[@]+"${skipped[@]}"}"; do log_warn "skipped $s"; done
  if [ "${#rekeys[@]}" = 0 ] && [ "${#moves[@]}" = 0 ]; then log_ok "Nothing to migrate."; return 0; fi
  if [ "$apply" != 1 ]; then log_info "Dry run — re-run with --apply (stop running replicas first: wpsite stop --all)."; return 0; fi

  if [ "${#rekeys[@]}" -gt 0 ]; then
    cp "$f" "$f.pre-ids-$(date +%Y%m%d%H%M%S)" || die "Could not back up $f"
    for m in "${rekeys[@]}"; do
      O="${m%%$'\t'*}" I="${m#*$'\t'}" yq -i '.clients[strenv(I)] = (.clients[strenv(O)] | .name_hint = strenv(O)) | del(.clients[strenv(O)])' "$f" \
        || die "Re-keying ${m%%$'\t'*} failed — the backup is next to $f"
    done
    log_ok "Shared registry re-keyed (backup: $f.pre-ids-*)."
  fi
  if [ "${#moves[@]}" -gt 0 ]; then
    mkdir -p "$root/.ids"
    for m in "${moves[@]}"; do
      n="${m%%$'\t'*}"; id="${m#*$'\t'}"
      mv "$root/$n" "$root/.ids/$id" && ln -s ".ids/$id" "$root/$n" || die "Moving clients/$n failed"
    done
    log_ok "Local folders moved; clients/<name> are links now."
  fi
}
