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

assert_not_contains() {
    [[ "$1" != *"$2"* ]] || fail "${3:-expected output not to contain [$2]}"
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
    shift || true
    BACKUP_MODE="$mode" PATH="$MOCK_DIR:$PATH" ENV_FILE="$T/env" \
        bash "$CLIENT" "$@" >"$T/out.txt" 2>&1 || status=$?
    printf '%s\n' "$status" >"$T/status"
}

run_job() {
    local status=0
    JOB_SCRIPT="${JOB_SCRIPT:-$T/job.sh}" LOG_DIR="$T/logs" \
        bash "$JOB" "$@" >"$T/out.txt" 2>&1 || status=$?
    printf '%s\n' "$status" >"$T/status"
}

run_docker_wrapper() {
    local status=0
    MOCK_DOCKER_LOG="$T/docker.log" PATH="$MOCK_DIR:$PATH" \
        bash "$REPO_DIR/run.sh" "$@" >"$T/out.txt" 2>&1 || status=$?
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

source_records() {
    if [[ -f "$MOCK_SOURCE_LOG" ]]; then
        cat "$MOCK_SOURCE_LOG"
    fi
}

assert_staging_empty() {
    assert_eq "" "$(find "${TMPDIR:-/tmp}" -mindepth 1 -maxdepth 1 -print -quit)" \
        "temporary staging directories should be removed"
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

test_dry_run_lists_all_without_uploading() {
    setup_tmp
    standard_sources
    export MOCK_NAMESPACE_LOG="$T/namespaces.log"

    run_client all --dry-run

    assert_eq 0 "$(<"$T/status")" "dry run should succeed"
    assert_eq 0 "$(line_count)" "dry run must not upload anything"
    assert_contains "$(<"$T/out.txt")" "[DRY RUN] Would back up: ns/alpha"
    assert_contains "$(<"$T/out.txt")" "[DRY RUN] Would back up: ns/gamma/gamma-two"
    assert_contains "$(<"$T/out.txt")" "Dry run: 4 backup(s) would run; nothing was uploaded."
    [[ ! -s "$T/namespaces.log" ]] || fail "dry run must not create namespaces"
}

test_dry_run_missing_mode_lists_only_missing() {
    setup_tmp
    standard_sources
    export MOCK_NAMESPACE_LOG="$T/namespaces.log"

    run_client missing --dry-run

    assert_eq 0 "$(<"$T/status")" "dry run should succeed"
    assert_eq 0 "$(line_count)" "dry run must not upload anything"
    assert_contains "$(<"$T/out.txt")" "[DRY RUN] Would back up: ns/alpha"
    assert_contains "$(<"$T/out.txt")" "[DRY RUN] Would back up: ns/gamma/gamma-two"
    assert_contains "$(<"$T/out.txt")" "Dry run: 2 backup(s) would run; nothing was uploaded."
    assert_not_contains "$(<"$T/out.txt")" "ns/beta" "dry run should skip present backups"
}

test_wildcard_backs_up_files_via_temp_dir() {
    setup_tmp
    mkdir -p "$T/src/gamma/subdir" "$T/staging"
    printf 'cover\n' >"$T/src/gamma/cover.jpg"
    write_env "$T/env" "BACKUPS_GAMMA_*=$T/src/gamma"
    export MOCK_LOG="$T/backups.log"
    export MOCK_SOURCE_LOG="$T/sources.log"
    export MOCK_EXISTING=""
    export TMPDIR="$T/staging"

    run_client all

    assert_eq 0 "$(<"$T/status")" "wildcard file backup should succeed"
    assert_eq 2 "$(line_count)" "both the folder and the file should be backed up"
    assert_eq "gamma-cover.jpg gamma-subdir" \
        "$(backup_ids | join_sorted)" \
        "file and folder should keep the existing id scheme"
    assert_contains "$(source_records)" "ns/gamma/gamma-cover.jpg|dir|$T/staging/pbs-file."
    assert_contains "$(source_records)" "|cover.jpg " \
        "the staged directory should contain the file"
    assert_contains "$(source_records)" "ns/gamma/gamma-subdir|dir|$T/src/gamma/subdir|" \
        "folders should still be backed up directly"
    assert_staging_empty
}

test_plain_file_entry_is_staged() {
    setup_tmp
    mkdir -p "$T/src" "$T/staging"
    printf 'notes\n' >"$T/src/notes.txt"
    write_env "$T/env" "BACKUPS_NOTES=$T/src/notes.txt"
    export MOCK_LOG="$T/backups.log"
    export MOCK_SOURCE_LOG="$T/sources.log"
    export MOCK_EXISTING=""
    export TMPDIR="$T/staging"

    run_client all

    assert_eq 0 "$(<"$T/status")" "plain file backup should succeed"
    assert_eq 1 "$(line_count)" "the file should be backed up"
    assert_eq "notes" "$(backup_ids)" "plain file should use the entry name as id"
    assert_contains "$(source_records)" "ns/notes|dir|$T/staging/pbs-file."
    assert_contains "$(source_records)" "|notes.txt " \
        "the staged directory should contain the file"
    assert_staging_empty
}

test_nested_wildcard_file_uses_parent_namespace() {
    setup_tmp
    mkdir -p "$T/src/gamma/one" "$T/staging"
    printf 'readme\n' >"$T/src/gamma/one/readme.md"
    write_env "$T/env" "BACKUPS_GAMMA_*_*=$T/src/gamma"
    export MOCK_LOG="$T/backups.log"
    export MOCK_SOURCE_LOG="$T/sources.log"
    export MOCK_EXISTING=""
    export TMPDIR="$T/staging"

    run_client all

    assert_eq 0 "$(<"$T/status")" "nested wildcard file backup should succeed"
    assert_eq 1 "$(line_count)" "the nested file should be backed up"
    assert_eq "gamma-one-readme.md" "$(backup_ids)"
    assert_contains "$(source_records)" "ns/gamma/one/gamma-one-readme.md|dir|$T/staging/pbs-file."
    assert_contains "$(source_records)" "|readme.md "
    assert_staging_empty
}

test_dry_run_file_does_not_stage() {
    setup_tmp
    mkdir -p "$T/src/gamma" "$T/staging"
    printf 'cover\n' >"$T/src/gamma/cover.jpg"
    write_env "$T/env" "BACKUPS_GAMMA_*=$T/src/gamma"
    export MOCK_LOG="$T/backups.log"
    export MOCK_SOURCE_LOG="$T/sources.log"
    export MOCK_EXISTING=""
    export TMPDIR="$T/staging"

    run_client all --dry-run

    assert_eq 0 "$(<"$T/status")" "dry run should succeed"
    assert_eq 0 "$(line_count)" "dry run must not upload anything"
    assert_contains "$(<"$T/out.txt")" "[DRY RUN] Would back up file: ns/gamma/gamma-cover.jpg"
    assert_staging_empty
    [[ ! -s "$MOCK_SOURCE_LOG" ]] || fail "dry run must not stage files"
}

test_file_temp_dir_removed_after_failure() {
    setup_tmp
    mkdir -p "$T/src" "$T/staging"
    printf 'broken\n' >"$T/src/broken.bin"
    write_env "$T/env" "BACKUPS_BROKEN=$T/src/broken.bin"
    export MOCK_LOG="$T/backups.log"
    export MOCK_SOURCE_LOG="$T/sources.log"
    export MOCK_EXISTING=""
    export MOCK_FAIL_IDS="broken"
    export TMPDIR="$T/staging"

    run_client all

    assert_eq 1 "$(<"$T/status")" "a failed file backup should fail the run"
    assert_contains "$(source_records)" "|broken.bin " \
        "the file should have been staged before the failure"
    assert_staging_empty
}

test_file_copy_fallback_when_hardlink_fails() {
    setup_tmp
    mkdir -p "$T/bin" "$T/src" "$T/staging"
    printf '#!/usr/bin/env bash\nexit 1\n' >"$T/bin/ln"
    chmod +x "$T/bin/ln"
    printf 'data\n' >"$T/src/data.bin"
    write_env "$T/env" "BACKUPS_DATA=$T/src/data.bin"
    export MOCK_LOG="$T/backups.log"
    export MOCK_SOURCE_LOG="$T/sources.log"
    export MOCK_EXISTING=""
    export TMPDIR="$T/staging"
    export PATH="$T/bin:$PATH"

    run_client all

    assert_eq 0 "$(<"$T/status")" "copy fallback should allow the backup to succeed"
    assert_eq 1 "$(line_count)" "the file should be backed up"
    assert_contains "$(source_records)" "|data.bin " \
        "the copied file should be present in the staged directory"
    assert_staging_empty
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

test_stale_backup_is_treated_as_missing() {
    setup_tmp
    standard_sources
    export MOCK_STALE_IDS="beta"
    export BACKUP_MAX_AGE_HOURS=24

    run_client missing

    assert_eq 0 "$(<"$T/status")" "missing mode should succeed"
    assert_eq 3 "$(line_count)" "stale backups should be attempted again"
    assert_eq "alpha beta gamma-two" \
        "$(backup_ids | join_sorted)" \
        "stale backups should be treated as missing"
}

test_fresh_backup_is_skipped_when_max_age_set() {
    setup_tmp
    standard_sources
    export BACKUP_MAX_AGE_HOURS=24

    run_client missing

    assert_eq 0 "$(<"$T/status")" "missing mode should succeed"
    assert_eq 2 "$(line_count)" "fresh backups should be skipped"
    assert_eq "alpha gamma-two" \
        "$(backup_ids | join_sorted)" \
        "fresh backups should not be backed up again"
}

test_stale_backup_ignored_when_max_age_disabled() {
    setup_tmp
    standard_sources
    export MOCK_STALE_IDS="beta"
    unset BACKUP_MAX_AGE_HOURS

    run_client missing

    assert_eq 0 "$(<"$T/status")" "missing mode should succeed"
    assert_eq 2 "$(line_count)" \
        "without an age check, existing snapshots should still be skipped"
    assert_eq "alpha gamma-two" "$(backup_ids | join_sorted)"
}

test_all_mode_runs_stale_before_present() {
    setup_tmp
    standard_sources
    export MOCK_STALE_IDS="beta"
    export BACKUP_MAX_AGE_HOURS=24

    run_client all

    assert_eq 0 "$(<"$T/status")" "all mode should succeed"
    assert_eq 4 "$(line_count)" "all mode should attempt every backup"
    assert_missing_before_present "alpha beta gamma-two" "gamma-one"
}

test_invalid_max_age_is_rejected() {
    setup_tmp
    standard_sources
    export BACKUP_MAX_AGE_HOURS="abc"

    run_client all

    assert_eq 2 "$(<"$T/status")" "an invalid age should exit 2"
    assert_contains "$(<"$T/out.txt")" \
        "BACKUP_MAX_AGE_HOURS must be a non-negative integer"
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
printf '%s %s\n' "$BACKUP_MODE" "${DRY_RUN:-0}" >"$OUT_FILE"
EOF
    chmod +x "$T/job.sh"
}

test_job_run_passes_all_mode() {
    setup_tmp
    write_fake_job
    export OUT_FILE="$T/mode.txt"

    run_job run --foreground

    assert_eq 0 "$(<"$T/status")" "run --foreground should succeed"
    assert_eq "all 0" "$(<"$OUT_FILE")" "run should pass BACKUP_MODE=all"
}

test_job_run_missing_passes_missing_mode() {
    setup_tmp
    write_fake_job
    export OUT_FILE="$T/mode.txt"

    run_job run-missing --foreground

    assert_eq 0 "$(<"$T/status")" "run-missing --foreground should succeed"
    assert_eq "missing 0" "$(<"$OUT_FILE")" "run-missing should pass BACKUP_MODE=missing"
}

test_job_run_forwards_dry_run() {
    setup_tmp
    write_fake_job
    export OUT_FILE="$T/mode.txt"

    run_job run --dry-run --foreground

    assert_eq 0 "$(<"$T/status")" "run --dry-run should succeed"
    assert_eq "all 1" "$(<"$OUT_FILE")" "run --dry-run should pass DRY_RUN=1"
}

test_job_run_missing_forwards_dry_run() {
    setup_tmp
    write_fake_job
    export OUT_FILE="$T/mode.txt"

    run_job run-missing --dry-run --foreground

    assert_eq 0 "$(<"$T/status")" "run-missing --dry-run should succeed"
    assert_eq "missing 1" "$(<"$OUT_FILE")" \
        "run-missing --dry-run should pass BACKUP_MODE=missing and DRY_RUN=1"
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
# run.sh (Docker wrapper)
#######################################

test_run_sh_runs_all_in_docker() {
    setup_tmp

    run_docker_wrapper

    assert_eq 0 "$(<"$T/status")" "run.sh should succeed"
    assert_contains "$(<"$T/docker.log")" \
        "compose --env-file compose.env run --rm backup run --foreground"
}

test_run_sh_runs_missing_in_docker() {
    setup_tmp

    run_docker_wrapper run-missing

    assert_eq 0 "$(<"$T/status")" "run.sh run-missing should succeed"
    assert_contains "$(<"$T/docker.log")" \
        "compose --env-file compose.env run --rm backup run-missing --foreground"
}

test_run_sh_runs_all_dry_run_in_docker() {
    setup_tmp

    run_docker_wrapper run --dry-run

    assert_eq 0 "$(<"$T/status")" "run.sh run --dry-run should succeed"
    assert_contains "$(<"$T/docker.log")" \
        "compose --env-file compose.env run --rm backup run --foreground --dry-run"
}

test_run_sh_runs_missing_dry_run_in_docker() {
    setup_tmp

    run_docker_wrapper run-missing --dry-run

    assert_eq 0 "$(<"$T/status")" "run.sh run-missing --dry-run should succeed"
    assert_contains "$(<"$T/docker.log")" \
        "compose --env-file compose.env run --rm backup run-missing --foreground --dry-run"
}

test_run_sh_rejects_unknown_command() {
    setup_tmp

    run_docker_wrapper bogus

    assert_eq 1 "$(<"$T/status")" "an unknown command should exit 1"
    assert_contains "$(<"$T/out.txt")" "run-missing"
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
run_case "client: dry run lists all without uploading" test_dry_run_lists_all_without_uploading
run_case "client: dry run missing mode lists only missing" test_dry_run_missing_mode_lists_only_missing
run_case "client: wildcard backs up files via temp dir" test_wildcard_backs_up_files_via_temp_dir
run_case "client: plain file entry is staged" test_plain_file_entry_is_staged
run_case "client: nested wildcard file uses parent namespace" test_nested_wildcard_file_uses_parent_namespace
run_case "client: dry run file does not stage" test_dry_run_file_does_not_stage
run_case "client: file temp dir removed after failure" test_file_temp_dir_removed_after_failure
run_case "client: file copy fallback when hardlink fails" test_file_copy_fallback_when_hardlink_fails
run_case "client: missing mode with nothing missing is a noop" test_missing_mode_with_nothing_missing_is_a_noop
run_case "client: lookup failure is treated as missing" test_lookup_failure_is_treated_as_missing
run_case "client: stale backup is treated as missing" test_stale_backup_is_treated_as_missing
run_case "client: fresh backup is skipped when max age set" test_fresh_backup_is_skipped_when_max_age_set
run_case "client: stale backup ignored when max age disabled" test_stale_backup_ignored_when_max_age_disabled
run_case "client: all mode runs stale before present" test_all_mode_runs_stale_before_present
run_case "client: invalid max age is rejected" test_invalid_max_age_is_rejected
run_case "client: invalid BACKUP_MODE is rejected" test_invalid_backup_mode_is_rejected
run_case "client: missing source warns and fails all mode" test_missing_source_warns_and_fails_all_mode
run_case "client: no BACKUPS_* entries is a noop" test_no_backup_entries_is_a_noop
run_case "job: run passes all mode" test_job_run_passes_all_mode
run_case "job: run-missing passes missing mode" test_job_run_missing_passes_missing_mode
run_case "job: run forwards dry-run" test_job_run_forwards_dry_run
run_case "job: run-missing forwards dry-run" test_job_run_missing_forwards_dry_run
run_case "job: rejects a bad option" test_job_rejects_bad_option
run_case "job: rejects an unknown command" test_job_rejects_unknown_command
run_case "job: writes log, status and list" test_job_writes_log_status_and_list
run_case "job: propagates job failure" test_job_propagates_job_failure
run_case "run.sh: runs all backups in Docker" test_run_sh_runs_all_in_docker
run_case "run.sh: runs missing backups in Docker" test_run_sh_runs_missing_in_docker
run_case "run.sh: runs all dry-run in Docker" test_run_sh_runs_all_dry_run_in_docker
run_case "run.sh: runs missing dry-run in Docker" test_run_sh_runs_missing_dry_run_in_docker
run_case "run.sh: rejects an unknown command" test_run_sh_rejects_unknown_command

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
