#!/bin/bash
# Releases wpsite from this Mac (Apple Silicon): tests, builds wpsite.app (with the CLI
# inside), signs the update, tags and uploads everything to GitHub Releases.
#
#   scripts/release.sh             # creates a DRAFT release to check first
#   scripts/release.sh --publish   # publishes right away (installed apps offer the update)
#
# Before: on main, bump the version in bin/wpsite (VERSION=),
# wpsite-gui/src-tauri/tauri.conf.json, wpsite-gui/src-tauri/Cargo.toml and
# wpsite-gui/package.json — all four the same — and commit.
# Needs: bats, yq, Node, Rust, the update key (~/.tauri/wpsite.key + wpsite.key.password),
# and the GitHub CLI logged in (gh auth login).
#
# Assets (fixed names, so releases/latest/download/<name> is always the newest):
#   wpsite.app.tar.gz + .sig   the in-app updater's download
#   latest.json                the updater feed
#   wpsite.dmg                 manual download (drag to Programme; the CLI link and the
#                              Homebrew dependencies then still need install.sh)
#   install.sh                 the README's one-line installer (also installs mandos)
# The app is ad-hoc signed only (no Apple Developer ID): installs go through install.sh
# (curl → no quarantine) and updates through the app, so Gatekeeper never blocks.

set -euo pipefail
cd "$(dirname "$0")/.."

PUBLISH=false
[[ "${1:-}" == "--publish" ]] && PUBLISH=true

step() { echo; echo "▶ $1"; }
fail() { echo "✗ $1" >&2; exit 1; }

GUI=wpsite-gui
CLI_VERSION=$(sed -n 's/^VERSION="\(.*\)"/\1/p' bin/wpsite)
CONF_VERSION=$(python3 -c "import json; print(json.load(open('$GUI/src-tauri/tauri.conf.json'))['version'])")
CARGO_VERSION=$(sed -n 's/^version = "\(.*\)"/\1/p' $GUI/src-tauri/Cargo.toml | head -1)
NPM_VERSION=$(python3 -c "import json; print(json.load(open('$GUI/package.json'))['version'])")
VERSION="$CLI_VERSION"
TAG="v$VERSION"

step "Prüfen, ob alles bereit ist ($TAG)"
[[ "$CONF_VERSION" == "$VERSION" && "$CARGO_VERSION" == "$VERSION" && "$NPM_VERSION" == "$VERSION" ]] \
  || fail "Versionen passen nicht: bin/wpsite $CLI_VERSION, tauri.conf.json $CONF_VERSION, Cargo.toml $CARGO_VERSION, package.json $NPM_VERSION"
[[ "$(uname -m)" == arm64 ]] || fail "Nur auf einem Mac mit Apple Silicon bauen"
[[ "$(git branch --show-current)" == main ]] || fail "Releases kommen nur von main (gerade: $(git branch --show-current))"
git diff --quiet && git diff --cached --quiet || fail "Es gibt noch nicht committete Änderungen"
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && fail "Tag $TAG gibt es schon"
git ls-remote --exit-code --tags origin "$TAG" >/dev/null 2>&1 && fail "Tag $TAG gibt es auf GitHub schon"
KEY="$HOME/.tauri/wpsite.key"
if [[ -z "${TAURI_SIGNING_PRIVATE_KEY:-}" ]]; then
  [[ -f "$KEY" ]] || fail "Update-Schlüssel fehlt ($KEY)"
  TAURI_SIGNING_PRIVATE_KEY="$(cat "$KEY")"
  TAURI_SIGNING_PRIVATE_KEY_PASSWORD="$(cat "$KEY.password" 2>/dev/null || true)"
  export TAURI_SIGNING_PRIVATE_KEY TAURI_SIGNING_PRIVATE_KEY_PASSWORD
fi
gh auth status >/dev/null 2>&1 || fail "GitHub CLI ist nicht angemeldet (gh auth login)"

step "Tests"
bats test/
(cd $GUI && npm ci --silent && npx tsc --noEmit)

step "App bauen (die wpsite-Kommandozeile kommt mit hinein)"
# CI=true: Tauri skips the Finder AppleScript that arranges the dmg window.
(cd $GUI && CI=true npx tauri build --bundles app,dmg)

MACOS="$GUI/src-tauri/target/release/bundle/macos"
DMG_DIR="$GUI/src-tauri/target/release/bundle/dmg"
APP="$MACOS/wpsite.app"
step "Prüfen"
CLI=$(find "$APP/Contents/Resources" -type f -name wpsite -path '*/bin/*' | head -1)
[[ -n "$CLI" ]] || fail "Die Kommandozeile fehlt in der App"
grep -q "^VERSION=\"$VERSION\"" "$CLI" || fail "Die Kommandozeile in der App ist nicht $VERSION"
[[ -d "$(dirname "$CLI")/../lib" ]] || fail "lib/ fehlt neben bin/wpsite in der App"
codesign --verify --deep --strict "$APP" && echo "Signatur (ad-hoc) ok"
[[ -f "$MACOS/wpsite.app.tar.gz" && -f "$MACOS/wpsite.app.tar.gz.sig" ]] || fail "Update-Dateien fehlen (Schlüssel richtig?)"

UPLOAD="$GUI/src-tauri/target/release/upload"
rm -rf "$UPLOAD" && mkdir -p "$UPLOAD"
cp "$MACOS/wpsite.app.tar.gz" "$MACOS/wpsite.app.tar.gz.sig" scripts/install.sh "$UPLOAD/"
cp "$DMG_DIR/wpsite_${VERSION}_aarch64.dmg" "$UPLOAD/wpsite.dmg"
python3 - "$VERSION" "$UPLOAD" <<'PY'
import json, sys, datetime
version, up = sys.argv[1:]
json.dump({
    "version": version,
    "pub_date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "platforms": {"darwin-aarch64": {
        "signature": open(f"{up}/wpsite.app.tar.gz.sig").read().strip(),
        "url": f"https://github.com/k1tesurfen/wpsite/releases/download/v{version}/wpsite.app.tar.gz",
    }},
}, open(f"{up}/latest.json", "w"), indent=2)
PY
ls -lh "$UPLOAD"

step "Hochladen"
git push origin main
git tag "$TAG"
git push origin "$TAG"
ARGS=(--title "wpsite $TAG" --notes "Installieren / aktualisieren: siehe README. Bereits installierte Apps bieten das Update selbst an." --verify-tag)
$PUBLISH && ARGS+=(--latest) || ARGS+=(--draft)
gh release create "$TAG" "$UPLOAD"/* "${ARGS[@]}"

echo
if $PUBLISH; then
  echo "✓ $TAG ist veröffentlicht. Installierte wpsite-Apps bieten das Update beim nächsten Start an."
else
  echo "✓ $TAG liegt als Entwurf auf GitHub. Veröffentlichen: gh release edit $TAG --draft=false --latest"
fi
