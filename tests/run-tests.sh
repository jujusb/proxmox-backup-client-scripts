#!/usr/bin/env bash
# Dependency-free test suite for backup-job.sh and proxmox-backup-client.sh.
# Usage: tests/run-tests.sh
set -Eeuo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$TEST_DIR/.." && pwd)"
MOCK_DIR="$TEST_DIR/mocks"
CLIENT="$REPO_DIR/proxmox-backup-client.sh"
JOB="$REPO_DIR/backup-job.sh"

PASS=0
FAIL=0
T=""

fail() {
    printf '    %s\n' "$*" >&2
    return 1
}

assert_eq() {
    [[ "$1" == "$2" ]] || fail "${3:-assertion failed} (expected [$1], got [$2])"
}

assert_contains() {
    [[ "$1" == *"$2"* ]] || fail "${3:-expected output to contain [$2]} (got [$1])"
}

setup_tmp() {
    T="$(mktemp -d)"
    trap 'rm -rf "$T"' EXIT
    mkdir -p "$T/logs"
}

write_env() {
    local file="$1"
    shift
    {
        printf 'PBS_USER=user\n'
        printf 'PBS_HOST=host\n'
        printf 'PBS_DATASTORE=store\n'
        printf 'NAMESPACE=ns\n'
        printf '%s\n' "$@"
    } >"$file"
}

standard_sources() {
    mkdir -p "$T/src/alpha" "$T/src/beta" "$T/src/gamma/one" "$T/src/gamma/two"
    write_env "$T/env" \
        "BACKUPS_ALPHA=$T/src/alpha" \
        "BACKUPS_BETA=$T/src/beta" \
        "BACKUPS_GAMMA_*=$T/src/gamma"
    export MOCK_LOG="$T/backups.log"
    export MOCK_EXISTING="beta gamma-one"
}

run_client() {
    local mode="$1" status=0
    BACKUP_MODE="$mode" PATH="$MOCK_DIR:$PATH" ENV_FILE="$T/env" \
        bash "$CLIENT" >"$T/out.txt" 2>&1 || status=$?
    printf '%s\n' "$status" >"$T/status"
}

run_job() {
    local status=0
    JOB_SCRIPT="${JOB_SCRIPT:-$T/job.sh}" LOG_DIR="$T/logs" \
        bash "$JOB" "$@" >"$T/out.txt" 2>&1 || status=$?
    printf '%s\n' "$status" >"$T/status"
}

backup_lines() {
    if [[ -f "$MOCK_LOG" ]]; then
        cat "$MOCK_LOG"
    fi
}

backup_ids() {
    backup_lines | sed 's#.*/##'
}

line_count() {
    backup_lines | wc -l | tr -d ' '
}

join_sorted() {
    sort | tr '\n' ' ' | sed 's/ $//'
}

assert_missing_before_present() {
    local missing=" $1 " present=" $2 " line id seen_present=0
    while IFS= read -r line; do
        id="${line##*/}"
        if [[ "$missing" == *" $id "* ]]; then
            if (( seen_present )); then
                fail "missing backup '$id' ran after a present one"
            fi
        elif [[ "$present" == *" $id "* ]]; then
            seen_present=1
        else
            fail "unexpected backup '$id'"
        fi
    done < <(backup_lines)
}

#######################################
# proxmox-backup-client.sh
#######################################

test_all_mode_runs_missing_first() {
    setup_tmp
    standard_sources
    run_client all

    assert_eq 0 "$(<"$T/status")" "all mode should succeed"
    assert_eq 4 "$(line_count)" "all mode should attempt every backup"
    assert_eq "alpha gamma-two" \
        "$(backup_ids | head -n 2 | join_sorted)" \
        "missing backups should run first"
    assert_eq "beta gamma-one" \
        "$(backup_ids | tail -n 2 | join_sorted)" \
        "present backups should run last"
    assert_missing_before_present "alpha gamma-two" "beta gamma-one"
}

test_missing_mode_runs_only_missing() {
    setup_tmp
    standard_sources
    run_client missing

    assert_eq 0 "$(<"$T/status")" "missing mode should succeed"
    assert_eq 2 "$(line_count)" "missing mode should only attempt missing backups"
    assert_eq "alpha gamma-two" \
        "$(backup_ids | join_sorted)" \
        "missing mode should skip backups that already exist"
}

test_missing_mode_with_nothing_missing_is_a_noop() {
    setup_tmp
    mkdir -p "$T/src/alpha" "$T/src/beta"
    write_env "$T/env" \
        "BACKUPS_ALPHA=$T/src/alpha" \
        "BACKUPS_BETA=$T/src/beta"
    export MOCK_LOG="$T/backups.log"
    export MOCK_EXISTING="alpha beta"

    run_client missing

    assert_eq 0 "$(<"$T/status")" "missing mode should succeed"
    assert_contains "$(<"$T/out.txt")" "No missing backups; nothing to do."
    assert_eq 0 "$(line_count)" "no backup should be attempted"
}

test_lookup_failure_is_treated_as_missing() {
    setup_tmp
    standard_sources
    export MOCK_FAIL_LOOKUPS=1

    run_client missing

    assert_eq 0 "$(<"$T/status")" "missing mode should succeed"
    assert_eq 4 "$(line_count)" \
        "lookup failures should fall back to attempting every backup"
}

test_invalid_backup_mode_is_rejected() {
    setup_tmp
    standard_sources

    run_client bogus

    assert_eq 2 "$(<"$T/status")" "invalid mode should exit 2"
    assert_contains "$(<"$T/out.txt")" "BACKUP_MODE must be 'all' or 'missing'"
}

test_missing_source_warns_and_fails_all_mode() {
    setup_tmp
    mkdir -p "$T/src/alpha"
    write_env "$T/env" \
        "BACKUPS_ALPHA=$T/src/alpha" \
        "BACKUPS_GONE=$T/src/gone"
    export MOCK_LOG="$T/backups.log"
    export MOCK_EXISTING=""

    run_client all

    assert_eq 1 "$(<"$T/status")" "a missing source should make the run fail"
    assert_contains "$(<"$T/out.txt")" "WARNING: Source does not exist, skipping: $T/src/gone"
    assert_eq 1 "$(line_count)" "only the existing source should be backed up"
}

test_no_backup_entries_is_a_noop() {
    setup_tmp
    write_env "$T/env"
    export MOCK_LOG="$T/backups.log"

    run_client all

    assert_eq 0 "$(<"$T/status")" "an empty config should succeed"
    assert_contains "$(<"$T/out.txt")" "No BACKUPS_* entries found"
    assert_eq 0 "$(line_count)" "nothing should be attempted"
}

#######################################
# backup-job.sh
#######################################

write_fake_job() {
    cat >"$T/job.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$BACKUP_MODE" >"$OUT_FILE"
EOF
    chmod +x "$T/job.sh"
}

test_job_run_passes_all_mode() {
    setup_tmp
    write_fake_job
    export OUT_FILE="$T/mode.txt"

    run_job run --foreground

    assert_eq 0 "$(<"$T/status")" "run --foreground should succeed"
    assert_eq "all" "$(<"$OUT_FILE")" "run should pass BACKUP_MODE=all"
}

test_job_run_missing_passes_missing_mode() {
    setup_tmp
    write_fake_job
    export OUT_FILE="$T/mode.txt"

    run_job run-missing --foreground

    assert_eq 0 "$(<"$T/status")" "run-missing --foreground should succeed"
    assert_eq "missing" "$(<"$OUT_FILE")" "run-missing should pass BACKUP_MODE=missing"
}

test_job_rejects_bad_option() {
    setup_tmp
    write_fake_job

    run_job run --bad

    assert_eq 2 "$(<"$T/status")" "a bad option should exit 2"
    assert_contains "$(<"$T/out.txt")" "Usage:"
}

test_job_rejects_unknown_command() {
    setup_tmp
    write_fake_job

    run_job bogus

    assert_eq 1 "$(<"$T/status")" "an unknown command should exit 1"
    assert_contains "$(<"$T/out.txt")" "run-missing"
}

test_job_writes_log_status_and_list() {
    setup_tmp
    cat >"$T/job.sh" <<'EOF'
#!/usr/bin/env bash
echo "hello from job"
EOF
    chmod +x "$T/job.sh"

    run_job run --foreground
    assert_eq 0 "$(<"$T/status")" "run --foreground should succeed"
    assert_contains "$(cat "$T/logs/latest.log")" "Job started:"
    assert_contains "$(cat "$T/logs/latest.log")" "hello from job"
    assert_contains "$(cat "$T/logs/latest.log")" "Job finished with exit code 0"

    run_job status
    assert_contains "$(<"$T/out.txt")" "NOT RUNNING"
    assert_contains "$(<"$T/out.txt")" "Latest log:"

    run_job list
    assert_contains "$(<"$T/out.txt")" "backup-"
}

test_job_propagates_job_failure() {
    setup_tmp
    cat >"$T/job.sh" <<'EOF'
#!/usr/bin/env bash
exit 3
EOF
    chmod +x "$T/job.sh"

    run_job run --foreground

    assert_eq 3 "$(<"$T/status")" "the job exit code should be propagated"
    assert_contains "$(cat "$T/logs/latest.log")" "Job finished with exit code 3"
}

#######################################
# runner
#######################################

run_case() {
    local name="$1" fn="$2" status
    printf '== %s\n' "$name"
    set +e
    ( set -e; "$fn" )
    status=$?
    set -e
    if (( status == 0 )); then
        PASS=$((PASS + 1))
        printf 'ok   - %s\n' "$name"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL - %s\n' "$name"
    fi
}

run_case "client: all mode runs missing backups first" test_all_mode_runs_missing_first
run_case "client: missing mode runs only missing backups" test_missing_mode_runs_only_missing
run_case "client: missing mode with nothing missing is a noop" test_missing_mode_with_nothing_missing_is_a_noop
run_case "client: lookup failure is treated as missing" test_lookup_failure_is_treated_as_missing
run_case "client: invalid BACKUP_MODE is rejected" test_invalid_backup_mode_is_rejected
run_case "client: missing source warns and fails all mode" test_missing_source_warns_and_fails_all_mode
run_case "client: no BACKUPS_* entries is a noop" test_no_backup_entries_is_a_noop
run_case "job: run passes all mode" test_job_run_passes_all_mode
run_case "job: run-missing passes missing mode" test_job_run_missing_passes_missing_mode
run_case "job: rejects a bad option" test_job_rejects_bad_option
run_case "job: rejects an unknown command" test_job_rejects_unknown_command
run_case "job: writes log, status and list" test_job_writes_log_status_and_list
run_case "job: propagates job failure" test_job_propagates_job_failure

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
