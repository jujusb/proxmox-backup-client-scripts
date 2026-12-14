#!/usr/bin/env bash
# Backs up the folders and files listed in .env (BACKUPS_<NAME>=<path>) to a
# Proxmox Backup Server using the native proxmox-backup-client found on PATH.
# Install the client first with: sudo ./install-pbs-client-linux.sh
#
# Backup layout (see the BACKUPS_* rules below):
#   BACKUPS_<NAME>=<path>          one backup "<name>" in the base namespace
#   BACKUPS_<NAME>_*=<path>        one backup per immediate subfolder/file "<sub>",
#                                  in namespace "<base>/<name>"
#   BACKUPS_<NAME>_*_*=<path>      one backup per sub-subfolder/file "<subsub>", in
#                                  namespace "<base>/<name>/<sub>"
#
# A plain entry or wildcard match that is a regular file is backed up on its own
# by staging it in a temporary directory first (hardlink, or copy as fallback),
# so proxmox-backup-client can store it as a pxar archive.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$SCRIPT_DIR/.env}"

if ! command -v proxmox-backup-client >/dev/null 2>&1; then
    echo "ERROR: proxmox-backup-client not found in PATH."
    echo "       Install it with: sudo $SCRIPT_DIR/install-pbs-client-linux.sh"
    exit 1
fi

if [[ ! -f "$ENV_FILE" ]]; then
    echo "ERROR: Config file not found: $ENV_FILE"
    echo "       Copy .env.example to .env and fill in the values."
    exit 1
fi

# Load connection settings (everything except the BACKUPS_* lines).
set -a
source <(grep -v '^BACKUPS_' "$ENV_FILE")
set +a

: "${PBS_USER:?PBS_USER is not set in $ENV_FILE}"
: "${PBS_HOST:?PBS_HOST is not set in $ENV_FILE}"
: "${PBS_DATASTORE:?PBS_DATASTORE is not set in $ENV_FILE}"

# API token: user@realm!tokenid@host:datastore, with the token secret in PBS_PASSWORD.
API_KEY="${PBS_API_KEY:+!$PBS_API_KEY}"
export PBS_REPOSITORY="${PBS_USER}@pbs${API_KEY}@${PBS_HOST}:${PBS_DATASTORE}"
export PBS_PASSWORD="${PBS_PASSWORD:-}"

BASE_NS="${NAMESPACE:-linux}"

# Treat a backup as missing when its newest snapshot is older than this many
# hours. 0 disables the age check and only requires a snapshot to exist.
BACKUP_MAX_AGE_HOURS="${BACKUP_MAX_AGE_HOURS:-0}"
if [[ ! "$BACKUP_MAX_AGE_HOURS" =~ ^[0-9]+$ ]]; then
    echo "ERROR: BACKUP_MAX_AGE_HOURS must be a non-negative integer (got '$BACKUP_MAX_AGE_HOURS')" >&2
    exit 2
fi

# Map of "namespace|backup-id" -> source path. BACKUP_FILE marks entries whose
# source is a regular file that must be staged in a temporary directory.
declare -A BACKUPS=() BACKUP_NS=() BACKUP_ID=() BACKUP_FILE=()

add_backup() {
    local key="$1|$2"
    BACKUPS["$key"]="$3"
    BACKUP_NS["$key"]="$1"
    BACKUP_ID["$key"]="$2"
    BACKUP_FILE["$key"]=0
}

# Parse the BACKUPS_* lines without splitting values that contain "=".
while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^BACKUPS_ ]] || continue
    key="${line%%=*}"
    value="${line#*=}"
    # Remove surrounding double quotes.
    value="${value%\"}"
    value="${value#\"}"

    if [[ "$key" == *_\* ]]; then
        # Wildcard rule: count the "_*" levels and walk that many folders deep.
        prefix="${key#BACKUPS_}"
        prefix="${prefix%%_\**}"
        prefix="${prefix,,}"
        stars="${key//[^\*]/}"
        depth=${#stars}
        value="${value%/}"

        if [[ ! -d "$value" ]]; then
            echo "WARNING: Source folder does not exist, skipping: $value"
            continue
        fi

        while IFS= read -r -d '' entry; do
            rel="${entry#"$value"/}"
            IFS=/ read -r -a parts <<< "$rel"
            ns="$BASE_NS/$prefix"
            for ((i = 0; i < ${#parts[@]} - 1; i++)); do
                ns+="/${parts[i],,}"
            done
            id="$prefix"
            for part in "${parts[@]}"; do
                id+="-${part,,}"
            done
            add_backup "$ns" "$id" "$entry"
            if [[ -f "$entry" ]]; then
                BACKUP_FILE["$ns|$id"]=1
            fi
        done < <(find "$value" -mindepth "$depth" -maxdepth "$depth" \
            \( -type d -o -type f \) -print0)
        continue
    fi

    # Plain rule: one backup named after the lowercased suffix.
    name="${key#BACKUPS_}"
    id="${name,,}"
    add_backup "$BASE_NS" "$id" "$value"
    if [[ -f "$value" && ! -L "$value" ]]; then
        BACKUP_FILE["$BASE_NS|$id"]=1
    fi
done < <(grep -E '^BACKUPS_' "$ENV_FILE")

if [[ ${#BACKUPS[@]} -eq 0 ]]; then
    echo "No BACKUPS_* entries found in $ENV_FILE. Nothing to do."
    exit 0
fi

# Which backups to run: "all" (missing ones first) or "missing" (only those
# that have no snapshot on the PBS yet, or none within BACKUP_MAX_AGE_HOURS).
BACKUP_MODE="${BACKUP_MODE:-all}"
case "$BACKUP_MODE" in
    all|missing) ;;
    *)
        echo "ERROR: BACKUP_MODE must be 'all' or 'missing' (got '$BACKUP_MODE')" >&2
        exit 2
        ;;
esac

# Dry run only prints which backups would run; nothing is uploaded and no
# namespaces are created.
DRY_RUN="${DRY_RUN:-0}"
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        *)
            echo "ERROR: unknown argument: $arg" >&2
            exit 2
            ;;
    esac
done
case "$DRY_RUN" in
    0|1) ;;
    *)
        echo "ERROR: DRY_RUN must be 0 or 1 (got '$DRY_RUN')" >&2
        exit 2
        ;;
esac

# Return success if the PBS holds a snapshot for the group that is recent
# enough. With BACKUP_MAX_AGE_HOURS unset (0), any snapshot counts. A failed
# lookup or an unusable timestamp is treated as "missing" so the backup is
# attempted instead of being silently skipped (for example when the namespace
# does not exist yet).
backup_exists() {
    local ns="$1" id="$2" json latest now
    if ! json="$(proxmox-backup-client snapshot list "host/$id" \
        --repository "$PBS_REPOSITORY" \
        --ns "$ns" \
        --output-format json 2>/dev/null)"; then
        return 1
    fi
    [[ "$json" == *'"backup-id"'* ]] || return 1

    (( BACKUP_MAX_AGE_HOURS > 0 )) || return 0

    latest="$(printf '%s\n' "$json" |
        grep -oE '"backup-time"[[:space:]]*:[[:space:]]*[0-9]+' |
        grep -oE '[0-9]+$' |
        sort -n | tail -n1)" || true
    [[ -n "$latest" ]] || return 1

    printf -v now '%(%s)T' -1
    (( now - latest < BACKUP_MAX_AGE_HOURS * 3600 ))
}

# Create a namespace and any missing parents. Existing namespaces are ignored.
ensure_namespace() {
    local ns="$1" path="" name
    local parts
    IFS=/ read -r -a parts <<< "$ns"
    for name in "${parts[@]}"; do
        path="${path:+$path/}$name"
        proxmox-backup-client namespace create "$path" --repository "$PBS_REPOSITORY" >/dev/null 2>&1 || true
    done
}

# Temporary directories created for single-file backups. Each is removed after
# its backup; the traps are a safety net for interruptions.
TEMP_DIRS=()
STAGED_DIR=""

cleanup_temp_dirs() {
    local dir
    for dir in "${TEMP_DIRS[@]}"; do
        [[ -n "$dir" ]] && rm -rf -- "$dir"
    done
}

on_exit() {
    local status=$?
    trap - EXIT INT TERM
    cleanup_temp_dirs
    exit "$status"
}

on_signal() {
    trap - EXIT INT TERM
    cleanup_temp_dirs
    exit "$1"
}

trap on_exit EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

# Stage a regular file in a temporary directory so it can be stored as a pxar
# archive. A hardlink avoids copying when the temporary directory is on the same
# filesystem; otherwise fall back to a full copy.
stage_file() {
    local src="$1" dir
    STAGED_DIR=""
    dir="$(mktemp -d "${TMPDIR:-/tmp}/pbs-file.XXXXXX")" || return 1
    TEMP_DIRS+=("$dir")
    if ! ln -- "$src" "$dir/" 2>/dev/null; then
        if ! cp -a -- "$src" "$dir/"; then
            rm -rf -- "$dir"
            return 1
        fi
    fi
    STAGED_DIR="$dir"
}

# Split the backups into those the PBS already has a recent snapshot for and
# those it does not (or whose snapshot is older than BACKUP_MAX_AGE_HOURS), so
# missing ones can run first (or exclusively).
missing_keys=() present_keys=()
for key in "${!BACKUPS[@]}"; do
    if [[ -e "${BACKUPS[$key]}" ]] &&
        ! backup_exists "${BACKUP_NS[$key]}" "${BACKUP_ID[$key]}"; then
        missing_keys+=("$key")
    else
        present_keys+=("$key")
    fi
done

if [[ "$BACKUP_MODE" == "missing" ]]; then
    if (( ${#missing_keys[@]} == 0 )); then
        echo "No missing backups; nothing to do."
        exit 0
    fi
    run_keys=("${missing_keys[@]}")
else
    run_keys=("${missing_keys[@]}" "${present_keys[@]}")
fi

failed=0
planned=0
for key in "${run_keys[@]}"; do
    src="${BACKUPS[$key]}"
    backup_id="${BACKUP_ID[$key]}"
    ns="${BACKUP_NS[$key]}"
    is_file="${BACKUP_FILE[$key]:-0}"

    if [[ ! -e "$src" ]]; then
        echo "WARNING: Source does not exist, skipping: $src"
        failed=1
        continue
    fi

    if [[ "$DRY_RUN" == "1" ]]; then
        if (( is_file )); then
            echo "[DRY RUN] Would back up file: $ns/$backup_id"
        else
            echo "[DRY RUN] Would back up: $ns/$backup_id"
        fi
        echo "[DRY RUN] Source: $src"
        planned=$((planned + 1))
        continue
    fi

    ensure_namespace "$ns"

    backup_src="$src"
    if (( is_file )); then
        echo "Backing up file: $ns/$backup_id"
        echo "Source: $src"
        if ! stage_file "$src"; then
            echo "ERROR: Could not stage file for backup: $src"
            failed=1
            continue
        fi
        backup_src="$STAGED_DIR"
        echo "Staged in temporary directory: $backup_src"
    else
        echo "Backing up: $ns/$backup_id"
        echo "Source: $src"
    fi

    # --all-file-systems true also includes mounted datasets under the source path.
    if ! proxmox-backup-client backup \
        "${backup_id}.pxar:${backup_src}" \
        --repository "$PBS_REPOSITORY" \
        --ns "$ns" \
        --backup-type host \
        --backup-id "$backup_id" \
        --all-file-systems true; then
        echo "ERROR: Backup failed: $ns/$backup_id"
        failed=1
    fi

    if (( is_file )); then
        rm -rf -- "$backup_src"
    fi
done

if [[ "$DRY_RUN" == "1" ]]; then
    echo "Dry run: $planned backup(s) would run; nothing was uploaded."
fi

exit "$failed"
