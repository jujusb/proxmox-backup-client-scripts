#!/usr/bin/env bash
# Runs proxmox-backup-client.sh as a detached background job and manages its logs.
#   run          Back up everything, starting with the backups that do not
#                exist on the PBS yet (use --foreground to stay attached)
#   run-missing  Back up only the entries that have no snapshot on the PBS yet
#                or whose newest snapshot is older than BACKUP_MAX_AGE_HOURS
#                Use --dry-run with either command to only print what would run
#   status       Show whether a backup is running and the result of the last one
#   logs         Show the last lines of the latest log (add -f to follow)
#   list         List all log files
set -Eeuo pipefail
shopt -s nullglob
# TrueNAS: /bin utilities fail with "Function not implemented"; prefer /usr/bin.
export PATH="/usr/bin:/usr/sbin:/bin:/sbin:$PATH"

src="${BASH_SOURCE[0]}"
[[ "$src" == */* ]] || src="./$src"
SCRIPT_DIR="$(cd "${src%/*}" && pwd)"
SCRIPT_PATH="$SCRIPT_DIR/${BASH_SOURCE[0]##*/}"

JOB_SCRIPT="${JOB_SCRIPT:-$SCRIPT_DIR/proxmox-backup-client.sh}"
LOG_DIR="${LOG_DIR:-$SCRIPT_DIR/logs}"
KEEP_LOGS="${KEEP_LOGS:-30}"                 # number of log files to keep
PID_FILE="$LOG_DIR/job.pid"
LATEST_LOG="$LOG_DIR/latest.log"

mkdir -p "$LOG_DIR"

log() {
    local ts
    printf -v ts '%(%Y-%m-%d %H:%M:%S)T' -1
    echo "[$ts] $*"
}

is_running() {
    local pid
    [[ -f "$PID_FILE" ]] || return 1
    pid="$(<"$PID_FILE")"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    # PID 1 always exists inside a container (it is the entrypoint itself), so
    # a stale "1" left by an interrupted foreground run would otherwise look
    # like a backup that is still running forever.
    (( pid > 1 )) || return 1
    [[ "$pid" == "$$" ]] && return 1
    kill -0 "$pid" 2>/dev/null
}

follow_log() {
    local pid="${1:-}"

    # The worker creates the log after it starts, so wait for it rather than
    # asking tail to open a dangling latest.log symlink.
    while [[ ! -e "$LATEST_LOG" ]]; do
        if [[ -z "$pid" ]] || ! kill -0 "$pid" 2>/dev/null; then
            echo "Log file was not created: $LATEST_LOG" >&2
            return 1
        fi
        sleep 0.2
    done

    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
        tail --pid="$pid" -n 50 -f "$LATEST_LOG"
    else
        tail -n 50 "$LATEST_LOG"
    fi
}

cmd_run() {
    local backup_mode="$1" foreground=0 dry_run=0 arg stamp log_file pid command_name
    shift || true
    if [[ "$backup_mode" == "missing" ]]; then
        command_name="run-missing"
    else
        command_name="run"
    fi

    for arg in "$@"; do
        case "$arg" in
            --foreground) foreground=1 ;;
            --dry-run) dry_run=1 ;;
            *)
                echo "Usage: $SCRIPT_PATH $command_name [--foreground] [--dry-run]" >&2
                return 2
                ;;
        esac
    done

    if is_running; then
        pid="$(<"$PID_FILE")"
        echo "Backup is already running (pid $pid); following its log."
        follow_log "$pid"
        return
    fi

    # Discard a PID left behind by a job that has already exited.
    rm -f "$PID_FILE"

    printf -v stamp '%(%Y%m%d-%H%M%S)T' -1
    log_file="$LOG_DIR/backup-$stamp.log"
    : > "$log_file"
    ln -sfn "${log_file##*/}" "$LATEST_LOG"

    if (( foreground )); then
        pid="$$"
        printf '%s\n' "$pid" > "$PID_FILE"
        cmd_worker "$log_file" "$backup_mode" --foreground "$dry_run"
        return $?
    fi

    # The worker is detached from this shell; this command follows its log.
    nohup bash "$SCRIPT_PATH" _worker "$log_file" "$backup_mode" "$dry_run" >/dev/null 2>&1 < /dev/null &
    pid=$!
    printf '%s\n' "$pid" > "$PID_FILE"
    # Handle a worker that exits immediately before its EXIT trap can see the PID file.
    if ! kill -0 "$pid" 2>/dev/null && [[ -f "$PID_FILE" ]] && [[ "$(<"$PID_FILE")" == "$pid" ]]; then
        rm -f "$PID_FILE"
    fi

    echo "Backup started in background (pid $pid). Following log; Ctrl+C stops following only."
    follow_log "$pid"
}

cmd_worker() {
    local log_file="$1" backup_mode="${2:-all}" mode="${3:-}" dry_run="${4:-0}"
    local status=0 old count i

    # Foreground mode displays output while also recording it to the log.
    if [[ "$mode" == "--foreground" ]]; then
        exec > >(tee -a "$log_file") 2>&1
    else
        exec >>"$log_file" 2>&1
    fi

    worker_cleanup() {
        local result=$?
        trap - EXIT
        log "Job finished with exit code $result"

        # Keep only the newest KEEP_LOGS log files. Names embed the timestamp,
        # so the glob (sorted by name) is already oldest to newest.
        old=("$LOG_DIR"/backup-*.log)
        count=${#old[@]}
        for ((i = 0; i < count - KEEP_LOGS; i++)); do
            rm -f -- "${old[i]}" || true
        done

        # Do not remove a PID file that has since been replaced by another run.
        if [[ -f "$PID_FILE" ]] && [[ "$(<"$PID_FILE")" == "$$" ]]; then
            rm -f "$PID_FILE" || true
        fi
        exit "$result"
    }
    trap worker_cleanup EXIT

    log "Job started: $JOB_SCRIPT (mode: $backup_mode, dry-run: $dry_run, pid $$)"
    BACKUP_MODE="$backup_mode" DRY_RUN="$dry_run" bash "$JOB_SCRIPT" || status=$?
    exit "$status"
}

cmd_status() {
    if is_running; then
        echo "RUNNING (pid $(<"$PID_FILE"))"
    else
        echo "NOT RUNNING"
        rm -f "$PID_FILE"
    fi
    if [[ -e "$LATEST_LOG" ]]; then
        echo "Latest log: $LATEST_LOG"
        tail -n 1 "$LATEST_LOG"
    else
        echo "No logs yet."
    fi
}

cmd_logs() {
    if [[ ! -e "$LATEST_LOG" ]]; then
        echo "No logs yet in $LOG_DIR"
        return 1
    fi
    if [[ "${1:-}" == "-f" ]]; then
        tail -n 50 -f "$LATEST_LOG"
    else
        tail -n "${1:-50}" "$LATEST_LOG"
    fi
}

cmd_list() {
    local files=("$LOG_DIR"/backup-*.log)
    if (( ${#files[@]} == 0 )); then
        echo "No logs yet in $LOG_DIR"
        return 0
    fi
    # Newest first, matching the old `ls -lt` order.
    local i
    for ((i = ${#files[@]} - 1; i >= 0; i--)); do
        echo "${files[i]}"
    done
}

case "${1:-status}" in
    run)
        shift
        cmd_run all "$@"
        ;;
    run-missing)
        shift
        cmd_run missing "$@"
        ;;
    _worker)
        [[ $# -ge 2 && $# -le 4 ]] || { echo "Internal worker requires a log file." >&2; exit 2; }
        cmd_worker "$2" "${3:-all}" "" "${4:-0}"
        ;;
    status) cmd_status ;;
    logs)   shift; cmd_logs "$@" ;;
    list)   cmd_list ;;
    *)
        echo "Usage: $0 {run|run-missing} [--foreground] [--dry-run] | status | logs [-f|N] | list"
        exit 1
        ;;
esac
