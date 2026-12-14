# shellcheck shell=bash
# wpsite doctor — verify dependencies and environment.
#
# Runs on both supported platforms (see CLAUDE.md "What this is"). Everything
# platform-specific goes through a shim in common.sh (_pkg_hint, _resolves_loopback,
# wpsite_resolver_file) rather than a `uname` branch here, and the machine's ROLE is
# reported from capability: mandos present = gateway (registry + production reachable),
# absent = dev box, which is a supported configuration and NOT a failure.

cmd_doctor() {
  local fail=0

  _check() { # cmd brew_pkg apt_pkg "purpose"
    local cmd="$1" brewp="$2" aptp="$3" purpose="$4"
    if have "$cmd"; then
      log_ok "$cmd — $purpose"
    else
      log_error "$cmd missing ($purpose) → $(_pkg_hint "$brewp" "$aptp")"
      fail=1
    fi
  }

  log_info "Checking local dependencies..."

  if have yq; then
    log_ok "yq — config parsing"
  elif have brew; then
    log_error "yq missing (config parsing) → brew install yq"
    fail=1
  else
    log_error "yq missing (config parsing) → install mikefarah/yq from https://github.com/mikefarah/yq/releases (NOT 'apt install yq' — that installs an unrelated Python jq-wrapper of the same name)"
    fail=1
  fi

  _check docker "--cask docker-desktop" docker-ce "containers"
  _check tar    gnu-tar        tar      "downloading backup artifacts"
  _check ffmpeg ffmpeg         ffmpeg   "video placeholders"
  _check ssh    openssh        openssh-client "remote access"

  if have magick || have convert; then
    log_ok "imagemagick — image placeholders"
  else
    log_error "imagemagick missing (image placeholders) → $(_pkg_hint imagemagick imagemagick)"
    fail=1
  fi

  # rsync: optional (push to a dev box; cloud copies fall back to cp). macOS's own
  # openrsync lacks options push uses — the installer adds Homebrew's real rsync.
  if have rsync && _rsync_is_openrsync; then
    log_info "rsync is macOS's openrsync (limited) → $(_pkg_hint rsync rsync)"
  fi

  # Docker daemon
  if have docker; then
    if docker info >/dev/null 2>&1; then
      log_ok "docker daemon is running"
    else
      if have systemctl; then
        log_error "docker daemon not reachable — sudo systemctl start docker"
      else
        log_error "docker daemon not reachable — start Docker Desktop"
      fi
      fail=1
    fi
  fi
  if have docker && docker info >/dev/null 2>&1; then _doctor_networks; fi

  # --- Role -----------------------------------------------------------------
  # mandos is the keyholder (production access + the Drive root). A dev box
  # deliberately has none of it and runs clone/new/inject/lifecycle without it, so its
  # absence is informational. See DEVBOX-PLAN.md.
  echo >&2
  local role="dev box"
  if have "$MANDOS_BIN"; then
    role="gateway"
    log_ok "mandos present — production access available (role: gateway)"
  else
    log_info "mandos not installed → role: dev box"
    log_info "  available: clone, new, inject, start/stop/destroy, db, status, list"
    log_info "  unavailable (gateway-only): backup, build, upgrade, apply, redirect, prune, hold, test"
  fi

  # Config
  echo >&2
  if [ -f "$WPSITE_CONFIG" ]; then
    log_ok "config present at $WPSITE_CONFIG"
    log_info "  base_dir: $(config_base_dir)"
    log_info "  dev-site host suffix: .$(config_dev_suffix)"
    if have yq && [ "$role" = "gateway" ]; then
      # Both shared registries on the Drive: mandos (access) and wpsite's own.
      local label file conflicts
      for label in mandos wpsite; do
        if [ "$label" = mandos ]; then file="$(_team_config_path)"; else file="$(wpsite_team_file)"; fi
        [ -n "$file" ] || { log_warn "$label registry: not configured"; continue; }
        if [ -f "$file" ]; then
          log_ok "$label registry reachable at $file"
          # A Drive "conflicted copy" means two people wrote it at once — flag it.
          conflicts="$(find "$(dirname "$file")" -maxdepth 1 -iname '*conflicted*' 2>/dev/null | grep -c . || true)"
          [ "$conflicts" -gt 0 ] && log_warn "  $conflicts 'conflicted copy' file(s) next to it — resolve them (concurrent edits)"
        elif [ "$label" = wpsite ] && [ -d "$(dirname "$(dirname "$file")")" ]; then
          log_warn "wpsite registry not created yet: $file (run: wpsite migrate-registry)"
        else
          log_warn "$label registry NOT reachable: $file (is Google Drive mounted?)"
        fi
      done
      local n na; n="$(config_clients 2>/dev/null | grep -c . || true)"
      na="$(access_clients 2>/dev/null | grep -c . || true)"
      log_info "  $n client(s) in wpsite, $na with access in mandos"
      # mandos ≥ 0.4.0 ids: entries still keyed by name, folders not yet moved, orphans.
      local legacy orphans k
      legacy="$(_wq '(.clients // {}) | keys | .[]' 2>/dev/null | while IFS= read -r k; do _is_id "$k" || [ -z "$(client_id "$k")" ] || echo "$k"; done | grep -c . || true)"
      [ "${legacy:-0}" -gt 0 ] && log_warn "  $legacy registry entr(y/ies) still keyed by name — run: wpsite migrate-ids"
      orphans="$(client_orphans 2>/dev/null || true)"
      if [ -n "$orphans" ]; then
        log_warn "  local folders of clients mandos no longer has (keep / archive / delete: wpsite orphans):"
        printf '%s\n' "$orphans" | while IFS=$'\t' read -r k n; do log_warn "    $n ($k)"; done
      fi
    fi
    local d; d="$(config_dev_sites 2>/dev/null | grep -c . || true)"
    log_info "  $d dev site(s) configured"
  else
    log_warn "no config at $WPSITE_CONFIG (run 'wpsite setup' or copy wpsite.yml.example)"
  fi

  # Multi-site (optional — replicas still work via /etc/hosts without it)
  echo >&2
  log_info "Multi-site (optional)..."
  if _proxy_running 2>/dev/null; then
    log_ok "reverse proxy running"
  else
    log_info "reverse proxy not running (auto-starts on 'wpsite build')"
  fi
  if _mail_running 2>/dev/null; then
    log_ok "Mailpit running (inbox: http://localhost:${WPSITE_MAIL_UI_PORT:-8025})"
  else
    log_info "Mailpit not running (auto-starts on 'wpsite build')"
  fi

  local resolver; resolver="$(wpsite_resolver_file)"
  if [ -f "$resolver" ]; then
    if _resolves_loopback "wpsite-doctor.test"; then
      log_ok "wildcard *.test DNS resolves to 127.0.0.1"
    else
      log_warn "$resolver exists but *.test doesn't resolve — is dnsmasq running?"
      have brew && log_warn "  try: sudo brew services restart dnsmasq"
    fi
  elif have brew; then
    log_info "wildcard DNS not set up — 'wpsite proxy install-dns' removes the per-build sudo (otherwise /etc/hosts is used)"
  else
    log_info "wildcard *.test DNS not configured — normal here; per-site /etc/hosts"
    log_info "  entries are added automatically on build (see 'wpsite proxy install-dns')"
  fi

  echo >&2
  if [ "$fail" = "0" ]; then
    log_ok "All required dependencies present."
  else
    die "Some dependencies are missing (see above)."
  fi
}

# Docker's address pools (see _docker_networks in common.sh): ~30 networks per machine.
# `wpsite stop` releases a site's network, so normally only running sites hold one.
# Networks without a running container are either sites stopped by an OLDER wpsite
# (whose stop kept the network — `wpsite stop --all` releases them) or leftovers of
# other projects (`docker network prune` removes networks no container uses).
_doctor_networks() {
  local nets n idle_site idle_other tab
  tab="$(printf '\t')"
  nets="$(_docker_networks)"
  n="$(printf '%s\n' "$nets" | grep -c . || true)"
  idle_site="$(printf '%s\n' "$nets" | grep -cE "^wpsite_.+_default${tab}0$" || true)"
  idle_other="$(printf '%s\n' "$nets" | grep -E "${tab}0$" | grep -vcE "^wpsite_(.+_default|proxy)${tab}" || true)"
  if [ "${n:-0}" -ge $((WPSITE_NET_POOL_APPROX - 5)) ]; then
    log_warn "docker networks: $n of about $WPSITE_NET_POOL_APPROX possible — new sites may fail to start"
  else
    log_ok "docker networks: $n of about $WPSITE_NET_POOL_APPROX possible"
  fi
  [ "${idle_site:-0}" -gt 0 ] \
    && log_info "  $idle_site held by sites that aren't running — release them: wpsite stop --all"
  [ "${idle_other:-0}" -gt 0 ] \
    && log_info "  $idle_other not wpsite's and unused — remove them: docker network prune"
  return 0
}
