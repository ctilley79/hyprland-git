#!/bin/bash
# One-time cleanup of files left behind by earlier versions of install.sh.
# Safe to delete this script once it has run.
#
#   1. removes superseded Hyprland library versions in /usr/lib (none are used)
#   2. removes hyprtavern (no longer built; its binaries need a library that's gone)
#   3. removes the old sdbus-c++ 2.2.1 and glaze 6.1.0 in /usr/local, which
#      shadowed pacman's sdbus-cpp and glaze 9.0.0 at build time
#   4. runs ./install.sh --rebuild, which moves Hyprland from /usr/local to /usr
#      and removes the /usr/local files its install manifest lists
#   5. removes the remaining Hyprland files in /usr/local the manifest missed

set -euo pipefail
cd "$(dirname "$0")"

MANIFEST_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/hyprland-git/manifests"

if [ ! -d "$MANIFEST_DIR" ] || [ -z "$(ls -A "$MANIFEST_DIR")" ]; then
  echo "ERROR: no saved manifests in $MANIFEST_DIR; refusing to guess what to keep."
  exit 1
fi

section() { printf '\n### %s\n\n' "$1"; }

remove() {
  local p
  for p in "$@"; do
    if [ -e "$p" ] || [ -L "$p" ]; then
      echo "Removing $p"
      sudo rm -rf -- "$p"
    fi
  done
}

sudo -v

section "Superseded library versions in /usr/lib"
old_libs=()
for f in /usr/lib/lib{aquamarine,hyprutils,hyprtoolkit,hyprlang,hyprgraphics,hyprcursor,hyprwire}.so*; do
  [ -e "$f" ] || [ -L "$f" ] || continue
  grep -qxF "$f" "$MANIFEST_DIR"/*.txt && continue
  pacman -Qo "$f" >/dev/null 2>&1 && continue
  old_libs+=("$f")
done
if [ ${#old_libs[@]} -gt 0 ]; then
  remove "${old_libs[@]}"
fi

section "hyprtavern"
remove /usr/bin/hyprtavern /usr/bin/hyprtavern-env /usr/bin/hyprtavern-kv \
       /usr/bin/hyprtavern-perm-daemon /usr/bin/hyprtavern-spy \
       /usr/share/hyprwire-protocols/hyprtavern

section "Old sdbus-c++ and glaze in /usr/local (pacman provides both)"
remove /usr/local/include/sdbus-c++ /usr/local/lib/cmake/sdbus-c++ \
       /usr/local/lib/pkgconfig/sdbus-c++.pc /usr/local/lib/libsdbus-c++.so \
       /usr/local/lib/libsdbus-c++.so.2 /usr/local/lib/libsdbus-c++.so.2.2.1 \
       /usr/local/include/glaze /usr/local/share/glaze
sudo ldconfig

section "Rebuilding everything into /usr"
./install.sh --rebuild

if [ ! -x /usr/bin/Hyprland ]; then
  echo "ERROR: /usr/bin/Hyprland is missing after the rebuild; leaving /usr/local alone."
  exit 1
fi

section "Remaining Hyprland files in /usr/local"
remove /usr/local/bin/hyprland /usr/local/include/hyprland /usr/local/share/hypr \
       /usr/local/man/man1/Hyprland.1 /usr/local/man/man1/hyprctl.1 \
       /usr/local/share/bash-completion/completions/hyprctl \
       /usr/local/share/fish/vendor_completions.d/hyprctl.fish \
       /usr/local/share/zsh/site-functions/_hyprctl
for d in /usr/local/share/wayland-sessions /usr/local/lib/systemd/user /usr/local/lib/systemd \
         /usr/local/share/hyprland /usr/local/lib/cmake /usr/local/lib/pkgconfig; do
  if [ -d "$d" ] && [ -z "$(ls -A "$d")" ]; then
    sudo rmdir "$d" && echo "Removed empty $d"
  fi
done

sudo ldconfig
systemctl --user daemon-reload

echo
echo "Done. Log out and back in so the session starts from /usr/bin."
