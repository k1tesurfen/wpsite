# wpsite — everything a machine needs from Homebrew.  brew bundle --file=Brewfile
# The release installer (scripts/install.sh) installs the same list; test/installer.bats
# keeps both in sync. mandos comes from its own installer, Docker images are pulled by
# wpsite on first use.

brew "yq"            # config parsing (mikefarah/yq)
brew "imagemagick"   # image placeholders
brew "ffmpeg"        # video placeholders
brew "rsync"         # real rsync 3.x (macOS ships openrsync, which lacks options push uses)
brew "dnsmasq"       # wildcard *.test DNS: wpsite proxy install-dns

cask "docker-desktop"  # containers for the replicas
cask "google-drive"    # shared drive: client registries + cloud backups
