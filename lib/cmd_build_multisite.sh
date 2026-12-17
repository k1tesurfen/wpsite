# shellcheck shell=bash
# Multisite (subdomain + domain-mapped) replica support for `build`. Gated behind
# MULTISITE=1 in the backup's meta.env; the single-site path is untouched.
#
# Mapping rule: read every network domain from sites.csv and put it under the replica's own
# host (shop.example.com -> shop.ksk-2026.test), so two replicas of the same network — a
# clone, or a customer's second server — never share an address. All resolve via dnsmasq
# *.test. (Replicas built before this swapped only the TLD; they keep that until rebuilt.)

# Swap the TLD of a domain to .test.
_swap_tld() { printf '%s.test' "${1%.*}"; }

# Map a production network domain to its local .test host.
#   ns empty → swap only the TLD (shop.example.com → shop.example.test).
#   ns with a dot (build) → a full host: the replica's address, e.g. ksk-2026.test — a
#                      client's replica is always bare .test, never the dev suffix.
#   ns without (clone) → the dev site's name; the dev suffix (default test) is added.
#   Every host goes under that base, here <ns>.test:
#       main domain            → <ns>.test            (matches the dev site's config host)
#       <label>.<main>         → <label>.<ns>.test    (subdomain subsites)
#       unrelated mapped domain→ <dom-dots-as-hyphens>.<ns>.test  (collision-free fallback)
_ms_local_host() { # prod_domain main_prod_domain ns
  local d="$1" main="$2" ns="$3" sfx
  if [ -z "$ns" ]; then _swap_tld "$d"; return; fi
  case "$ns" in
    *.*) sfx="${ns#*.}"; ns="${ns%%.*}" ;;
    *)   sfx="$(config_dev_suffix)" ;;
  esac
  if [ "$d" = "$main" ]; then
    printf '%s.%s' "$ns" "$sfx"
  elif [ "$d" != "${d%".$main"}" ]; then          # d ends with ".$main" → subdomain subsite
    printf '%s.%s.%s' "${d%".$main"}" "$ns" "$sfx"
  else                                            # mapped domain on an unrelated host
    printf '%s.%s.%s' "$(printf '%s' "$d" | tr '.' '-')" "$ns" "$sfx"
  fi
}

# Main (blog 1) production domain from sites.csv (first data row).
_ms_main_domain() { tail -n +2 "$1" 2>/dev/null | head -1 | cut -d, -f2; }

# "prod_domain local_domain" for every site in sites.csv (one per line). With a
# devname (clone) the local hosts are namespaced under <devname>.test; without one
# (build) the TLD is simply swapped to .test.
_ms_pairs() { # sites.csv [devname]
  local csv="$1" ns="${2:-}" main d
  main="$(_ms_main_domain "$csv")"
  tail -n +2 "$csv" 2>/dev/null | cut -d, -f2 | while IFS= read -r d; do
    [ -n "$d" ] && printf '%s %s\n' "$d" "$(_ms_local_host "$d" "$main" "$ns")"
  done
}

# The multisite wp-config defines (unindented). DOMAIN_CURRENT_SITE = main local host.
# COOKIE_DOMAIN = the requested host: on a SUBDOMAIN_INSTALL WordPress otherwise sets
# it to ".<main domain>", so a subsite on its OWN mapped domain (schatz: 3 of 6) gets a
# cookie for a foreign domain, the browser drops it, and wp-login dies "Cookies sind
# gesperrt…" — frontend fine, backend unreachable. Production gets away with it via its
# own wp-config/SSO plugin, which a replica doesn't carry. Host-only per site is right
# locally (log in per site). isset() because WP-CLI has no HTTP_HOST. `$$` is Compose's
# escape for a literal `$` — a bare `$_SERVER` would be interpolated away to nothing.
_ms_config_extra() { # main_local_domain subdomain_install(0/1)
  local sub=false; [ "$2" = "1" ] && sub=true
  cat <<EOF
define('WP_ALLOW_MULTISITE', true);
define('MULTISITE', true);
define('SUBDOMAIN_INSTALL', $sub);
define('DOMAIN_CURRENT_SITE', '$1');
define('PATH_CURRENT_SITE', '/');
define('SITE_ID_CURRENT_SITE', 1);
define('BLOG_ID_CURRENT_SITE', 1);
define('COOKIE_DOMAIN', isset(\$\$_SERVER['HTTP_HOST']) ? \$\$_SERVER['HTTP_HOST'] : '');
EOF
}

# Fix the network's domains with RAW SQL (no WP bootstrap needed) so wp-cli can then
# load the network — breaks the bootstrap chicken-and-egg. <prefix>site forced to the
# main local domain; each <prefix>blogs row to its swapped domain. The prefix must
# match the imported DB (hosts often customize it, e.g. hfm3_) — defaults to wp_.
_ms_fix_domains() { # db_container main_local sites.csv [ns] [table_prefix]
  local db="$1" main_local="$2" csv="$3" ns="${4:-}" prefix="${5:-wp_}"
  local main_prod; main_prod="$(_ms_main_domain "$csv")"
  local sql="UPDATE ${prefix}site SET domain='$main_local';" blog_id domain rest local_d
  while IFS=, read -r blog_id domain rest; do
    case "$blog_id" in ''|blog_id) continue ;; esac
    [ -n "$domain" ] || continue
    local_d="$(_ms_local_host "$domain" "$main_prod" "$ns")"
    sql="$sql UPDATE ${prefix}blogs SET domain='$local_d' WHERE blog_id=$blog_id;"
  done < "$csv"
  docker exec -i "$db" mariadb -h127.0.0.1 -uwordpress -pwordpress wordpress -e "$sql"
}

# Per-domain content rewrite across the network — each prod domain → its local .test.
# Covers http/https × plain/escaped × protocol-relative (same matrix as single-site).
_ms_rewrite_content() { # app_container sites.csv [ns]
  local app="$1" csv="$2" ns="${3:-}"
  local wp=(docker exec "$app" wp --allow-root --path=/var/www/html --skip-plugins --skip-themes)
  local f=(--all-tables --skip-columns=guid)
  local prod local_d
  while read -r prod local_d; do
    [ -n "$prod" ] || continue
    "${wp[@]}" search-replace "https://$prod"      "http://$local_d"      "${f[@]}" || true
    "${wp[@]}" search-replace "http://$prod"       "http://$local_d"      "${f[@]}" || true
    "${wp[@]}" search-replace "https:\\/\\/$prod"  "http:\\/\\/$local_d"  "${f[@]}" || true
    "${wp[@]}" search-replace "http:\\/\\/$prod"   "http:\\/\\/$local_d"  "${f[@]}" || true
    "${wp[@]}" search-replace "//$prod"            "//$local_d"           "${f[@]}" || true
  done < <(_ms_pairs "$csv" "$ns")
}

# Proxy route listing every local domain: Host(`a`) || Host(`b`) || …
_ms_write_route() { # stack sites.csv [ns]
  local stack="$1" csv="$2" ns="${3:-}" dyn rule="" prod local_d
  dyn="$(_proxy_dynamic_dir)"; mkdir -p "$dyn"
  while read -r prod local_d; do
    [ -n "$local_d" ] || continue
    rule="${rule:+$rule || }Host(\`$local_d\`)"
  done < <(_ms_pairs "$csv" "$ns")
  cat > "$dyn/$stack.yml" <<EOF
http:
  routers:
    $stack:
      rule: "$rule"
      entryPoints: [web]
      service: $stack
  services:
    $stack:
      loadBalancer:
        servers:
          - url: "http://wp_${stack}_app:80"
EOF
}

# Add the known admin to EVERY blog as administrator, so the admin-bar "My Sites"
# menu lists all subsites (super-admin grants caps but not blog membership — without
# this the replica admin only sees the main site, unlike the production admin).
_ms_join_all_sites() { # app_container known_user sites.csv
  local app="$1" user="$2" csv="$3" ids
  ids="$(tail -n +2 "$csv" 2>/dev/null | cut -d, -f1 | grep -E '^[0-9]+$' | paste -sd, -)"
  [ -n "$ids" ] || return 0
  docker exec "$app" wp --allow-root --path=/var/www/html --skip-plugins --skip-themes \
    eval "\$u=get_user_by('login','$user'); if(\$u){ foreach([$ids] as \$bid){ add_user_to_blog(\$bid,\$u->ID,'administrator'); } }" \
    >/dev/null 2>&1 || true
}

# Ensure every local domain resolves (dnsmasq *.test covers all; else /etc/hosts each).
_ms_ensure_dns() { # sites.csv [ns]
  local prod local_d
  while read -r prod local_d; do
    [ -n "$local_d" ] && _ensure_local_dns "$local_d"
  done < <(_ms_pairs "$1" "${2:-}")
  return 0
}
