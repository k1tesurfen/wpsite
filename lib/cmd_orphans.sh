# shellcheck shell=bash
# wpsite orphans [--porcelain] [--keep|--archive|--delete <id>] [--yes]
#
# Local client folders (clients/.ids/<id>/) whose client this machine's mandos no
# longer has — removed, or dropped from the team and removed. Per orphan: keep (asked
# again next time), archive (moved to clients/.archived/<name>--<date>/, never asked
# again) or delete (the local data only; typed confirmation unless --yes).
# Google Drive is NEVER touched — cloud backups are deleted by hand, if ever. The shared
# wpsite registry entry is NOT touched either (colleagues may still have the client;
# `wpsite forget` is the explicit way).

cmd_orphans() {
  local porcelain=0 action="" target="" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --porcelain) porcelain=1; shift ;;
      --keep|--archive|--delete) action="${1#--}"; target="${2:-}"; [ -n "$target" ] || die "$1 needs an id"; shift 2 ;;
      --yes|-y) yes=1; shift ;;
      *) die "Usage: wpsite orphans [--porcelain] [--keep|--archive|--delete <id>] [--yes]" ;;
    esac
  done
  config_require

  local list; list="$(client_orphans)"
  if [ "$porcelain" = 1 ]; then printf '%s' "${list:+$list
}"; return 0; fi
  if [ -z "$list" ]; then log_ok "No orphaned client folders."; return 0; fi

  if [ -n "$action" ]; then
    local label; label="$(printf '%s\n' "$list" | awk -F'\t' -v id="$target" '$1 == id { print $2 }')"
    [ -n "$label" ] || die "No orphaned client folder with id $target (see: wpsite orphans)."
    _orphan_apply "$action" "$target" "$label" "$yes"
    return 0
  fi

  local id label size ans root; root="$(config_base_dir)/clients"
  while IFS=$'\t' read -r id label; do
    size="$(du -sh "$root/.ids/$id" 2>/dev/null | cut -f1 || true)"
    log_info "Orphan: $label  ($id, ${size:-?}) — mandos no longer has this client."
    if [ ! -t 0 ] && [ ! -r /dev/tty ]; then continue; fi
    printf '  [k]eep / [a]rchive / [d]elete local data? [k] ' >&2
    read -r ans < /dev/tty 2>/dev/null || ans=""
    case "$ans" in
      a|A) _orphan_apply archive "$id" "$label" 0 ;;
      d|D) _orphan_apply delete "$id" "$label" 0 ;;
      *) log_info "  kept." ;;
    esac
  done <<< "$list"
}

_orphan_apply() { # action id label yes
  local action="$1" id="$2" label="$3" yes="$4" root real l
  root="$(config_base_dir)/clients"; real="$root/.ids/$id"
  case "$action" in
    keep) log_info "Kept $label."; return 0 ;;
    archive)
      local dest; dest="$root/.archived/${label}--$(date +%Y%m%d)"
      [ -e "$dest" ] && dest="$dest-$id"
      mkdir -p "$root/.archived" && mv "$real" "$dest" || die "Could not move $real"
      log_ok "Archived $label → $dest" ;;
    delete)
      if [ "$yes" != 1 ]; then
        local ans=""
        printf 'Type %s to delete its LOCAL data for good (Drive is not touched): ' "$label" >&2
        read -r ans < /dev/tty 2>/dev/null || read -r ans || ans=""
        [ "$ans" = "$label" ] || { log_info "Not deleted."; return 0; }
      fi
      rm -rf "$real"
      log_ok "Deleted the local data of $label (Google Drive untouched)." ;;
  esac
  for l in "$root"/*; do [ -L "$l" ] && [ "$(readlink "$l")" = ".ids/$id" ] && rm -f "$l"; done
  return 0
}
