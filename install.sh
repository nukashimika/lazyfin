#!/usr/bin/env bash
# Build and install Lazyfin from a complete source checkout.
set -eo pipefail
# macOS ships Bash 3.2, where empty arrays are incompatible with nounset.
if (( BASH_VERSINFO[0] >= 5 )); then set -u; fi

say() { printf '%s\n' "$*"; }
warn() { printf 'Warning: %s\n' "$*" >&2; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

prefix=${HOME:-}/.local
jobs=1
if have getconf; then jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf 1); fi
[[ $jobs =~ ^[1-9][0-9]*$ ]] || jobs=1
yes=0; deps=1; check=0; update=1; fallback=0
while (($#)); do
    case $1 in
        --prefix) (($# >= 2)) || die '--prefix requires a path'; prefix=$2; shift ;;
        --jobs|-j) (($# >= 2)) || die '--jobs requires a number'; jobs=$2; shift ;;
        --yes|-y) yes=1 ;;
        --no-deps) deps=0 ;;
        --check) check=1; deps=0 ;;
        --offline) update=0; deps=0 ;;
        --with-mpv) fallback=1 ;;
        --help|-h) cat <<'HELP'
Usage: bash install.sh [options]
  --prefix PATH   Install into PATH/bin (default: ~/.local)
  --jobs N        Parallel build jobs
  --yes, -y       Approve system dependency installation
  --no-deps       Check dependencies without installing packages
  --check         Check prerequisites only; do not build or install
  --offline       Skip package installation and Cabal index update;
                  require all Haskell dependencies to be cached
  --with-mpv      Also require the optional mpv fallback
  --help          Show this help
HELP
            exit 0 ;;
        *) die "Unknown option: $1 (see --help)" ;;
    esac
    shift
done
[[ $jobs =~ ^[1-9][0-9]*$ ]] || die 'Jobs must be a positive integer.'
[[ $prefix = /* ]] || die 'Use an absolute installation prefix.'
os=$(uname -s)
case $os in Linux|Darwin|FreeBSD|OpenBSD|NetBSD|DragonFly) ;; *) die "Unsupported operating system: $os" ;; esac
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
cd "$root"
[[ -f lazyfin.cabal && -f cabal.project && -f vendor/sdl3-hs/sdl3.cabal ]] || die 'Place install.sh in the complete Lazyfin source checkout.'
[[ $EUID != 0 || $check = 1 ]] || die 'Run as a regular user, not root. The installer requests elevation for system packages only.'
# Honour an existing GHCup installation without changing shell startup files.
export PATH="$HOME/.ghcup/bin:$HOME/.cabal/bin:$PATH"
# Common native dependencies; PipeWire is Linux-specific.
modules=(libavcodec libavfilter libavformat libavutil libswresample libswscale libass)
[[ $os != Linux ]] || modules+=(libpipewire-0.3)
if [[ $os = Darwin ]]; then
    for dir in /opt/homebrew/bin /usr/local/bin /opt/local/bin; do
        [[ ! -d $dir ]] || export PATH="$PATH:$dir"
    done
    if ! xcode-select -p >/dev/null 2>&1; then
        die 'Install the Apple command line tools with xcode-select --install, then rerun.'
    fi
elif [[ $os != Linux ]]; then
    export PATH="$PATH:/usr/local/bin:/usr/pkg/bin:/usr/pkg/sbin"
fi
# Preserve user-provided search paths; include common non-system prefixes.
if [[ $os != Linux ]]; then
    for dir in /opt/homebrew/lib/pkgconfig /opt/homebrew/share/pkgconfig /usr/local/lib/pkgconfig /usr/local/share/pkgconfig /opt/local/lib/pkgconfig /usr/pkg/lib/pkgconfig; do
        if [[ -d $dir ]]; then export PKG_CONFIG_PATH="${PKG_CONFIG_PATH:+$PKG_CONFIG_PATH:}$dir"; fi
    done
fi
missing=()
probe() {
    missing=()
    local cmd mod
    for cmd in ghc cabal pkg-config cc; do have "$cmd" || missing+=("$cmd"); done
    if have pkg-config; then
        for mod in "${modules[@]}"; do pkg-config --exists "$mod" || missing+=("$mod (development files)"); done
        pkg-config --atleast-version=3.3.0 sdl3 || missing+=('SDL3 >= 3.3.0 (development files)')
    fi
    if have ghc; then
        local v major minor
        v=$(ghc --numeric-version); IFS=. read -r major minor _ <<< "$v"
        if ((major < 9 || (major == 9 && minor < 6))); then missing+=("GHC >= 9.6 (found $v; 9.10 recommended)"); fi
    fi
    if ((fallback)) && ! have mpv; then missing+=(mpv); fi
}
confirm() {
    ((yes)) && return 0
    [[ -t 0 ]] || die 'Interactive approval unavailable; rerun with --yes or --no-deps.'
    local answer
    read -r -p 'Install these system packages? [y/N] ' answer
    [[ $answer = y || $answer = Y || $answer = yes || $answer = YES ]]
}
install_deps() {
    local manager='' p
    local -a packages=() command=() elevate=()
    # Prefer the distribution package manager; do not add third-party repositories.
    if [[ $os = Darwin ]]; then
        if have brew; then
            manager=brew; packages=(ghc cabal-install pkgconf ffmpeg libass sdl3); command=(brew install)
        elif have port; then
            manager=port; packages=(ghc cabal-install pkgconfig ffmpeg libass libsdl3); command=(port install)
        else
            die 'Install Homebrew (https://brew.sh/) or MacPorts (https://www.macports.org/), or supply dependencies manually.'
        fi
    elif [[ $os = FreeBSD || $os = DragonFly ]]; then
        manager=pkg; packages=(ghc hs-cabal-install pkgconf ffmpeg libass sdl3); command=(pkg install)
    elif [[ $os = OpenBSD ]]; then
        manager=pkg_add; packages=(ghc cabal-install pkgconf ffmpeg libass sdl3); command=(pkg_add)
    elif [[ $os = NetBSD ]]; then
        have pkgin || die 'Install pkgin or supply dependencies through pkgsrc manually.'
        manager=pkgin; packages=(ghc cabal-install pkgconf ffmpeg libass SDL3); command=(pkgin install)
    elif have pacman; then
        manager=pacman; packages=(base-devel ghc cabal-install pkgconf ffmpeg libass libpipewire sdl3)
        command=(pacman -S --needed)
    elif have apt-get; then
        manager=apt; packages=(build-essential ghc cabal-install pkg-config libavcodec-dev libavfilter-dev libavformat-dev libavutil-dev libswresample-dev libswscale-dev libass-dev libpipewire-0.3-dev libsdl3-dev libgmp-dev zlib1g-dev libtinfo-dev)
        command=(apt-get install)
    elif have dnf; then
        manager=dnf; packages=(gcc gcc-c++ make ghc cabal-install pkgconf-pkg-config ffmpeg-free-devel libass-devel pipewire-devel SDL3-devel gmp-devel zlib-devel ncurses-devel)
        command=(dnf install)
        # RPM Fusion users may already have the full FFmpeg development package.
        if have rpm && rpm -q ffmpeg-devel >/dev/null 2>&1; then
            packages[5]=ffmpeg-devel
        fi
    elif have zypper; then
        manager=zypper; packages=(gcc gcc-c++ make ghc cabal-install pkg-config libavcodec-devel libavfilter-devel libavformat-devel libavutil-devel libswresample-devel libswscale-devel libass-devel pipewire-devel SDL3-devel gmp-devel zlib-devel ncurses-devel)
        command=(zypper install)
    elif have apk; then
        manager=apk; packages=(build-base ghc cabal pkgconf ffmpeg-dev libass-dev pipewire-dev sdl3-dev gmp-dev zlib-dev ncurses-dev)
        command=(apk add)
    elif have xbps-install; then
        manager=xbps; packages=(base-devel ghc cabal-install pkg-config ffmpeg-devel libass-devel pipewire-devel SDL3-devel gmp-devel zlib-devel ncurses-devel)
        command=(xbps-install)
    else
        die 'No supported package manager found. Install the missing prerequisites manually and rerun with --no-deps.'
    fi
    # Do not replace a working compiler/toolchain or FFmpeg installation.
    local -a filtered=()
    for p in "${packages[@]}"; do
        case $p in
            ghc) have ghc && continue ;;
            cabal|cabal-install|hs-cabal-install) have cabal && continue ;;
            ffmpeg|ffmpeg-devel|ffmpeg-free-devel|ffmpeg-dev|libav*-dev|libav*-devel|libsw*-dev|libsw*-devel)
                local all=1 mod
                for mod in "${modules[@]:0:6}"; do
                    [[ $mod = libass || $mod = libpipewire-0.3 ]] && continue
                    if ! have pkg-config || ! pkg-config --exists "$mod"; then all=0; fi
                done
                ((all)) && continue ;;
        esac
        filtered+=("$p")
    done
    packages=("${filtered[@]}")
    if ((fallback)) && ! have mpv; then packages+=(mpv); fi
    if [[ $manager = brew ]]; then elevate=(); elif have sudo; then elevate=(sudo); elif have doas; then elevate=(doas); else die 'Neither sudo nor doas is available. Install system packages as an administrator, then rerun with --no-deps.'; fi
    ((${#packages[@]})) || die "No additional packages selected; resolve the reported version or toolchain issue manually."
    say "Package manager: $manager"
    printf 'Packages: %s\n' "${packages[*]}"
    confirm || die 'Dependency installation declined. Nothing was built.'
    # Never refresh pacman's databases in isolation (partial upgrades are unsafe).
    # A stale package database should be resolved by the administrator.
    if ((yes)); then
        case $manager in pacman) command+=(--noconfirm);; apt|dnf|xbps|pkg) command+=(-y);; pkgin) command=(pkgin -y install);; zypper) command+=(--no-confirm);; esac
    fi
    "${elevate[@]}" "${command[@]}" "${packages[@]}" || die 'Package installation failed. Check repository availability and package versions, or install the prerequisites manually.'
}
probe
if ((${#missing[@]})); then
    printf 'Missing or unsuitable prerequisites:\n'; printf '  - %s\n' "${missing[@]}"
    if ((deps)); then install_deps; probe; fi
fi
if ((${#missing[@]})); then
    printf 'Unresolved prerequisites:\n' >&2; printf '  - %s\n' "${missing[@]}" >&2
    die 'Install suitable development packages and GHC/Cabal (GHCup is an alternative: https://www.haskell.org/ghcup/). Older distributions may require newer repositories or a newer distribution.'
fi
say "GHC: $(ghc --numeric-version)"
say "Cabal: $(cabal --numeric-version)"
for mod in "${modules[@]}" sdl3; do say "$mod: $(pkg-config --modversion "$mod")"; done
if ! have mpv; then warn 'mpv is not installed; the external player fallback will be unavailable.'; fi
if ! have ghostty && ! have kitty; then warn 'For in-terminal video, use Ghostty or kitty (including on a remote client).'; fi
((check)) && { say 'Prerequisite checks passed. A successful build is still required to establish compatibility.'; exit 0; }
mkdir -p -- "$prefix/bin"
[[ -w $prefix/bin ]] || die "Cannot write to $prefix/bin; choose a user-writable prefix."
if ((update)); then
    say 'Updating the Haskell package index...'
    cabal update || die 'Cabal index update failed. Check your connection or use --offline with a populated cache.'
fi
args=(--jobs="$jobs")
((update)) || args+=(--offline)
say 'Building Lazyfin (the first build may take some time)...'
cabal build exe:lazyfin "${args[@]}" || die 'Build failed. Review the Cabal/compiler output above; native library or Haskell package versions may be incompatible.'
binary=$(cabal list-bin exe:lazyfin)
[[ -f $binary && -x $binary ]] || die 'Cabal did not produce an executable.'
# Stage on the destination filesystem; leave any previous installation intact
# until the build and copy have both succeeded.
stage=$(mktemp "$prefix/bin/.lazyfin.XXXXXXXX")
trap 'rm -f -- "$stage"' EXIT
cp -- "$binary" "$stage"
chmod 755 "$stage"
[[ ! -d $prefix/bin/lazyfin ]] || die 'Destination is a directory.'
# BSD/macOS mv does not implement GNU -T. Reject symlinks to directories above.
if [[ $os = Linux ]]; then
    mv -fT -- "$stage" "$prefix/bin/lazyfin"
else
    mv -f -- "$stage" "$prefix/bin/lazyfin"
fi
say "Installed: $prefix/bin/lazyfin"
case ":$PATH:" in
    *":$prefix/bin:"*) say 'Run: lazyfin' ;;
    *) printf 'Run: %q\n' "$prefix/bin/lazyfin"; printf 'To make it available in your shell, add:\n  export PATH=%q:"$PATH"\n' "$prefix/bin" ;;
esac
