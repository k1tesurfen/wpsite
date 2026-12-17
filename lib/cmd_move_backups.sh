# shellcheck shell=bash
# wpsite move-backups <client>|--all [--apply | --undo] — give each server its own folder
# inside its customer's 100_Backup on the Drive.
#
#   <project>/100_Backup/20260101_120000/       →  <project>/100_Backup/ksk-2022/20260101_120000/
#   <project>/100_Backup/wp-staging/            →  <project>/100_Backup/ksk-2022/wp-staging/
#
# The folder name is the TEAM's name of the server (a private client: its own). After an
# admin rename the same command renames the folder. Only timestamp folders and wp-staging/
# are touched; anything else in 100_Backup stays where it is. Default is a DRY RUN.
#
# How a server's move stays safe:
#   * it starts only when every complete backup on the Drive also exists in the local
#     cache, file for file with the same size — so there are two copies of each. (Except
#     wp-staging/, which is on the Drive only: it is renamed in place, never copied.)
#   * everything is a rename on the same volume; nothing is copied or deleted;
#   * the state is written BEFORE the first rename (base_dir/clients/.move-backups/<key>/:
#     `open` = from/to, `before` = every file and its size, `log` = every rename). While
#     `open` exists, cloud_guard refuses every other Drive command for this server — an
#     interrupted move must not look to `sync` like "deleted on the Drive";
#   * afterwards the file list is compared with `before`. Only if it matches is
#     backup_folder written to the registry; otherwise everything is moved back, reported,
#     and the run stops.
# Re-running continues an interrupted move. --undo takes the last move back (also one that
# was interrupted); run it again for the one before.

# One line in a server's log + nothing on the terminal. Best-effort.
_mb_log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$2" >> "$1/log" 2>/dev/null || true; } # state_dir text

# <root>[/<folder>]
_mb_path() { printf '%s%s' "$1" "${2:+/$2}"; } # root folder

# What a move touches inside a backup dir: timestamp folders, then wp-staging. Names only.
_mb_items() { # dir
  local d n
  [ -d "$1" ] || return 0
  for d in "$1"/*/; do
    [ -d "$d" ] && [ ! -L "${d%/}" ] || continue
    d="${d%/}"; n="${d##*/}"
    if _is_backup_id "$n"; then printf '%s\n' "$n"; fi
  done
  [ -d "$1/$WPSITE_WPSTG_SUBDIR" ] && printf '%s\n' "$WPSITE_WPSTG_SUBDIR"
  return 0
}

# "relative path<TAB>size" of every file in the movable items of a dir, sorted. Finder's
# .DS_Store comes and goes by itself and is ignored. Non-zero when something can't be read.
_mb_listing() { # dir
  local item f s list out=""
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    list="$(cd "$1" && find "$item" -type f ! -name .DS_Store)" || return 1
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      s="$(wc -c < "$1/$f")" || return 1
      out="$out$f"$'\t'"${s//[[:space:]]/}"$'\n'
    done <<< "$list"
  done < <(_mb_items "$1")
  printf '%s' "$out" | LC_ALL=C sort
}

# Every COMPLETE Drive backup must exist locally with the same files and sizes. Prints the
# problems; non-zero when there are any.
_mb_local_copies_ok() { # client dir…
  local client="$1" bd dir id f s here bad=0; shift
  bd="$(client_backup_dir "$client")"
  for dir in "$@"; do
    while IFS= read -r id; do
      [ -n "$id" ] && [ "$id" != "$WPSITE_WPSTG_SUBDIR" ] || continue
      _is_complete_backup "$dir/$id" || continue
      if [ ! -d "$bd/$id" ]; then
        log_error "  $id is only on the Drive — fetch it first: wpsite backup sync $client"; bad=1; continue
      fi
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        s="$(wc -c < "$dir/$id/$f" | tr -d ' ')"
        here="$(wc -c < "$bd/$id/$f" 2>/dev/null | tr -d ' ' || true)"
        if [ "$s" != "$here" ]; then
          log_error "  $id: $f differs between the Drive (${s:-?} bytes) and this Mac (${here:-missing}) — check by hand which one is good"; bad=1
        fi
      done < <(cd "$dir/$id" && find . -type f ! -name .DS_Store)
    done < <(_mb_items "$dir")
  done
  [ "$bad" = 0 ]
}

# Rename every item of <src> into <dst>. An item that already exists in <dst> is an error
# (never overwritten). Non-zero at the first failure.
_mb_rename_items() { # state_dir src dst
  local st="$1" src="$2" dst="$3" item items
  items="$(_mb_items "$src")"
  [ -n "$items" ] || return 0
  mkdir -p "$dst" || { log_error "  cannot create $dst"; return 1; }
  while IFS= read -r item; do
    if [ -e "$dst/$item" ]; then log_error "  $dst/$item already exists — not overwritten"; return 1; fi
    _mb_log "$st" "move $src/$item → $dst/$item"
    _mb_mv "$src/$item" "$dst/$item" || { log_error "  could not move $src/$item"; return 1; }
  done <<< "$items"
}
_mb_mv() { mv -n "$1" "$2" && [ ! -e "$1" ] && [ -e "$2" ]; } # src dst — stubbable in tests

# The whole move of one server, from folder → to folder ("" = directly in 100_Backup).
# Returns 0 done, 1 not started (precondition), 2 failed and moved back, 3 failed and NOT
# fully moved back (stays open).
_mb_transfer() { # client root from to kind(move|undo)
  local client="$1" root="$2" from="$3" to="$4" kind="$5" st src dst now
  st="$(_move_state_dir "$client")"; src="$(_mb_path "$root" "$from")"; dst="$(_mb_path "$root" "$to")"
  _mb_local_copies_ok "$client" "$src" "$dst" || return 1
  mkdir -p "$st" || { log_error "  cannot create $st"; return 1; }

  # State first. Continuing an interrupted move: keep what was listed then, add what is
  # still (or newly) in the old place.
  now="$(_mb_listing "$src")" || { log_error "  cannot read $src"; return 1; }
  { [ -f "$st/open" ] && [ -f "$st/before" ] && cat "$st/before"; printf '%s\n' "$now"; } \
    | grep . | LC_ALL=C sort -u > "$st/before.tmp" || true
  mv "$st/before.tmp" "$st/before" || return 1
  if ! { printf '%s\t%s\t%s\t%s\n' "$kind" "${from:--}" "${to:--}" "$root" > "$st/open.tmp" && mv "$st/open.tmp" "$st/open"; }; then
    log_error "  cannot write $st/open"; return 1
  fi
  _mb_log "$st" "$kind started: $src → $dst"

  local ok=1
  _mb_rename_items "$st" "$src" "$dst" || ok=0
  if [ "$ok" = 1 ] && ! _mb_unchanged "$st" "$dst"; then ok=0; fi
  if [ "$ok" = 1 ] && ! _mb_set_folder "$client" "$to"; then
    log_error "  could not write backup_folder to the registry"; ok=0
  fi
  if [ "$ok" = 1 ]; then
    _mb_log "$st" "$kind done: backup_folder = ${to:-(none)}"
    if [ "$kind" = undo ]; then
      [ -f "$st/done" ] && { sed '$d' "$st/done" > "$st/done.tmp"; mv "$st/done.tmp" "$st/done"; }
    else
      # (Already there when the interruption hit right after this line.)
      [ "$(tail -n1 "$st/done" 2>/dev/null)" = "${from:--}"$'\t'"${to:--}" ] \
        || printf '%s\t%s\n' "${from:--}" "${to:--}" >> "$st/done"
    fi
    rm -f "$st/open" "$st/before"
    _mb_tidy "$src" "$from"
    return 0
  fi

  # Failed: put everything back.
  log_warn "  moving everything back..."
  _mb_log "$st" "failed — moving back"
  if _mb_rename_items "$st" "$dst" "$src" && _mb_unchanged "$st" "$src" && _mb_set_folder "$client" "$from"; then
    rm -f "$st/open" "$st/before"
    _mb_tidy "$dst" "$to"
    _mb_log "$st" "moved back; nothing changed"
    log_error "$client: NOT moved — everything is back where it was ($src)."
    return 2
  fi
  log_error "$client: the move failed and could not be taken back completely."
  log_error "  Old place: $src"
  log_error "  New place: $dst"
  log_error "  Every step: $st/log — nothing was deleted. Other Drive commands refuse this client until"
  log_error "  it is finished (wpsite move-backups $client --apply) or taken back (--undo)."
  return 3
}

# Same files, same sizes as before? Reports the difference.
_mb_unchanged() { # state_dir dir
  local diff
  _mb_listing "$2" > "$1/after" || { log_error "  cannot read $2"; return 1; }
  diff="$(LC_ALL=C comm -23 "$1/before" "$1/after")"
  rm -f "$1/after"
  [ -z "$diff" ] && return 0
  log_error "  files differ after the move (path, size before):"
  printf '%s\n' "$diff" | head -10 | sed 's/^/    /' >&2
  return 1
}

# Write (or remove) backup_folder and read it back.
_mb_set_folder() { # client folder
  if [ -n "$2" ]; then wclient_set "$1" backup_folder "$2" || return 1
  elif [ -n "$(client_backup_folder "$1")" ]; then wclient_unset "$1" backup_folder || return 1; fi
  [ "$(client_backup_folder "$1")" = "$2" ]
}

# Remove a server folder that is empty now (Finder's .DS_Store doesn't count). Never
# 100_Backup itself, never anything with content.
_mb_tidy() { # dir folder
  [ -n "$2" ] && [ -d "$1" ] || return 0
  [ "$(ls -A "$1" 2>/dev/null)" = .DS_Store ] && rm -f "$1/.DS_Store"
  rmdir "$1" 2>/dev/null || log_info "  $1 keeps other files — left in place."
  return 0
}

# One shared copy of the registry per run, before the first write.
_MB_REGISTRY_SAVED=""
_mb_save_registry() {
  [ -z "$_MB_REGISTRY_SAVED" ] || return 0
  local f; f="$(wpsite_team_file)"
  _MB_REGISTRY_SAVED="$f.pre-move-$(date +%Y%m%d%H%M%S)"
  cp "$f" "$_MB_REGISTRY_SAVED" || die "Could not copy wpsite's registry to $_MB_REGISTRY_SAVED — nothing moved."
  log_info "Registry copied to $_MB_REGISTRY_SAVED"
}

# Plan + (with apply) run for one client. Returns _mb_transfer's codes; 0 also for
# "nothing to do".
_mb_one() { # client mode(plan|apply|undo)
  local client="$1" mode="$2" st root from to kind=move open="" label
  label="$(client_label "$client")"
  if [ -n "$(wclient_get "$client" cloud_dir)" ]; then
    log_info "$label: has its own cloud_dir — nothing to move."; return 0
  fi
  root="$(client_cloud_root "$client")"
  [ -n "$root" ] || { log_info "$label: no project folder on the Drive — nothing to move."; return 0; }
  [ -d "$(dirname "$root")" ] || { log_error "$label: project folder not found (is Google Drive mounted?): $(dirname "$root")"; return 1; }
  from="$(client_backup_folder "$client")" || { log_error "$label: its backup_folder can't be read from the registry"; return 1; }

  st="$(_move_state_dir "$client")"; open="$(_move_open_file "$client")"
  if [ -n "$open" ]; then
    # kind, from, to, root of the interrupted run ("-" = directly in 100_Backup).
    local o_kind o_from o_to o_root
    IFS=$'\t' read -r o_kind o_from o_to o_root < "$open"
    [ "$o_from" = - ] && o_from=""; [ "$o_to" = - ] && o_to=""
    [ "$o_root" = "$root" ] || { log_error "$label: its project folder changed during an unfinished move (was $o_root) — set it back in mandos, then finish the move."; return 1; }
    if [ "$mode" = undo ] && [ "$o_kind" = move ]; then
      # Take the interrupted move back: both places may hold backups.
      log_info "$label: taking an interrupted move back → $(_mb_path "$root" "$o_from")"
      _mb_save_registry; _mb_cancel "$client" "$root" "$o_from" "$o_to"; return $?
    fi
    [ "$mode" != apply ] || [ "$o_kind" = move ] || { log_error "$label: an undo was interrupted — finish it: wpsite move-backups $client --undo"; return 1; }
    log_warn "$label: an interrupted $o_kind is continued."
    from="$o_from"; to="$o_to"; kind="$o_kind"
  elif [ "$mode" = undo ]; then
    local last; last="$(tail -n1 "$st/done" 2>/dev/null || true)"
    [ -n "$last" ] || { log_info "$label: no move to take back."; return 0; }
    to="${last%%$'\t'*}"; [ "$to" = - ] && to=""
    [ "${last#*$'\t'}" = "$from" ] || { log_error "$label: backup_folder is '${from:-(none)}', but the last move set '${last#*$'\t'}' — changed by hand? Not undone."; return 1; }
    kind=undo
    # The old place must still be this server's alone — another one may work there by now.
    local taken; _cloud_map_build all
    taken="$(printf '%s\n' "$_WPSITE_CLOUD_MAP" | N="$client" P="$(_mb_path "$root" "$to" | tr '[:upper:]' '[:lower:]')" \
      awk -F'\t' '$2 == ENVIRON["P"] && $1 != ENVIRON["N"] { print $1; exit }')"
    _WPSITE_CLOUD_MAP=""
    [ -z "$taken" ] || { log_error "$label: $(_mb_path "$root" "$to") is used by '$taken' now — not undone."; return 1; }
  else
    to="$(backup_folder_for "$client")" || return 1
    if [ "$to" = "$from" ]; then log_info "$label: already in $(_mb_path "$root" "$to")"; return 0; fi
  fi
  [ -n "$_WPSITE_CLOUD_MAP" ] || _cloud_map_build     # here, not in the subshell: kept for --all
  _mb_shared "$client" || return 1

  local src dst items others n
  src="$(_mb_path "$root" "$from")"; dst="$(_mb_path "$root" "$to")"
  items="$(_mb_items "$src")"; n="$(printf '%s\n' "$items" | grep -c . || true)"
  log_info "$label: $src"
  log_info "  → $dst   ($n folder(s))"
  while IFS= read -r others; do
    [ -n "$others" ] || continue
    if [ "$others" != "$WPSITE_WPSTG_SUBDIR" ] && ! _is_complete_backup "$src/$others"; then others="$others  (incomplete)"; fi
    log_info "    $others"
  done <<< "$items"
  if [ "$mode" = plan ]; then
    _mb_local_copies_ok "$client" "$src" || return 1
    return 0
  fi
  _mb_save_registry
  local rc=0; _mb_transfer "$client" "$root" "$from" "$to" "$kind" || rc=$?
  [ "$rc" = 0 ] && log_ok "$label: backups are in $dst"
  return "$rc"
}

# Undo of a move that never finished: rename back what already moved; the registry still
# says the old folder.
_mb_cancel() { # client root from to
  local client="$1" root="$2" from="$3" to="$4" st src dst
  st="$(_move_state_dir "$client")"; src="$(_mb_path "$root" "$from")"; dst="$(_mb_path "$root" "$to")"
  _mb_log "$st" "interrupted move taken back"
  if _mb_rename_items "$st" "$dst" "$src" && _mb_unchanged "$st" "$src" && _mb_set_folder "$client" "$from"; then
    rm -f "$st/open" "$st/before"; _mb_tidy "$dst" "$to"
    log_ok "$client: everything is back in $src"
    return 0
  fi
  log_error "$client: could not take the move back completely — see $st/log"
  return 3
}

# cloud_guard without its "a move is open" rule: two servers in one folder can't be told
# apart, so neither may be moved.
_mb_shared() { # client
  # shellcheck disable=SC2329  # overrides the one cloud_guard calls
  ( _move_open_file() { :; }; cloud_guard "$1" )
}

cmd_move_backups() {
  local all=0 mode=plan client=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --all)     all=1; shift ;;
      --apply)   [ "$mode" != undo ] || die "Use either --apply or --undo."; mode=apply; shift ;;
      --undo)    [ "$mode" != apply ] || die "Use either --apply or --undo."; mode=undo; shift ;;
      --dry-run) shift ;;
      -*) die "Unknown flag: $1 (usage: wpsite move-backups <client>|--all [--apply | --undo])" ;;
      *) [ -z "$client" ] || die "Unexpected argument: $1"; client="$1"; shift ;;
    esac
  done
  [ "$all" = 1 ] || [ -n "$client" ] || die "Usage: wpsite move-backups <client>|--all [--apply | --undo]"
  [ "$all" = 0 ] || [ -z "$client" ] || die "Use either a <client> or --all, not both."
  config_require_registry
  require "$MANDOS_BIN"
  [ -n "$(config_cloud_base)" ] || die "No cloud_base configured in mandos — there is nothing on the Drive to move."

  local clients=() c rc skipped=0
  if [ "$all" = 1 ]; then
    while IFS= read -r c; do [ -n "$c" ] && clients+=("$c"); done < <(config_clients)
    [ "${#clients[@]}" -gt 0 ] || die "No clients configured."
  else
    client="$(client_resolve "$client")" || exit 1
    require_client "$client"; clients=("$client")
  fi

  # Entries of servers this mandos doesn't have (removed from the team …) can't be moved:
  # nobody knows their project folder here. Their backups stay where they are.
  if [ "$all" = 1 ] && [ "$mode" != undo ]; then
    local known k; known="$(_mandos client list --ids 2>/dev/null | cut -f1)"
    while IFS= read -r k; do
      _is_id "$k" || continue
      printf '%s\n' "$known" | grep -qx "$k" && continue
      log_info "$(I="$k" _wq '.clients[strenv(I)].name_hint // strenv(I)'): not in your mandos — its backups stay where they are."
    done < <(_wq '(.clients // {}) | keys | .[]')
  fi

  for c in "${clients[@]}"; do
    client_link "$c"
    rc=0; _mb_one "$c" "$mode" || rc=$?
    case "$rc" in
      0) ;;
      1) skipped=$((skipped + 1)) ;;
      *) die "Stopped at '$c' — the clients after it were not touched." ;;
    esac
  done
  if [ "$skipped" -gt 0 ]; then
    log_warn "$skipped client(s) not $([ "$mode" = plan ] && echo ready || echo moved) — see above."
  fi
  [ "$mode" != plan ] || log_info "Dry run — nothing moved. Run again with --apply."
  [ "$skipped" = 0 ]
}
