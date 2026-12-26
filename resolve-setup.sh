#!/usr/bin/env bash
#
# resolve-setup.sh
#
# Installs and configures DaVinci Resolve (Free or Studio) on
# Debian Testing with AMD graphics. Covers the things that otherwise
# make Resolve fail on Debian:
#
#   - missing dependencies and the installer's package check
#   - the bundled GLib/libc++ libraries that collide with the
#     system libpango
#   - OpenCL via Mesa/Rusticl (RUSTICL_ENABLE=radeonsi), without which
#     Resolve finds no GPU
#   - a menu entry that actually passes that environment along
#
# Usage:
#   ./resolve-setup.sh                    look for an installer next to the script
#   ./resolve-setup.sh <file.run|.zip>   point at an installer explicitly
#
# Options:
#   --dry-run          show what would happen, change nothing
#   --check            inspect current state, change nothing
#   --undo             remove wrapper and personal menu entry, bring back
#                      earlier versions (does NOT uninstall Resolve)
#   --restore-libs     move the disabled libraries back into
#                      /opt/resolve/libs
#   --skip-deps        skip package installation
#   --skip-install     do not install Resolve, only configure it
#                      (after an update you already installed)
#   --gpu-driver NAME  Rusticl driver, default: radeonsi
#                      (Intel: iris, fallback: llvmpipe)
#   -y, --yes          assume yes, no prompts
#
# Do not run with sudo - the script calls sudo itself where needed.

set -euo pipefail

# ------------------------------------------------------------- Constants

RESOLVE_ROOT=/opt/resolve
RESOLVE_BIN="$RESOLVE_ROOT/bin/resolve"
RESOLVE_LIBS="$RESOLVE_ROOT/libs"
DISABLED_DIR="$RESOLVE_LIBS/disabled"
WRAPPER=/usr/local/bin/resolve
WRAPPER_BACKUP="$WRAPPER.resolve-setup-backup"

DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
APPDIR="$DATA_HOME/applications"
BACKUPDIR="$DATA_HOME/resolve-setup/backups"
SYSDIRS=(/usr/share/applications /usr/local/share/applications)

# Libraries Resolve ships that the system does better.
# shellcheck disable=SC2034  # via nameref in disable_shadow_libs
SHADOW_LIBS=(libglib-2.0.so libgio-2.0.so libgmodule-2.0.so libgobject-2.0.so)
# shellcheck disable=SC2034  # via nameref in disable_shadow_libs
SHADOW_LIBS_CXX=(libc++.so libc++abi.so)

# Candidates. Alternatives are separated by "|" - the first one apt
# can actually install wins, so the t64 rename is handled either way.
PKGS=(
    "libapr1t64|libapr1"
    "libaprutil1t64|libaprutil1"
    "libasound2t64|libasound2"
    "libglib2.0-0t64|libglib2.0-0"
    libxcb-cursor0 libxcb-composite0 libxcb-xinerama0 libxkbcommon-x11-0
    libc++1
    xdg-utils desktop-file-utils unzip
    xwayland
    mesa-opencl-icd ocl-icd-libopencl1 clinfo
    firmware-amd-graphics
)

# ------------------------------------------------------------- State

DRY_RUN=0
ASSUME_YES=0
SKIP_DEPS=0
SKIP_INSTALL=0
MODE=setup
GPU_DRIVER=radeonsi
INSTALLER=""
TMPDIR_CREATED=""
TMPFILE=""
EDITION="DaVinci Resolve"

RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; BLD=$'\033[1m'; RST=$'\033[0m'
[[ -t 1 ]] || { RED=; GRN=; YEL=; BLD=; RST=; }

info() { printf '%s\n' "  $*"; }
ok()   { printf '%s\n' "${GRN}  OK${RST}   $*"; }
warn() { printf '%s\n' "${YEL}  !${RST}    $*"; }
die()  { printf '\n%s\n' "${RED}Error:${RST} $*" >&2; exit 1; }
step() { printf '\n%s\n' "${BLD}$*${RST}"; }

# First five lines, indented. Not "printf | head": head closes the pipe
# early, and with pipefail a long list would abort the whole script.
excerpt() {
    local total
    sed -n '1,5s/^/       /p' <<<"$1"
    total="$(wc -l <<<"$1")"
    if (( total > 5 )); then
        printf '       ... (%d more)\n' $(( total - 5 ))
    fi
}

# Print the header comment up to the first non-comment line instead
# of guessing fixed line numbers.
show_help() {
    local line
    while IFS= read -r line; do
        [[ $line == '#!'* ]] && continue
        [[ $line == '#'* || -z $line ]] || break
        printf '%s\n' "${line###}" | sed 's/^ //'
    done < "$0"
}

run() {
    if (( DRY_RUN )); then
        printf '%s\n' "  [dry-run] $*"
    else
        "$@"
    fi
}

cleanup() {
    [[ -n $TMPDIR_CREATED && -d $TMPDIR_CREATED ]] && rm -rf "$TMPDIR_CREATED"
    [[ -n $TMPFILE ]] && rm -f "$TMPFILE"
    return 0
}
trap cleanup EXIT

confirm() {
    (( ASSUME_YES )) && return 0
    (( DRY_RUN )) && return 0
    local answer
    read -r -p "  $1 [y/N] " answer
    [[ $answer =~ ^[yY]$ ]]
}

# ------------------------------------------------------------- Arguments

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)      DRY_RUN=1 ;;
        --check)        MODE=check ;;
        --undo)         MODE=undo ;;
        --restore-libs) MODE=restore ;;
        --skip-deps)    SKIP_DEPS=1 ;;
        --skip-install) SKIP_INSTALL=1 ;;
        --gpu-driver)   [[ ${2:-} && ${2:-} != -* ]] \
                            || die "--gpu-driver needs a value, e.g. --gpu-driver radeonsi"
                        GPU_DRIVER="$2"; shift ;;
        -y|--yes)       ASSUME_YES=1 ;;
        -h|--help)      show_help; exit 0 ;;
        -*)             die "Unknown option: $1" ;;
        *)              INSTALLER="$1" ;;
    esac
    shift
done

[[ $EUID -eq 0 ]] && die "Please run as a normal user, not with sudo.
        The script calls sudo itself where it is needed.
        As root the menu entry would end up in /root."

# ============================================================== Functions

have() { command -v "$1" >/dev/null 2>&1; }

# Root is needed for /opt/resolve, /usr/local/bin and apt. Better to
# bail out now than halfway through the work.
require_sudo() {
    (( DRY_RUN )) && return 0
    have sudo || die "sudo is not installed.
        Install it as root:  apt install sudo
        and add user $USER to the sudo group."
    if ! sudo -v; then
        die "No sudo privileges for $USER."
    fi
}

# --- Locate the installer ---------------------------------------------

# Prints "edition, version, type, path" for sorting. The version has to be
# taken out of the name first: on whole paths the directory would decide,
# and on whole names sort -V puts 20.0.1 below 20.0_Linux. The "~" makes a
# beta (20.0b1) older than its release.
installer_key() {
    local name="${1##*/}" edition=0 version
    version="${name%_Linux.*}"
    version="${version#DaVinci_Resolve}"
    if [[ $version == _Studio* ]]; then
        edition=1
        version="${version#_Studio}"
    fi
    version="${version#_}"
    printf '%s\t%s\t%s\t%s\n' "$edition" "${version/b/"~b"}" "${name##*.}" "$1"
}

find_installer() {
    local here candidates=() d f
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

    if [[ -n $INSTALLER ]]; then
        printf '%s\n' "$(readlink -f "$INSTALLER")"
        return 0
    fi

    for d in "$PWD" "$here"; do
        while IFS= read -r f; do
            candidates+=("$f")
        done < <(find "$d" -maxdepth 1 -type f \
                    \( -name 'DaVinci_Resolve*_Linux.run' \
                       -o -name 'DaVinci_Resolve*_Linux.zip' \) 2>/dev/null | sort -u)
    done

    # Drop duplicates (PWD and script dir can be the same)
    mapfile -t candidates < <(printf '%s\n' "${candidates[@]}" | awk 'NF' | sort -u)

    (( ${#candidates[@]} == 0 )) && return 1

    if (( ${#candidates[@]} > 1 )); then
        # Highest version wins, no matter which directory it is in.
        # With Free and Studio side by side Studio wins - in that case pass
        # the installer you want as an argument.
        mapfile -t candidates < <(
            for f in "${candidates[@]}"; do installer_key "$f"; done \
                | sort -t $'\t' -k1,1n -k2,2V -k3,3 | cut -f4-)
        {
            printf '%s\n' "  Multiple installers found:"
            printf '       %s\n' "${candidates[@]##*/}"
        } >&2
    fi
    printf '%s\n' "${candidates[-1]}"
}

# --- Unpack .zip, get at the .run -------------------------------------

# Sets RUN_FILE globally. Deliberately does NOT return via stdout and
# command substitution - that would run this in a subshell and
# TMPDIR_CREATED would never reach the cleanup trap.
extract_run() {
    local src="$1" list
    if [[ $src == *.run ]]; then
        RUN_FILE="$src"
        return 0
    fi

    have unzip || die "unzip is missing. Install it first: sudo apt install unzip"

    # The archive is large, so a dry run only reads its table of contents.
    if (( DRY_RUN )); then
        list="$(unzip -Z1 "$src")" || die "Could not read $src."
        RUN_FILE="$(grep -m1 -E '^([^/]+/)?[^/]+\.run$' <<<"$list" || true)"
        [[ -n $RUN_FILE ]] || die "The archive contains no .run file."
        info "[dry-run] would extract $(basename "$RUN_FILE") from $(basename "$src")"
        return 0
    fi

    TMPDIR_CREATED="$(mktemp -d)"
    info "Extracting $(basename "$src") ..."
    unzip -q -o "$src" -d "$TMPDIR_CREATED" \
        || die "Could not extract $src."
    RUN_FILE="$(find "$TMPDIR_CREATED" -maxdepth 2 -name '*.run' -type f | head -1)"
    [[ -n $RUN_FILE ]] || die "The archive contains no .run file."
    chmod +x "$RUN_FILE"
    info "Extracted: $(basename "$RUN_FILE")"
}

detect_edition() {
    if [[ $(basename "$1") == *Studio* ]]; then
        EDITION="DaVinci Resolve Studio"
    else
        EDITION="DaVinci Resolve"
    fi
}

# --- Packages ---------------------------------------------------------

# apt-cache show also succeeds for purely virtual packages such as
# libasound2 after the t64 rename, which then fail to install. Only a
# real installation candidate counts.
pkg_installable() {
    local cand
    cand="$(LC_ALL=C apt-cache policy "$1" 2>/dev/null | sed -n 's/^ *Candidate: //p')"
    [[ -n $cand && $cand != "(none)" ]]
}

install_deps() {
    local available=() skipped=() alts=() entry chosen p
    have apt-get || { warn "No apt found - skipping the package step."; return 0; }

    # Refresh first - the selection below depends on what the index offers.
    if ! run sudo apt-get update -qq; then
        warn "apt-get update failed - continuing with the existing index."
    fi

    for entry in "${PKGS[@]}"; do
        chosen=""
        IFS='|' read -r -a alts <<< "$entry"
        for p in "${alts[@]}"; do
            if pkg_installable "$p"; then chosen="$p"; break; fi
        done
        if [[ -n $chosen ]]; then
            available+=("$chosen")
        else
            skipped+=("${alts[0]}")
        fi
    done
    # Every single package unavailable is implausible - that is a
    # detection failure, not reality. Hand the list to apt anyway and
    # let it decide.
    if (( ${#available[@]} == 0 )); then
        warn "No package looked installable - that is almost certainly a"
        warn "detection problem, not your system. Letting apt decide instead."
        for entry in "${PKGS[@]}"; do
            IFS='|' read -r -a alts <<< "$entry"
            available+=("${alts[0]}")
        done
        skipped=()
    fi

    if (( ${#skipped[@]} )); then
        info "Not offered by your sources, skipped: ${skipped[*]}"
        # This one matters on AMD: without the firmware the kernel driver
        # may not bring the GPU up at all.
        if [[ " ${skipped[*]} " == *" firmware-amd-graphics "* ]]; then
            warn "firmware-amd-graphics is missing. On Debian it lives in the"
            warn "non-free-firmware component - enable it in your sources and"
            warn "install the package, otherwise the GPU may not initialise."
        fi
    fi

    info "Installing: ${available[*]}"
    if (( DRY_RUN )); then
        info "[dry-run] sudo apt-get install -y ${available[*]}"
        return 0
    fi

    # Everything at once first. If that trips over a single name
    # (purely virtual package, a rename), retry one by one so the
    # rest still gets installed.
    if sudo apt-get install -y "${available[@]}"; then
        ok "Packages installed"
        return 0
    fi

    warn "Bulk install failed - retrying one by one."
    local failed=()
    for p in "${available[@]}"; do
        sudo apt-get install -y "$p" >/dev/null 2>&1 || failed+=("$p")
    done
    if (( ${#failed[@]} )); then
        warn "Not installable: ${failed[*]}"
        warn "If Resolve starts later on, this is usually harmless."
    else
        ok "Packages installed"
    fi
}

# --- Install Resolve --------------------------------------------------

install_resolve() {
    local run_file="$1"
    info "Launching the installer. The package check is bypassed"
    info "(SKIP_PACKAGE_CHECK=1); the licence dialog appears as a window."
    run sudo env SKIP_PACKAGE_CHECK=1 "$run_file" -i
    [[ -x $RESOLVE_BIN ]] || (( DRY_RUN )) \
        || die "$RESOLVE_BIN is missing after the installer - was it cancelled?"
}

# --- Defuse the bundled libraries -------------------------------------

# Returns 0 = moved something, 1 = nothing there, 2 = at least one file
# could not be moved. Callers use the result, and that switches off set -e
# in here - so every command that can fail is checked explicitly.
disable_shadow_libs() {
    local -n libs=$1
    local pattern f files=() result=0
    shopt -s nullglob
    for pattern in "${libs[@]}"; do
        for f in "$RESOLVE_LIBS/$pattern"*; do
            [[ -f $f || -L $f ]] && files+=("$f")
        done
    done
    shopt -u nullglob
    (( ${#files[@]} )) || return 1

    run sudo mkdir -p "$DISABLED_DIR" || return 2
    for f in "${files[@]}"; do
        if ! run sudo mv "$f" "$DISABLED_DIR/"; then
            warn "could not be moved: $f"
            result=2
        elif (( ! DRY_RUN )); then
            info "moved: $(basename "$f")"
        fi
    done
    return "$result"
}

move_shadow_libs() {
    local rc=0
    disable_shadow_libs "$1" || rc=$?
    case $rc in
        1) info "nothing to move (already done)" ;;
        2) die "The bundled libraries are still active in $RESOLVE_LIBS.
        Resolve will not start like this. Fix the cause, then run again
        with --skip-install --skip-deps." ;;
    esac
}

# ldd -r resolves relocations too and therefore reports exactly the
# "undefined symbol" cases that kill Resolve on startup. It exits with 0
# even if a library is missing, so the text decides; the exit code only
# tells whether ldd could read the file at all.
LINK_ERROR=""
LINK_MISSING=""
LINK_UNDEF=""
check_linking() {
    local out rc=0
    LINK_ERROR="" LINK_MISSING="" LINK_UNDEF=""
    if [[ ! -x $RESOLVE_BIN ]]; then
        LINK_ERROR="$RESOLVE_BIN is missing or not executable"
        return 0
    fi
    out="$(LC_ALL=C ldd -r "$RESOLVE_BIN" 2>&1)" || rc=$?
    LINK_MISSING="$(grep 'not found' <<<"$out" | sed 's/^[[:space:]]*//' || true)"
    LINK_UNDEF="$(grep -iE 'undefined symbol|not defined in file' <<<"$out" || true)"
    if (( rc )) && [[ -z $LINK_MISSING$LINK_UNDEF ]]; then
        LINK_ERROR="${out:-ldd: exit code $rc}"
    fi
}

report_linking() {
    if [[ -n $LINK_ERROR ]]; then
        warn "Libraries could not be checked:"
        excerpt "$LINK_ERROR"
    fi
    if [[ -n $LINK_MISSING ]]; then
        warn "Missing libraries - install the packages that provide them:"
        excerpt "$LINK_MISSING"
    fi
    if [[ -n $LINK_UNDEF ]]; then
        warn "Unresolved symbols:"
        excerpt "$LINK_UNDEF"
    fi
    if [[ -z $LINK_ERROR$LINK_MISSING$LINK_UNDEF ]]; then
        ok "All libraries found, all symbols resolve"
    fi
}

fix_libraries() {
    if [[ ! -d $RESOLVE_LIBS ]]; then
        (( DRY_RUN )) && { info "[dry-run] $RESOLVE_LIBS does not exist yet"; return 0; }
        warn "$RESOLVE_LIBS not found - skipped."
        return 0
    fi

    info "Removing the GLib family from $RESOLVE_LIBS"
    move_shadow_libs SHADOW_LIBS

    check_linking
    # A missing library leaves unresolved C++ symbols behind as well, and
    # moving libc++ would not help then.
    if [[ -z $LINK_MISSING ]] \
            && grep -qi 'libc++\|__cxa\|_ZNSt\|_ZNKSt' <<<"$LINK_UNDEF"; then
        report_linking
        info "Looks like the bundled libc++ libraries, moving those as well."
        move_shadow_libs SHADOW_LIBS_CXX
        check_linking
    fi
    report_linking
}

# --- OpenCL -----------------------------------------------------------

# Reads clinfo output and prints "<image support><TAB><name>" for every
# Rusticl device. clinfo lists all platforms once up front, then each one
# again with its devices. The "NULL platform" part at the end repeats
# device names without their properties and has to stay out.
rusticl_devices() {
    awk '
        function flush() {
            if (name != "") print (image == "" ? "?" : image) "\t" name
            name = image = ""
        }
        /^NULL platform/    { exit }
        /^ *Platform Name / { flush(); rusticl = (tolower($0) ~ /rusticl/) }
        /^ *Device Name /   { flush()
                              if (rusticl) { sub(/^ *Device Name +/, ""); name = $0 } }
        /^ *Image support / { if (name != "") image = $3 }
        END                 { flush() }'
}

check_opencl() {
    if ! have clinfo; then
        warn "clinfo not installed - cannot verify OpenCL."
        return 1
    fi
    local out devices image name usable=0
    out="$(RUSTICL_ENABLE=$GPU_DRIVER LC_ALL=C clinfo 2>/dev/null || true)"

    if ! grep -qiE '^ *Platform Name .*rusticl' <<<"$out"; then
        warn "Rusticl reports no platform with RUSTICL_ENABLE=$GPU_DRIVER."
        warn "Without it Resolve finds no GPU. Check with:"
        warn "  RUSTICL_ENABLE=$GPU_DRIVER clinfo | head -30"
        return 1
    fi

    # The platform shows up even when the driver finds no GPU at all.
    devices="$(rusticl_devices <<<"$out")"
    if [[ -z $devices ]]; then
        warn "Rusticl is installed, but RUSTICL_ENABLE=$GPU_DRIVER yields no device."
        warn "Resolve finds no GPU like this. Does the driver match your GPU"
        warn "(--gpu-driver), and are you allowed to access /dev/dri/render*?"
        return 1
    fi
    ok "Rusticl platform present"

    while IFS=$'\t' read -r image name; do
        if [[ $image == Yes ]]; then
            ok "Device: $name - image support: yes"
            usable=1
        else
            warn "Device: $name - image support: ${image,,}"
        fi
    done <<<"$devices"

    if (( ! usable )); then
        warn "No Rusticl device reports image support - Resolve usually rejects"
        warn "such devices. Check in full with:"
        warn "  RUSTICL_ENABLE=$GPU_DRIVER clinfo | grep -i 'image support'"
    fi
    return 0
}

# --- Backups ----------------------------------------------------------

# Prints $1, or $1.1, $1.2 ... - the first name that is not taken yet, so
# a backup never overwrites an earlier one.
free_name() {
    local name="$1" n=0
    while [[ -e $name || -L $name ]]; do
        n=$((n + 1))
        name="$1.$n"
    done
    printf '%s\n' "$name"
}

desktop_backup_name() {
    free_name "$BACKUPDIR/$1.$(date +%Y%m%d%H%M%S)"
}

# --- Wrapper ----------------------------------------------------------

render_wrapper() {
    cat <<WRAPPER_EOF
#!/bin/sh
# Starts DaVinci Resolve with the environment it needs on Debian
# with AMD graphics. Generated by resolve-setup.sh.
#
#   RUSTICL_ENABLE  exposes the GPU to OpenCL via Mesa/Rusticl
#   QT_QPA_PLATFORM Resolve does not run on native Wayland
export RUSTICL_ENABLE=$1
export QT_QPA_PLATFORM=xcb
exec "$RESOLVE_BIN" "\$@"
WRAPPER_EOF
}

# The comment above identifies the wrapper, in either language. A symlink
# is never ours.
wrapper_is_ours() {
    [[ -f $1 && ! -L $1 ]] || return 1
    grep -qaE '^# .*(Generated by|Erzeugt von) resolve-setup(\.de)?\.sh\.' "$1" 2>/dev/null
}

wrapper_driver() {
    [[ -f $WRAPPER && -r $WRAPPER && ! -L $WRAPPER ]] || return 0
    sed -nE "/^export RUSTICL_ENABLE=[\"']?([^\"'[:space:]]+).*/{s//\1/p;q}" "$WRAPPER"
}

# none      nothing there
# ours      written by this script, unchanged (comments aside)
# modified  written by this script and edited since
# foreign   anything else
wrapper_state() {
    if [[ ! -e $WRAPPER && ! -L $WRAPPER ]]; then
        echo none
    elif ! wrapper_is_ours "$WRAPPER"; then
        echo foreign
    elif cmp -s <(render_wrapper "$(wrapper_driver)" | grep -v '^#') \
                <(grep -v '^#' "$WRAPPER"); then
        echo ours
    else
        echo modified
    fi
}

create_wrapper() {
    local state bak=""
    state="$(wrapper_state)"
    if [[ $state == foreign || $state == modified ]]; then
        bak="$(free_name "$WRAPPER_BACKUP")"
        warn "There already is a different $WRAPPER."
        info "It is kept as $bak"
    fi

    if (( DRY_RUN )); then
        info "[dry-run] would write $WRAPPER (RUSTICL_ENABLE=$GPU_DRIVER)"
        return 0
    fi

    TMPFILE="$(mktemp)"
    render_wrapper "$GPU_DRIVER" > "$TMPFILE"
    if [[ -n $bak ]]; then
        sudo mv "$WRAPPER" "$bak" || die "Could not back up $WRAPPER - left unchanged."
    fi
    if ! sudo install -m 0755 "$TMPFILE" "$WRAPPER"; then
        [[ -z $bak ]] || sudo mv "$bak" "$WRAPPER" || true
        die "Could not write $WRAPPER."
    fi
    rm -f "$TMPFILE"
    TMPFILE=""
    ok "$WRAPPER created (RUSTICL_ENABLE=$GPU_DRIVER)"
}

# --- Menu entry -------------------------------------------------------

# Does this line start program $2 directly - quoted or not, optionally
# behind "env VAR=..."? A mention in an argument or a longer name does not
# count. Leaves what follows the program (field codes like %u) in EXEC_ARGS.
EXEC_ARGS=""
exec_starts() {
    local ws='[[:space:]]+' var='[A-Za-z_][A-Za-z0-9_]*=' env
    env="(/usr/bin/|/bin/)?env(${ws}(${var}[^[:space:]\"]*|\"${var}([^\"\\\\]|\\\\.)*\"))*${ws}"
    [[ $1 =~ ^Exec[[:space:]]*=[[:space:]]*($env)?("$2"|\""$2"\")($ws(.*))?$ ]] || return 1
    EXEC_ARGS="${BASH_REMATCH[-1]}"
}

# Same question for a whole desktop file. Its main Exec= decides, not the
# ones in additional [Desktop Action ...] groups.
desktop_starts() {
    local line group=""
    grep -qF "$2" "$1" 2>/dev/null || return 1
    while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line == '['* ]]; then
            group="$line"
        elif [[ $group == '[Desktop Entry]'* && $line =~ ^Exec[[:space:]]*= ]]; then
            exec_starts "$line" "$2"
            return
        fi
    done < "$1"
    return 1
}

# /usr/local/share takes precedence over /usr/share if both provide the
# same file name, as it does on the desktop.
find_desktop_files() {
    local i f
    for (( i = ${#SYSDIRS[@]} - 1; i >= 0; i-- )); do
        [[ -d ${SYSDIRS[i]} ]] || continue
        while IFS= read -r f; do
            if desktop_starts "$f" "$RESOLVE_BIN"; then printf '%s\n' "$f"; fi
        done < <(grep -rlF "$RESOLVE_BIN" "${SYSDIRS[i]}" --include='*.desktop' 2>/dev/null | sort)
    done
}

# The menu entry built from system file $1, or a generic one without it.
render_desktop() {
    local line
    if [[ -z $1 ]]; then
        cat <<EOF
[Desktop Entry]
Type=Application
Name=$EDITION
Comment=Video editing and color grading
Exec=$WRAPPER %u
Icon=$RESOLVE_ROOT/graphics/DV_Resolve.png
Terminal=false
Categories=AudioVideo;Video;AudioVideoEditing;
EOF
        return 0
    fi
    while IFS= read -r line || [[ -n $line ]]; do
        if exec_starts "$line" "$RESOLVE_BIN"; then
            # An "env VAR=..." prefix is dropped, field codes like %u survive.
            line="Exec=$WRAPPER${EXEC_ARGS:+ $EXEC_ARGS}"
        elif [[ $line =~ ^DBusActivatable[[:space:]]*=[[:space:]]*true ]]; then
            # D-Bus activation bypasses Exec= entirely.
            line="DBusActivatable=false"
        fi
        printf '%s\n' "$line"
    done < "$1"
}

# Writes the entry for system file $1 (may be empty) to $2. The new file is
# complete before it replaces anything, and whatever was there before is
# backed up first.
install_desktop() {
    local src="$1" dst="$2" bak
    if (( DRY_RUN )); then
        if [[ -e $dst || -L $dst ]]; then
            info "[dry-run] would back up the existing $dst"
        fi
        info "[dry-run] would write $dst with Exec=$WRAPPER"
        return 0
    fi

    TMPFILE="$(mktemp "$APPDIR/.resolve-setup.XXXXXX")"
    render_desktop "$src" > "$TMPFILE"
    chmod 0644 "$TMPFILE"
    desktop_starts "$TMPFILE" "$WRAPPER" \
        || die "The new menu entry does not start $WRAPPER - $dst left unchanged."

    if [[ ! -L $dst ]] && cmp -s "$TMPFILE" "$dst"; then
        rm -f "$TMPFILE"
        TMPFILE=""
        ok "Already up to date: $dst"
        return 0
    fi
    if [[ -e $dst || -L $dst ]]; then
        bak="$(desktop_backup_name "$(basename "$dst")")"
        { mkdir -p "$BACKUPDIR" && cp -a "$dst" "$bak"; } \
            || die "Could not back up $dst - left unchanged."
        info "backed up to $bak"
    fi
    mv -f "$TMPFILE" "$dst"
    TMPFILE=""
    ok "Written: $dst"
    grep -E '^Exec=' "$dst" | sed 's/^/       /'
}

setup_desktop() {
    local files=() src base seen="/"
    mapfile -t files < <(find_desktop_files)
    run mkdir -p "$APPDIR"

    if (( ${#files[@]} == 0 )); then
        warn "No system desktop file starts $RESOLVE_BIN directly - creating one."
        install_desktop "" "$APPDIR/davinci-resolve.desktop"
    fi
    for src in "${files[@]}"; do
        base="$(basename "$src")"
        [[ $seen == *"/$base/"* ]] && continue
        seen+="$base/"
        info "Source: $src"
        install_desktop "$src" "$APPDIR/$base"
    done

    if have update-desktop-database; then
        run update-desktop-database "$APPDIR"
    else
        warn "desktop-file-utils missing - the menu may only update after re-login."
    fi
}

# ============================================================== Modes

check_wrapper() {
    local state exports
    state="$(wrapper_state)"
    if [[ $state == none ]]; then
        warn "No wrapper at $WRAPPER"
        return 0
    fi
    if [[ -L $WRAPPER ]]; then
        warn "$WRAPPER is a link to $(readlink "$WRAPPER"), not the wrapper."
        return 0
    fi
    if [[ ! -r $WRAPPER ]]; then
        warn "$WRAPPER exists but cannot be read."
        return 0
    fi
    case $state in
        ours)     ok "Wrapper: $WRAPPER" ;;
        modified) ok "Wrapper: $WRAPPER (edited since)" ;;
        foreign)  warn "$WRAPPER does not come from this script." ;;
    esac
    [[ -x $WRAPPER ]] || warn "$WRAPPER is not executable."
    exports="$(grep -aE '^export' "$WRAPPER" || true)"
    if [[ -n $exports ]]; then
        excerpt "$exports"
    else
        warn "It sets no environment variables - Resolve finds no GPU that way."
    fi
}

check_process() {
    local pid envout rusticl qt
    # Anchored, or an editor or shell with that path as an argument matches too.
    pid="$(pgrep -u "$(id -u)" -f "^$RESOLVE_BIN( |\$)" 2>/dev/null | head -1 || true)"
    if [[ -z $pid ]]; then
        info "Resolve is not running right now."
        return 0
    fi
    if ! envout="$( { tr '\0' '\n' < "/proc/$pid/environ"; } 2>/dev/null )"; then
        warn "Resolve is running (PID $pid), but its environment cannot be read."
        return 0
    fi
    rusticl="$(sed -n 's/^RUSTICL_ENABLE=//p' <<<"$envout")"
    qt="$(sed -n 's/^QT_QPA_PLATFORM=//p' <<<"$envout")"
    info "     RUSTICL_ENABLE=${rusticl:-(not set)}"
    info "     QT_QPA_PLATFORM=${qt:-(not set)}"

    if [[ -z $rusticl ]]; then
        warn "Resolve is running without RUSTICL_ENABLE - started around the wrapper."
    elif [[ $rusticl != "$GPU_DRIVER" ]]; then
        warn "RUSTICL_ENABLE differs from the expected value $GPU_DRIVER - started"
        warn "around the wrapper, or before it was changed."
    fi
    if [[ $qt != xcb ]]; then
        warn "QT_QPA_PLATFORM is not xcb - Resolve does not run on native Wayland."
    fi
    if [[ $rusticl == "$GPU_DRIVER" && $qt == xcb ]]; then
        ok "The environment reached the running process."
    fi
}

do_check() {
    step "State"

    # Use the driver actually recorded in the wrapper, not the default.
    local from_wrapper
    from_wrapper="$(wrapper_driver)"
    [[ -n $from_wrapper ]] && GPU_DRIVER="$from_wrapper"

    if [[ -x $RESOLVE_BIN ]]; then
        ok "Resolve installed: $RESOLVE_BIN"
    else
        warn "No Resolve at $RESOLVE_BIN"
    fi

    check_wrapper

    if [[ -d $DISABLED_DIR ]]; then
        ok "Disabled libraries: $(find "$DISABLED_DIR" -type f | wc -l) file(s)"
    else
        warn "No $DISABLED_DIR - bundled libraries may still be active"
    fi

    check_linking
    report_linking

    check_opencl || true

    if compgen -G "$RESOLVE_LIBS/libOpenCL*" >/dev/null 2>&1; then
        warn "Resolve ships its own ICD loader:"
        find "$RESOLVE_LIBS" -maxdepth 1 -name 'libOpenCL*' | sed 's/^/       /'
        warn "Harmless as long as the GPU is detected. If the list in Resolve"
        warn "stays empty, move these files to $DISABLED_DIR."
    fi

    step "Menu entry"
    local found=0 f
    shopt -s nullglob
    for f in "$APPDIR"/*.desktop; do
        desktop_starts "$f" "$WRAPPER" || continue
        found=1
        ok "$f"
        grep -E '^Exec|^DBusActivatable' "$f" | sed 's/^/       /'
    done
    shopt -u nullglob
    (( found )) || warn "No menu entry under $APPDIR starts the wrapper"

    step "Running process"
    check_process
}

do_restore_libs() {
    step "Moving libraries back"
    if [[ ! -d $DISABLED_DIR ]]; then
        warn "$DISABLED_DIR does not exist - nothing to do."
        return 0
    fi
    local f files=() kept=()
    shopt -s nullglob
    files=("$DISABLED_DIR"/*)
    shopt -u nullglob
    if (( ${#files[@]} == 0 )); then
        info "Directory was empty."
        return 0
    fi

    for f in "${files[@]}"; do
        # After an update the installer has put its own, newer files here.
        if [[ -e $RESOLVE_LIBS/${f##*/} || -L $RESOLVE_LIBS/${f##*/} ]]; then
            kept+=("${f##*/}")
            continue
        fi
        run sudo mv "$f" "$RESOLVE_LIBS/"
        (( DRY_RUN )) || info "restored: ${f##*/}"
    done
    if (( ${#kept[@]} )); then
        warn "Already present in $RESOLVE_LIBS, probably from an update."
        warn "Those stay active, the older versions stay in $DISABLED_DIR:"
        printf '       %s\n' "${kept[@]}"
    fi
    warn "Resolve will most likely stop starting on Debian now."
    warn "To undo: run this script again with --skip-install --skip-deps."
}

# Newest backup of menu entry $1 that does not start the wrapper, i.e. one
# that was not generated by this script.
personal_desktop_backup() {
    local f found=""
    [[ -d $BACKUPDIR ]] || return 0
    while IFS= read -r f; do
        desktop_starts "$f" "$WRAPPER" || found="$f"
    done < <(find "$BACKUPDIR" -maxdepth 1 -name "$1.[0-9]*" | sort -V)
    printf '%s' "$found"
}

personal_wrapper_backup() {
    local name="$WRAPPER_BACKUP" n=0 found=""
    while [[ -e $name || -L $name ]]; do
        wrapper_is_ours "$name" || found="$name"
        n=$((n + 1))
        name="$WRAPPER_BACKUP.$n"
    done
    printf '%s' "$found"
}

# A menu entry that starts the wrapper is useless without it. It may have
# been edited, though, so it moves to the backups instead of being deleted.
undo_desktop() {
    local base previous bak
    base="$(basename "$1")"
    previous="$(personal_desktop_backup "$base")"
    bak="$(desktop_backup_name "$base")"
    run mkdir -p "$BACKUPDIR"
    run mv "$1" "$bak"
    (( DRY_RUN )) || info "removed: $1 (copy: $bak)"
    if [[ -n $previous ]]; then
        run mv "$previous" "$1"
        (( DRY_RUN )) || info "restored your earlier version: $1"
    fi
}

undo_wrapper() {
    local previous bak
    previous="$(personal_wrapper_backup)"
    case $1 in
        ours)
            run sudo rm -v "$WRAPPER" ;;
        modified)
            bak="$(free_name "$WRAPPER_BACKUP")"
            run sudo mv "$WRAPPER" "$bak"
            info "$WRAPPER had been edited, copy: $bak" ;;
    esac
    if [[ -n $previous ]]; then
        run sudo mv "$previous" "$WRAPPER"
        (( DRY_RUN )) || info "restored your earlier version: $WRAPPER"
    fi
}

do_undo() {
    step "Teardown (Resolve itself stays installed)"
    local state f entries=()
    state="$(wrapper_state)"
    if [[ $state == foreign ]]; then
        warn "$WRAPPER does not come from this script. It stays,"
        warn "and so do the menu entries that start it."
    else
        shopt -s nullglob
        entries=("$APPDIR"/*.desktop)
        shopt -u nullglob
        for f in "${entries[@]}"; do
            desktop_starts "$f" "$WRAPPER" || continue
            undo_desktop "$f"
        done
        undo_wrapper "$state"
    fi
    if have update-desktop-database && [[ -d $APPDIR ]]; then
        run update-desktop-database "$APPDIR"
    fi
    info "Backups remain in $BACKUPDIR."
    info "Libraries in $DISABLED_DIR were not moved back."
    ok "Done."
}

# ============================================================== Main flow

case $MODE in
    check)   do_check;        exit 0 ;;
    undo)    do_undo;         exit 0 ;;
    restore) do_restore_libs; exit 0 ;;
esac

step "DaVinci Resolve - setup for Debian with AMD graphics"
(( DRY_RUN )) && warn "Dry run - nothing will be changed."

# --- Umgebung pruefen

step "0. Environment"

require_sudo
(( DRY_RUN )) || ok "sudo privileges available"

if [[ ${XDG_SESSION_TYPE:-} == wayland ]]; then
    warn "Wayland session detected. Resolve only runs through Xwayland"
    warn "(QT_QPA_PLATFORM=xcb is set). If it misbehaves, pick an X11 session."
else
    ok "Session: ${XDG_SESSION_TYPE:-unknown}"
fi

if have glxinfo; then
    renderer="$(grep -m1 'OpenGL renderer' <<<"$(LC_ALL=C glxinfo -B 2>/dev/null)" || true)"
    [[ -n $renderer ]] && info "${renderer#*: }"
fi

# --- Installer bestimmen

RUN_FILE=""
if (( SKIP_INSTALL )); then
    info "Installation skipped (--skip-install)."
    [[ -x $RESOLVE_BIN ]] || die "Resolve is not installed - run without --skip-install."
    # You cannot reliably tell the edition from an existing install -
    # when in doubt, claim nothing.
    if grep -qri 'Resolve Studio' "$RESOLVE_ROOT" "${SYSDIRS[0]}" \
            --include='*.desktop' 2>/dev/null; then
        EDITION="DaVinci Resolve Studio"
    else
        EDITION="DaVinci Resolve"
    fi
else
    step "1. Locating the installer"
    [[ -z $INSTALLER || -f $INSTALLER ]] \
        || die "File not found: $INSTALLER"
    if ! src="$(find_installer)"; then
        die "No installer found.
        Put DaVinci_Resolve[_Studio]_<version>_Linux.run or .zip next to
        this script, or pass it as an argument:
            $0 ~/Downloads/DaVinci_Resolve_Studio_21.1_Linux.zip"
    fi
    detect_edition "$src"
    ok "Found: $(basename "$src")"
    info "Edition: $EDITION"

    extract_run "$src"

    if [[ -x $RESOLVE_BIN ]]; then
        warn "A version is already installed under $RESOLVE_ROOT."
        confirm "Install over the existing installation?" \
            || die "Aborted."
    fi
fi

# --- Pakete

if (( SKIP_DEPS )); then
    info "Package installation skipped (--skip-deps)."
else
    step "2. Dependencies"
    install_deps
fi

# --- Installation

if (( ! SKIP_INSTALL )); then
    step "3. Installing Resolve"
    install_resolve "$RUN_FILE"
    [[ -x $RESOLVE_BIN ]] && ok "Installed into $RESOLVE_ROOT"
fi

# --- Bibliotheken

step "4. Defusing the bundled libraries"
fix_libraries

# --- OpenCL

step "5. OpenCL / Rusticl"
check_opencl || warn "Continuing - the menu entry is set up regardless."

# --- Wrapper and menu

step "6. Launch wrapper"
create_wrapper

step "7. Menu entry"
setup_desktop

case ":$PATH:" in
    *":/usr/local/bin:"*) ;;
    *) warn "/usr/local/bin is not in your PATH - the menu entry works"
       warn "anyway, but in a terminal give the full path $WRAPPER." ;;
esac

# --- Abschluss

step "Done"
cat <<EOF
  $EDITION is set up.

  Start it:
      resolve                      (terminal)
      or from the application menu

  Then verify the GPU is actually detected:
      $0 --check
      In Resolve: Preferences -> System -> Memory and GPU

  If the GPU list stays empty:
      RUSTICL_ENABLE=$GPU_DRIVER $RESOLVE_BIN
      grep -iE 'gpuconfig|opencl' ~/.local/share/DaVinciResolve/logs/ResolveDebug.txt | tail -20

  Note on the free edition: no H.264/H.265 import and no AAC.
  Transcode your footage first, for example:
      ffmpeg -i in.mp4 -c:v dnxhd -profile:v dnxhr_hq -c:a pcm_s16le \\
             -pix_fmt yuv422p out.mov
EOF
