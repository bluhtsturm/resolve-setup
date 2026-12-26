#!/usr/bin/env bash
#
# resolve-setup.de.sh
#
# Installiert und konfiguriert DaVinci Resolve (Free oder Studio) auf
# Debian Testing mit AMD-Grafik. Deckt die Punkte ab, die Resolve auf
# Debian sonst scheitern lassen:
#
#   - fehlende Abhaengigkeiten und der Paketcheck des Installers
#   - die mitgelieferten GLib-/libc++-Bibliotheken, die mit dem
#     System-libpango kollidieren
#   - OpenCL ueber Mesa/Rusticl (RUSTICL_ENABLE=radeonsi), ohne das
#     Resolve keine GPU findet
#   - ein Menueeintrag, der diese Umgebung auch wirklich mitgibt
#
# Aufruf:
#   ./resolve-setup.de.sh                    Installer im Verzeichnis suchen
#   ./resolve-setup.de.sh <datei.run|.zip>   Installer explizit angeben
#
# Optionen:
#   --dry-run          nur anzeigen, was passieren wuerde
#   --check            Zustand pruefen, nichts aendern
#   --undo             Wrapper und Menueeintrag entfernen, fruehere Fassungen
#                      zurueckholen (deinstalliert Resolve NICHT)
#   --restore-libs     verschobene Bibliotheken nach /opt/resolve/libs
#                      zurueckholen
#   --skip-deps        Paketinstallation ueberspringen
#   --skip-install     Resolve nicht installieren, nur konfigurieren
#                      (nach einem Update, das schon eingespielt ist)
#   --gpu-driver NAME  Rusticl-Treiber, Standard: radeonsi
#                      (Intel: iris, Fallback: llvmpipe)
#   -y, --yes          keine Rueckfragen
#
# Nicht mit sudo starten - das Skript ruft sudo selbst auf, wo noetig.

set -euo pipefail

# ------------------------------------------------------------- Konstanten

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

# Bibliotheken, die Resolve mitbringt und die das System besser kann.
# shellcheck disable=SC2034  # via nameref in disable_shadow_libs
SHADOW_LIBS=(libglib-2.0.so libgio-2.0.so libgmodule-2.0.so libgobject-2.0.so)
# shellcheck disable=SC2034  # via nameref in disable_shadow_libs
SHADOW_LIBS_CXX=(libc++.so libc++abi.so)

# Kandidaten. Alternativen mit "|" getrennt - es gewinnt der erste
# Name, den apt wirklich installieren kann, damit ist die t64-Umbenennung
# in beide Richtungen abgedeckt.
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

# ------------------------------------------------------------- Zustand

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
die()  { printf '\n%s\n' "${RED}Fehler:${RST} $*" >&2; exit 1; }
step() { printf '\n%s\n' "${BLD}$*${RST}"; }

# Die ersten fuenf Zeilen, eingerueckt. Nicht "printf | head": head schliesst
# die Pipe vorzeitig, eine lange Liste braeche mit pipefail das Skript ab.
excerpt() {
    local total
    sed -n '1,5s/^/       /p' <<<"$1"
    total="$(wc -l <<<"$1")"
    if (( total > 5 )); then
        printf '       ... (%d weitere)\n' $(( total - 5 ))
    fi
}

# Kopfkommentar bis zur ersten Nicht-Kommentarzeile ausgeben, statt
# feste Zeilennummern zu raten.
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
    read -r -p "  $1 [j/N] " answer
    [[ $answer =~ ^([jJ]|[yY])$ ]]
}

# ------------------------------------------------------------- Argumente

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)      DRY_RUN=1 ;;
        --check)        MODE=check ;;
        --undo)         MODE=undo ;;
        --restore-libs) MODE=restore ;;
        --skip-deps)    SKIP_DEPS=1 ;;
        --skip-install) SKIP_INSTALL=1 ;;
        --gpu-driver)   [[ ${2:-} && ${2:-} != -* ]] \
                            || die "--gpu-driver braucht einen Wert, z.B. --gpu-driver radeonsi"
                        GPU_DRIVER="$2"; shift ;;
        -y|--yes)       ASSUME_YES=1 ;;
        -h|--help)      show_help; exit 0 ;;
        -*)             die "Unbekannte Option: $1" ;;
        *)              INSTALLER="$1" ;;
    esac
    shift
done

[[ $EUID -eq 0 ]] && die "Bitte als normaler Benutzer starten, nicht mit sudo.
        Das Skript ruft sudo selbst auf, wo es gebraucht wird.
        Als root landet der Menueeintrag sonst in /root."

# ============================================================== Funktionen

have() { command -v "$1" >/dev/null 2>&1; }

# Root-Rechte werden fuer /opt/resolve, /usr/local/bin und apt gebraucht.
# Lieber sofort abbrechen als nach der halben Arbeit.
require_sudo() {
    (( DRY_RUN )) && return 0
    have sudo || die "sudo ist nicht installiert.
        Als root nachinstallieren:  apt install sudo
        und den Benutzer $USER der Gruppe sudo hinzufuegen."
    if ! sudo -v; then
        die "Keine sudo-Rechte fuer $USER."
    fi
}

# --- Installer finden -------------------------------------------------

# Gibt "Edition, Version, Typ, Pfad" zum Sortieren aus. Die Version muss
# erst aus dem Namen heraus: bei ganzen Pfaden entschiede das Verzeichnis,
# und bei ganzen Namen sortiert sort -V 20.0.1 unter 20.0_Linux ein. Das
# "~" macht eine Beta (20.0b1) aelter als die fertige Version.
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

    # Duplikate raus (PWD und Skriptverzeichnis koennen identisch sein)
    mapfile -t candidates < <(printf '%s\n' "${candidates[@]}" | awk 'NF' | sort -u)

    (( ${#candidates[@]} == 0 )) && return 1

    if (( ${#candidates[@]} > 1 )); then
        # Neueste Version gewinnt, egal in welchem Verzeichnis sie liegt.
        # Liegen Free und Studio nebeneinander, gewinnt Studio - in dem Fall
        # den gewuenschten Installer besser als Argument angeben.
        mapfile -t candidates < <(
            for f in "${candidates[@]}"; do installer_key "$f"; done \
                | sort -t $'\t' -k1,1n -k2,2V -k3,3 | cut -f4-)
        {
            printf '%s\n' "  Mehrere Installer gefunden:"
            printf '       %s\n' "${candidates[@]##*/}"
        } >&2
    fi
    printf '%s\n' "${candidates[-1]}"
}

# --- .zip auspacken, .run herausholen ---------------------------------

# Setzt RUN_FILE global. Bewusst KEINE Ausgabe ueber stdout mit
# Command-Substitution - sonst liefe die Funktion in einer Subshell und
# TMPDIR_CREATED erreichte den Cleanup-Trap nicht.
extract_run() {
    local src="$1" list
    if [[ $src == *.run ]]; then
        RUN_FILE="$src"
        return 0
    fi

    have unzip || die "unzip fehlt. Erst installieren: sudo apt install unzip"

    # Das Archiv ist gross, der Trockenlauf liest nur das Inhaltsverzeichnis.
    if (( DRY_RUN )); then
        list="$(unzip -Z1 "$src")" || die "Konnte $src nicht lesen."
        RUN_FILE="$(grep -m1 -E '^([^/]+/)?[^/]+\.run$' <<<"$list" || true)"
        [[ -n $RUN_FILE ]] || die "Im Archiv ist keine .run-Datei enthalten."
        info "[dry-run] wuerde $(basename "$RUN_FILE") aus $(basename "$src") entpacken"
        return 0
    fi

    TMPDIR_CREATED="$(mktemp -d)"
    info "Entpacke $(basename "$src") ..."
    unzip -q -o "$src" -d "$TMPDIR_CREATED" \
        || die "Konnte $src nicht entpacken."
    RUN_FILE="$(find "$TMPDIR_CREATED" -maxdepth 2 -name '*.run' -type f | head -1)"
    [[ -n $RUN_FILE ]] || die "Im Archiv ist keine .run-Datei enthalten."
    chmod +x "$RUN_FILE"
    info "Entpackt: $(basename "$RUN_FILE")"
}

detect_edition() {
    if [[ $(basename "$1") == *Studio* ]]; then
        EDITION="DaVinci Resolve Studio"
    else
        EDITION="DaVinci Resolve"
    fi
}

# --- Pakete -----------------------------------------------------------

# apt-cache show meldet auch bei rein virtuellen Paketen Erfolg - etwa
# libasound2 nach der t64-Umbenennung - die sich dann nicht installieren
# lassen. Nur ein echter Installationskandidat zaehlt.
pkg_installable() {
    local cand
    cand="$(LC_ALL=C apt-cache policy "$1" 2>/dev/null | sed -n 's/^ *Candidate: //p')"
    [[ -n $cand && $cand != "(none)" ]]
}

install_deps() {
    local available=() skipped=() alts=() entry chosen p
    have apt-get || { warn "Kein apt gefunden - Paketschritt uebersprungen."; return 0; }

    # Erst aktualisieren - die Auswahl unten haengt vom Paketindex ab.
    if ! run sudo apt-get update -qq; then
        warn "apt-get update fehlgeschlagen - arbeite mit dem vorhandenen Index weiter."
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
    # Dass ausnahmslos jedes Paket fehlt, ist unplausibel - das ist ein
    # Erkennungsfehler, keine Realitaet. Dann die Liste trotzdem an apt
    # geben und das entscheiden lassen.
    if (( ${#available[@]} == 0 )); then
        warn "Kein Paket schien installierbar - das ist fast sicher ein"
        warn "Erkennungsproblem, nicht dein System. Ueberlasse es jetzt apt."
        for entry in "${PKGS[@]}"; do
            IFS='|' read -r -a alts <<< "$entry"
            available+=("${alts[0]}")
        done
        skipped=()
    fi

    if (( ${#skipped[@]} )); then
        info "Nicht in deinen Quellen, uebersprungen: ${skipped[*]}"
        # Bei AMD entscheidend: ohne die Firmware bekommt der Kerneltreiber
        # die GPU unter Umstaenden gar nicht hoch.
        if [[ " ${skipped[*]} " == *" firmware-amd-graphics "* ]]; then
            warn "firmware-amd-graphics fehlt. Unter Debian liegt das Paket in"
            warn "der Komponente non-free-firmware - diese in den Quellen"
            warn "aktivieren, sonst kommt die GPU moeglicherweise nicht hoch."
        fi
    fi

    info "Installiere: ${available[*]}"
    if (( DRY_RUN )); then
        info "[dry-run] sudo apt-get install -y ${available[*]}"
        return 0
    fi

    # Erst alles zusammen. Scheitert das an einem einzelnen Namen
    # (rein virtuelles Paket, Umbenennung), einzeln nachziehen, damit
    # der Rest trotzdem ankommt.
    if sudo apt-get install -y "${available[@]}"; then
        ok "Pakete installiert"
        return 0
    fi

    warn "Sammelinstallation fehlgeschlagen - versuche einzeln."
    local failed=()
    for p in "${available[@]}"; do
        sudo apt-get install -y "$p" >/dev/null 2>&1 || failed+=("$p")
    done
    if (( ${#failed[@]} )); then
        warn "Nicht installierbar: ${failed[*]}"
        warn "Wenn Resolve spaeter startet, ist das meist unkritisch."
    else
        ok "Pakete installiert"
    fi
}

# --- Resolve installieren ---------------------------------------------

install_resolve() {
    local run_file="$1"
    info "Starte den Installer. Der Paketcheck wird uebergangen"
    info "(SKIP_PACKAGE_CHECK=1), die Lizenzabfrage erscheint als Fenster."
    run sudo env SKIP_PACKAGE_CHECK=1 "$run_file" -i
    [[ -x $RESOLVE_BIN ]] || (( DRY_RUN )) \
        || die "Nach dem Installer fehlt $RESOLVE_BIN - Installation abgebrochen?"
}

# --- Mitgelieferte Bibliotheken entschaerfen --------------------------

# Ergebnis: 0 = etwas verschoben, 1 = nichts da, 2 = mindestens eine Datei
# liess sich nicht verschieben. Weil der Aufrufer das Ergebnis auswertet,
# gilt hier drin kein set -e - jeder Befehl wird deshalb einzeln geprueft.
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
            warn "nicht verschoben: $f"
            result=2
        elif (( ! DRY_RUN )); then
            info "verschoben: $(basename "$f")"
        fi
    done
    return "$result"
}

move_shadow_libs() {
    local rc=0
    disable_shadow_libs "$1" || rc=$?
    case $rc in
        1) info "nothing to move (already done)" ;;
        2) die "Die mitgelieferten Bibliotheken sind in $RESOLVE_LIBS noch aktiv.
        So startet Resolve nicht. Ursache beheben, dann erneut mit
        --skip-install --skip-deps starten." ;;
    esac
}

# ldd -r loest auch Relocations auf und meldet damit genau die
# "undefined symbol"-Faelle, an denen Resolve sonst beim Start stirbt. Auch
# bei fehlender Bibliothek endet ldd mit 0, darum entscheidet der Text; der
# Exit-Code sagt nur, ob ldd die Datei ueberhaupt lesen konnte.
LINK_ERROR=""
LINK_MISSING=""
LINK_UNDEF=""
check_linking() {
    local out rc=0
    LINK_ERROR="" LINK_MISSING="" LINK_UNDEF=""
    if [[ ! -x $RESOLVE_BIN ]]; then
        LINK_ERROR="$RESOLVE_BIN fehlt oder ist nicht ausfuehrbar"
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
        warn "Bibliotheken nicht pruefbar:"
        excerpt "$LINK_ERROR"
    fi
    if [[ -n $LINK_MISSING ]]; then
        warn "Fehlende Bibliotheken - die zugehoerigen Pakete installieren:"
        excerpt "$LINK_MISSING"
    fi
    if [[ -n $LINK_UNDEF ]]; then
        warn "Ungeloeste Symbole:"
        excerpt "$LINK_UNDEF"
    fi
    if [[ -z $LINK_ERROR$LINK_MISSING$LINK_UNDEF ]]; then
        ok "Alle Bibliotheken gefunden, alle Symbole aufloesbar"
    fi
}

fix_libraries() {
    if [[ ! -d $RESOLVE_LIBS ]]; then
        (( DRY_RUN )) && { info "[dry-run] $RESOLVE_LIBS existiert noch nicht"; return 0; }
        warn "$RESOLVE_LIBS nicht gefunden - uebersprungen."
        return 0
    fi

    info "GLib-Familie aus $RESOLVE_LIBS entfernen"
    move_shadow_libs SHADOW_LIBS

    check_linking
    # Auch eine fehlende Bibliothek hinterlaesst ungeloeste C++-Symbole, da
    # hilft es nichts, libc++ zu verschieben.
    if [[ -z $LINK_MISSING ]] \
            && grep -qi 'libc++\|__cxa\|_ZNSt\|_ZNKSt' <<<"$LINK_UNDEF"; then
        report_linking
        info "Sieht nach den mitgelieferten libc++-Bibliotheken aus, verschiebe die auch."
        move_shadow_libs SHADOW_LIBS_CXX
        check_linking
    fi
    report_linking
}

# --- OpenCL -----------------------------------------------------------

# Liest clinfo-Ausgabe und gibt je Rusticl-Geraet "<Image support><TAB><Name>"
# aus. clinfo zaehlt erst alle Plattformen auf und dann jede noch einmal mit
# ihren Geraeten. Der Teil "NULL platform" am Ende wiederholt Geraetenamen
# ohne deren Eigenschaften und muss draussen bleiben.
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
        warn "clinfo nicht installiert - OpenCL nicht pruefbar."
        return 1
    fi
    local out devices image name usable=0
    out="$(RUSTICL_ENABLE=$GPU_DRIVER LC_ALL=C clinfo 2>/dev/null || true)"

    if ! grep -qiE '^ *Platform Name .*rusticl' <<<"$out"; then
        warn "Rusticl meldet mit RUSTICL_ENABLE=$GPU_DRIVER keine Plattform."
        warn "Ohne das findet Resolve keine GPU. Pruefen:"
        warn "  RUSTICL_ENABLE=$GPU_DRIVER clinfo | head -30"
        return 1
    fi

    # Die Plattform erscheint auch dann, wenn der Treiber keine GPU findet.
    devices="$(rusticl_devices <<<"$out")"
    if [[ -z $devices ]]; then
        warn "Rusticl ist da, zeigt mit RUSTICL_ENABLE=$GPU_DRIVER aber kein Geraet."
        warn "So findet Resolve keine GPU. Passt der Treiber zur GPU (--gpu-driver),"
        warn "und hast du Zugriff auf /dev/dri/render*?"
        return 1
    fi
    ok "Rusticl-Plattform vorhanden"

    while IFS=$'\t' read -r image name; do
        if [[ $image == Yes ]]; then
            ok "Geraet: $name - Image support: ja"
            usable=1
        else
            warn "Geraet: $name - Image support: ${image/No/nein}"
        fi
    done <<<"$devices"

    if (( ! usable )); then
        warn "Kein Rusticl-Geraet meldet Image support - Resolve lehnt solche"
        warn "Geraete in der Regel ab. Vollstaendig pruefen mit:"
        warn "  RUSTICL_ENABLE=$GPU_DRIVER clinfo | grep -i 'image support'"
    fi
    return 0
}

# --- Sicherungen ------------------------------------------------------

# Gibt $1 aus, sonst $1.1, $1.2 ... - den ersten freien Namen, damit eine
# Sicherung nie eine fruehere ueberschreibt.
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
# Startet DaVinci Resolve mit der Umgebung, die es unter Debian mit
# AMD-Grafik braucht. Erzeugt von resolve-setup.de.sh.
#
#   RUSTICL_ENABLE  meldet die GPU ueber Mesa/Rusticl an OpenCL an
#   QT_QPA_PLATFORM Resolve laeuft nicht nativ unter Wayland
export RUSTICL_ENABLE=$1
export QT_QPA_PLATFORM=xcb
exec "$RESOLVE_BIN" "\$@"
WRAPPER_EOF
}

# Am Kommentar oben ist der Wrapper erkennbar, in beiden Sprachen. Ein
# Symlink ist nie unserer.
wrapper_is_ours() {
    [[ -f $1 && ! -L $1 ]] || return 1
    grep -qaE '^# .*(Generated by|Erzeugt von) resolve-setup(\.de)?\.sh\.' "$1" 2>/dev/null
}

wrapper_driver() {
    [[ -f $WRAPPER && -r $WRAPPER && ! -L $WRAPPER ]] || return 0
    sed -nE "/^export RUSTICL_ENABLE=[\"']?([^\"'[:space:]]+).*/{s//\1/p;q}" "$WRAPPER"
}

# none      nichts da
# ours      von diesem Skript und unveraendert (Kommentare ausgenommen)
# modified  von diesem Skript und seitdem bearbeitet
# foreign   alles andere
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
        warn "Unter $WRAPPER liegt schon etwas anderes."
        info "Es bleibt erhalten als $bak"
    fi

    if (( DRY_RUN )); then
        info "[dry-run] wuerde $WRAPPER schreiben (RUSTICL_ENABLE=$GPU_DRIVER)"
        return 0
    fi

    TMPFILE="$(mktemp)"
    render_wrapper "$GPU_DRIVER" > "$TMPFILE"
    if [[ -n $bak ]]; then
        sudo mv "$WRAPPER" "$bak" || die "Konnte $WRAPPER nicht sichern - unveraendert gelassen."
    fi
    if ! sudo install -m 0755 "$TMPFILE" "$WRAPPER"; then
        [[ -z $bak ]] || sudo mv "$bak" "$WRAPPER" || true
        die "Konnte $WRAPPER nicht schreiben."
    fi
    rm -f "$TMPFILE"
    TMPFILE=""
    ok "$WRAPPER angelegt (RUSTICL_ENABLE=$GPU_DRIVER)"
}

# --- Menueeintrag -----------------------------------------------------

# Startet diese Zeile direkt das Programm $2 - mit oder ohne
# Anfuehrungszeichen, auch hinter "env VAR=..."? Ein Argument oder ein
# laengerer Name zaehlt nicht. Der Rest (Feldcodes wie %u) steht in EXEC_ARGS.
EXEC_ARGS=""
exec_starts() {
    local ws='[[:space:]]+' var='[A-Za-z_][A-Za-z0-9_]*=' env
    env="(/usr/bin/|/bin/)?env(${ws}(${var}[^[:space:]\"]*|\"${var}([^\"\\\\]|\\\\.)*\"))*${ws}"
    [[ $1 =~ ^Exec[[:space:]]*=[[:space:]]*($env)?("$2"|\""$2"\")($ws(.*))?$ ]] || return 1
    EXEC_ARGS="${BASH_REMATCH[-1]}"
}

# Dieselbe Frage fuer eine ganze Desktop-Datei. Es entscheidet das
# Haupt-Exec=, nicht die in weiteren [Desktop Action ...]-Gruppen.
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

# /usr/local/share hat Vorrang vor /usr/share, wenn beide denselben
# Dateinamen enthalten - genau wie auf dem Desktop.
find_desktop_files() {
    local i f
    for (( i = ${#SYSDIRS[@]} - 1; i >= 0; i-- )); do
        [[ -d ${SYSDIRS[i]} ]] || continue
        while IFS= read -r f; do
            if desktop_starts "$f" "$RESOLVE_BIN"; then printf '%s\n' "$f"; fi
        done < <(grep -rlF "$RESOLVE_BIN" "${SYSDIRS[i]}" --include='*.desktop' 2>/dev/null | sort)
    done
}

# Der Menueeintrag aus Systemdatei $1, ohne sie ein allgemeiner.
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
            # Ein "env VAR=..."-Praefix faellt weg, Feldcodes wie %u bleiben.
            line="Exec=$WRAPPER${EXEC_ARGS:+ $EXEC_ARGS}"
        elif [[ $line =~ ^DBusActivatable[[:space:]]*=[[:space:]]*true ]]; then
            # D-Bus-Aktivierung umgeht Exec= komplett.
            line="DBusActivatable=false"
        fi
        printf '%s\n' "$line"
    done < "$1"
}

# Schreibt den Eintrag zu Systemdatei $1 (darf leer sein) nach $2. Die neue
# Datei ist fertig, bevor sie etwas ersetzt, und was vorher dort lag, wird
# zuerst gesichert.
install_desktop() {
    local src="$1" dst="$2" bak
    if (( DRY_RUN )); then
        if [[ -e $dst || -L $dst ]]; then
            info "[dry-run] wuerde das vorhandene $dst sichern"
        fi
        info "[dry-run] wuerde $dst mit Exec=$WRAPPER schreiben"
        return 0
    fi

    TMPFILE="$(mktemp "$APPDIR/.resolve-setup.XXXXXX")"
    render_desktop "$src" > "$TMPFILE"
    chmod 0644 "$TMPFILE"
    desktop_starts "$TMPFILE" "$WRAPPER" \
        || die "Der neue Menueeintrag startet $WRAPPER nicht - $dst unveraendert gelassen."

    if [[ ! -L $dst ]] && cmp -s "$TMPFILE" "$dst"; then
        rm -f "$TMPFILE"
        TMPFILE=""
        ok "Schon aktuell: $dst"
        return 0
    fi
    if [[ -e $dst || -L $dst ]]; then
        bak="$(desktop_backup_name "$(basename "$dst")")"
        { mkdir -p "$BACKUPDIR" && cp -a "$dst" "$bak"; } \
            || die "Konnte $dst nicht sichern - unveraendert gelassen."
        info "gesichert als $bak"
    fi
    mv -f "$TMPFILE" "$dst"
    TMPFILE=""
    ok "Geschrieben: $dst"
    grep -E '^Exec=' "$dst" | sed 's/^/       /'
}

setup_desktop() {
    local files=() src base seen="/"
    mapfile -t files < <(find_desktop_files)
    run mkdir -p "$APPDIR"

    if (( ${#files[@]} == 0 )); then
        warn "Keine System-Desktop-Datei startet $RESOLVE_BIN direkt - lege eine an."
        install_desktop "" "$APPDIR/davinci-resolve.desktop"
    fi
    for src in "${files[@]}"; do
        base="$(basename "$src")"
        [[ $seen == *"/$base/"* ]] && continue
        seen+="$base/"
        info "Quelle: $src"
        install_desktop "$src" "$APPDIR/$base"
    done

    if have update-desktop-database; then
        run update-desktop-database "$APPDIR"
    else
        warn "desktop-file-utils fehlt - Menue erscheint ggf. erst nach Neuanmeldung."
    fi
}

# ============================================================== Modi

check_wrapper() {
    local state exports
    state="$(wrapper_state)"
    if [[ $state == none ]]; then
        warn "Kein Wrapper unter $WRAPPER"
        return 0
    fi
    if [[ -L $WRAPPER ]]; then
        warn "$WRAPPER ist ein Link auf $(readlink "$WRAPPER"), nicht der Wrapper."
        return 0
    fi
    if [[ ! -r $WRAPPER ]]; then
        warn "$WRAPPER ist vorhanden, aber nicht lesbar."
        return 0
    fi
    case $state in
        ours)     ok "Wrapper: $WRAPPER" ;;
        modified) ok "Wrapper: $WRAPPER (seitdem bearbeitet)" ;;
        foreign)  warn "$WRAPPER stammt nicht von diesem Skript." ;;
    esac
    [[ -x $WRAPPER ]] || warn "$WRAPPER ist nicht ausfuehrbar."
    exports="$(grep -aE '^export' "$WRAPPER" || true)"
    if [[ -n $exports ]]; then
        excerpt "$exports"
    else
        warn "Er setzt keine Umgebungsvariablen - so findet Resolve keine GPU."
    fi
}

check_process() {
    local pid envout rusticl qt
    # Verankert, sonst passt auch ein Editor oder eine Shell mit dem Pfad als Argument.
    pid="$(pgrep -u "$(id -u)" -f "^$RESOLVE_BIN( |\$)" 2>/dev/null | head -1 || true)"
    if [[ -z $pid ]]; then
        info "Resolve laeuft gerade nicht."
        return 0
    fi
    if ! envout="$( { tr '\0' '\n' < "/proc/$pid/environ"; } 2>/dev/null )"; then
        warn "Resolve laeuft (PID $pid), die Umgebung ist aber nicht lesbar."
        return 0
    fi
    rusticl="$(sed -n 's/^RUSTICL_ENABLE=//p' <<<"$envout")"
    qt="$(sed -n 's/^QT_QPA_PLATFORM=//p' <<<"$envout")"
    info "     RUSTICL_ENABLE=${rusticl:-(nicht gesetzt)}"
    info "     QT_QPA_PLATFORM=${qt:-(nicht gesetzt)}"

    if [[ -z $rusticl ]]; then
        warn "Resolve laeuft, aber ohne RUSTICL_ENABLE - am Wrapper vorbei gestartet."
    elif [[ $rusticl != "$GPU_DRIVER" ]]; then
        warn "RUSTICL_ENABLE weicht vom erwarteten Wert $GPU_DRIVER ab - am Wrapper"
        warn "vorbei gestartet oder bevor er geaendert wurde."
    fi
    if [[ $qt != xcb ]]; then
        warn "QT_QPA_PLATFORM ist nicht xcb - nativ unter Wayland laeuft Resolve nicht."
    fi
    if [[ $rusticl == "$GPU_DRIVER" && $qt == xcb ]]; then
        ok "Die Umgebung ist im laufenden Prozess angekommen."
    fi
}

do_check() {
    step "Zustand"

    # Den tatsaechlich eingetragenen Treiber verwenden, nicht den Standard.
    local from_wrapper
    from_wrapper="$(wrapper_driver)"
    [[ -n $from_wrapper ]] && GPU_DRIVER="$from_wrapper"

    if [[ -x $RESOLVE_BIN ]]; then
        ok "Resolve installiert: $RESOLVE_BIN"
    else
        warn "Resolve nicht unter $RESOLVE_BIN"
    fi

    check_wrapper

    if [[ -d $DISABLED_DIR ]]; then
        ok "Deaktivierte Bibliotheken: $(find "$DISABLED_DIR" -type f | wc -l) Datei(en)"
    else
        warn "Kein $DISABLED_DIR - mitgelieferte Bibliotheken evtl. noch aktiv"
    fi

    check_linking
    report_linking

    check_opencl || true

    if compgen -G "$RESOLVE_LIBS/libOpenCL*" >/dev/null 2>&1; then
        warn "Resolve bringt einen eigenen ICD-Loader mit:"
        find "$RESOLVE_LIBS" -maxdepth 1 -name 'libOpenCL*' | sed 's/^/       /'
        warn "Solange die GPU erkannt wird, ist das egal. Bleibt die Liste"
        warn "in Resolve leer, diese Dateien nach $DISABLED_DIR verschieben."
    fi

    step "Menueeintrag"
    local found=0 f
    shopt -s nullglob
    for f in "$APPDIR"/*.desktop; do
        desktop_starts "$f" "$WRAPPER" || continue
        found=1
        ok "$f"
        grep -E '^Exec|^DBusActivatable' "$f" | sed 's/^/       /'
    done
    shopt -u nullglob
    (( found )) || warn "Kein Menueeintrag unter $APPDIR startet den Wrapper"

    step "Laufender Prozess"
    check_process
}

do_restore_libs() {
    step "Bibliotheken zurueckschieben"
    if [[ ! -d $DISABLED_DIR ]]; then
        warn "$DISABLED_DIR existiert nicht - nichts zu tun."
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
        # Nach einem Update liegen hier schon neuere Dateien des Installers.
        if [[ -e $RESOLVE_LIBS/${f##*/} || -L $RESOLVE_LIBS/${f##*/} ]]; then
            kept+=("${f##*/}")
            continue
        fi
        run sudo mv "$f" "$RESOLVE_LIBS/"
        (( DRY_RUN )) || info "zurueck: ${f##*/}"
    done
    if (( ${#kept[@]} )); then
        warn "In $RESOLVE_LIBS schon vorhanden, vermutlich durch ein Update."
        warn "Diese bleiben aktiv, die aelteren Fassungen bleiben in $DISABLED_DIR:"
        printf '       %s\n' "${kept[@]}"
    fi
    warn "Resolve startet damit unter Debian sehr wahrscheinlich nicht mehr."
    warn "Rueckgaengig: dieses Skript mit --skip-install --skip-deps erneut laufen lassen."
}

# Neueste Sicherung von Menueeintrag $1, die nicht den Wrapper startet, also
# nicht von diesem Skript stammt.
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

# Ein Menueeintrag, der den Wrapper startet, ist ohne ihn nutzlos. Er kann
# aber bearbeitet sein, darum wird er gesichert und nicht geloescht.
undo_desktop() {
    local base previous bak
    base="$(basename "$1")"
    previous="$(personal_desktop_backup "$base")"
    bak="$(desktop_backup_name "$base")"
    run mkdir -p "$BACKUPDIR"
    run mv "$1" "$bak"
    (( DRY_RUN )) || info "entfernt: $1 (Kopie: $bak)"
    if [[ -n $previous ]]; then
        run mv "$previous" "$1"
        (( DRY_RUN )) || info "deine fruehere Fassung ist zurueck: $1"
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
            info "$WRAPPER war bearbeitet, Kopie: $bak" ;;
    esac
    if [[ -n $previous ]]; then
        run sudo mv "$previous" "$WRAPPER"
        (( DRY_RUN )) || info "deine fruehere Fassung ist zurueck: $WRAPPER"
    fi
}

do_undo() {
    step "Rueckbau (Resolve selbst bleibt installiert)"
    local state f entries=()
    state="$(wrapper_state)"
    if [[ $state == foreign ]]; then
        warn "$WRAPPER stammt nicht von diesem Skript. Er bleibt,"
        warn "ebenso die Menueeintraege, die ihn starten."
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
    info "Backups bleiben unter $BACKUPDIR."
    info "Bibliotheken in $DISABLED_DIR wurden nicht zurueckgeschoben."
    ok "Fertig."
}

# ============================================================== Ablauf

case $MODE in
    check)   do_check;        exit 0 ;;
    undo)    do_undo;         exit 0 ;;
    restore) do_restore_libs; exit 0 ;;
esac

step "DaVinci Resolve - Einrichtung fuer Debian mit AMD-Grafik"
(( DRY_RUN )) && warn "Trockenlauf - es wird nichts veraendert."

# --- Umgebung pruefen

step "0. Umgebung"

require_sudo
(( DRY_RUN )) || ok "sudo-Rechte vorhanden"

if [[ ${XDG_SESSION_TYPE:-} == wayland ]]; then
    warn "Wayland-Session erkannt. Resolve laeuft nur ueber Xwayland"
    warn "(QT_QPA_PLATFORM=xcb, wird gesetzt). Bei Problemen X11-Sitzung waehlen."
else
    ok "Session: ${XDG_SESSION_TYPE:-unbekannt}"
fi

if have glxinfo; then
    renderer="$(grep -m1 'OpenGL renderer' <<<"$(LC_ALL=C glxinfo -B 2>/dev/null)" || true)"
    [[ -n $renderer ]] && info "${renderer#*: }"
fi

# --- Installer bestimmen

RUN_FILE=""
if (( SKIP_INSTALL )); then
    info "Installation uebersprungen (--skip-install)."
    [[ -x $RESOLVE_BIN ]] || die "Resolve ist nicht installiert - ohne --skip-install starten."
    # Die Edition laesst sich einer fertigen Installation nicht sicher
    # ansehen - im Zweifel nichts behaupten.
    if grep -qri 'Resolve Studio' "$RESOLVE_ROOT" "${SYSDIRS[0]}" \
            --include='*.desktop' 2>/dev/null; then
        EDITION="DaVinci Resolve Studio"
    else
        EDITION="DaVinci Resolve"
    fi
else
    step "1. Installer suchen"
    [[ -z $INSTALLER || -f $INSTALLER ]] \
        || die "Datei nicht gefunden: $INSTALLER"
    if ! src="$(find_installer)"; then
        die "Kein Installer gefunden.
        Lege die Datei DaVinci_Resolve[_Studio]_<version>_Linux.run oder .zip
        neben dieses Skript, oder gib sie als Argument an:
            $0 ~/Downloads/DaVinci_Resolve_Studio_21.1_Linux.zip"
    fi
    detect_edition "$src"
    ok "Gefunden: $(basename "$src")"
    info "Edition: $EDITION"

    extract_run "$src"

    if [[ -x $RESOLVE_BIN ]]; then
        warn "Unter $RESOLVE_ROOT ist bereits eine Version installiert."
        confirm "Ueber die bestehende Installation installieren?" \
            || die "Abgebrochen."
    fi
fi

# --- Pakete

if (( SKIP_DEPS )); then
    info "Paketinstallation uebersprungen (--skip-deps)."
else
    step "2. Abhaengigkeiten"
    install_deps
fi

# --- Installation

if (( ! SKIP_INSTALL )); then
    step "3. Resolve installieren"
    install_resolve "$RUN_FILE"
    [[ -x $RESOLVE_BIN ]] && ok "Installiert nach $RESOLVE_ROOT"
fi

# --- Bibliotheken

step "4. Mitgelieferte Bibliotheken entschaerfen"
fix_libraries

# --- OpenCL

step "5. OpenCL / Rusticl"
check_opencl || warn "Weiter - der Menueeintrag wird trotzdem eingerichtet."

# --- Wrapper und Menue

step "6. Startwrapper"
create_wrapper

step "7. Menueeintrag"
setup_desktop

case ":$PATH:" in
    *":/usr/local/bin:"*) ;;
    *) warn "/usr/local/bin liegt nicht in deinem PATH - der Menueeintrag"
       warn "funktioniert trotzdem, im Terminal aber $WRAPPER voll angeben." ;;
esac

# --- Abschluss

step "Fertig"
cat <<EOF
  $EDITION ist eingerichtet.

  Starten:
      resolve                      (Terminal)
      oder ueber das Anwendungsmenue

  Danach pruefen, ob die GPU wirklich erkannt wird:
      $0 --check
      In Resolve: Preferences -> System -> Memory and GPU

  Wenn die GPU-Liste leer bleibt:
      RUSTICL_ENABLE=$GPU_DRIVER $RESOLVE_BIN
      grep -iE 'gpuconfig|opencl' ~/.local/share/DaVinciResolve/logs/ResolveDebug.txt | tail -20

  Hinweis zur Free-Version: kein H.264/H.265-Import und kein AAC.
  Material vorher wandeln, zum Beispiel:
      ffmpeg -i in.mp4 -c:v dnxhd -profile:v dnxhr_hq -c:a pcm_s16le \\
             -pix_fmt yuv422p out.mov
EOF
