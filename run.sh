#!/usr/bin/env bash
# Build and run the containerised Proxmox Backup Client.
#   ./run.sh              build (if needed) and run all backups in the foreground
#   ./run.sh run-missing  build (if needed) and back up only missing/stale entries
#   ./run.sh build        build the image only
#   ./run.sh status       show last run status
#   ./run.sh logs [N|-f]  show latest log (optionally follow)
set -Eeuo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
export COMPOSE_PROJECT_NAME=proxmox-backup-client

# .env holds BACKUPS_<NAME>_* keys whose "*" Docker Compose rejects, so use a
# separate file for compose interpolation.
dc() { docker compose --env-file compose.env "$@"; }

# The PBS client only ships as an amd64 static binary; aarch64 hosts need the
# kernel binfmt handler to execute it. Register it once if it is missing.
ensure_binfmt() {
    [[ -e /proc/sys/fs/binfmt_misc/qemu-x86_64 ]] && return 0
    echo "Registering amd64 binfmt emulation (x86_64 PBS client on $(uname -m))..."
    if ! docker run --privileged --rm tonistiigi/binfmt --install amd64 >/dev/null; then
        echo "ERROR: could not register binfmt." >&2
        echo "On Debian/Ubuntu install it with:" >&2
        echo "  sudo apt-get install -y qemu-user-static binfmt-support" >&2
        exit 1
    fi
}

case "${1:-run}" in
    build)
        shift
        ensure_binfmt
        dc build "$@"
        ;;
    run|run-missing)
        job_command="${1:-run}"
        shift || true
        ensure_binfmt
        dc build
        dc run --rm backup "$job_command" --foreground "$@"
        ;;
    status)
        ensure_binfmt
        dc run --rm backup status
        ;;
    logs)
        shift
        ensure_binfmt
        dc run --rm backup logs "$@"
        ;;
    *)
        echo "Usage: $0 {run|run-missing|build|status|logs [N|-f]}" >&2
        exit 1
        ;;
esac
