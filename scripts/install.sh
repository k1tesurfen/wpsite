#!/bin/bash
# wpsite installer — run in Terminal:
#
#   curl -fsSL https://github.com/k1tesurfen/wpsite/releases/latest/download/install.sh | bash
#
# Installs EVERYTHING a machine needs, all through Homebrew (missing Homebrew → a hint how
# to install it, nothing else happens):
#   1. mandos (the keyholder wpsite needs) — via its own one-line installer.
#   2. Command-line tools (Homebrew formulae) — see FORMULAE.
#   3. Apps (Homebrew casks) — see CASKS; skipped when the app is already installed by
#      hand (brew would refuse to overwrite it).
#   4. The newest wpsite.app from GitHub Releases into /Applications, and the wpsite
#      command (it lives inside the app) linked to /usr/local/bin/wpsite.
#   5. Machine setup: start Docker Desktop, wildcard *.test DNS (dnsmasq — so builds
#      never need sudo for /etc/hosts), check port 80 for the local proxy, wpsite doctor.
# Docker images (WordPress, MariaDB, Traefik, Mailpit) are pulled by wpsite on first use.
# Downloaded with curl, so macOS doesn't quarantine it (the app isn't signed by Apple).
# Re-runnable. Later updates come from inside the app. macOS on Apple Silicon only.
#
# Keep FORMULAE/CASKS in sync with the repo's Brewfile (test/installer.bats checks it).

set -euo pipefail

REPO="k1tesurfen/wpsite"
APP="wpsite.app"
APPS_DIR="/Applications"
BIN_DIR="/usr/local/bin"
URL="https://github.com/$REPO/releases/latest/download/wpsite.app.tar.gz"
MANDOS_INSTALL="https://github.com/k1tesurfen/mandos/releases/latest/download/install.sh"

# What each one is for — shown while installing, and the reason it is on the list.
FORMULAE=(
  "yq|Konfiguration lesen"
  "imagemagick|Platzhalter-Bilder"
  "ffmpeg|Platzhalter-Videos"
  "rsync|schnelle Kopien (das rsync von macOS kann zu wenig)"
  "dnsmasq|*.test-Adressen ohne Passwort-Abfrage bei jedem Build"
)
# cask|app bundle it installs|purpose
CASKS=(
  "docker-desktop|Docker.app|Container für die lokalen Kopien"
  "google-drive|Google Drive.app|Kunden-Registry und Backups im Shared Drive"
)

c_ok=$'\033[32m'; c_warn=$'\033[33m'; c_err=$'\033[31m'; c_dim=$'\033[2m'; c_off=$'\033[0m'
step() { printf '\n%s▶ %s%s\n' "$c_dim" "$1" "$c_off"; }
ok()   { printf '%s✓ %s%s\n' "$c_ok" "$1" "$c_off"; }
warn() { printf '%s! %s%s\n' "$c_warn" "$1" "$c_off"; }
die()  { printf '%s✗ %s%s\n' "$c_err" "$1" "$c_off" >&2; exit 1; }
# Run as the user when DIRECTORY $1 is writable, else with sudo (asks once for the password).
# Always the directory, never the file: replacing or removing an entry needs write access to
# the folder — a symlink pointing at a file you own says nothing about that.
as_root() { if [ -w "$1" ]; then shift; "$@"; else shift; sudo "$@"; fi; }

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || die "wpsite läuft nur auf macOS mit Apple Silicon (M1 oder neuer)."
if ! command -v brew >/dev/null 2>&1; then
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    [ -x "$b" ] && eval "$("$b" shellenv)" && break
  done
fi
command -v brew >/dev/null 2>&1 || die "Homebrew fehlt. Bitte zuerst selbst installieren:
    /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\"
  (Anleitung: https://brew.sh) — danach ein neues Terminal öffnen und diesen Befehl erneut ausführen."

echo "wpsite — Installation"

# `curl … | bash` feeds THIS SCRIPT on stdin: a child that reads stdin would swallow the
# rest of it. Every command that needs no input gets </dev/null; password prompts (sudo,
# Docker Desktop) read the terminal directly and still work.
# Docker Desktop's CLI only lands in /usr/local/bin after its first start — also look in
# the app bundle so the checks below find it right after the cask install.
export PATH="$PATH:/usr/local/bin:$HOME/.docker/bin:/Applications/Docker.app/Contents/Resources/bin"

step "mandos (Zugänge zu den Kundenservern) …"
if [ -x "$BIN_DIR/mandos" ]; then
  ok "mandos vorhanden: $("$BIN_DIR/mandos" version)"
else
  curl -fsSL "$MANDOS_INSTALL" | bash || die "mandos konnte nicht installiert werden."
fi

step "Werkzeuge über Homebrew …"
brewfile=""
for f in "${FORMULAE[@]}"; do
  printf '  • %-12s %s\n' "${f%%|*}" "${f#*|}"
  brewfile+="brew \"${f%%|*}\""$'\n'
done
printf '%s' "$brewfile" | brew bundle --file=- || warn "Einige Werkzeuge konnten nicht installiert werden — siehe oben."

step "Programme über Homebrew …"
for c in "${CASKS[@]}"; do
  IFS='|' read -r cask bundle purpose <<<"$c"
  if [ -d "$APPS_DIR/$bundle" ]; then
    ok "${bundle%.app} vorhanden ($purpose)"
  else
    printf '  • %s — %s\n' "${bundle%.app}" "$purpose"
    brew install --cask "$cask" </dev/null || warn "${bundle%.app} konnte nicht installiert werden — bitte von Hand installieren."
  fi
done

step "Lade die neueste wpsite-Version …"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
curl -fSL --progress-bar "$URL" -o "$tmp/wpsite.tgz" || die "Download fehlgeschlagen: $URL"
tar -xzf "$tmp/wpsite.tgz" -C "$tmp" || die "Das Archiv ist beschädigt."
[ -d "$tmp/$APP" ] || die "$APP fehlt im Archiv."

step "Installiere $APP nach $APPS_DIR …"
pkill -x wpsite 2>/dev/null || true
as_root "$APPS_DIR" rm -rf "$APPS_DIR/$APP"
as_root "$APPS_DIR" mv "$tmp/$APP" "$APPS_DIR/$APP"
[ -O "$APPS_DIR/$APP" ] || sudo chown -R "$(id -un)" "$APPS_DIR/$APP"
xattr -dr com.apple.quarantine "$APPS_DIR/$APP" 2>/dev/null || true
ok "$APP installiert."

step "Verknüpfe den Befehl wpsite (evtl. Passwort-Abfrage) …"
cli="$(find "$APPS_DIR/$APP/Contents/Resources" -type f -name wpsite -path '*/bin/*' | head -1)"
[ -n "$cli" ] || die "Die wpsite-Kommandozeile fehlt im App-Bundle."
chmod +x "$cli"
[ -d "$BIN_DIR" ] || sudo mkdir -p "$BIN_DIR"
as_root "$BIN_DIR" ln -sfn "$cli" "$BIN_DIR/wpsite"
ok "wpsite → $BIN_DIR/wpsite"

# --- Machine setup (each step only warns: the install itself is done) ----------------
step "Docker Desktop …"
docker_up=0
if docker info >/dev/null 2>&1; then
  docker_up=1; ok "Docker läuft."
elif [ -d "$APPS_DIR/Docker.app" ]; then
  open -a Docker </dev/null || true
  printf '  Starte Docker Desktop — beim ersten Start bitte die Lizenz bestätigen und das Passwort eingeben.\n  Warte bis zu 3 Minuten '
  for _ in $(seq 1 60); do
    if docker info >/dev/null 2>&1; then docker_up=1; break; fi
    printf '.'; sleep 3
  done
  echo
  if [ "$docker_up" = 1 ]; then ok "Docker läuft."; else warn "Docker antwortet noch nicht — Docker Desktop öffnen und den Dialog abschließen."; fi
else
  warn "Docker Desktop fehlt — siehe oben."
fi

step "*.test-Adressen (einmalig, Passwort-Abfrage) …"
if [ -f /etc/resolver/test ]; then
  ok "schon eingerichtet."
else
  "$BIN_DIR/wpsite" proxy install-dns </dev/null || warn "Nicht eingerichtet — später: wpsite proxy install-dns (bis dahin fragt jeder Build nach dem Passwort)."
fi

step "Port 80 (lokaler Proxy) …"
# +c 0: full command names (lsof cuts them to 9 chars: "com.docke").
holder="$(lsof +c 0 -nP -iTCP:80 -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {print $1}' | sort -u | tr '\n' ' ')"
case "$holder" in
  "")              ok "frei." ;;
  *com.docker*|*vpnkit*|*docker*) ok "von Docker belegt (der wpsite-Proxy)." ;;
  *)               warn "Port 80 ist belegt von: $holder— wpsite braucht ihn für die lokalen Kopien. Das Programm (z.B. MAMP, Valet, Local, Apache) beenden." ;;
esac

if [ "$docker_up" = 1 ]; then
  step "Prüfung (wpsite doctor) …"
  "$BIN_DIR/wpsite" doctor </dev/null || warn "wpsite doctor meldet noch offene Punkte — siehe oben."
fi

echo
ok "Fertig."
echo "  • mandos einrichten: Konfiguration → Vom Team importieren → Schlüssel überall installieren."
echo "  • 'wpsite' starten (Programme / Spotlight) — beim ersten Start führt die App durch"
echo "    die Einrichtung. Updates bietet die App selbst an."
