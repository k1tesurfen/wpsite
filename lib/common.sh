# shellcheck shell=bash
# Shared library for wpsite: logging, config loading, dependency checks, ssh helpers.
# Sourced by bin/wpsite — do not execute directly.

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

WPSITE_VERBOSE="${WPSITE_VERBOSE:-0}"

if [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
  _C_RESET=$'\033[0m'; _C_RED=$'\033[31m'; _C_YEL=$'\033[33m'
  _C_BLU=$'\033[34m'; _C_GRN=$'\033[32m'; _C_DIM=$'\033[2m'
else
  _C_RESET=''; _C_RED=''; _C_YEL=''; _C_BLU=''; _C_GRN=''; _C_DIM=''
fi

_log() { # level color message...
  local level="$1" color="$2"; shift 2
  printf '%s%s%s %s\n' "$color" "$level" "$_C_RESET" "$*" >&2
}

log_info()  { _log "•" "$_C_BLU" "$@"; }
log_ok()    { _log "✓" "$_C_GRN" "$@"; }
log_warn()  { _log "!" "$_C_YEL" "$@"; }
log_error() { _log "✗" "$_C_RED" "$@"; }
log_debug() { [ "$WPSITE_VERBOSE" = "1" ] && _log "·" "$_C_DIM" "$@" || true; }

die() { log_error "$@"; exit 1; }

# ---------------------------------------------------------------------------
# Dependency checks
# ---------------------------------------------------------------------------

have() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# Platform shims
#
# wpsite runs on macOS (gateway) and Debian 13 (dev box) from one codebase. Where a
# platform-specific COMMAND is unavoidable it is confined to a shim here — detected by
# CAPABILITY (`have`), never by `uname`, so both branches are exercisable anywhere by
# adjusting PATH. Do not add platform branches to cmd_*.sh; extend a shim instead.
# ---------------------------------------------------------------------------

# Install hint for a missing dependency, matched to the host's package manager. Package
# names genuinely differ between the two (`--cask docker-desktop` vs `docker.io`, `gnu-tar` vs
# `tar`), so callers may pass both. Run via $() — set -e safe.
_pkg_hint() { # brew_pkg [apt_pkg]
  local brewp="$1" aptp="${2:-$1}"
  if have brew;        then printf 'brew install %s' "$brewp"
  elif have apt-get;   then printf 'sudo apt install %s' "$aptp"
  else                      printf 'install %s' "$aptp"; fi
  return 0
}

# Open a file or URL in the host's default handler. `xdg-open` is checked FIRST because
# it is unambiguous (it exists only where it means "open this"), while `open` is a macOS
# builtin whose name is taken by unrelated tools elsewhere. With neither — the normal
# case on a HEADLESS dev box, where there is no browser at all — it just prints the
# target so it can be pasted into a browser on another machine. Never fails.
_open_file() { # path_or_url
  local t="$1"
  if have xdg-open; then
    xdg-open "$t" >/dev/null 2>&1 || log_info "Open manually: $t"
  elif have open; then
    open "$t" >/dev/null 2>&1 || log_info "Open manually: $t"
  else
    log_info "Open manually: $t"
  fi
  return 0
}

# Modification time of a path as a Unix timestamp; empty when it cannot be determined.
# GNU coreutils spells this `stat -c %Y`, BSD/macOS `stat -f %m` — and the wrong one is
# not a clean failure: GNU's `-f` means --file-system and would treat `%m` as a FILENAME,
# printing filesystem info on stdout while exiting non-zero. So try GNU first (BSD stat
# rejects -c outright with no stdout) and VALIDATE that what came back is numeric before
# trusting it. Run via $() — set -e safe.
_mtime() { # path
  local t
  t="$(stat -c %Y "$1" 2>/dev/null || true)"
  case "$t" in ''|*[!0-9]*) t="$(stat -f %m "$1" 2>/dev/null || true)" ;; esac
  case "$t" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s' "$t"
  return 0
}

# MD5 hex digest of a file; empty when no tool can compute it. GNU coreutils has
# `md5sum`, macOS has `md5 -q`; `openssl md5 -r` (same "<hex> *<file>" shape as md5sum)
# covers anything else. Detected by capability — the WP Staging download verification
# compares this against the server's digest. Run via $() — set -e safe.
_md5_file() { # path
  local h=""
  if have md5sum; then h="$(md5sum "$1" 2>/dev/null | awk '{print $1}' || true)"
  elif have md5; then h="$(md5 -q "$1" 2>/dev/null || true)"
  elif have openssl; then h="$(openssl md5 -r "$1" 2>/dev/null | awk '{print $1}' || true)"
  fi
  case "$h" in *[!0-9a-f]*|'') return 0 ;; esac
  printf '%s' "$h"
  return 0
}

# macOS ships `openrsync` (Apple's BSD-licensed reimplementation, swapped in years ago to
# drop the GPLv3 dependency of classic rsync) as /usr/bin/rsync. It self-identifies via
# `rsync --version`'s first line starting with "openrsync:" instead of "rsync  version".
# openrsync has no --info, --skip-compress or --append-verify at all — passing them is a
# hard `unrecognized option` failure, not a silent ignore. Homebrew's `rsync` formula
# installs the real (samba/GNU) rsync 3.x, which has all three. Debian's `rsync` package
# is already the real one. Capability-detected here, not by `uname`, so a Mac with
# `brew install rsync` on PATH gets the fast path automatically. Run via `if`.
_rsync_is_openrsync() {
  rsync --version 2>&1 | head -1 | grep -q '^openrsync:'
}

# This machine's ROLE, or empty when unset (= unrestricted, the default). "dev" makes the
# dispatcher refuse the gateway commands outright — see bin/wpsite. A GUARDRAIL against
# running a production command on the wrong machine, NOT a security control: the real
# boundary is that a dev box holds no production credential (DEVBOX-PLAN.md §5.10).
config_role() {
  local r="${WPSITE_ROLE:-}"
  if [ -z "$r" ] && [ -f "$WPSITE_CONFIG" ]; then
    r="$(_yq '.role' 2>/dev/null || true)"
  fi
  printf '%s' "$r"
  return 0
}

# A `docker run -p` spec, honouring WPSITE_BIND_ADDR. Empty (the default) publishes on
# ALL interfaces, exactly as before. Set it to 127.0.0.1 — or a tailnet address — on a
# networked dev box so replicas, the mail inbox and the DB browser aren't exposed to the
# whole LAN. Covers the proxy, Mailpit and Adminer. Run via $() — set -e safe.
_port_spec() { # host_port container_port
  local a="${WPSITE_BIND_ADDR:-}"
  if [ -n "$a" ]; then printf '%s:%s:%s' "$a" "$1" "$2"
  else printf '%s:%s' "$1" "$2"; fi
  return 0
}

# Does <host> resolve to 127.0.0.1? macOS has no getent and Linux has no dscacheutil,
# so try each. A status helper — use it in `if`; returns non-zero when it cannot tell.
_resolves_loopback() { # host
  if have dscacheutil; then
    dscacheutil -q host -a name "$1" 2>/dev/null | grep -q '127.0.0.1'
  elif have getent; then
    getent hosts "$1" 2>/dev/null | grep -q '127.0.0.1'
  else
    return 1
  fi
}

# The macOS per-TLD resolver file that makes wildcard *.test work. Overridable so tests
# (and Linux, which has no /etc/resolver) can point it elsewhere.
wpsite_resolver_file() { printf '%s' "${WPSITE_RESOLVER:-/etc/resolver/test}"; }

require() { # cmd [brew-package] [apt-package]
  local cmd="$1" pkg="${2:-$1}" aptp="${3:-}"
  have "$cmd" || die "'$cmd' not found. Install with: $(_pkg_hint "$pkg" "${aptp:-$pkg}")"
}

# ---------------------------------------------------------------------------
# Config (YAML, parsed with yq)
# ---------------------------------------------------------------------------

WPSITE_CONFIG="${WPSITE_CONFIG:-$HOME/.config/wpsite/wpsite.yml}"

# The mandos CLI owns the client registry, SSH access and Google Drive paths; wpsite
# shells out to it (see the client-registry + cloud sections below). Override for tests
# via MANDOS_BIN (point it at a stub).
MANDOS_BIN="${MANDOS_BIN:-mandos}"

# Baseline preconditions for ANY command: yq + a config file. Deliberately does NOT
# require mandos — a dev box (see DEVBOX-PLAN.md) runs `clone`/`new`/`inject`/lifecycle
# with no client registry at all, and the few `client_get`/`cloud base` calls those
# paths make are `|| true`-wrapped and degrade to empty.
config_require() {
  require yq
  [ -f "$WPSITE_CONFIG" ] || die "Config not found at $WPSITE_CONFIG (see wpsite.yml.example)"
}

# Preconditions for commands that work on CLIENTS (backup, build, apply, redirect, prune,
# test, upgrade, review, hold, …): wpsite's own client registry must be READABLE. An
# unreadable registry (Drive unmounted) must never look like "no clients / nothing held".
# Deliberately does NOT require mandos: only commands that reach production need access,
# and they call require_access for the specific client.
config_require_registry() {
  config_require
  wteam_require
  _orphan_notice
}

# Expand a leading ~/ to $HOME (avoids eval on config values).
expand_tilde() {
  local stripped="${1#"~/"}"
  if [ "$stripped" != "$1" ]; then    # had a literal ~/ prefix
    printf '%s' "$HOME/$stripped"
  else
    printf '%s' "$1"
  fi
}

# yq query helper; prints empty string for missing keys (never the literal "null").
_yq() { yq -r "$1 // \"\"" "$WPSITE_CONFIG"; }

# ---------------------------------------------------------------------------
# TWO REGISTRIES, deliberately NOT linked (see HARDENING-PLAN.md Phase 1):
#   mandos — the KEYHOLDER. Access only: ssh, wp_root, cloud_folder (the Drive project
#            folder). Read via client_get / written via client_set. Knows nothing about
#            WordPress, and must stay usable without it.
#   wpsite — its OWN shared file on the Drive (wpsite.team.yml), keyed by client ID:
#            everything WordPress/maintenance-specific (hold lists, deactivate lists,
#            review pages, remote_tmp, local_host, login_path, …). Read via wclient_*.
# A client is "in wpsite" only once registered here; only a PASSING `wpsite test <c>` or
# a successful `wpsite backup <c>` registers an ID that mandos knows. Deleting a client in mandos never
# touches wpsite — the client then simply has no production access.
# ---------------------------------------------------------------------------

# Resolved path of mandos's team file, or empty when mandos runs solo / is absent.
_team_config_path() { _mandos config get team-config 2>/dev/null || true; }

# Reachability probe for mandos's registry file (for mandos WRITES only, e.g. the
# cloud_folder auto-remap): prints its path, non-zero when configured but missing.
_client_file() {
  local t; t="$(_team_config_path)"
  [ -n "$t" ] || { printf '%s' "$WPSITE_CONFIG"; return 0; }   # mandos solo → local file
  [ -f "$t" ] || return 1
  printf '%s' "$t"
}

config_base_dir() {
  local d; d="$(_yq '.base_dir')"
  [ -n "$d" ] || die "base_dir not set in $WPSITE_CONFIG"
  expand_tilde "$d"
}

# Run a mandos subcommand. When mandos is not installed AT ALL — a supported dev-box
# configuration, see DEVBOX-PLAN.md — return non-zero silently rather than letting the
# shell print "…: No such file or directory" on stderr for every registry read. Note
# this is NOT the Drive-unmounted case: there mandos exists and explains itself on
# stderr, which callers still want to see. Commands that need production access gate
# on require_access, which fails with a real message instead.
_mandos() { have "$MANDOS_BIN" || return 127; "$MANDOS_BIN" "$@"; }

# --- mandos: ACCESS fields only (ssh, wp_root, cloud_folder) -----------------------
# Reads end with `|| true` so a `set -e` script degrades to empty when mandos or the
# Drive is unreachable (mandos explains why on stderr).
client_get()      { _mandos client get "$1" "$2" 2>/dev/null || true; }
client_set()      { _mandos client set "$1" "$2" "$3"; }
client_unset()    { _mandos client unset "$1" "$2"; }
access_clients()  { _mandos client list 2>/dev/null || true; }
access_has()      { _mandos client has "$1" >/dev/null 2>&1; }

# Production access for <client>: mandos must know it, and it must be a WordPress site.
# Used by every command that reaches the server (backup, apply, test, redirect). Also
# selects the client's SSH port for every following wpsite_ssh call (_ssh_use_client).
require_access() { # client
  local c="$1"
  [ -n "$c" ] || die "No client specified."
  have "$MANDOS_BIN" || die "mandos is not installed — production access needs it (see: wpsite doctor)."
  access_has "$c" || die "No production access for '$c' in mandos (add it with: mandos client add $c)."
  is_wordpress_client "$c" || die "'$c' is not a WordPress client (no wp_root in mandos) — wpsite doesn't manage it. (Set one with: mandos client edit $c)"
  client_link "$c"
  _ssh_use_client "$c"
}

# A client mandos marks as NOT a WordPress site has no wp_root (the add wizard's "Is this
# a WordPress site? → no"). wpsite leaves such clients alone: never registered, never
# backed up, never listed as a candidate.
is_wordpress_client() { [ -n "$(client_get "$1" wp_root)" ]; }

# The SSH port for the client whose server we talk to next. mandos stores `port` only
# when it isn't 22, so this is almost always empty (= ssh's default). One client per
# call path (backup --all switches per client), so a plain global is enough.
_WPSITE_SSH_PORT=""
_ssh_use_client() { # client
  _WPSITE_SSH_PORT="$(client_get "$1" port)"
  return 0
}

# --- wpsite's own registry file -----------------------------------------------------
# Location, in order: WPSITE_TEAM_CONFIG → `team_config:` in the local wpsite.yml →
# DERIVED from mandos's team file (…/01_Global/mandos/mandos.team.yml →
# …/01_Global/wpsite/wpsite.team.yml), so a gateway already set up for mandos needs no
# extra configuration. Empty when none of them resolves (e.g. a dev box).
wpsite_team_file() {
  if [ -n "${WPSITE_TEAM_CONFIG:-}" ]; then printf '%s' "$WPSITE_TEAM_CONFIG"; return 0; fi
  local p=""
  [ -f "$WPSITE_CONFIG" ] && p="$(_yq '.team_config' 2>/dev/null || true)"
  if [ -n "$p" ]; then expand_tilde "$p"; return 0; fi
  local m; m="$(_team_config_path)"
  [ -n "$m" ] || return 0
  printf '%s/wpsite/wpsite.team.yml' "$(dirname "$(dirname "$m")")"
}

# True when the registry file exists and is readable.
wteam_readable() { local f; f="$(wpsite_team_file)"; [ -n "$f" ] && [ -r "$f" ]; }

# Hard gate: the registry must be readable. Never degrade to "empty" here — for upgrade
# and apply an empty hold list would mean updating plugins someone deliberately held.
wteam_require() {
  local f; f="$(wpsite_team_file)"
  [ -n "$f" ] || die "wpsite's client registry is not configured (set team_config: in $WPSITE_CONFIG, or configure mandos so it can be derived)."
  [ -r "$f" ] && return 0
  if [ -d "$(dirname "$f")" ]; then
    die "wpsite's client registry $f does not exist yet (first time? run: wpsite migrate-registry)."
  fi
  die "wpsite's client registry is not reachable: $f (is Google Drive mounted?)"
}

# Read one yq expression from the registry; empty output when unreadable/missing key.
# Values are passed in via strenv() — never interpolated into the expression.
_wq() { # expr
  local f; f="$(wpsite_team_file)"
  [ -n "$f" ] && [ -r "$f" ] || return 0
  yq -r "$1" "$f" 2>/dev/null || true
}

# Write via `yq -i` (comments survive). Refuses when the Drive/parent dir is missing;
# creates the file with a header on first write into an existing folder.
_wq_write() { # expr
  local f; f="$(wpsite_team_file)"
  [ -n "$f" ] || die "wpsite's client registry is not configured."
  if [ ! -f "$f" ]; then
    [ -d "$(dirname "$f")" ] || die "Cannot write wpsite's client registry: $(dirname "$f") is missing (is Google Drive mounted?)"
    printf '%s\n' "# wpsite client registry — WordPress/maintenance settings per client, keyed by" \
      "# client ID. Access (ssh, wp_root, Drive project folder) lives in mandos, NOT here." \
      "# Edited by wpsite (yq -i keeps comments); hand edits are fine." "clients: {}" > "$f"
  fi
  yq -i "$1" "$f"
}

# --- client ids (mandos ≥ 0.4.0) ----------------------------------------------------
# mandos gives every client an immutable id (UUID); names are each colleague's own and
# renamable. wpsite keys its SHARED registry by that id, so hold lists etc. survive a
# rename and match across colleagues. Every function below still takes the NAME the user
# typed. Without mandos (dev box) or for a client mandos doesn't know, the name stands in.
_is_id() { [[ "$1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; }

# The mandos id of a client name ("" when mandos doesn't know it / isn't installed).
client_id() { # name
  local id; id="$(client_get "$1" id)"
  _is_id "$id" && printf '%s' "$id"
  return 0
}

# --- names: local name, team name, customer (mandos with customers) --------------------
# A server has up to three names: the LOCAL one (what this Mac's mandos calls it — folder
# links, containers and every function below use it), the TEAM's original name, and, when
# its customer has exactly one server, the customer's name. Every command accepts all of
# them and translates once, right after parsing (client_resolve). Older mandos versions
# know only the local name; then nothing is translated.

# Every server mandos knows, one per line:
#   id<TAB>local name<TAB>team name<TAB>customer id<TAB>customer name<TAB>customer's team name
# (empty columns allowed — read it with awk -F'\t', never `read`). Empty when mandos is
# missing or too old (0.5.1 ignores the flag and prints bare names: no tabs → dropped).
client_servers() {
  MANDOS_NO_SYNC=1 _mandos client list --servers 2>/dev/null | awk -F'\t' 'NF >= 6' || true
}

# The typed name → this Mac's local name. Order: local name, dev site, team name,
# customer name — an exact match here always wins over a translated one. A customer with
# several servers is never guessed: lists them on stderr, returns 1. Anything unknown is
# printed unchanged (the caller's own check then says what's wrong).
client_resolve() { # typed
  local typed="$1" id name rows
  if [ -z "$typed" ] || ! have "$MANDOS_BIN"; then printf '%s' "$typed"; return 0; fi
  id="$(client_id "$typed")"
  name="$([ -n "$id" ] && _mandos client name "$id" 2>/dev/null || true)"
  if [ "$name" = "$typed" ] || { [ -f "$WPSITE_CONFIG" ] && config_has_dev "$typed"; }; then
    printf '%s' "$typed"; return 0
  fi
  if [ -n "$name" ]; then printf '%s' "$name"; return 0; fi
  if [ -z "$id" ]; then
    rows="$(client_servers | N="$typed" awk -F'\t' 'BEGIN { n = tolower(ENVIRON["N"]) }
      tolower($5) == n || tolower($6) == n { print "  " $2 ($3 != "" && $3 != $2 ? " (" $3 ")" : "") }')"
    if [ "$(printf '%s\n' "$rows" | grep -c .)" -gt 1 ]; then
      log_error "'$typed' is a customer with several servers — name one of them:"
      printf '%s\n' "$rows" >&2
      return 1
    fi
  fi
  printf '%s' "$typed"
}

# The team's original name of a client ("" for a private one, or with an older mandos).
client_team_name() { client_get "$1" team_name; }

# The name shared things are called by (replica address, backup folder): the team's name,
# else the local one.
client_shared_name() { local t; t="$(client_team_name "$1")"; printf '%s' "${t:-$1}"; }

# For people: "sparkasse-web (ksk-2026)" when renamed here, else just the name.
client_label() { # name
  local t; t="$(client_team_name "$1")"
  if [ -n "$t" ] && [ "$t" != "$1" ]; then printf '%s (%s)' "$1" "$t"; else printf '%s' "$1"; fi
}

# How many servers this client's customer has (1 when mandos knows no customer).
client_sibling_count() { # name
  local n
  n="$(client_servers | N="$1" awk -F'\t' '{ c[NR] = $4 } $2 == ENVIRON["N"] { mine = $4 }
    END { if (mine != "") for (i in c) if (c[i] == mine) n++; print n + 0 }')"
  [ "${n:-0}" -ge 1 ] || n=1
  printf '%s' "$n"
}

# The registry key for a client name: its id — unless the registry still has a legacy
# entry under the NAME and none under the id (not migrated yet: wpsite migrate-ids).
_wkey() { # name
  local id f; id="$(client_id "$1")"
  if [ -z "$id" ]; then printf '%s' "$1"; return 0; fi
  f="$(wpsite_team_file)"
  if [ -n "$f" ] && [ -r "$f" ] \
     && ! C="$id" yq -e '.clients | has(strenv(C))' "$f" >/dev/null 2>&1 \
     && C="$1" yq -e '.clients | has(strenv(C))' "$f" >/dev/null 2>&1; then
    printf '%s' "$1"
  else
    printf '%s' "$id"
  fi
}

# Registered clients by LOCAL name: id keys are translated through mandos (ids this
# machine's mandos doesn't know are left out — no name to show), legacy name keys as is.
wclient_list() {
  local k n map; map="$(_mandos client list --ids 2>/dev/null || true)"
  _client_links_refresh "$map"
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    if _is_id "$k"; then
      n="$(printf '%s\n' "$map" | awk -F'\t' -v id="$k" '$1 == id { print $2; exit }')"
      [ -n "$n" ] && printf '%s\n' "$n"
    else
      printf '%s\n' "$k"
    fi
  done < <(_wq '(.clients // {}) | keys | .[]')
}
wclient_has()  { # client
  local f; f="$(wpsite_team_file)"
  [ -n "$f" ] && [ -r "$f" ] || return 1
  C="$(_wkey "$1")" yq -e '.clients | has(strenv(C))' "$f" >/dev/null 2>&1
}
# A scalar, or a list printed one item per line. Empty when unset.
wclient_get() { # client key
  C="$(_wkey "$1")" K="$2" _wq '.clients[strenv(C)][strenv(K)] | select(. != null) | ((select(tag == "!!seq") | .[]), select(tag != "!!seq"))'
}
# Writes keep a name_hint (the writer's name for the client) next to id keys, so the
# shared file stays readable by hand.
_whint() { # key name → yq suffix setting name_hint when the key is an id
  if _is_id "$1"; then printf ' | .clients[strenv(C)].name_hint = strenv(N)'; fi
}
wclient_set()   { local k; k="$(_wkey "$1")"; C="$k" N="$1" K="$2" V="$3" _wq_write ".clients[strenv(C)][strenv(K)] = strenv(V)$(_whint "$k" "$1")"; }
wclient_unset() { C="$(_wkey "$1")" K="$2" _wq_write 'del(.clients[strenv(C)][strenv(K)])'; }
wclient_register() { # client
  local k; k="$(_wkey "$1")"
  C="$k" N="$1" D="$(date +%Y-%m-%d)" _wq_write ".clients[strenv(C)].registered = (.clients[strenv(C)].registered // strenv(D))$(_whint "$k" "$1")"
}
# A NEW client (first passing test / first backup): registered WITH its own backup folder,
# before anything of it reaches the Drive. An entry that already exists keeps what it has —
# no backup_folder there means "backups are still directly in 100_Backup" (move-backups).
wclient_register_new() { # client
  local folder k
  if wclient_has "$1"; then wclient_register "$1"; return; fi
  folder="$(backup_folder_for "$1")" || return 1
  k="$(_wkey "$1")"
  C="$k" N="$1" D="$(date +%Y-%m-%d)" F="$folder" \
    _wq_write ".clients[strenv(C)].registered = strenv(D) | .clients[strenv(C)].backup_folder = strenv(F)$(_whint "$k" "$1")" || return 1
  _WPSITE_CLOUD_MAP=""
}
wclient_forget() { C="$(_wkey "$1")" _wq_write 'del(.clients[strenv(C)])'; }

# Maps under a client (hold_plugins / manual_updates): name → reason.
wclient_map_keys() { C="$(_wkey "$1")" M="$2" _wq '(.clients[strenv(C)][strenv(M)] // {}) | keys | .[]'; }
wclient_map_get()  { C="$(_wkey "$1")" M="$2" K="$3" _wq '.clients[strenv(C)][strenv(M)][strenv(K)] // ""'; }
wclient_map_has()  { # client map key
  local f; f="$(wpsite_team_file)"; [ -n "$f" ] && [ -r "$f" ] || return 1
  C="$(_wkey "$1")" M="$2" K="$3" yq -e '(.clients[strenv(C)][strenv(M)] // {}) | has(strenv(K))' "$f" >/dev/null 2>&1
}
wclient_map_set()  { local k; k="$(_wkey "$1")"; C="$k" N="$1" M="$2" K="$3" V="$4" _wq_write ".clients[strenv(C)][strenv(M)][strenv(K)] = strenv(V)$(_whint "$k" "$1")"; }
wclient_map_del()  { C="$(_wkey "$1")" M="$2" K="$3" _wq_write 'del(.clients[strenv(C)][strenv(M)][strenv(K)])'; }

# Global settings (settings.<key>), e.g. test_mail_to.
wsetting_get() { K="$1" _wq '.settings[strenv(K)] // ""'; }

# The client list/has helpers the rest of wpsite uses = the WPSITE registry.
config_clients()    { wclient_list; }
config_has_client() { wclient_has "$1"; }

# A client wpsite works on: registered in wpsite's registry. (Production access is a
# separate check — require_access.)
require_client() { # client_name
  local c="$1"
  [ -n "$c" ] || die "No client specified."
  if wclient_has "$c"; then client_link "$c"; return 0; fi
  if access_has "$c"; then
    die "'$c' is not in wpsite yet — register it with: wpsite test $c   (or its first backup)"
  fi
  die "Client '$c' not found (neither in wpsite nor in mandos)."
}

# A name the creators (new/clone) must refuse: a wpsite client, a dev site, or an ID
# mandos knows (it may be registered in wpsite later).
_name_taken() { # name
  [ -n "$(target_kind "$1")" ] || access_has "$1"
}

# ---------------------------------------------------------------------------
# Dev sites (local-only sandboxes; no SSH source). Live under .dev in the config,
# created by `wpsite new` / `wpsite clone`. A name is EITHER a client or a dev site
# — never both (the creators refuse a name that already exists as either kind).
# ---------------------------------------------------------------------------

# null-guarded: `keys` on a missing .dev would error, so default to {}.
config_dev_sites() { yq -r '(.dev // {}) | keys | .[]' "$WPSITE_CONFIG"; }

config_has_dev() { yq -e ".dev.\"$1\"" "$WPSITE_CONFIG" >/dev/null 2>&1; }

# dev_get <name> <key> — reads .dev.<name>.<key>
dev_get() { _yq ".dev.\"$1\".\"$2\""; }

# dev_set <name> <key> <value> — in-place config write (yq -i, NOT eval/source;
# preserves comments). Strings only — fine for host/version/source fields.
dev_set() { # name key value
  yq -i ".dev.\"$1\".\"$2\" = \"$3\"" "$WPSITE_CONFIG"
}

# Remove a dev site's whole config entry (used by `destroy`).
config_remove_dev() { yq -i "del(.dev.\"$1\")" "$WPSITE_CONFIG"; }

# Classify a name: "client", "dev", or "" (unknown). Clients win on collision,
# though the creators prevent collisions in the first place.
target_kind() { # name
  if config_has_client "$1"; then printf 'client'
  elif config_has_dev "$1"; then printf 'dev'
  fi
  return 0
}

require_target() { # name
  local n="$1"
  [ -n "$n" ] || die "No site specified."
  [ -n "$(target_kind "$n")" ] || die "No client or dev site named '$n' in $WPSITE_CONFIG"
}

# Every managed site (clients + dev), one per line. Used by status / stop --all.
config_all_targets() { config_clients; config_dev_sites; }

# A DNS-label-safe site name: lowercase letters, digits, hyphens; not empty; no
# leading/trailing hyphen. Used for container names, the compose project, the
# .test host and the proxy route filename, so it must be strict.
_valid_site_name() { # name
  local n="$1"
  [[ "$n" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]
}

# Per-client derived paths (SSH-backed clients live under base_dir/clients/). The path
# printed is always the readable clients/<name>; for a client mandos knows by id that
# is a SYMLINK to clients/.ids/<id>/, where the data really lives — so a rename in
# mandos only re-points the link (client_link) and never moves data. Folders from
# before ids stay real folders until `wpsite migrate-ids` moves them.
client_base()       { printf '%s/clients/%s' "$(config_base_dir)" "$1"; }

# Keep clients/<name> → .ids/<id> right for one client: creates the link (and the id
# folder) for a new client, re-points it after a rename, drops the old name's link.
# Never moves data: a legacy REAL folder clients/<name> is left as it is.
client_link() { # name
  local n="$1" id root real link l
  id="$(client_id "$n")"; [ -n "$id" ] || return 0
  root="$(config_base_dir)/clients"; real="$root/.ids/$id"; link="$root/$n"
  if [ -d "$link" ] && [ ! -L "$link" ]; then return 0; fi   # legacy folder: migrate-ids moves it
  mkdir -p "$real" || return 0
  for l in "$root"/*; do                                    # old names of this client (renamed)
    [ -L "$l" ] && [ "$l" != "$link" ] && [ "$(readlink "$l")" = ".ids/$id" ] && rm -f "$l"
  done
  if [ -L "$link" ]; then
    [ "$(readlink "$link")" = ".ids/$id" ] && return 0
    rm -f "$link"                                           # the name now belongs to another client
  fi
  ln -s ".ids/$id" "$link"
}

# The same for ALL clients at once, for the commands that only list (status, list, stop
# --all …): renames arrive by themselves with mandos's team sync, so a replica must not
# look "not built" until somebody names it. Only re-points links of id folders that exist;
# never creates folders, never touches a real one. One readlink call, so it is cheap.
_client_links_refresh() { # "id<TAB>name" lines
  local map="$1" root l links=() have_now want id n
  root="$(config_base_dir 2>/dev/null)/clients" || return 0
  [ -n "$map" ] && [ -d "$root/.ids" ] || return 0
  for l in "$root"/*; do [ -L "$l" ] && links+=("$l"); done
  have_now=""
  [ "${#links[@]}" -gt 0 ] && have_now="$(paste <(printf '%s\n' "${links[@]##*/}") <(readlink "${links[@]}"))"
  want="$(while IFS=$'\t' read -r id n; do
      [ -n "$n" ] && [ -d "$root/.ids/$id" ] || continue
      if [ -e "$root/$n" ] && [ ! -L "$root/$n" ]; then continue; fi
      printf '%s\t.ids/%s\n' "$n" "$id"
    done <<< "$map")"
  [ -n "$want" ] || return 0
  # Old names of a client that has its right link, and wrong targets, go first (a swap).
  while IFS=$'\t' read -r n id; do
    [ -n "$n" ] || continue
    printf '%s\n' "$want" | grep -qxF "$n"$'\t'"$id" && continue
    if printf '%s\n' "$want" | cut -f1 | grep -qxF "$n" || printf '%s\n' "$want" | cut -f2 | grep -qxF "$id"; then
      rm -f "${root:?}/$n"
    fi
  done <<< "$have_now"
  while IFS=$'\t' read -r n id; do
    [ -L "$root/$n" ] || ln -s "$id" "$root/$n" 2>/dev/null || true
  done <<< "$want"
  return 0
}

# The real folder behind clients/<name> (resolves the symlink) — for anything that
# deletes or measures the whole client folder.
client_real_base() { # name
  local b; b="$(client_base "$1")"
  if [ -L "$b" ]; then (cd "$b" 2>/dev/null && pwd -P) || printf '%s' "$b"; else printf '%s' "$b"; fi
}

# Local client folders whose id this machine's mandos no longer has: "id<TAB>label"
# per line (label: a name still linking to it, else the registry's name_hint, else the
# id). Silent when mandos is missing or knows no clients at all (not imported yet) —
# never call everything an orphan.
client_orphans() {
  local root ids d id label l
  root="$(config_base_dir 2>/dev/null)/clients"
  [ -d "$root/.ids" ] && have "$MANDOS_BIN" || return 0
  ids="$(_mandos client list --ids 2>/dev/null)" || return 0
  [ -n "$ids" ] || return 0
  for d in "$root/.ids"/*/; do
    [ -d "$d" ] || continue
    id="$(basename "$d")"
    printf '%s\n' "$ids" | cut -f1 | grep -qx "$id" && continue
    label=""
    for l in "$root"/*; do [ -L "$l" ] && [ "$(readlink "$l")" = ".ids/$id" ] && label="$(basename "$l")"; done
    [ -n "$label" ] || label="$(I="$id" _wq '.clients[strenv(I)].name_hint // ""')"
    printf '%s\t%s\n' "$id" "${label:-$id}"
  done
}

# One stderr line when orphans exist (never blocks; `wpsite orphans` handles them).
_orphan_notice() {
  local n; n="$(client_orphans 2>/dev/null | grep -c . || true)"
  [ "${n:-0}" -gt 0 ] && log_warn "$n local client folder(s) belong to clients mandos no longer has — see: wpsite orphans"
  return 0
}
client_backup_dir() { printf '%s/backups' "$(client_base "$1")"; }
client_docker_dir() { printf '%s/docker' "$(client_base "$1")"; }

# ---------------------------------------------------------------------------
# Cloud backup sync (mounted Google Drive folder = single source of truth)
# ---------------------------------------------------------------------------

# Global cloud root — now owned by mandos (its local config's cloud_base). Empty when
# unset; every cloud operation then no-ops with a quiet skip.
config_cloud_base() { _mandos cloud base 2>/dev/null || true; }

# Rolling retention is a FIXED team-wide policy: keep the newest ONE non-permanent
# backup per client — the one the replica is built and the upgrade rehearsed from. Our
# own backups are not a history (the user's decision, Dec 2026: the snapshots were
# never used; production's restore point is apply's WP Staging backup). Deliberately
# NOT configurable — everyone prunes to the same depth on the shared cloud. Persist a
# backup (`--persist`) to keep it on purpose. These stay functions (arg-tolerant) so
# callers don't change.
WPSITE_KEEP_BACKUPS=1
config_keep_backups() { printf '%s' "$WPSITE_KEEP_BACKUPS"; }
client_keep_backups() { printf '%s' "$WPSITE_KEEP_BACKUPS"; }

# Production domain (host only, no proto/path/port/www) from a backup's meta.env
# SOURCE_HOME — for reports and display only, NEVER for a folder on the Drive. Empty if none yet. Scans backups
# newest→oldest and uses the first with a valid SOURCE_HOME, so an incomplete newest
# backup (interrupted run, no meta.env) doesn't hide the domain earlier runs recorded.
_cloud_domain_from_meta() { # client
  local backup_dir d meta source_home host
  backup_dir="$(client_backup_dir "$1")"
  [ -d "$backup_dir" ] || return 0
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    meta="${d%/}/meta.env"
    [ -f "$meta" ] || continue
    source_home="$(grep -m1 '^SOURCE_HOME=' "$meta" 2>/dev/null | cut -d= -f2- || true)"
    [ -n "$source_home" ] || continue
    host="${source_home#*://}"; host="${host%%/*}"; host="${host%%:*}"; host="${host#www.}"
    printf '%s' "$host"
    return 0
  done < <(
    # shellcheck disable=SC2012  # timestamp dirs; mtime sort via ls is fine
    ls -td "$backup_dir"/*/ 2>/dev/null
  )
  return 0
}

# Production domain of a client (host only, no proto/www), as recorded by its
# backups. This is what the CUSTOMER-facing report is named after and headed with —
# the client id stays our internal reference. Falls back to the id when no backup
# has recorded a domain yet.
# The backup id a site's replica was built from (written by a successful build into its
# docker dir). Empty when unknown: not built, or built before the marker existed.
WPSITE_BUILT_FROM_FILE=".wpsite-built-from"
target_built_from() { # site
  local f; f="$(target_docker_dir "$1" 2>/dev/null || true)/$WPSITE_BUILT_FROM_FILE"
  [ -f "$f" ] && head -n1 "$f"
  return 0
}

client_domain() { # client
  local domain; domain="$(_cloud_domain_from_meta "$1")"
  [ -n "$domain" ] || domain="$1"
  printf '%s' "$domain"
}

# Every production domain of the client, one per line: a multisite network's sites (from
# the newest backup's sites.csv, in blog order), else the one client_domain. Used by the
# customer report, which must name EVERY site that was maintained.
client_domains() { # client
  local b; b="$(latest_backup_dir "$1" 2>/dev/null || true)"
  if [ -n "$b" ] && grep -qx 'MULTISITE=1' "$b/meta.env" 2>/dev/null && [ -s "$b/sites.csv" ]; then
    tail -n +2 "$b/sites.csv" | cut -d, -f2 | grep -E '^[A-Za-z0-9.-]+$' | awk '!seen[$0]++' || true
    return 0
  fi
  client_domain "$1"; printf '\n'
}

# Backups live in a fixed subfolder INSIDE each domain's project folder — never at
# the domain root. The rest of the domain folder (assets, layout, kunde input, …) is
# the team's working folder and must never be touched by wpsite.
WPSITE_CLOUD_BACKUP_SUBDIR="100_Backup"

# Where a client's backups live on the Drive:
#   <cloud_base>/<project-folder>/100_Backup[/<backup_folder>]
# The <project-folder> is, in order of precedence:
#   1. clients.<c>.cloud_dir  — a FULL absolute path, used verbatim as the backup dir
#      (machine-specific, discouraged; escape hatch only — no backup_folder is added).
#   2. mandos's cloud_folder — just the folder NAME under cloud_base (PORTABLE: resolves
#      against each colleague's own cloud_base). It belongs to the CUSTOMER, so two servers
#      of one customer share it — which is why each has its own backup_folder below it.
# Nothing else. The folder is ALWAYS set by hand in mandos, never worked out from a domain:
# a relaunch server runs on a staging domain, and a domain can move to another server. No
# folder set = no Drive backups, and wpsite says so (_cloud_missing_folder).
# backup_folder (wpsite's registry): the server's own folder inside 100_Backup, set when it
# is registered or moved (`wpsite move-backups`). Unset = directly in 100_Backup (the old
# layout). It is ONLY ever read from the registry, never derived from a name — so a rename
# can't point wpsite at another folder.
# The project folder itself is NEVER created — cloud_available() requires it to exist.

# The client's backup_folder ("" = old layout). Non-zero when that can't be told (registry
# configured but unreadable, or a value that isn't a plain folder name): "unknown" must
# never look like the old layout — sync would see an empty folder and delete local backups.
client_backup_folder() { # client
  local f v; f="$(wpsite_team_file)"
  [ -n "$f" ] || return 0                       # no registry at all (dev box)
  [ -r "$f" ] || return 1
  v="$(C="$(_wkey "$1")" yq -r '.clients[strenv(C)].backup_folder // ""' "$f" 2>/dev/null)" || return 1
  [ -z "$v" ] || _valid_site_name "$v" || return 1
  printf '%s' "$v"
}

# <project>/100_Backup of a client, WITHOUT its own folder. Empty when the cloud is off or
# no project folder is known. Not meaningful with a cloud_dir override.
client_cloud_root() { # client
  local base folder
  base="$(config_cloud_base)"
  [ -n "$base" ] || return 0
  folder="$(client_get "$1" cloud_folder)"
  [ -n "$folder" ] || return 0
  printf '%s/%s/%s' "${base%/}" "$folder" "$WPSITE_CLOUD_BACKUP_SUBDIR"
}

client_cloud_dir() { # client
  local override root folder; override="$(wclient_get "$1" cloud_dir)"
  if [ -n "$override" ]; then expand_tilde "$override"; return 0; fi
  root="$(client_cloud_root "$1")"
  [ -n "$root" ] || return 0
  folder="$(client_backup_folder "$1")" || return 0     # unknown → no cloud dir at all
  printf '%s%s' "$root" "${folder:+/$folder}"
}

# True (with a warning) when the cloud is on but nobody has set this client's Drive folder.
_cloud_missing_folder() { # client
  [ -n "$(config_cloud_base)" ] || return 1
  [ -z "$(wclient_get "$1" cloud_dir)" ] && [ -z "$(client_get "$1" cloud_folder)" ] || return 1
  log_warn "$1: no Drive folder set in mandos — its backups stay on this Mac only."
  log_warn "  Set the customer's project folder: mandos.app → the client → Bearbeiten → Cloud-Projektordner"
}

# The folder that must already exist before wpsite writes: the PROJECT folder (the parent
# of 100_Backup), or the parent of a cloud_dir override.
client_project_dir() { # client
  local dir folder; dir="$(client_cloud_dir "$1")"
  [ -n "$dir" ] || return 0
  if [ -z "$(wclient_get "$1" cloud_dir)" ]; then
    folder="$(client_backup_folder "$1" || true)"; dir="${dir%"${folder:+/$folder}"}"
  fi
  dirname "$dir"
}

# True when a client's cloud dir resolves AND its project folder (so: the Drive mount)
# exists — i.e. we can safely read/write it. Guards every cloud op so an unmounted Drive
# degrades to a warning, never a failure.
cloud_available() { # client
  [ -n "$(client_cloud_dir "$1")" ] || return 1
  [ -d "$(client_project_dir "$1")" ]
}

# --- one backup folder per server (the guard) -------------------------------------------
# Two servers writing into the same folder would download each other's backups, prune each
# other's and build the wrong site. Every command that writes, syncs or prunes on the Drive
# calls cloud_guard first; it refuses, naming both, when the folder isn't this server's own —
# and while a move of its backups is unfinished (cmd_move_backups.sh).

# "name<TAB>lower-cased backup dir" of every registered client (macOS and the Drive ignore
# case). Built once per command; "" = rebuild.
_WPSITE_CLOUD_MAP=""
_cloud_map_build() { # [all]
  local f ids k n cdir folder path every="${1:-}"
  _WPSITE_CLOUD_MAP="-"
  f="$(wpsite_team_file)"; [ -n "$f" ] && [ -r "$f" ] || return 0
  ids="$(_mandos client list --ids 2>/dev/null || true)"
  # Only entries whose backup_folder occurs more than once can clash (plus cloud_dir
  # overrides), so after the move this asks mandos nothing. `all` = really every client.
  while IFS='|' read -r k cdir folder; do
    [ -n "$k" ] || continue
    n="$k"
    if _is_id "$k"; then
      n="$(printf '%s\n' "$ids" | awk -F'\t' -v id="$k" '$1 == id { print $2; exit }')"
      [ -n "$n" ] || continue                   # a client this mandos doesn't know
    fi
    if [ -n "$cdir" ]; then path="$(expand_tilde "$cdir")"
    else
      path="$(client_cloud_root "$n")"; [ -n "$path" ] || continue
      path="$path${folder:+/$folder}"
    fi
    _WPSITE_CLOUD_MAP="$_WPSITE_CLOUD_MAP
$n	$(printf '%s' "${path%/}" | tr '[:upper:]' '[:lower:]')"
  done < <(yq -r '(.clients // {}) | to_entries | .[] | [.key, (.value.cloud_dir // ""), (.value.backup_folder // "")] | join("|")' "$f" 2>/dev/null \
    | awk -F'|' -v any="${every:+1}" '{ l[NR] = $0; f[NR] = $3; d[NR] = $2; c[$3]++; if ($2 != "") any = 1 } END { for (i = 1; i <= NR; i++) if (any || c[f[i]] > 1 || d[i] != "") print l[i] }')
  return 0
}

# Is this client's backup folder its own? Non-zero + an explanation when not. Call it
# directly (not in $(…)), so the map is kept for the next client.
cloud_guard() { # client
  local mine others
  if [ -n "$(_move_open_file "$1" 2>/dev/null)" ]; then
    log_error "$1: a move of its Drive backups was interrupted — finish it first: wpsite move-backups $1 --apply  (or --undo)"
    return 1
  fi
  if wteam_readable && ! client_backup_folder "$1" >/dev/null; then
    log_error "$1: its backup folder can't be read from wpsite's registry ($(wpsite_team_file)) — nothing is done on the Drive."
    return 1
  fi
  [ -n "$_WPSITE_CLOUD_MAP" ] || _cloud_map_build
  mine="$(printf '%s\n' "$_WPSITE_CLOUD_MAP" | N="$1" awk -F'\t' '$1 == ENVIRON["N"] { print $2; exit }')"
  [ -n "$mine" ] || return 0
  others="$(printf '%s\n' "$_WPSITE_CLOUD_MAP" | N="$1" P="$mine" awk -F'\t' '$2 == ENVIRON["P"] && $1 != ENVIRON["N"] { printf "%s%s", s, $1; s = ", " }')"
  [ -n "$others" ] || return 0
  log_error "$1 and $others use the SAME backup folder on the Drive — refusing, or their backups would be mixed and pruned together:"
  log_error "  $(client_cloud_dir "$1")"
  log_error "  Give each its own (backup_folder in $(wpsite_team_file)) or its own project folder in mandos."
  return 1
}

# The state file of an unfinished `wpsite move-backups` for this client; empty when none.
_move_state_dir() { printf '%s/clients/.move-backups/%s' "$(config_base_dir)" "$(_wkey "$1")"; } # client
_move_open_file() { # client
  local f; f="$(_move_state_dir "$1")/open"
  [ -f "$f" ] && printf '%s' "$f"
  return 0
}

# The team's name of a client from the TEAM file (what shared folders are called); a
# private client uses its own name. Non-zero when it is a team client but the team file
# can't be read now — never fall back to a personal name for a shared folder.
_team_name_now() { # client
  local id list n=""
  id="$(client_id "$1")"
  [ -n "$id" ] || { printf '%s' "$1"; return 0; }
  if list="$(_mandos team list --ids 2>/dev/null)"; then
    n="$(printf '%s\n' "$list" | awk -F'\t' -v id="$id" '$1 == id { print $2; exit }')"
  elif [ "$(client_get "$1" origin)" = team ]; then
    n="$(client_team_name "$1")"
    [ -n "$n" ] || return 1
  fi
  printf '%s' "${n:-$1}"
}

# Is <folder> free for <client> inside its 100_Backup? Not when another server in the
# registry uses that name, and not when the folder already holds backups that aren't this
# client's — e.g. the archive of a removed server that had the same name.
_backup_folder_free() { # client folder root
  local f key used id mine="" any=""
  f="$(wpsite_team_file)"; key="$(_wkey "$1")"
  used="$(C="$key" F="$2" yq -r '(.clients // {}) | to_entries | .[] | select(.key != strenv(C) and .value.backup_folder == strenv(F)) | .key' "$f" 2>/dev/null)" || return 1
  [ -z "$used" ] || return 1
  [ -n "$3" ] && [ -d "$3/$2" ] || return 0
  for id in "$3/$2"/*/; do
    id="${id%/}"; id="${id##*/}"
    if [ "$id" = "${WPSITE_WPSTG_SUBDIR:-wp-staging}" ]; then any=1; continue; fi
    _is_backup_id "$id" || continue
    any=1
    if [ -d "$(client_backup_dir "$1")/$id" ]; then mine=1; break; fi
  done
  [ -z "$any" ] || [ -n "$mine" ]
}

# The backup folder a client should have: its team name, or <name>-2, -3 … when taken.
backup_folder_for() { # client
  local name root n i cur; name="$(_team_name_now "$1")" \
    || { log_error "$1: the team file isn't readable — can't tell the team's name for its backup folder (is Google Drive mounted?)"; return 1; }
  _valid_site_name "$name" || { log_error "$1: '$name' can't be a backup folder name"; return 1; }
  root="$(client_cloud_root "$1")"; n="$name"; i=2
  cur="$(client_backup_folder "$1" || true)"     # what it already has is its own
  while [ "$n" != "$cur" ] && ! _backup_folder_free "$1" "$n" "$root"; do
    [ "$i" -le 20 ] || { log_error "$1: no free backup folder name (tried $name … $n)"; return 1; }
    n="$name-$i"; i=$((i + 1))
  done
  [ "$n" = "$name" ] || log_warn "$1: 100_Backup/$name belongs to another server (or its archive) — using 100_Backup/$n"
  printf '%s' "$n"
}

# A backup dir is "complete" (eligible to sync/build) only with all core artifacts.
_is_complete_backup() { # dir
  local d="$1"
  [ -s "$d/db.sql" ] && [ -s "$d/wp-content.tar.gz" ] && [ -s "$d/meta.env" ]
}

# Backup folder identity: YYYYMMDD_HHMMSS, optionally a -permanent suffix.
_is_backup_id()         { [[ "$1" =~ ^[0-9]{8}_[0-9]{6}(-permanent)?$ ]]; }
_is_persistent_backup() { case "$(basename "$1")" in *-permanent) return 0 ;; *) return 1 ;; esac; }

# Map a backup id to its dir, tolerating the -permanent suffix (option A): a bare
# id resolves to <id>-permanent when only the persistent variant exists. Returns
# the canonical path even when missing, so callers can produce their own error.
resolve_backup_dir() { # client id
  local bd id
  bd="$(client_backup_dir "$1")"; id="$2"
  if   [ -d "$bd/$id" ];           then printf '%s/%s' "$bd" "$id"
  elif [ -d "$bd/$id-permanent" ]; then printf '%s/%s-permanent' "$bd" "$id"
  else printf '%s/%s' "$bd" "$id"; fi
}

# Host suffix for DEV SITES (never for client replicas). Default "test"; a dev box sets
# `dev_suffix: dev.test` (or WPSITE_DEV_SUFFIX) so dev sites land on <name>.dev.test and
# a gateway serving *.test can coexist with a dev box serving *.dev.test under one
# dnsmasq, resolved by longest match. NEVER use `.dev` — Google owns it as a real gTLD
# and the whole TLD is HSTS-preloaded, so http:// is force-upgraded to https:// and our
# HTTP-only replicas become unreachable. Run via $() — set -e safe.
config_dev_suffix() {
  local s="${WPSITE_DEV_SUFFIX:-}"
  if [ -z "$s" ] && [ -f "$WPSITE_CONFIG" ]; then
    s="$(_yq '.dev_suffix' 2>/dev/null || true)"
  fi
  [ -n "$s" ] || s="test"
  printf '%s' "${s#.}"
  return 0
}

# The dev box `wpsite push` ships packets to: an ssh target (WPSITE_DEVBOX env, else
# `devbox.host:` in the config) and the base_dir to land them under on that machine
# (`devbox.base_dir:`, default "websites", relative to the remote $HOME unless absolute).
config_devbox_host() {
  local h="${WPSITE_DEVBOX:-}"
  if [ -z "$h" ] && [ -f "$WPSITE_CONFIG" ]; then h="$(_yq '.devbox.host' 2>/dev/null || true)"; fi
  printf '%s' "$h"
  return 0
}
config_devbox_base() {
  local b=""
  [ -f "$WPSITE_CONFIG" ] && b="$(_yq '.devbox.base_dir' 2>/dev/null || true)"
  [ -n "$b" ] || b="websites"
  printf '%s' "$b"
  return 0
}

# Newest COMPLETE backup dir for a site name; empty when there is none. Ranked by the
# id NAME (chronological and machine-robust — the same convention prune uses), not by
# mtime: an rsync'd packet's mtime says when it was copied, not when it was taken. The
# glob is alphabetical, so the last match wins. Completeness is enforced here so a
# half-transferred packet can never be selected. Run via $() — set -e safe.
latest_backup_dir() { # name
  local bd d best=""
  bd="$(client_backup_dir "$1")"
  [ -d "$bd" ] || return 0
  for d in "$bd"/*/; do
    [ -d "$d" ] || continue
    d="${d%/}"
    _is_backup_id "$(basename "$d")" || continue
    _is_complete_backup "$d" || continue
    best="$d"
  done
  [ -n "$best" ] && printf '%s' "$best"
  return 0
}

# Days since a YYYYMMDD date, computed arithmetically (Howard Hinnant's days_from_civil).
# Deliberately avoids `date -d` (GNU) / `date -j` (BSD) — those are the exact BSD-vs-GNU
# split the shims exist for, and there is no need for either when the input is a plain
# civil date. 10# forces base 10 so 08/09 aren't read as invalid octal.
_days_from_civil() { # YYYY MM DD
  local y=$((10#$1)) m=$((10#$2)) d=$((10#$3)) era yoe doy doe
  [ "$m" -le 2 ] && y=$((y - 1))
  if [ "$y" -ge 0 ]; then era=$((y / 400)); else era=$(((y - 399) / 400)); fi
  yoe=$((y - era * 400))
  if [ "$m" -gt 2 ]; then doy=$(((153 * (m - 3) + 2) / 5 + d - 1))
  else doy=$(((153 * (m + 9) + 2) / 5 + d - 1)); fi
  doe=$((yoe * 365 + yoe / 4 - yoe / 100 + doy))
  printf '%s' $((era * 146097 + doe - 719468))
}

# Age in whole days of a backup id (YYYYMMDD_HHMMSS[-permanent]). Empty if unparseable.
# The id IS the capture timestamp, so this needs no filesystem call at all.
_backup_age_days() { # backup_id
  local id="${1%-permanent}" today
  _is_backup_id "$id" || return 0
  today="$(date +%Y%m%d)"
  printf '%s' $(( $(_days_from_civil "${today:0:4}" "${today:4:2}" "${today:6:2}") \
                  - $(_days_from_civil "${id:0:4}" "${id:4:2}" "${id:6:2}") ))
  return 0
}

# Per-dev-site derived paths (local sandboxes live under base_dir/dev/; no backups).
dev_base()       { printf '%s/dev/%s' "$(config_base_dir)" "$1"; }
dev_docker_dir() { printf '%s/docker' "$(dev_base "$1")"; }

# Docker dir for either kind — lifecycle/destroy/status resolve a name to its dir.
target_docker_dir() { # name
  case "$(target_kind "$1")" in
    dev) dev_docker_dir "$1" ;;
    *)   client_docker_dir "$1" ;;
  esac
}

# Ensure the clients/ and dev/ subfolders exist under base_dir. Called when a site
# is created/added; mkdir -p on the full per-site chain also creates them, but this
# guarantees both top-level buckets exist explicitly.
_ensure_base_layout() {
  mkdir -p "$(config_base_dir)/clients" "$(config_base_dir)/dev"
  return 0
}

# Extract the base domain from a URL/hostname and return it with .test suffix.
_local_host_from_url() {
  local url="$1"
  # Strip protocol
  local host="${url#*://}"
  # Strip path/query
  host="${host%%/*}"
  # Strip port if present
  host="${host%%:*}"
  # Strip www.
  host="${host#www.}"

  # Strip common TLD suffixes: .co.uk, .com.au, .or.at, etc.
  case "$host" in
    *.co.*|*.com.*|*.org.*|*.net.*|*.gov.*|*.edu.*)
      local temp="${host%.*}"
      host="${temp%.*}"
      ;;
    *)
      host="${host%.*}"
      ;;
  esac

  printf '%s.test' "$host"
}

# --- a built replica keeps its names ------------------------------------------------------
# Container names and the address are fixed when a replica is BUILT and read back from its
# docker dir afterwards, so a client renamed in mandos (admin renames arrive by themselves)
# keeps a working replica; the next build uses the new name.

# The <name> in wp_<name>_app / wp_<name>_db / project wpsite_<name> / the proxy route file.
# Recorded in the generated compose file itself — so this also covers replicas built before
# this rule existed. Not built → the site's own name.
target_stack() { # site
  local f n=""; f="$(target_docker_dir "$1" 2>/dev/null || true)/docker-compose.yml"
  [ -f "$f" ] && n="$(_compose_stack "$f")"
  printf '%s' "${n:-$1}"
}
_compose_stack() { sed -n 's/^[[:space:]]*container_name:[[:space:]]*wp_\(.*\)_app[[:space:]]*$/\1/p' "$1" | head -n1; } # compose_file

# The stack name for a NEW build: the site's name — unless another built site still runs
# under it (built as "a", renamed since; now this client is called "a"). Taking it would
# tear down that site's containers and database, so a piece of the id is added.
new_stack() { # site
  local root f own id; root="$(config_base_dir)"
  own="$(cd "$(target_docker_dir "$1")" 2>/dev/null && pwd -P || true)"
  for f in "$root"/clients/.ids/*/docker/docker-compose.yml "$root"/clients/*/docker/docker-compose.yml "$root"/dev/*/docker/docker-compose.yml; do
    [ -f "$f" ] && [ "$(_compose_stack "$f")" = "$1" ] || continue
    [ "$(cd "$(dirname "$f")" && pwd -P)" != "$own" ] || continue
    id="$(client_id "$1")"
    printf '%s-%s' "$1" "${id:+${id:0:8}}"
    [ -n "$id" ] || printf 'new'
    return 0
  done
  printf '%s' "$1"
}

# The address a build gives a client's replica: clients.<c>.local_host, else
# <team name>.test — so two servers of one customer run side by side, and the address is
# the same on every Mac.
client_build_host() { # client
  local override; override="$(wclient_get "$1" local_host)"
  if [ -n "$override" ]; then printf '%s' "$override"; else printf '%s.test' "$(client_shared_name "$1")"; fi
}

# The address of a client's replica as it is NOW: what its last build recorded. A replica
# built before addresses were recorded keeps the one it got then (override, else derived
# from the newest backup's domain); not built → what a build would use.
WPSITE_HOST_FILE=".wpsite-host"
client_local_host() { # client
  local dir h; dir="$(client_docker_dir "$1")"
  if [ -s "$dir/$WPSITE_HOST_FILE" ]; then head -n1 "$dir/$WPSITE_HOST_FILE" | tr -d '[:space:]'; return 0; fi
  if [ -f "$dir/docker-compose.yml" ] && [ -z "$(wclient_get "$1" local_host)" ]; then
    h="$(_legacy_local_host "$1")"
    [ -z "$h" ] || { printf '%s' "$h"; return 0; }
  fi
  client_build_host "$1"
}

# The pre-recording rule: the newest backup's SOURCE_HOME with its TLD swapped for .test.
_legacy_local_host() { # client
  local d home; d="$(client_backup_dir "$1")"
  [ -d "$d" ] || return 0
  # shellcheck disable=SC2012
  d="$(ls -td "$d"/*/ 2>/dev/null | head -1)"
  [ -f "${d%/}/meta.env" ] || return 0
  home="$(grep -m1 "^SOURCE_HOME=" "${d%/}/meta.env" 2>/dev/null | cut -d= -f2- || true)"
  [ -z "$home" ] || _local_host_from_url "$home"
  return 0
}

# Local hostname for either kind of site. Dev sites store their host explicitly
# (default <name>.test); clients derive it from the backup (client_local_host).
target_local_host() { # name
  if config_has_dev "$1"; then
    local h; h="$(dev_get "$1" host)"
    [ -n "$h" ] && { printf '%s' "$h"; return; }
    printf '%s.%s' "$1" "$(config_dev_suffix)"
  else
    client_local_host "$1"
  fi
}

# ---------------------------------------------------------------------------
# WP-CLI output hygiene
# ---------------------------------------------------------------------------
# A noisy plugin makes WP-CLI print PHP diagnostics on STDOUT, in the middle of data —
# weinwege: `multiple-domain-mapping-on-single-site` prints "Warning: Undefined array key
# "HTTP_HOST"" (after an empty line) before every CSV header and URL list, so the
# screenshot run got a page called "Warning:" and every CSV its header on line 3. A PHP
# setting can't prevent it (WordPress/WP-CLI switch display_errors back at runtime), so
# both WP-CLI runners (_upgrade_wp, _prod_wp) pass their output through this filter:
# diagnostics — plus the empty line WP-CLI prints before them and a fatal's stack trace —
# move to STDERR. Data captures (2>/dev/null) get clean data; logs (>>log 2>&1) keep the
# lines; the fatal classification (_run_to merges stderr) still sees "Fatal error".
_wp_diag_to_stderr() {
  awk '
    function diag(l) { return l ~ /^(<br \/>)?[[:space:]]*(<b>)?(PHP )?(Warning|Notice|Deprecated|Strict Standards|Fatal error|Parse error|Recoverable fatal error|Catchable fatal error)(<\/b>)?:/ }
    hasheld { if (diag($0)) print held > "/dev/stderr"; else print held; hasheld = 0 }
    diag($0) { print > "/dev/stderr"; trace = ($0 ~ /[Ff]atal error/); next }
    trace && /^(PHP )?(Stack trace:|#[0-9]+ |  thrown in )/ { print > "/dev/stderr"; next }
    { trace = 0 }
    /^[[:space:]]*$/ { held = $0; hasheld = 1; next }   # held: goes wherever the NEXT line goes
    { print }
    END { if (hasheld) print held }
  '
}

# Run a WP-CLI invocation through _wp_diag_to_stderr, keeping its exit status. The status
# travels through a file (a DEBUG trap — bats has one — clobbers PIPESTATUS).
_wp_filtered() { # cmd...
  local rcf rc; rcf="$(mktemp)"
  { local r=0; "$@" || r=$?; echo "$r" > "$rcf"; } | _wp_diag_to_stderr
  rc="$(cat "$rcf" 2>/dev/null || echo 1)"; rm -f "$rcf"
  return "$rc"
}

# ---------------------------------------------------------------------------
# SSH with connection multiplexing (one auth, reused across calls)
# ---------------------------------------------------------------------------

# Kept under /tmp (not $TMPDIR) because the ControlPath socket has a hard 104-byte
# limit on macOS, and $TMPDIR (/var/folders/...) is too long once the %C hash is added.
WPSITE_SSH_CONTROL_DIR="/tmp/wpsite-ssh.$$"

ssh_setup_mux() {
  mkdir -p "$WPSITE_SSH_CONTROL_DIR"
  chmod 700 "$WPSITE_SSH_CONTROL_DIR"
}

# wpsite_ssh <ssh_target> [ssh args...] — every production SSH call goes through here.
# A non-default port (mandos `port`, selected by _ssh_use_client) becomes -p; the mux
# ControlPath's %C hash includes the port, so connections never get mixed up.
wpsite_ssh() {
  local target="$1"; shift
  local port_opt=()
  [ -n "${_WPSITE_SSH_PORT:-}" ] && [ "$_WPSITE_SSH_PORT" != 22 ] && port_opt=(-p "$_WPSITE_SSH_PORT")
  # ServerAlive: some hosts/firewalls cut an SSH connection after ~5 min WITHOUT
  # traffic (ksk/Mittwald: measured, idle session dropped at 300 s, rc 255). backup's
  # remote `tar -czf` of a 10 GB wp-content prints nothing for longer than that, so the
  # session died silently mid-archive. A keepalive every 30 s keeps it up; 6 misses
  # (3 min) still detects a genuinely dead link. Set on the mux master, so it also
  # covers every call multiplexed over it.
  ssh -o ControlMaster=auto \
      -o ControlPath="$WPSITE_SSH_CONTROL_DIR/%C" \
      -o ControlPersist=120 \
      -o ServerAliveInterval=30 \
      -o ServerAliveCountMax=6 \
      ${port_opt[@]+"${port_opt[@]}"} \
      "$target" "$@"
}

# ---------------------------------------------------------------------------
# Docker
# ---------------------------------------------------------------------------

# Gracefully tear down a client's compose project: stop+remove containers, the
# network, named volumes (-v) and any orphans. Must pass -p <project> — the
# containers are created with it, and without it Compose guesses the project from
# the directory name and tears down nothing. Works with or without the dir/file.
_compose_down() { # project docker_dir
  local project="$1" dir="$2"
  # The shared Adminer container attaches to a site's project network on demand
  # (wpsite db); detach it first so `compose down` can actually remove that
  # network instead of leaving it dangling. Best-effort, harmless when absent.
  if [ -n "${WPSITE_ADMINER_CONTAINER:-}" ]; then
    docker network disconnect -f "${project}_default" "$WPSITE_ADMINER_CONTAINER" >/dev/null 2>&1 || true
  fi
  if [ -f "$dir/docker-compose.yml" ]; then
    ( cd "$dir" && docker compose -p "$project" down -v --remove-orphans >/dev/null 2>&1 || true )
  else
    docker compose -p "$project" down -v --remove-orphans >/dev/null 2>&1 || true
  fi
}

# Was <container> created from exactly <image> (the reference string, e.g. traefik:v3.7.8)?
# The shared proxy/Mailpit use pinned tags; a container from an older tag gets replaced.
_container_on_image() { # container image
  [ "$(docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null)" = "$2" ]
}

# Docker's own address pools: every compose project gets a subnet from a small fixed
# list (Docker Desktop and docker-ce defaults: 172.17–31.x as /16 + 192.168.x as /20,
# ~30 networks in all). When it is used up, `compose up` dies with "all predefined
# address pools have been fully subnetted". `wpsite stop` releases a site's network
# (cmd_lifecycle.sh), so only running sites count — these helpers explain the error
# when it happens anyway (wpsite doctor, a failed `up`).
WPSITE_NET_POOL_APPROX=30

# User-defined bridge networks as "name<TAB>running containers", one per line (Docker's
# default "bridge" excluded — it doesn't use the pool). Empty when Docker is down.
_docker_networks() {
  local ids
  ids="$(docker network ls -q --filter driver=bridge 2>/dev/null || true)"
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086  # word-splitting the id list is intended
  docker network inspect $ids --format '{{.Name}}{{"\t"}}{{len .Containers}}' 2>/dev/null \
    | grep -v "^bridge$(printf '\t')" || true
}

# After a failed `compose up`: if the pool is (nearly) used up, say so and how to fix it.
_network_pool_hint() {
  local nets n idle
  nets="$(_docker_networks)"
  n="$(printf '%s\n' "$nets" | grep -c . || true)"
  [ "${n:-0}" -ge $((WPSITE_NET_POOL_APPROX - 5)) ] || return 0
  idle="$(printf '%s\n' "$nets" | grep -cE "^wpsite_.+_default$(printf '\t')0$" || true)"
  log_warn "Docker has $n networks; its address pools hold about $WPSITE_NET_POOL_APPROX. That is the likely cause."
  [ "${idle:-0}" -gt 0 ] && log_warn "  $idle belong to sites that aren't running. Release them: wpsite stop --all"
  log_warn "  Details: wpsite doctor"
  return 0
}

# `docker compose up -d` for a site; on failure explain a full address pool and die.
_compose_up() { # project site
  docker compose -p "$1" up -d && return 0
  _network_pool_hint
  die "Could not start the containers for '$2' (see above)."
}

ssh_close_mux() {
  [ -d "$WPSITE_SSH_CONTROL_DIR" ] || return 0
  local sock
  for sock in "$WPSITE_SSH_CONTROL_DIR"/*; do
    [ -S "$sock" ] || continue
    ssh -o ControlPath="$sock" -O exit _ 2>/dev/null || true
  done
  rm -rf "$WPSITE_SSH_CONTROL_DIR"
}

# --- Remote WP-CLI resolution (host wp → host phar via CLI PHP → bundled phar) ----------
# Which wp-cli runs on a production server is DETECTED once per command
# (_remote_wp_prepare, after ssh_setup_mux) and then used by every caller through
# _remote_wp_cmd: _prod_wp, `test`, the backup payload (WPSITE_WP_PHP/WPSITE_WP_PHAR), the
# redirect/maintenance/WP Staging paths. No registry key. Three options, in order:
#
#  host     — the host's `wp`, run AS-IS. Managed hosts know best: Mittwald's wrapper picks
#             the site's PHP, Strato's /bin/wp is a phar whose shebang names the right CLI
#             PHP (/opt/RZphp84/bin/php-cli). It is never wrapped in `php …`: on Strato the
#             shell's `php` is the CGI build (`php -v` says cgi-fcgi), so the old
#             `php -d … $(which wp)` printed HTTP headers + "404" — and the box has no
#             `which` either, so the path was lost before that (client hoerrgmbh).
#             No memory/time overrides needed: CLI PHP has max_execution_time=0, and
#             WP-CLI lifts memory_limit to -1 once WordPress boots (measured on hoerrgmbh).
#             WP_CLI_PHP_ARGS does NOT help here — it only applies when wp-cli relaunches
#             itself, not to a directly executed phar (measured).
#  host-php — the host's wp is a phar that can't run by itself (no exec bit, a shebang
#             pointing at a CGI php): run THAT file with a CLI PHP we found.
#  bundled  — the host's wp is unusable altogether (checkdomain/Plesk, client gerfin:
#             WP-Toolkit's wrapper require_once's a file the chrooted shell can't see;
#             Mittwald's old `php_cli wp-cli.phar $@` wrapper that re-splits arguments —
#             ksk, maute-areal): upload wpsite's OWN wp-cli.phar (<base_dir>/.cache) to
#             a writable folder (_remote_phar_dir) and run it with a CLI PHP we found.
#
# "Runs" means `core version` works AND arguments arrive intact (_remote_wp_args_ok: a
# spaced argument through `eval --skip-wordpress`, no WordPress loaded). A splitting
# wrapper counts as unusable: apply used to report "WP-CLI can't boot WordPress" on a
# healthy site while `wpsite test` said READY.
#
# A "CLI PHP" is found by _remote_php_probe: candidates whose `-v` says "(cli)" — the
# CGI/FPM builds hosts put on PATH as `php` can't run wp-cli. See there for the list.
_WPSITE_WP_MODE=host                        # host | host-php | bundled
_WPSITE_REMOTE_PHAR=""                      # absolute REMOTE path of the phar (host-php/bundled)
_WPSITE_REMOTE_PHP=""                       # absolute REMOTE path of the CLI PHP (host-php/bundled)
_WPSITE_REMOTE_PHP_VERSION=""               # its version, for messages
_WPSITE_WP_BUNDLED=0                        # 1 = mode bundled (kept for callers/tests)
_WPSITE_WP_PREPARED=""                      # client already probed in this process
# Hoster-specific CLI PHP locations (globs, expanded on the server). Strato, Plesk,
# CloudLinux (alt-php), cPanel (ea-php), self-built, Debian/Ubuntu versioned binaries.
WPSITE_REMOTE_PHP_GLOBS="${WPSITE_REMOTE_PHP_GLOBS:-/opt/RZphp*/bin/php-cli /opt/plesk/php/*/bin/php /opt/alt/php*/usr/bin/php /opt/cpanel/ea-php*/root/usr/bin/php /usr/local/php*/bin/php /usr/local/bin/php[0-9]* /usr/bin/php[0-9]*}"

# Is <path> safe to embed in a remote command line inside single/double quotes?
_remote_path_ok() { case "$1" in /*) case "$1" in *[!A-Za-z0-9._/@+-]*) return 1 ;; esac; return 0 ;; esac; return 1; }

# The first writable folder on the server for the bundled phar, printed as an absolute
# path. Candidates: $HOME/.wpsite → <remote_tmp>/.wpsite (when set and not /tmp) →
# ${TMPDIR:-/tmp}/wpsite-<uid>. A folder must be ours, not a symlink, and is made 0700
# (in a shared /tmp nobody else may swap the phar we then run on production). The uid
# comes from bash's $UID: Mittwald's chroot has no `id` binary. The folder also gets an
# .htaccess that denies web access: on Strato $HOME IS the webspace root (…/htdocs).
_remote_phar_dir() { # ssh_target client
  local extra out
  extra="$(wclient_get "$2" remote_tmp 2>/dev/null || true)"
  # shellcheck disable=SC2088  # ~ is a literal pattern; it is resolved on the SERVER
  case "$extra" in "~"|"~/"*) _remote_path_ok "/${extra#\~}" || extra="" ;; *) _remote_path_ok "$extra" || extra="" ;; esac
  # shellcheck disable=SC2016  # expanded on the SERVER
  out="$(wpsite_ssh "$1" 'WPSITE_PHAR_DIR=1; b='"'$extra'"'
case "$b" in "~"|"~/"*) b="$HOME${b#\~}" ;; esac
if [ -n "$b" ] && [ "$b" != /tmp ] && [ "$b" != /tmp/ ]; then b="${b%/}/.wpsite"; else b=""; fi
u="${UID:-$(id -u 2>/dev/null)}"; [ -n "$u" ] || u="${USER:-x}"
for d in "$HOME/.wpsite" "$b" "${TMPDIR:-/tmp}/wpsite-$u"; do
  [ -n "$d" ] || continue
  [ -L "$d" ] && continue
  [ -d "$d" ] || mkdir -p "$d" 2>/dev/null || continue
  [ -O "$d" ] && chmod 700 "$d" 2>/dev/null && [ -w "$d" ] || continue
  [ -e "$d/.htaccess" ] || printf "%s\n" "<IfModule mod_authz_core.c>" "Require all denied" "</IfModule>" "<IfModule !mod_authz_core.c>" "Deny from all" "</IfModule>" > "$d/.htaccess" 2>/dev/null || :
  echo "WPSITE_DIR $d"; exit 0
done
exit 1' </dev/null 2>/dev/null | tr -d '\r' | sed -n 's/^WPSITE_DIR //p' | head -n1 || true)"
  _remote_path_ok "$out" || return 1
  printf '%s' "$out"
}

# The PHP series (X.Y) the client's newest backup recorded, or empty. Prefers a CLI PHP of
# the same series, so plugins run on the PHP they were last seen on.
_client_php_series() { # client
  local d v
  d="$(latest_backup_dir "$1" 2>/dev/null || true)"
  [ -n "$d" ] || return 0
  v="$(grep -m1 '^PHP_VERSION=' "$d/meta.env" 2>/dev/null | cut -d= -f2- | tr -d '\r' || true)"
  case "$v" in [0-9]*.[0-9]*) printf '%s' "$v" | cut -d. -f1-2 ;; esac
  return 0
}

# One read-only SSH call that reports the host's wp and every CLI PHP on the server:
#   HOSTWP <phar|shell> <path>   (the host's `wp`, via `command -v` — `which` is missing
#                                 on Strato and in Mittwald's chroot)
#   PHP <group> <path> <version> (group 0: the wp shebang's interpreter, php-cli, php,
#                                 php<X.Y>/php<XY>; group 1: WPSITE_REMOTE_PHP_GLOBS)
# Only binaries whose `-v` says "(cli)" are reported — CGI/FPM builds can't run wp-cli.
# Only plain PHP NAMES are ever executed (php, php-cli, php84, php8.4): a Plesk/CloudLinux
# /usr/local/bin also holds php83dbg (phpdbg — waits for input, hung the probe on gerfin),
# php74ize, php80-config, php83-cgi. Each `-v` is capped at 5 s where `timeout` exists.
_remote_php_probe() { # ssh_target [series X.Y]
  local series="$2" globs="$WPSITE_REMOTE_PHP_GLOBS" s1="" s2=""
  case "$series" in [0-9].[0-9]|[0-9].[0-9][0-9]) s1="php$series"; s2="php${series%%.*}${series#*.}" ;; esac
  case "$globs" in *[!A-Za-z0-9._/*\[\]\ -]*) globs="" ;; esac
  # shellcheck disable=SC2016  # expanded on the SERVER
  wpsite_ssh "$1" 'WPSITE_PHP_PROBE=1
T=""; command -v timeout >/dev/null 2>&1 && T="timeout 5"
chk() { [ -n "$2" ] && [ -f "$2" ] && [ -x "$2" ] || return 0
  case "${2##*/}" in php|php-cli|php[0-9]|php[0-9][0-9]|php[0-9].[0-9]|php[0-9].[0-9][0-9]) ;; *) return 0 ;; esac
  l="$($T "$2" -v </dev/null 2>/dev/null | head -n1)"
  case "$l" in "PHP "*"(cli)"*) set -- "$1" "$2" $l; echo "PHP $1 $2 $4" ;; esac; }
h="$(command -v wp 2>/dev/null)"
if [ -n "$h" ] && [ -f "$h" ]; then
  s="$(head -n1 "$h" 2>/dev/null)"
  if printf "%s\n" "$s" | grep -qE "^#!.*(/|env )(ba|da|k|z)?sh( |$)"; then echo "HOSTWP shell $h"; else echo "HOSTWP phar $h"; fi
  case "$s" in "#!"*) set -- ${s#??}
    if [ "${1##*/}" = env ]; then shift; [ "$1" = -S ] && shift; i="$(command -v "$1" 2>/dev/null)"; else i="$1"; fi
    chk 0 "$i" ;; esac
fi
for n in php-cli php '"$s1 $s2"'; do chk 0 "$(command -v "$n" 2>/dev/null)"; done
for p in '"$globs"'; do chk 1 "$p"; done
exit 0' </dev/null 2>/dev/null | tr -d '\r' | grep -E '^(HOSTWP|PHP) ' || true
}

# Pick the CLI PHP from _remote_php_probe's output, printed as "<path> <version>": the
# first of the wanted series, else the first group-0 one (the host's own choice), else the
# newest of the hoster locations. Duplicates (symlinks) don't matter — first wins.
_remote_php_pick() { # probe_output [series X.Y]
  printf '%s\n' "$1" | awk -v want="$2" '
    $1 != "PHP" { next }
    !pathok($3) { next }
    { n++; g[n] = $2; p[n] = $3; v[n] = $4 }
    function pathok(s) { return s ~ /^\/[A-Za-z0-9._\/@+-]+$/ }
    function newer(a, b,   x, y, i, k) {   # a > b, numeric per dotted part
      split(a, x, "."); split(b, y, ".")
      for (i = 1; i <= 3; i++) { if (x[i] + 0 != y[i] + 0) return x[i] + 0 > y[i] + 0 }
      return 0 }
    END {
      if (want != "") for (i = 1; i <= n; i++) if (index(v[i] ".", want ".") == 1) { print p[i], v[i]; exit }
      for (i = 1; i <= n; i++) if (g[i] == 0) { print p[i], v[i]; exit }
      b = 0; for (i = 1; i <= n; i++) if (!b || newer(v[i], v[b])) b = i
      if (b) print p[b], v[b]
    }'
  return 0
}

# Does the current selection (_remote_wp_cmd) run on the server — `core version` AND
# arguments intact? Sets the mode first; resets to host on failure.
_remote_wp_try() { # ssh_target wp_root mode phar
  _WPSITE_WP_MODE="$3"; _WPSITE_REMOTE_PHAR="$4"
  _WPSITE_WP_BUNDLED=0; [ "$3" = bundled ] && _WPSITE_WP_BUNDLED=1
  if wpsite_ssh "$1" "cd '$2' && $(_remote_wp_cmd) core version --allow-root >/dev/null 2>&1" </dev/null \
     && _remote_wp_args_ok "$1" "$2" "$(_remote_wp_cmd)"; then
    return 0
  fi
  _WPSITE_WP_MODE=host; _WPSITE_WP_BUNDLED=0; _WPSITE_REMOTE_PHAR=""
  return 1
}

# Decide which wp-cli runs on <client>'s server (see the block comment above). Call once
# per command AFTER ssh_setup_mux (repeat calls for the same client are free). Never
# fails: if nothing works it stays on the host's wp so the caller surfaces the real error.
_remote_wp_prepare() { # client
  local client="$1" t root series probe pick host_wp cache want have_sum dir phar
  [ "$_WPSITE_WP_PREPARED" = "$client" ] && return 0
  _WPSITE_WP_PREPARED="$client"
  _WPSITE_WP_MODE=host; _WPSITE_WP_BUNDLED=0
  _WPSITE_REMOTE_PHAR=""; _WPSITE_REMOTE_PHP=""; _WPSITE_REMOTE_PHP_VERSION=""
  t="$(client_get "$client" ssh)"; root="$(client_get "$client" wp_root)"
  if wpsite_ssh "$t" "cd '$root' && wp core version --allow-root >/dev/null 2>&1" </dev/null; then
    _remote_wp_args_ok "$t" "$root" wp && return 0
    log_warn "$client: the host's wp-cli splits arguments at spaces (a wrapper with an unquoted \$@) — wp eval / db query would fail; looking for another way to run wp-cli"
  else
    log_warn "$client: the host's wp-cli does not boot the site from this SSH login — looking for another way to run wp-cli"
  fi

  series="$(_client_php_series "$client")"
  probe="$(_remote_php_probe "$t" "$series")"
  pick="$(_remote_php_pick "$probe" "$series")"
  if [ -z "$pick" ]; then
    log_warn "  no command-line PHP on the server (only CGI/FPM builds, or none) — keeping the host's wp"
    log_warn "  if the host has one somewhere unusual, add its path to WPSITE_REMOTE_PHP_GLOBS"
    return 0
  fi
  _WPSITE_REMOTE_PHP="${pick%% *}"; _WPSITE_REMOTE_PHP_VERSION="${pick#* }"
  log_info "  command-line PHP: $_WPSITE_REMOTE_PHP ($_WPSITE_REMOTE_PHP_VERSION)"

  # host-php: the host's own wp phar, run with that PHP.
  host_wp="$(printf '%s\n' "$probe" | sed -n 's/^HOSTWP phar //p' | head -n1)"
  if _remote_path_ok "$host_wp" && _remote_wp_try "$t" "$root" host-php "$host_wp"; then
    log_warn "  using the host's wp-cli ($host_wp) via $_WPSITE_REMOTE_PHP for $client"
    return 0
  fi

  # bundled: upload wpsite's own phar.
  _wp_cli_cache_warm || { log_warn "  no local wp-cli.phar to upload (run: wpsite prefetch)"; return 0; }
  cache="$(_wp_cli_cache)"
  dir="$(_remote_phar_dir "$t" "$client" || true)"
  if [ -z "$dir" ]; then
    log_warn "  no writable folder on the server for wp-cli.phar (tried \$HOME/.wpsite, remote_tmp, /tmp)"
    log_warn "  set clients.$client.remote_tmp in wpsite's registry to a writable folder above the docroot"
    return 0
  fi
  phar="$dir/wp-cli.phar"
  want="$(cksum < "$cache" | awk '{print $1 "-" $2}')"
  have_sum="$(wpsite_ssh "$t" "cksum 2>/dev/null < '$phar'" </dev/null \
    | awk '{print $1 "-" $2}' || true)"
  if [ "$want" != "$have_sum" ]; then
    log_info "  uploading wp-cli.phar to $phar ..."
    wpsite_ssh "$t" "cat > '$phar.tmp' && mv -f '$phar.tmp' '$phar'" < "$cache" \
      || { log_warn "  could not upload wp-cli.phar to $dir"; return 0; }
  fi
  if _remote_wp_try "$t" "$root" bundled "$phar"; then
    log_warn "  using bundled wp-cli ($phar) via $_WPSITE_REMOTE_PHP for $client"
  else
    log_warn "  the bundled wp-cli does not boot the site either — keeping the host's wp"
  fi
  return 0
}

# Does <wp_cmd> on the server receive an argument containing spaces as ONE argument?
# `eval --skip-wordpress` loads no WordPress (no DB, no plugins), so it is a pure
# argument-passing probe, safe on production. The marker is concatenated in PHP, so an
# echo of the command line itself (a stub, an error message) can never match it.
_remote_wp_args_ok() { # ssh_target wp_root wp_cmd
  wpsite_ssh "$1" "cd '$2' && $3 eval --skip-wordpress 'echo \"WPSITE ARGS\" . \" OK\";' --allow-root 2>/dev/null" </dev/null \
    | tr -d '\r' | grep -qx 'WPSITE ARGS OK'
}

# The remote command that invokes wp-cli, as a string for a remote shell: plain `wp`
# (host mode), else "<cli php> -d … <phar>". The ONLY place that wraps wp-cli in PHP.
_remote_wp_cmd() {
  if [ "${_WPSITE_WP_MODE:-host}" != host ] && [ -n "$_WPSITE_REMOTE_PHAR" ]; then
    printf '"%s" -d memory_limit=512M -d max_execution_time=300 "%s"' "${_WPSITE_REMOTE_PHP:-php}" "$_WPSITE_REMOTE_PHAR"
  else
    printf 'wp'
  fi
  return 0
}

# One line for humans: which wp-cli the server runs.
_remote_wp_desc() {
  case "${_WPSITE_WP_MODE:-host}" in
    host-php) printf "the host's wp-cli %s via %s (PHP %s)" "$_WPSITE_REMOTE_PHAR" "$_WPSITE_REMOTE_PHP" "$_WPSITE_REMOTE_PHP_VERSION" ;;
    bundled)  printf "wpsite's bundled wp-cli %s via %s (PHP %s) — the host's wp is unusable" "$_WPSITE_REMOTE_PHAR" "$_WPSITE_REMOTE_PHP" "$_WPSITE_REMOTE_PHP_VERSION" ;;
    *)        printf "the host's wp" ;;
  esac
  return 0
}
