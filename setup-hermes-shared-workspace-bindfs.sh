#!/usr/bin/env bash
set -Eeuo pipefail

# setup-hermes-shared-workspace-bindfs.sh
# Configure un workspace Linux instantanément partagé entre deux utilisateurs
# grâce à bindfs. Aucun rsync, aucune copie, aucun filtrage de fichiers.
#
# Usage:
#   sudo bash setup-hermes-shared-workspace-bindfs.sh [USER_1] [USER_2]
#
# Exemple:
#   sudo bash setup-hermes-shared-workspace-bindfs.sh yoan hermes

SCRIPT_VERSION="1.0.0"
MAIN_USER="${1:-${SUDO_USER:-}}"
AGENT_USER="${2:-hermes}"
SOURCE_DIR="/srv/hermes-workspace-data"
VIEW_DIR="/srv/hermes-workspace"
LINK_NAME="shared-workspace"
FSTAB_FILE="/etc/fstab"
FSTAB_BEGIN="# BEGIN hermes-shared-workspace bindfs (managed)"
FSTAB_END="# END hermes-shared-workspace bindfs (managed)"
FSTAB_ENTRY="${SOURCE_DIR} ${VIEW_DIR} fuse.bindfs mirror-only=${MAIN_USER}:${AGENT_USER},perms=u+rwX,chmod-filter=u+rwX,create-as-user 0 0"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
REPORT_FILE="/tmp/hermes-shared-workspace-report-${TIMESTAMP}.txt"
FSTAB_BACKUP="${FSTAB_FILE}.backup-${TIMESTAMP}"
SETUP_STATUS="IN_PROGRESS"
TEST_MAIN_TO_AGENT="NOT_RUN"
TEST_AGENT_TO_MAIN="NOT_RUN"
TEST_DELETE="NOT_RUN"
PREVIOUS_MOUNT="none"
FILE_MAIN=""
FILE_AGENT=""
FILE_MAIN_FROM_AGENT_VIEW=""
FILE_AGENT_FROM_MAIN_VIEW=""

exec > >(tee -a "${REPORT_FILE}") 2>&1

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf '\nWARNING: %s\n' "$*" >&2; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

command_exists() { command -v "$1" >/dev/null 2>&1; }

run_as() {
    local user="$1"
    local home="$2"
    shift 2
    runuser -u "$user" -- env HOME="$home" "$@"
}

is_empty_dir() {
    local dir="$1"
    [[ -d "$dir" ]] && [[ -z "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]
}

print_report() {
    local exit_code="${1:-0}"
    printf '\n'
    printf '============================================================\n'
    printf ' HERMES SHARED WORKSPACE - INSTALLATION REPORT\n'
    printf '============================================================\n'
    printf 'script_version      : %s\n' "$SCRIPT_VERSION"
    printf 'timestamp           : %s\n' "$(date --iso-8601=seconds 2>/dev/null || date)"
    printf 'status              : %s\n' "$SETUP_STATUS"
    printf 'exit_code           : %s\n' "$exit_code"
    printf 'report_file         : %s\n' "$REPORT_FILE"
    printf '\n'
    printf '[SYSTEM]\n'
    if [[ -r /etc/os-release ]]; then
        grep -E '^(PRETTY_NAME|ID|VERSION_ID)=' /etc/os-release || true
    fi
    printf 'kernel              : %s\n' "$(uname -srmo 2>/dev/null || true)"
    printf 'selinux              : %s\n' "$(getenforce 2>/dev/null || echo unavailable)"
    printf 'bindfs_version      : %s\n' "$(bindfs --version 2>/dev/null | head -n 1 || echo unavailable)"
    printf '\n'
    printf '[USERS]\n'
    printf 'main_user           : %s\n' "$MAIN_USER"
    id "$MAIN_USER" 2>/dev/null || true
    printf 'agent_user          : %s\n' "$AGENT_USER"
    id "$AGENT_USER" 2>/dev/null || true
    printf '\n'
    printf '[PATHS]\n'
    printf 'storage             : %s\n' "$SOURCE_DIR"
    stat -c 'storage_stat        : %A %a %U:%G %n' "$SOURCE_DIR" 2>/dev/null || true
    printf 'mounted_view        : %s\n' "$VIEW_DIR"
    stat -c 'view_stat           : %A %a %U:%G %n' "$VIEW_DIR" 2>/dev/null || true
    printf 'main_link           : %s/%s\n' "${MAIN_HOME:-unknown}" "$LINK_NAME"
    ls -ld "${MAIN_HOME:-/nonexistent}/${LINK_NAME}" 2>/dev/null || true
    printf 'agent_link          : %s/%s\n' "${AGENT_HOME:-unknown}" "$LINK_NAME"
    ls -ld "${AGENT_HOME:-/nonexistent}/${LINK_NAME}" 2>/dev/null || true
    printf '\n'
    printf '[MOUNT]\n'
    printf 'previous_mount      : %s\n' "$PREVIOUS_MOUNT"
    findmnt --target "$VIEW_DIR" 2>/dev/null || true
    printf '\n'
    printf '[FSTAB]\n'
    printf 'fstab_backup        : %s\n' "$FSTAB_BACKUP"
    awk -v begin="$FSTAB_BEGIN" -v end="$FSTAB_END" '
        $0 == begin {printing=1}
        printing {print}
        $0 == end {printing=0}
    ' "$FSTAB_FILE" 2>/dev/null || true
    printf '\n'
    printf '[TESTS]\n'
    printf 'main_to_agent_600   : %s\n' "$TEST_MAIN_TO_AGENT"
    printf 'agent_to_main_600   : %s\n' "$TEST_AGENT_TO_MAIN"
    printf 'bidirectional_delete: %s\n' "$TEST_DELETE"
    printf '\n'
    printf '[NOTES]\n'
    printf -- '- Un seul dossier physique existe. Il ne s agit pas d une sauvegarde.\n'
    printf -- '- Les suppressions sont immédiatement visibles par les deux utilisateurs.\n'
    printf -- '- Aucun fichier du workspace n est filtré.\n'
    printf -- '- Le stockage réel est protégé par root; utiliser uniquement les liens shared-workspace.\n'
    printf '============================================================\n'
}

on_exit() {
    local exit_code="$?"
    # Nettoyage best-effort des fichiers de test, y compris après erreur.
    rm -f "${FILE_MAIN:-}" "${FILE_AGENT:-}" \
          "${FILE_MAIN_FROM_AGENT_VIEW:-}" "${FILE_AGENT_FROM_MAIN_VIEW:-}" 2>/dev/null || true
    if [[ "$exit_code" -eq 0 ]]; then
        SETUP_STATUS="SUCCESS"
    else
        SETUP_STATUS="FAILED"
    fi
    print_report "$exit_code"
    printf '\nCopie-colle le rapport ci-dessus pour diagnostic si nécessaire.\n'
    exit "$exit_code"
}
trap on_exit EXIT

[[ "$EUID" -eq 0 ]] || die "Exécute ce script avec sudo."
[[ -f "$FSTAB_FILE" ]] || die "Fichier introuvable: $FSTAB_FILE"
[[ -n "$MAIN_USER" ]] || die "Utilisateur principal introuvable. Passe-le explicitement: sudo bash $0 yoan hermes"
[[ "$MAIN_USER" != "$AGENT_USER" ]] || die "Les deux utilisateurs doivent être différents."
[[ "$MAIN_USER" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || die "Nom utilisateur principal non supporté: $MAIN_USER"
[[ "$AGENT_USER" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || die "Nom utilisateur agent non supporté: $AGENT_USER"
getent passwd "$MAIN_USER" >/dev/null || die "Utilisateur introuvable: $MAIN_USER"
getent passwd "$AGENT_USER" >/dev/null || die "Utilisateur introuvable: $AGENT_USER"

MAIN_HOME="$(getent passwd "$MAIN_USER" | cut -d: -f6)"
AGENT_HOME="$(getent passwd "$AGENT_USER" | cut -d: -f6)"
MAIN_GROUP="$(id -gn "$MAIN_USER")"
AGENT_GROUP="$(id -gn "$AGENT_USER")"
MAIN_LINK="${MAIN_HOME}/${LINK_NAME}"
AGENT_LINK="${AGENT_HOME}/${LINK_NAME}"

[[ -d "$MAIN_HOME" ]] || die "Home introuvable: $MAIN_HOME"
[[ -d "$AGENT_HOME" ]] || die "Home introuvable: $AGENT_HOME"

log "Installation de bindfs"
if ! command_exists bindfs; then
    if command_exists dnf; then
        dnf install -y bindfs
    elif command_exists apt-get; then
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y bindfs
    elif command_exists pacman; then
        pacman -Sy --needed --noconfirm bindfs
    elif command_exists zypper; then
        zypper --non-interactive install bindfs
    else
        die "Gestionnaire de paquets non pris en charge. Installe bindfs manuellement puis relance le script."
    fi
fi
command_exists bindfs || die "bindfs reste introuvable après installation."
command_exists findmnt || die "findmnt est requis mais introuvable."
command_exists mountpoint || die "mountpoint est requis mais introuvable."
command_exists runuser || die "runuser est requis mais introuvable."

log "Inspection de l état existant"
if mountpoint -q "$VIEW_DIR" 2>/dev/null; then
    PREVIOUS_MOUNT="$(findmnt -n -o SOURCE,FSTYPE,OPTIONS --target "$VIEW_DIR" 2>/dev/null || true)"
    log "Démontage du montage existant: $VIEW_DIR"
    umount "$VIEW_DIR" || die "Impossible de démonter $VIEW_DIR. Ferme les terminaux ou applications qui l utilisent puis relance."
fi

# Migration sûre de l ancien workspace vers le stockage réel.
if [[ ! -e "$SOURCE_DIR" ]]; then
    if [[ -e "$VIEW_DIR" ]]; then
        [[ -d "$VIEW_DIR" && ! -L "$VIEW_DIR" ]] || die "$VIEW_DIR existe mais n est pas un dossier normal. Intervention manuelle requise."
        log "Migration de l ancien workspace vers $SOURCE_DIR"
        mv "$VIEW_DIR" "$SOURCE_DIR"
    else
        log "Création du stockage réel: $SOURCE_DIR"
        install -d -m 700 -o root -g root "$SOURCE_DIR"
    fi
else
    [[ -d "$SOURCE_DIR" && ! -L "$SOURCE_DIR" ]] || die "$SOURCE_DIR doit être un dossier normal."
    if [[ -e "$VIEW_DIR" ]]; then
        [[ -d "$VIEW_DIR" && ! -L "$VIEW_DIR" ]] || die "$VIEW_DIR existe mais n est pas un dossier normal."
        if ! is_empty_dir "$VIEW_DIR"; then
            die "$SOURCE_DIR et $VIEW_DIR contiennent tous les deux des données hors montage. Situation ambiguë: sauvegarde puis fusion manuelle requise."
        fi
    fi
fi

# Le stockage réel doit être traversable uniquement par root. Les utilisateurs passent par bindfs.
chown root:root "$SOURCE_DIR"
chmod 700 "$SOURCE_DIR"
install -d -m 755 -o root -g root "$VIEW_DIR"

log "Configuration persistante dans /etc/fstab"
cp -a "$FSTAB_FILE" "$FSTAB_BACKUP"
TMP_FSTAB="$(mktemp)"
awk -v begin="$FSTAB_BEGIN" -v end="$FSTAB_END" -v view="$VIEW_DIR" '
    $0 == begin {skip=1; next}
    $0 == end   {skip=0; next}
    skip        {next}
    /^[[:space:]]*#/ {print; next}
    NF >= 2 && $2 == view {next}
    {print}
' "$FSTAB_FILE" > "$TMP_FSTAB"
printf '\n%s\n%s\n%s\n' "$FSTAB_BEGIN" "$FSTAB_ENTRY" "$FSTAB_END" >> "$TMP_FSTAB"
install -m 644 -o root -g root "$TMP_FSTAB" "$FSTAB_FILE"
rm -f "$TMP_FSTAB"

log "Montage de la vue partagée"
if ! mount "$VIEW_DIR"; then
    cp -a "$FSTAB_BACKUP" "$FSTAB_FILE"
    die "Le montage bindfs a échoué. /etc/fstab a été restauré automatiquement depuis $FSTAB_BACKUP"
fi
mountpoint -q "$VIEW_DIR" || die "$VIEW_DIR n est pas monté."
[[ "$(findmnt -n -o FSTYPE --target "$VIEW_DIR")" == "fuse.bindfs" ]] || die "Type de montage inattendu pour $VIEW_DIR."

create_link() {
    local user="$1"
    local group="$2"
    local link="$3"

    if [[ -L "$link" ]]; then
        [[ "$(readlink -f "$link")" == "$(readlink -f "$VIEW_DIR")" ]] || die "Le lien $link pointe ailleurs. Intervention manuelle requise."
    elif [[ -e "$link" ]]; then
        if is_empty_dir "$link"; then
            rmdir "$link"
            ln -s "$VIEW_DIR" "$link"
        else
            die "$link existe déjà et contient des données. Déplace-les manuellement avant de relancer."
        fi
    else
        ln -s "$VIEW_DIR" "$link"
    fi
    chown -h "$user:$group" "$link"
}

log "Création des accès locaux dans les deux homes"
create_link "$MAIN_USER" "$MAIN_GROUP" "$MAIN_LINK"
create_link "$AGENT_USER" "$AGENT_GROUP" "$AGENT_LINK"

log "Tests bidirectionnels avec fichiers chmod 600"
TEST_ID="bindfs-test-${TIMESTAMP}-$$"
FILE_MAIN="${MAIN_LINK}/.${TEST_ID}-from-${MAIN_USER}"
FILE_AGENT="${AGENT_LINK}/.${TEST_ID}-from-${AGENT_USER}"
FILE_MAIN_FROM_AGENT_VIEW="${AGENT_LINK}/.${TEST_ID}-from-${MAIN_USER}"
FILE_AGENT_FROM_MAIN_VIEW="${MAIN_LINK}/.${TEST_ID}-from-${AGENT_USER}"

run_as "$MAIN_USER" "$MAIN_HOME" bash --noprofile --norc -c \
    'printf "%s\n" "created-by-main" > "$1" && chmod 600 "$1"' _ "$FILE_MAIN"
run_as "$AGENT_USER" "$AGENT_HOME" bash --noprofile --norc -c \
    'grep -qx "created-by-main" "$1" && printf "%s\n" "modified-by-agent" >> "$1"' _ "$FILE_MAIN_FROM_AGENT_VIEW"
grep -qx 'modified-by-agent' "$FILE_MAIN" || die "Test $MAIN_USER -> $AGENT_USER échoué."
TEST_MAIN_TO_AGENT="PASS"

run_as "$AGENT_USER" "$AGENT_HOME" bash --noprofile --norc -c \
    'printf "%s\n" "created-by-agent" > "$1" && chmod 600 "$1"' _ "$FILE_AGENT"
run_as "$MAIN_USER" "$MAIN_HOME" bash --noprofile --norc -c \
    'grep -qx "created-by-agent" "$1" && printf "%s\n" "modified-by-main" >> "$1"' _ "$FILE_AGENT_FROM_MAIN_VIEW"
grep -qx 'modified-by-main' "$FILE_AGENT" || die "Test $AGENT_USER -> $MAIN_USER échoué."
TEST_AGENT_TO_MAIN="PASS"

run_as "$AGENT_USER" "$AGENT_HOME" rm -f "$FILE_MAIN_FROM_AGENT_VIEW"
[[ ! -e "$FILE_MAIN" ]] || die "Test suppression bidirectionnelle échoué."
TEST_DELETE="PASS"
rm -f "$FILE_AGENT_FROM_MAIN_VIEW"

log "Configuration terminée avec succès"
printf '\nUtilise désormais uniquement:\n'
printf '  - %s\n' "$MAIN_LINK"
printf '  - %s\n' "$AGENT_LINK"
printf '\nLe rapport final est enregistré dans: %s\n' "$REPORT_FILE"
