#!/bin/bash
# wpsite installer — run in Terminal:
#
#   curl -fsSL https://github.com/k1tesurfen/wpsite/releases/latest/download/install.sh | bash
#
# 1. mandos (the keyholder wpsite needs) — installed first if it's missing, via its own
#    one-line installer.
# 2. The runtime dependencies via your Homebrew (yq, imagemagick, ffmpeg, Docker Desktop).
# 3. The newest wpsite.app from GitHub Releases into /Applications, and the wpsite
#    command (it lives inside the app) linked to /usr/local/bin/wpsite.
# Downloaded with curl, so macOS doesn't quarantine it (the app isn't signed by Apple).
# Re-runnable. Later updates come from inside the app. macOS on Apple Silicon only.

set -euo pipefail

REPO="k1tesurfen/wpsite"
APP="wpsite.app"
APPS_DIR="/Applications"
BIN_DIR="/usr/local/bin"
URL="https://github.com/$REPO/releases/latest/download/wpsite.app.tar.gz"
MANDOS_INSTALL="https://github.com/k1tesurfen/mandos/releases/latest/download/install.sh"

c_ok=$'\033[32m'; c_warn=$'\033[33m'; c_err=$'\033[31m'; c_dim=$'\033[2m'; c_off=$'\033[0m'
step() { printf '\n%s▶ %s%s\n' "$c_dim" "$1" "$c_off"; }
ok()   { printf '%s✓ %s%s\n' "$c_ok" "$1" "$c_off"; }
warn() { printf '%s! %s%s\n' "$c_warn" "$1" "$c_off"; }
die()  { printf '%s✗ %s%s\n' "$c_err" "$1" "$c_off" >&2; exit 1; }
# Run as the user when DIRECTORY $1 is writable, else with sudo (asks once for the password).
# Always the directory, never the file: replacing or removing an entry needs write access to
# the folder — a symlink pointing at a file you own says nothing about that.
as_root() { if [ -w "$1" ]; then shift; "$@"; else shift; sudo "$@"; fi; }

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || die "wpsite runs on macOS with Apple Silicon (M1 or newer) only."
command -v brew >/dev/null 2>&1 || die "Homebrew fehlt. Bitte zuerst installieren: https://brew.sh — dann diesen Befehl erneut ausführen."

echo "wpsite — Installation"

step "mandos (Zugänge zu den Kundenservern) …"
if [ -x "$BIN_DIR/mandos" ]; then
  ok "mandos vorhanden: $("$BIN_DIR/mandos" version)"
else
  curl -fsSL "$MANDOS_INSTALL" | bash || die "mandos konnte nicht installiert werden."
fi

step "Abhängigkeiten über Homebrew (yq, imagemagick, ffmpeg, Docker) …"
brew bundle --file=- <<'BREWFILE' || warn "Einige Pakete konnten nicht installiert werden — siehe oben."
brew "yq"
brew "imagemagick"
brew "ffmpeg"
cask "docker-desktop"
BREWFILE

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

echo
ok "Fertig."
echo "  • Docker Desktop einmal starten und die Rechte-Abfrage bestätigen."
echo "  • 'wpsite' starten (Programme / Spotlight) — beim ersten Start führt die App durch"
echo "    die Einrichtung. Updates bietet die App selbst an."
