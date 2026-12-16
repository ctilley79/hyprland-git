#!/usr/bin/env bash
# Builds and installs the git versions of the Hyprland ecosystem into /usr.
#
# Usage:
#   ./install.sh                         pull everything, rebuild only what needs it
#   ./install.sh --dry-run               show what would be rebuilt and why, change nothing
#   ./install.sh --graph                 print the dependency graph and build order
#   ./install.sh --rebuild               rebuild everything
#   ./install.sh --rebuild-only hyprutils Hyprland
#                                        rebuild these, plus everything that depends on them
#   ./install.sh --rebuild-only hyprutils --no-dependents
#                                        rebuild only these (dependents are caught next run)
#   ./install.sh --lto                   build with -flto (changing this rebuilds everything)
#   ./install.sh --skip-sysdeps          don't run the distro package install step
#
# How "only what's required" works
# --------------------------------
# After a repo installs successfully, a stamp in ~/.local/state/hyprland-git/stamps
# records the commit it was built from, the build flags, a unique build id, and the
# build id of every ecosystem library it was built against. A repo is rebuilt when:
#   - its upstream commit changed,
#   - the build flags changed,
#   - any dependency's build id differs from the one it was built against
#     (the dependency was rebuilt, in this run or an earlier one), or
#   - a binary or library it installed links against a library that no longer
#     exists (e.g. a pacman update bumped re2/abseil/icu's soname).
# Because stamps are only written after a successful install, a failed run
# resumes correctly next time: nothing is skipped just because git already pulled it.
#
# Dependencies are read from each repo's CMakeLists.txt / meson.build after
# pulling, so the build order follows upstream when a repo adds or drops a
# dependency. As of 2026-12 upstream (github.com/hyprwm), the graph is:
#
#   hyprutils, hyprwayland-scanner, hyprland-protocols   (no ecosystem deps)
#   hyprlang            <- hyprutils
#   hyprwire            <- hyprutils                     (also provides hyprwire-scanner)
#   hyprgraphics        <- hyprutils
#   hyprcursor          <- hyprlang
#   aquamarine          <- hyprutils hyprwayland-scanner
#   hyprtoolkit         <- aquamarine hyprgraphics hyprlang hyprutils hyprwayland-scanner
#   hyprtoolkit-lua     <- hyprtoolkit                   (needs Lua 5.5, CMake >= 4.3)
#   hyprland-qt-support <- hyprlang
#   hyprqt6engine       <- hyprlang hyprutils
#   hyprland-guiutils   <- hyprlang hyprtoolkit hyprutils
#   Hyprland            <- aquamarine hyprcursor hyprgraphics hyprland-protocols hyprtoolkit
#                          hyprtoolkit-lua hyprutils hyprwayland-scanner hyprwire
#                                                          (no longer uses hyprlang)
#   xdg-desktop-portal-hyprland <- hyprland-protocols hyprlang hyprtoolkit hyprutils hyprwayland-scanner
#   hyprlock            <- hyprgraphics hyprlang hyprutils hyprwayland-scanner
#   hypridle, hyprsunset <- hyprland-protocols hyprlang hyprutils hyprwayland-scanner
#   hyprpaper           <- hyprlang hyprtoolkit hyprutils hyprwayland-scanner hyprwire
#   hyprpicker          <- hyprutils hyprwayland-scanner
#   hyprpolkitagent     <- hyprgraphics hyprlang hyprtoolkit hyprutils
#   hyprlauncher        <- hyprlang hyprtoolkit hyprutils hyprwire
#   hyprsysteminfo, hyprpwcenter, hyprshutdown <- hyprtoolkit hyprutils
#
# Old versions
# ------------
# Each repo's install manifest is kept. Files a repo installed last time but not
# this time (old library sonames, moved headers) are removed at the end of the
# run, along with older lib<name>.so* versions not listed in any manifest and
# copies of our files under /usr/local that would shadow the /usr ones. Files
# owned by a pacman package are never touched, and a shared library is never
# removed while any program on the system (ours or not) still links against it.
#
# Local patches
# -------------
# patches/<repo>/*.patch are local fixes (git diff format, applied in name
# order). They are taken off before every pull, so upstream always wins, and
# put back afterwards only if they still apply cleanly. Once upstream touches
# the patched code (usually by fixing it), the patch is skipped with a note
# saying it can be deleted.

set -euo pipefail
shopt -s nullglob

SCRIPT_PATH=$(readlink -f "$0")
cd "$(dirname "$SCRIPT_PATH")"

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------
# CPU-specific optimization (this machine only; not portable)
OPTFLAGS="-O2 -pipe -march=native"

# LTO can cause occasional headaches in this ecosystem. Off by default; --lto.
ENABLE_LTO=false

# Bump to force every repo to rebuild once (e.g. after changing how builds work).
CONFIG_VERSION=1

PATCH_DIR="$PWD/patches"

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/hyprland-git"
MANIFEST_DIR="$STATE_DIR/manifests"
STAMP_DIR="$STATE_DIR/stamps"
PENDING_REMOVAL="$STATE_DIR/pending-removal.txt"

# Every repo this script manages. This order is only a tie-break: the real
# build order is a topological sort of the dependency graph read from the repos.
REPOS=(
  hyprwayland-scanner
  hyprland-protocols
  hyprutils
  hyprlang
  hyprwire
  hyprgraphics
  hyprcursor
  aquamarine
  hyprtoolkit
  hyprtoolkit-lua
  hyprland-qt-support
  hyprqt6engine
  hyprland-guiutils
  Hyprland
  xdg-desktop-portal-hyprland
  hyprlock
  hypridle
  hyprpaper
  hyprpicker
  hyprsunset
  hyprpolkitagent
  hyprsysteminfo
  hyprpwcenter
  hyprlauncher
  hyprshutdown
  Hyprshot
)

declare -A REPO_URL=(
  [Hyprshot]="https://github.com/Gustash/Hyprshot.git"
)
repo_url() { echo "${REPO_URL[$1]:-https://github.com/hyprwm/$1.git}"; }

# Extra CMake arguments per repo.
declare -A CMAKE_EXTRA=(
  [hyprland-qt-support]="-DINSTALL_QML_PREFIX=/lib/qt6/qml"
  [xdg-desktop-portal-hyprland]="-DCMAKE_INSTALL_LIBEXECDIR=/usr/lib"
  [hyprshutdown]="--no-warn-unused-cli"
)

# pkg-config / CMake package names other repos can depend on, and the repo that
# provides each one. Repos not listed here are leaves (nothing builds against them).
declare -A PROVIDES=(
  [hyprutils]="hyprutils"
  [hyprlang]="hyprlang"
  [hyprwire]="hyprwire hyprwire-scanner"
  [hyprgraphics]="hyprgraphics"
  [hyprcursor]="hyprcursor"
  [aquamarine]="aquamarine"
  [hyprtoolkit]="hyprtoolkit"
  [hyprtoolkit-lua]="hyprtoolkit-lua"
  [hyprwayland-scanner]="hyprwayland-scanner"
  [hyprland-protocols]="hyprland-protocols"
  [hyprland-qt-support]="hyprland-qt-support"
)

# Repos that aren't CMake projects.
declare -A SCRIPT_REPO=( [Hyprshot]=1 )

# -----------------------------------------------------------------------------
# Runtime state
# -----------------------------------------------------------------------------
rebuild_all=false
rebuild_only=()
with_dependents=true
dry_run=false
show_graph=false
skip_sysdeps=false

declare -A PKG2REPO=()   # package name -> repo
declare -A DEPS=()       # repo -> space-separated repos it depends on
declare -A FORCE=()      # repo -> 1 if forced
declare -A PLANNED=()    # dry run: repo -> 1 if it would be rebuilt
built=()
skipped=()

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
nprocs() { nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1; }

die() { echo "ERROR: $*" >&2; exit 1; }

section() {
  echo
  echo "###############################################"
  printf "# %s\n" "$1"
  echo "###############################################"
  echo
}

is_repo() {
  local r
  for r in "${REPOS[@]}"; do [ "$r" = "$1" ] && return 0; done
  return 1
}

start_sudo_keepalive() {
  sudo -v || die "sudo is required to install into /usr"
  # Keep the sudo timestamp fresh through long builds; stops when we exit.
  ( while kill -0 $$ 2>/dev/null; do sudo -n true 2>/dev/null; sleep 50; done ) &
  SUDO_KEEPALIVE_PID=$!
  trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT
}

# -----------------------------------------------------------------------------
# Toolchain and flags
# -----------------------------------------------------------------------------
setup_toolchain() {
  # Hyprland repos are built with GCC; ignore a CC/CXX pointing at clang.
  if [ -n "${CC:-}" ] && command -v "$CC" >/dev/null 2>&1 \
     && "$CC" --version 2>/dev/null | head -n1 | grep -qi clang; then
    echo "INFO: CC was set to clang; using GCC instead."
  fi
  command -v gcc >/dev/null 2>&1 || die "gcc not found on PATH (Arch: sudo pacman -S gcc)"
  export CC=gcc CXX=g++
  echo "Using $(gcc --version | head -n1)"
}

lto_flags() { [ "$ENABLE_LTO" = true ] && printf '%s' "-flto" || true; }

# Hash of everything about the build configuration that should trigger a
# rebuild when it changes.
flags_hash() {
  printf '%s|' "$CONFIG_VERSION" "$OPTFLAGS" "$ENABLE_LTO" "${CMAKE_EXTRA[$1]:-}" \
    | sha1sum | cut -c1-12
}

# -----------------------------------------------------------------------------
# Stamps
# -----------------------------------------------------------------------------
stamp_get() {
  local f="$STAMP_DIR/$1"
  [ -f "$f" ] || return 0
  awk -v k="$2" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$f"
}

# Records a successful install of <repo> from <commit>, including the build id
# of every dependency it was built against.
write_stamp() {
  local r=$1 commit=$2 d tmp
  mkdir -p "$STAMP_DIR"
  tmp="$STAMP_DIR/.$r.tmp"
  {
    echo "commit=$commit"
    echo "flags=$(flags_hash "$r")"
    echo "id=$(date +%s%N)"
    echo "date=$(date -Is)"
    for d in ${DEPS[$r]:-}; do echo "dep.$d=$(stamp_get "$d" id)"; done
  } > "$tmp"
  mv "$tmp" "$STAMP_DIR/$r"
}

# First run after switching to stamps: a repo whose build dir still holds the
# install manifest that was last installed is known to be installed from its
# current (pre-pull) HEAD, so record that instead of rebuilding it.
adopt_existing_installs() {
  local r saved
  for r in $(topo_sort "${REPOS[@]}"); do
    [ -f "$STAMP_DIR/$r" ] && continue
    [ -d "$r/.git" ] || continue
    saved="$MANIFEST_DIR/$r.txt"
    [ -f "$saved" ] && [ -f "$r/build/install_manifest.txt" ] || continue
    cmp -s "$saved" <(sort -u "$r/build/install_manifest.txt") || continue
    all_files_present "$r" || continue
    write_stamp "$r" "$(git -C "$r" rev-parse HEAD)"
    echo "Recorded existing install of $r at $(git -C "$r" rev-parse --short HEAD)"
  done
}

# -----------------------------------------------------------------------------
# Dependency graph
# -----------------------------------------------------------------------------
build_pkg_map() {
  local r p
  for r in "${!PROVIDES[@]}"; do
    for p in ${PROVIDES[$r]}; do PKG2REPO[$p]=$r; done
  done
}

# Prints the ecosystem repos <repo> depends on, read from its build files.
scan_deps() {
  local repo=$1 tok dep
  [ -d "$repo" ] || return 0
  find "$repo" \( -name .git -o -name build -o -name subprojects -o -name nix \) -prune \
       -o -type f \( -name CMakeLists.txt -o -name '*.cmake' -o -name meson.build \) -print0 \
    | xargs -0 -r grep -ohE '[A-Za-z0-9_-]+' 2>/dev/null \
    | sort -u \
    | while IFS= read -r tok; do
        dep=${PKG2REPO[$tok]:-}
        if [ -n "$dep" ] && [ "$dep" != "$repo" ]; then echo "$dep"; fi
      done \
    | sort -u | tr '\n' ' ' | sed 's/ $//' || true
}

scan_all_deps() {
  local r
  for r in "${REPOS[@]}"; do DEPS[$r]="$(scan_deps "$r")"; done
}

# Topological sort of the given repos (dependencies first), ties broken by
# their order in REPOS. Dependencies outside the given set are ignored.
topo_sort() {
  local -A inset=() indeg=()
  local r d pick remaining=() next=()
  for r in "${REPOS[@]}"; do
    for d in "$@"; do [ "$r" = "$d" ] && { inset[$r]=1; remaining+=("$r"); }; done
  done
  for r in "${remaining[@]}"; do
    indeg[$r]=0
    for d in ${DEPS[$r]:-}; do
      if [ -n "${inset[$d]:-}" ]; then indeg[$r]=$(( indeg[$r] + 1 )); fi
    done
  done
  while [ ${#remaining[@]} -gt 0 ]; do
    pick=""
    for r in "${remaining[@]}"; do
      if [ "${indeg[$r]}" -eq 0 ]; then pick=$r; break; fi
    done
    [ -n "$pick" ] || die "dependency cycle among: ${remaining[*]}"
    echo "$pick"
    next=()
    for r in "${remaining[@]}"; do
      [ "$r" = "$pick" ] && continue
      next+=("$r")
      for d in ${DEPS[$r]:-}; do
        if [ "$d" = "$pick" ]; then indeg[$r]=$(( indeg[$r] - 1 )); fi
      done
    done
    remaining=("${next[@]}")
  done
}

# Prints the given repos plus every repo that (transitively) depends on them.
with_all_dependents() {
  local -A seen=()
  local queue=("$@") r d
  while [ ${#queue[@]} -gt 0 ]; do
    r=${queue[0]}; queue=("${queue[@]:1}")
    [ -n "${seen[$r]:-}" ] && continue
    seen[$r]=1
    echo "$r"
    for d in "${REPOS[@]}"; do
      if [[ " ${DEPS[$d]:-} " == *" $r "* ]]; then queue+=("$d"); fi
    done
  done
}

print_graph() {
  local r
  section "Dependency graph (build order)"
  for r in $(topo_sort "${REPOS[@]}"); do
    printf "  %-30s <- %s\n" "$r" "${DEPS[$r]:--}"
  done
}

# -----------------------------------------------------------------------------
# Git
# -----------------------------------------------------------------------------
# Files a patch changes, one per line.
patch_targets() { git apply --numstat "$1" | cut -f3; }

# Takes our patches off <repo>, newest first. A patch is only reverted when its
# files differ from HEAD, so an identical fix that upstream made is left alone.
unapply_patches() {
  local r=$1 i p files=() patches=("$PATCH_DIR/$1"/*.patch)
  for (( i = ${#patches[@]} - 1; i >= 0; i-- )); do
    p=${patches[i]}
    mapfile -t files < <(patch_targets "$p")
    if ! git -C "$r" diff --quiet HEAD -- "${files[@]}" \
       && git -C "$r" apply --reverse --check "$p" 2>/dev/null; then
      git -C "$r" apply --reverse "$p"
    fi
  done
}

# Puts our patches back on <repo> where they still apply cleanly.
apply_patches() {
  local r=$1 p name
  for p in "$PATCH_DIR/$r"/*.patch; do
    name=${p#"$PATCH_DIR/"}
    if git -C "$r" apply --check "$p" 2>/dev/null; then
      git -C "$r" apply "$p"
      echo "  $r: applied local patch $name"
    elif git -C "$r" apply --reverse --check "$p" 2>/dev/null; then
      echo "  $r: upstream already has patches/$name; delete it"
    else
      echo "  $r: skipped patches/$name: upstream changed that code. Delete it if upstream fixed the problem."
    fi
  done
}

sync_repo() {
  local r=$1
  if [ ! -d "$r/.git" ]; then
    echo "Cloning $r"
    if [ "$dry_run" = true ]; then return 0; fi
    git clone --recursive "$(repo_url "$r")" "$r"
    apply_patches "$r"
    return 0
  fi

  if [ "$dry_run" = true ]; then
    git -C "$r" fetch --quiet || die "git fetch failed in $r"
    return 0
  fi

  local before after
  before=$(git -C "$r" rev-parse HEAD)
  unapply_patches "$r"
  if ! git -C "$r" pull --ff-only --quiet 2>/dev/null; then
    # Local commits or changes: rebase them onto upstream.
    git -C "$r" pull --rebase --autostash --quiet \
      || die "git pull failed in $r. Fix the checkout and re-run."
  fi
  git -C "$r" submodule update --init --recursive --quiet || true
  apply_patches "$r"
  after=$(git -C "$r" rev-parse HEAD)
  if [ "$before" != "$after" ]; then
    printf "  %-30s %s..%s\n" "$r" "${before:0:9}" "${after:0:9}"
  fi
}

# The commit that would be built: HEAD, or in a dry run the fetched upstream.
target_commit() {
  local r=$1
  [ -d "$r/.git" ] || { echo "none"; return 0; }
  if [ "$dry_run" = true ]; then
    git -C "$r" rev-parse '@{u}' 2>/dev/null || git -C "$r" rev-parse HEAD
  else
    git -C "$r" rev-parse HEAD
  fi
}

# -----------------------------------------------------------------------------
# Install checks
# -----------------------------------------------------------------------------
all_files_present() {
  local f man="$MANIFEST_DIR/$1.txt"
  [ -f "$man" ] || return 1
  while IFS= read -r f; do
    [ -z "$f" ] || [ -e "$f" ] || [ -L "$f" ] || return 1
  done < "$man"
}

is_elf() {
  local magic
  [ -f "$1" ] && [ -r "$1" ] || return 1
  LC_ALL=C read -r -n 4 magic < "$1" 2>/dev/null || true
  [ "$magic" = $'\x7fELF' ]
}

# Prints the libraries that files installed by <repo> need but can't find.
missing_libs() {
  local f man="$MANIFEST_DIR/$1.txt"
  [ -f "$man" ] || return 0
  while IFS= read -r f; do
    is_elf "$f" || continue
    ldd "$f" 2>/dev/null | awk '/=> not found/ { print $1 }' || true
  done < "$man" | sort -u | tr '\n' ' ' | sed 's/ $//' || true
}

# Prints why <repo> must be rebuilt; returns 1 if it is up to date.
build_reason() {
  local r=$1 head old d want got missing
  if [ -n "${FORCE[$r]:-}" ]; then echo "rebuild requested"; return 0; fi
  if [ ! -f "$STAMP_DIR/$r" ]; then echo "not installed by this script yet"; return 0; fi

  head=$(target_commit "$r")
  old=$(stamp_get "$r" commit)
  if [ "$old" != "$head" ]; then echo "upstream changed (${old:0:9}..${head:0:9})"; return 0; fi

  if [ "$(stamp_get "$r" flags)" != "$(flags_hash "$r")" ]; then
    echo "build flags changed"; return 0
  fi

  for d in ${DEPS[$r]:-}; do
    if [ -n "${PLANNED[$d]:-}" ]; then echo "dependency $d will be rebuilt"; return 0; fi
    want=$(stamp_get "$d" id)
    [ -n "$want" ] || continue   # dependency not managed by this script
    got=$(stamp_get "$r" "dep.$d")
    if [ "$got" != "$want" ]; then echo "dependency $d was rebuilt"; return 0; fi
  done

  if [ -n "${SCRIPT_REPO[$r]:-}" ]; then
    if ! cmp -s "$r/hyprshot" "$HOME/.local/bin/hyprshot"; then
      echo "installed copy differs"; return 0
    fi
    return 1
  fi

  if ! all_files_present "$r"; then echo "installed files are missing"; return 0; fi

  missing=$(missing_libs "$r")
  if [ -n "$missing" ]; then echo "links against missing libraries: $missing"; return 0; fi

  return 1
}

# Warn about distro packages that install the same files we do.
check_package_conflicts() {
  command -v pacman >/dev/null || return 0
  local r p found=()
  for r in "${REPOS[@]}"; do
    [ -n "${SCRIPT_REPO[$r]:-}" ] && continue
    for p in "${r,,}" "${r,,}-git"; do
      if pacman -Qq "$p" >/dev/null 2>&1; then found+=("$p"); fi
    done
  done
  if [ ${#found[@]} -gt 0 ]; then
    echo "WARNING: these pacman packages install the same files as this script:"
    printf "  %s\n" "${found[@]}"
    echo "They will be overwritten and may come back on the next pacman -Syu."
    echo "Remove them with: sudo pacman -Rdd ${found[*]}"
    echo
  fi
}

# -----------------------------------------------------------------------------
# Manifests and cleanup
# -----------------------------------------------------------------------------
in_any_manifest() { grep -qxF "$1" "$MANIFEST_DIR"/*.txt 2>/dev/null; }

pacman_owns() { command -v pacman >/dev/null && pacman -Qo "$1" >/dev/null 2>&1; }

# Saves this install's manifest and queues files the last install had but
# this one doesn't. The queue is a file, so a failed run doesn't lose it.
record_manifest() {
  local r=$1 new="$1/build/install_manifest.txt" old="$MANIFEST_DIR/$1.txt"
  [ -f "$new" ] || return 0
  mkdir -p "$MANIFEST_DIR"
  if [ -f "$old" ]; then
    comm -23 "$old" <(sort -u "$new") >> "$PENDING_REMOVAL"
  fi
  sort -u "$new" > "$old"
}

remove_file() {
  local f=$1 dir
  echo "  removing $f"
  sudo rm -f -- "$f"
  # Drop directories left empty, but never a top-level one like /usr/include.
  dir=$(dirname "$f")
  while [[ "$dir" == /usr/*/*/* ]] && [ -d "$dir" ] && [ -z "$(ls -A "$dir")" ]; do
    sudo rmdir "$dir"
    dir=$(dirname "$dir")
  done
}

# Where programs that load our libraries live: everything we installed, plus
# the usual places for other programs (pacman packages, AUR builds, plugins,
# things built by hand) that link against them.
consumer_paths() {
  local man f
  for man in "$MANIFEST_DIR"/*.txt; do
    while IFS= read -r f; do is_elf "$f" && echo "$f"; done < "$man"
  done
  for f in /usr/bin /usr/local/bin /usr/local/lib /usr/libexec /usr/lib/qt6/plugins \
           /usr/lib/qt6/qml /opt "$HOME/.local/bin" "$HOME/.local/lib" \
           "$HOME/.local/share/hyprpm" /var/cache/hyprpm /usr/lib/*.so*; do
    [ -e "$f" ] && echo "$f"
  done
  # Directories in /usr/lib that hold our own private executables/plugins.
  for f in /usr/lib/hypr* /usr/lib/xdg-desktop-portal-hyprland; do
    [ -e "$f" ] && echo "$f"
  done
}

# Escapes a string for use in a grep -P pattern.
pcre_quote() { printf '%s' "$1" | sed 's/[][\\.*^$()+?{}|]/\\&/g'; }

# Prints the first file that still lists <soname> as NEEDED (other than the
# library's own files). Returns 1 if nothing needs it.
soname_user() {
  local soname=$1 family pat cand
  family=${soname%%.so*}
  # Sonames sit NUL-terminated in .dynstr, so this matches whole names only.
  pat='\x00'$(pcre_quote "$soname")'\x00'
  while IFS= read -r cand; do
    # grep is a fast pre-filter; readelf confirms it's a real NEEDED entry.
    if readelf -d "$cand" 2>/dev/null | grep -F '(NEEDED)' | grep -qF "[$soname]"; then
      echo "$cand"; return 0
    fi
  done < <(consumer_paths | sort -u | xargs -r -d '\n' grep -rlsaP -- "$pat" 2>/dev/null \
             | grep -vP "/$(pcre_quote "$family")\.so[^/]*$" || true)
  return 1
}

# Returns 0 (and says why) if removing <f> would break a program: it is a
# libfoo.so.N that something still loads and that isn't provided elsewhere
# in /usr/lib, or it is the file such a libfoo.so.N symlink points to.
lib_still_needed() {
  local f=$1 base dir target link name user
  base=$(basename -- "$f")
  [[ "$base" == lib*.so.* ]] || return 1   # libfoo.so is only used at build time
  dir=$(dirname -- "$f")
  target=$(readlink -f -- "$f" 2>/dev/null) || target=$f

  for link in "$f" "$dir/${base%%.so*}".so.*; do
    [ -e "$link" ] || continue
    name=$(basename -- "$link")
    [[ "$name" =~ ^lib.+\.so\.[0-9]+$ ]] || continue
    # Only names that load this file: $f itself, or a link resolving to it.
    [ "$link" = "$f" ] || [ "$(readlink -f -- "$link")" = "$target" ] || continue
    # A /usr/local copy isn't needed when /usr/lib provides the same soname
    # from a different file.
    if [ "$dir" != /usr/lib ] && [ -e "/usr/lib/$name" ] \
       && [ "$(readlink -f "/usr/lib/$name")" != "$target" ]; then
      continue
    fi
    if user=$(soname_user "$name"); then
      echo "  keeping $f ($name is still used by $user)"
      return 0
    fi
  done
  return 1
}

# Removes a file unless it's still installed by some repo, owned by pacman, or
# (for a shared library) still loaded by some program on the system.
remove_if_stale() {
  local f=$1 real
  [ -e "$f" ] || [ -L "$f" ] || return 0
  # Resolve symlinked directories (on Arch /usr/lib64 -> lib) but not the file
  # itself, so /usr/lib64/libfoo.so.1 matches the manifest's /usr/lib/libfoo.so.1.
  real="$(cd -P -- "$(dirname -- "$f")" 2>/dev/null && pwd)/$(basename -- "$f")"
  in_any_manifest "$f" && return 0
  in_any_manifest "$real" && return 0
  if pacman_owns "$f"; then echo "  keeping $f (owned by a pacman package)"; return 0; fi
  lib_still_needed "$f" && return 0
  remove_file "$f"
}

remove_old_versions() {
  section "Removing old versions"
  local f base prefix man count=0

  # 1. Files an earlier install of a repo had that its latest install doesn't.
  if [ -s "$PENDING_REMOVAL" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] && remove_if_stale "$f"
    done < <(sort -u "$PENDING_REMOVAL")
  fi
  : > "$PENDING_REMOVAL"

  # 2. Older sonames of our libraries that no manifest lists (left by builds
  #    from before manifests were kept), in /usr/lib and /usr/local/lib.
  for man in "$MANIFEST_DIR"/*.txt; do
    while IFS= read -r f; do
      base=$(basename "$f")
      prefix="${base%%.so*}.so"
      for f in /usr/lib/"$prefix"* /usr/lib64/"$prefix"* /usr/local/lib/"$prefix"*; do
        # /usr/lib64 is a symlink to /usr/lib on Arch: same files, skip them.
        [[ "$f" == /usr/lib64/* && /usr/lib64 -ef /usr/lib ]] && continue
        remove_if_stale "$f"
      done
    done < <(grep -E '^/usr/lib/lib[^/]+\.so' "$man" || true)
  done

  # 3. Copies of our files under /usr/local. GCC searches /usr/local/include
  #    before /usr/include, so a stale header there silently wins.
  for man in "$MANIFEST_DIR"/*.txt; do
    while IFS= read -r f; do
      remove_if_stale "/usr/local${f#/usr}"
    done < <(grep -E '^/usr/' "$man" | grep -v '^/usr/local/' || true)
  done

  sudo ldconfig

  # 4. Report anything still linking against a library that's gone.
  for man in "$MANIFEST_DIR"/*.txt; do
    f=$(missing_libs "$(basename "$man" .txt)")
    if [ -n "$f" ]; then
      echo "WARNING: $(basename "$man" .txt) links against missing libraries: $f"
      count=$((count + 1))
    fi
  done
  [ "$count" -eq 0 ] && echo "All installed binaries resolve their libraries."
  return 0
}

# -----------------------------------------------------------------------------
# Building
# -----------------------------------------------------------------------------
cmake_build_install() {
  local r=$1 extra=() opt lto
  lto=$(lto_flags)
  # shellcheck disable=SC2206 # CMAKE_EXTRA values are space-separated args
  [ -n "${CMAKE_EXTRA[$r]:-}" ] && extra=(${CMAKE_EXTRA[$r]})
  opt="$OPTFLAGS${lto:+ $lto}"

  # git clean -x also removes the old build dir, so every build is from scratch.
  git -C "$r" clean -fdxq

  cmake -S "$r" -B "$r/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr \
    -DCMAKE_C_COMPILER="$CC" \
    -DCMAKE_CXX_COMPILER="$CXX" \
    "-DCMAKE_C_FLAGS=$opt" \
    "-DCMAKE_CXX_FLAGS=$opt" \
    "-DCMAKE_EXE_LINKER_FLAGS=$lto" \
    "-DCMAKE_SHARED_LINKER_FLAGS=$lto" \
    "${extra[@]}"

  cmake --build "$r/build" --config Release -j"$(nprocs)"
  sudo cmake --install "$r/build"
  # Let the next repo's build (and its tests) find a new soname right away.
  sudo ldconfig
  record_manifest "$r"
}

script_install() {
  local r=$1
  install -Dm755 "$r/hyprshot" "$HOME/.local/bin/hyprshot"
  echo "Installed hyprshot to ~/.local/bin"
}

process_repo() {
  local r=$1 reason
  if ! reason=$(build_reason "$r"); then
    skipped+=("$r")
    return 0
  fi

  if [ "$dry_run" = true ]; then
    printf "  %-30s %s\n" "$r" "$reason"
    PLANNED[$r]=1
    built+=("$r")
    return 0
  fi

  section "$r: $reason"
  if [ -n "${SCRIPT_REPO[$r]:-}" ]; then
    script_install "$r"
  else
    cmake_build_install "$r"
  fi
  write_stamp "$r" "$(git -C "$r" rev-parse HEAD)"
  built+=("$r")
}

# -----------------------------------------------------------------------------
# Distro packages
# -----------------------------------------------------------------------------
install_system_deps() {
  # Match on os-release ID and ID_LIKE (lowercase, e.g. "cachyos" / "arch"), so
  # Arch derivatives are recognised even when they aren't listed by name.
  # lsb_release -si is only a fallback; its case varies by distro.
  local distro_id="" distro_like=""
  if [ -r /etc/os-release ]; then
    distro_id=$( . /etc/os-release && echo "${ID:-}")
    distro_like=$( . /etc/os-release && echo "${ID_LIKE:-}")
  fi
  if [ -z "$distro_id" ]; then
    distro_id=$(lsb_release -si 2>/dev/null || echo unknown)
  fi
  distro_id=${distro_id,,}
  distro_like=${distro_like,,}

  section "Installing required distro packages"

  local family=$distro_id d
  for d in $distro_id $distro_like; do
    case "$d" in
      arch|cachyos|endeavouros|manjaro|garuda|artix) family=arch; break ;;
      opensuse*|suse)                                family=opensuse; break ;;
      ubuntu|debian)                                 family=ubuntu; break ;;
    esac
  done

  case "$family" in
    arch)
      if ! command -v yay >/dev/null 2>&1; then
        echo "yay not found; install it (CachyOS: sudo pacman -S yay) or use --skip-sysdeps."
        return 0
      fi
      yay -S --needed --noconfirm --sudoloop \
        gdb gcc cmake meson ninja pkgconf git \
        wayland wayland-protocols libxkbcommon libinput libliftoff libdisplay-info \
        seatd libdrm mesa hwdata pixman cairo pango \
        libxcb xcb-proto xcb-util xcb-util-keysyms xcb-util-wm xcb-util-errors \
        libxfixes libx11 libxcomposite libxrender xorg-xinput xorg-xwayland \
        pugixml libzip tomlplusplus glaze muparser re2 lcms2 libcanberra libei lua \
        sdbus-cpp libffi iniparser abseil-cpp icu fontconfig libqalculate \
        librsvg libjpeg-turbo libpng libwebp libjxl libheif file \
        pipewire pciutils pam cpio \
        qt6-base qt6-declarative polkit-qt6
      ;;
    opensuse)
      sudo zypper dup --non-interactive --no-recommends
      sudo zypper install --non-interactive --no-recommends \
        gcc-c++ ninja file-devel git meson cmake pugixml-devel librsvg-devel \
        libzip-devel xcb-util-devel \
        "pkgconfig(cairo)" "pkgconfig(egl)" "pkgconfig(gbm)" \
        "pkgconfig(gl)" "pkgconfig(glesv2)" "pkgconfig(libdrm)" \
        "pkgconfig(libinput)" "pkgconfig(libseat)" "pkgconfig(libudev)" \
        "pkgconfig(pango)" "pkgconfig(pangocairo)" "pkgconfig(pixman-1)" \
        "pkgconfig(vulkan)" "pkgconfig(wayland-client)" "pkgconfig(wayland-protocols)" \
        "pkgconfig(wayland-scanner)" "pkgconfig(wayland-server)" "pkgconfig(xcb)" \
        "pkgconfig(xcb-icccm)" "pkgconfig(xcb-renderutil)" "pkgconfig(xkbcommon)" \
        "pkgconfig(xwayland)" "pkgconfig(xcb-errors)" \
        glslang-devel Mesa-libGLESv3-devel tomlplusplus-devel
      ;;
    ubuntu)
      sudo apt-get install -y \
        meson wget build-essential ninja-build cmake-extras cmake gettext gettext-base \
        fontconfig libfontconfig-dev libffi-dev libxml2-dev libdrm-dev \
        libxkbcommon-x11-dev libxkbregistry-dev libxkbcommon-dev libpixman-1-dev \
        libudev-dev libseat-dev seatd libxcb-dri3-dev libegl-dev libgles2 \
        libegl1-mesa-dev glslang-tools libinput-bin libinput-dev libxcb-composite0-dev \
        libavutil-dev libavcodec-dev libavformat-dev libxcb-ewmh2 libxcb-ewmh-dev \
        libxcb-present-dev libxcb-icccm4-dev libxcb-render-util0-dev libxcb-res0-dev \
        libxcb-xinput-dev libtomlplusplus3
      ;;
    *)
      echo "Distro '$distro_id' not recognized; skipping system packages. Install build dependencies yourself."
      ;;
  esac
}

# -----------------------------------------------------------------------------
# CLI
# -----------------------------------------------------------------------------
usage() { sed -n '2,15p' "$SCRIPT_PATH" | sed 's/^# \{0,1\}//'; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --rebuild) rebuild_all=true; shift ;;
    --rebuild-only|--rebuild_only)
      shift
      while [ "$#" -gt 0 ] && [[ "$1" != --* ]]; do
        is_repo "$1" || die "unknown repository '$1' (known: ${REPOS[*]})"
        rebuild_only+=("$1"); shift
      done
      [ ${#rebuild_only[@]} -gt 0 ] || die "--rebuild-only needs at least one repository"
      ;;
    --no-dependents) with_dependents=false; shift ;;
    --lto) ENABLE_LTO=true; shift ;;
    --dry-run|-n) dry_run=true; shift ;;
    --graph) show_graph=true; shift ;;
    --skip-sysdeps) skip_sysdeps=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

# -----------------------------------------------------------------------------
# Run
# -----------------------------------------------------------------------------
mkdir -p "$MANIFEST_DIR" "$STAMP_DIR"
touch "$PENDING_REMOVAL"
build_pkg_map
scan_all_deps

if [ "$show_graph" = true ]; then
  print_graph
  exit 0
fi

setup_toolchain
if [ "$dry_run" = false ]; then
  start_sudo_keepalive
  [ "$skip_sysdeps" = true ] || install_system_deps
fi
check_package_conflicts

# Must run before pulling: it records the commit that is currently installed.
adopt_existing_installs

# Which repos to consider this run.
if [ ${#rebuild_only[@]} -gt 0 ]; then
  for r in "${rebuild_only[@]}"; do FORCE[$r]=1; done
  section "Updating repositories"
  for r in "${rebuild_only[@]}"; do sync_repo "$r"; done
  scan_all_deps
  if [ "$with_dependents" = true ]; then
    mapfile -t selected < <(with_all_dependents "${rebuild_only[@]}")
    for r in "${selected[@]}"; do
      [ -n "${FORCE[$r]:-}" ] || sync_repo "$r"
    done
  else
    selected=("${rebuild_only[@]}")
  fi
  # A dependency this script has never installed (e.g. one upstream just
  # added, like hyprtoolkit-lua for Hyprland) must be cloned and built first,
  # or the requested repos fail to configure.
  while :; do
    added=false
    for r in "${selected[@]}"; do
      for d in ${DEPS[$r]:-}; do
        [[ " ${selected[*]} " == *" $d "* ]] && continue
        [ -f "$STAMP_DIR/$d" ] && continue
        echo "Adding $d: $r depends on it and it isn't installed yet"
        sync_repo "$d"
        selected+=("$d")
        added=true
      done
    done
    [ "$added" = true ] || break
    scan_all_deps
  done
else
  selected=("${REPOS[@]}")
  if [ "$rebuild_all" = true ]; then
    for r in "${REPOS[@]}"; do FORCE[$r]=1; done
  fi
  section "Updating repositories"
  for r in "${selected[@]}"; do sync_repo "$r"; done
fi

# Read dependencies again from the updated sources and order the build.
scan_all_deps
mapfile -t order < <(topo_sort "${selected[@]}")
[ ${#order[@]} -eq ${#selected[@]} ] || die "could not order the build (dependency cycle?)"

if [ "$dry_run" = true ]; then
  section "Would rebuild (in this order)"
fi
for r in "${order[@]}"; do
  process_repo "$r"
done

if [ "$dry_run" = true ]; then
  [ ${#built[@]} -gt 0 ] || echo "  nothing; everything is up to date."
  echo
  echo "Up to date: ${skipped[*]:-none}"
  [ -s "$PENDING_REMOVAL" ] && echo "Old files queued for removal: $(sort -u "$PENDING_REMOVAL" | wc -l)"
  exit 0
fi

remove_old_versions

section "Done"
echo "Rebuilt:    ${built[*]:-nothing}"
echo "Up to date: ${skipped[*]:-none}"
