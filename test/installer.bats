#!/usr/bin/env bats
# The release installer (scripts/install.sh) and the repo's Brewfile list the same
# Homebrew dependencies — one is what colleagues run, the other what developers run.

setup() { REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"; }

_brewfile() { # brew|cask
  sed -nE "s/^$1 \"([^\"]+)\".*/\1/p" "$REPO/Brewfile" | sort
}
_installer() { # FORMULAE|CASKS
  sed -n "/^$1=(/,/^)/p" "$REPO/scripts/install.sh" | sed -nE 's/^  "([^|]+)\|.*/\1/p' | sort
}

@test "installer and Brewfile list the same formulae" {
  [ -n "$(_brewfile brew)" ]
  [ "$(_brewfile brew)" = "$(_installer FORMULAE)" ]
}

@test "installer and Brewfile list the same casks" {
  [ -n "$(_brewfile cask)" ]
  [ "$(_brewfile cask)" = "$(_installer CASKS)" ]
}

@test "every tool doctor requires is installed by the installer" {
  local t
  for t in yq imagemagick ffmpeg; do _installer FORMULAE | grep -qx "$t"; done
  _installer CASKS | grep -qx docker-desktop
}

@test "installer: missing Homebrew -> hint, nothing installed" {
  run env PATH="/usr/bin:/bin" HOME="$BATS_TEST_TMPDIR" bash -c '
    uname() { case "$1" in -s) echo Darwin ;; -m) echo arm64 ;; esac; }
    export -f uname
    [ -x /opt/homebrew/bin/brew ] || [ -x /usr/local/bin/brew ] && exit 77
    bash "$0"' "$REPO/scripts/install.sh"
  [ "$status" -eq 77 ] && skip "Homebrew is installed here (the fallback finds it)"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Homebrew fehlt"* ]]
  [[ "$output" == *"brew.sh"* ]]
  [[ "$output" != *"mandos"* ]]
}
