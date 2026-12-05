#!/usr/bin/env bats

setup() {
    source "${BATS_TEST_DIRNAME}/setup_teardown.sh"
    knit_test_require_sqlite
    knit_test_db_setup

    _KNIT_TEST_TMPDIR="$(mktemp -d)"
}

teardown() {
    rm -rf "${_KNIT_TEST_TMPDIR}"
    unset KNIT_JOB_PREFIX
    unset KNIT_SETUP_PREFIX
    knit_test_db_teardown
}

# ---------- submit command registration ----------

@test "submit command is registered" {
    _knit_set_find _KNIT_COMMANDS "submit"
}

@test "submit command uses the \"Jobs\" subcommand title" {
    [ "${_KNIT_CMD_submit_subcommand_title}" = "Jobs" ]
}

# ---------- knit_register_job ----------

@test "knit_register_job adds name to _KNIT_JOBS" {
    _test_job_fn() { :; }
    knit_register_job "myjob" "_test_job_fn" "A test job."
    knit_done
    [[ -v _KNIT_JOBS["myjob"] ]]
}

@test "knit_register_job registers submit:<name> command" {
    _test_job_fn() { :; }
    knit_register_job "myjob" "_test_job_fn" "A test job."
    knit_done
    _knit_set_find _KNIT_COMMANDS "submit__1__myjob"
}

@test "knit_register_job creates DB table named after the job" {
    _test_job_fn() { :; }
    knit_register_job "myjob" "_test_job_fn" "A test job."
    knit_done
    local result
    result=$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='myjob';")
    [ "$result" -eq 1 ]
}

@test "the per-job table has the __exit_status__ column" {
    _test_job_fn() { :; }
    knit_register_job "myjob" "_test_job_fn" "A test job."
    knit_done
    local names
    names=$(sqlite3 "${_KNIT_DATABASE}" \
        "PRAGMA table_info('myjob');" | cut -d'|' -f2 | tr '\n' ',')
    [[ "$names" == *",__exit_status__,"* ]]
}

@test "the submissions jobs table has no __exit_status__ column (state carve-out)" {
    # The submit dispatcher declares the jobs table and opts it out via
    # _knit_without_exit_status; its status lives in the "state" column instead.
    _knit_db_setup_table "submit" "${_KNIT_JOBS_TABLE}"
    local names
    names=$(sqlite3 "${_KNIT_DATABASE}" \
        "PRAGMA table_info('${_KNIT_JOBS_TABLE}');" | cut -d'|' -f2 | tr '\n' ',')
    [[ "$names" != *"__exit_status__"* ]]
    [[ "$names" == *",state,"* ]]
}

# ---------- knit_with_setup ----------

@test "knit_with_setup records the required setup type for the job" {
    _test_job_fn() { :; }
    knit_register_job "myjob" "_test_job_fn" "A test job."
    knit_with_setup "mcenv"
    knit_done
    [ "${_KNIT_CMD_submit__1__myjob_setup}" = "mcenv" ]
}

@test "job --help shows the setup requirement and the parent --setup option" {
    _test_job_fn() { :; }
    knit_register_job "myjob" "_test_job_fn" "A test job."
    knit_with_setup "mcenv"
    knit_with_optional "samples:integer" "10" "Number of samples."
    knit_done
    local result
    result=$(_knit_invoke_command "submit" "myjob" "--help")
    [[ "$result" == *"submit [OPTIONS] -- myjob [OPTIONS]"* ]]
    [[ "$result" == *"--samples"* ]]
    [[ "$result" == *"submit options"* ]]
    [[ "$result" == *"--setup"* ]]
    [[ "$result" == *"Requirements"* ]]
    [[ "$result" == *'Requires a --setup built by the "mcenv" setup.'* ]]
}

@test "job --help omits Requirements when the job needs no setup" {
    _test_job_fn() { :; }
    knit_register_job "myjob" "_test_job_fn" "A test job."
    knit_with_optional "samples:integer" "10" "Number of samples."
    knit_done
    local result
    result=$(_knit_invoke_command "submit" "myjob" "--help")
    [[ "$result" == *"submit [OPTIONS] -- myjob [OPTIONS]"* ]]
    [[ "$result" != *"Requirements"* ]]
}

@test "a job without knit_with_setup has no setup marker" {
    _test_job_fn() { :; }
    knit_register_job "myjob" "_test_job_fn" "A test job."
    knit_done
    [[ ! -v _KNIT_CMD_submit__1__myjob_setup ]]
}

@test "knit_with_setup rejects an invalid setup type name" {
    _test_job_fn() { :; }
    knit_register_job "myjob" "_test_job_fn" "A test job."
    run knit_with_setup "not a name"
    [ "$status" -ne 0 ]
    knit_done
}

@test "knit_with_setup fails when not registering a job" {
    run knit_with_setup "mcenv"
    [ "$status" -ne 0 ]
}

@test "knit_with_setup succeeds inside a non-job command registration" {
    # knit_with_setup is no longer job-only: a plain command may declare it and
    # gains a --setup option plus the generic setup marker (see test_setup.sh for
    # the full generic behavior).
    _test_fn() { :; }
    knit_register "notajob" "_test_fn" "A plain command."
    knit_with_setup "mcenv"
    knit_done
    [ "${_KNIT_CMD_notajob_setup}" = "mcenv" ]
    _knit_set_find "_KNIT_CMD_notajob_optional" "setup"
}

@test "knit_register_job installs before callback" {
    _test_job_fn() { :; }
    knit_register_job "myjob" "_test_job_fn" "A test job."
    knit_done
    local cmd
    _knit_command_mangle cmd "submit:myjob"
    local cb_content
    eval "cb_content=\"\${_KNIT_CMD_${cmd}_before_cb[*]}\""
    [[ "${cb_content}" == *_knit_job_before_cb* ]]
}

@test "knit_register_job installs after callback" {
    _test_job_fn() { :; }
    knit_register_job "myjob" "_test_job_fn" "A test job."
    knit_done
    local cmd
    _knit_command_mangle cmd "submit:myjob"
    local cb_content
    eval "cb_content=\"\${_KNIT_CMD_${cmd}_after_cb[*]}\""
    [[ "${cb_content}" == *_knit_job_after_cb* ]]
}

# Create a minimal jobs table and seed one row. The lifecycle callbacks update
# the "state" column and _knit_job_record_hostnames updates "hostnames", both by
# id; _knit_job_set_state also writes a started_at/ended_at timestamp alongside
# the state, so the table carries those two columns too.
_seed_jobs() {
    local id="$1" state="$2"
    sqlite3 "${_KNIT_DATABASE}" \
        "CREATE TABLE IF NOT EXISTS jobs (id TEXT, state TEXT, hostnames TEXT, started_at TEXT, ended_at TEXT);"
    sqlite3 "${_KNIT_DATABASE}" \
        "INSERT INTO jobs (id, state, hostnames) VALUES ('${id}', '${state}', '');"
}

_state_of() {
    sqlite3 "${_KNIT_DATABASE}" "SELECT state FROM jobs WHERE id='$1';"
}

_hostnames_of() {
    sqlite3 "${_KNIT_DATABASE}" "SELECT hostnames FROM jobs WHERE id='$1';"
}

# Read a lifecycle timestamp column (started_at/ended_at) for a seeded row.
_ts_of() {
    sqlite3 "${_KNIT_DATABASE}" "SELECT $2 FROM jobs WHERE id='$1';"
}

# Replace the backend host source with a fixture exercising the two raw hostfile
# shapes knit_job_hostnames normalises: a ":N" slot suffix and a repeated host.
_stub_hostfile() {
    _knit_sched_hostfile() { printf 'nodeA\nnodeA:4\nnodeB\n'; }
}

# ---------- _knit_job_set_state ----------

@test "set state is a no-op when KNIT_JOB_PREFIX is not set" {
    unset KNIT_JOB_PREFIX
    run _knit_job_set_state "running"
    [ "$status" -eq 0 ]
}

@test "set state updates the jobs row keyed by the job UUID" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/abc-uuid"
    _seed_jobs "abc-uuid" "submitted"
    _knit_job_set_state "running"
    [ "$(_state_of "abc-uuid")" = "running" ]
}

@test "set state running sets started_at and leaves ended_at NULL" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/abc-uuid"
    _seed_jobs "abc-uuid" "submitted"
    _knit_job_set_state "running"
    [[ "$(_ts_of "abc-uuid" started_at)" \
        =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}$ ]]
    [ -z "$(_ts_of "abc-uuid" ended_at)" ]
}

@test "set state terminal sets ended_at for completed, failed and killed" {
    local st
    for st in completed failed killed; do
        export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/${st}-uuid"
        _seed_jobs "${st}-uuid" "running"
        _knit_job_set_state "${st}"
        [ "$(_state_of "${st}-uuid")" = "${st}" ]
        [[ "$(_ts_of "${st}-uuid" ended_at)" \
            =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}$ ]]
    done
}

@test "a running then completed sequence leaves both timestamps set and ordered" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/abc-uuid"
    _seed_jobs "abc-uuid" "submitted"

    # Drive the clock from a stub that yields strictly increasing timestamps
    # instead of the real wall clock: the two transitions fire sub-millisecond
    # apart, so an NTP step on CI could make the second real reading precede the
    # first and spuriously fail the ordering check. The stub still exercises that
    # "running" writes started_at and the terminal state writes ended_at, each
    # with the clock reading taken at its own transition.
    local _tick=0
    _knit_timestamp_now() {
        local -n __knit_ret=$1
        _tick=$(( _tick + 1 ))
        printf -v __knit_ret '2026-01-01 00:00:%02d.000' "${_tick}"
    }

    _knit_job_set_state "running"
    _knit_job_set_state "completed"
    local started ended
    started="$(_ts_of "abc-uuid" started_at)"
    ended="$(_ts_of "abc-uuid" ended_at)"
    [ "${started}" = "2026-01-01 00:00:01.000" ]
    [ "${ended}" = "2026-01-01 00:00:02.000" ]
    # Lexical order equals time order for this format.
    [[ ! "${started}" > "${ended}" ]]
}

@test "set state submitting carries no lifecycle timestamp" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/abc-uuid"
    _seed_jobs "abc-uuid" "prepared"
    _knit_job_set_state "submitting"
    [ -z "$(_ts_of "abc-uuid" started_at)" ]
    [ -z "$(_ts_of "abc-uuid" ended_at)" ]
}

# ---------- _knit_job_record_hostnames ----------

@test "record hostnames is a no-op when KNIT_JOB_PREFIX is not set" {
    unset KNIT_JOB_PREFIX
    _stub_hostfile
    run _knit_job_record_hostnames
    [ "$status" -eq 0 ]
}

@test "record hostnames writes the deduplicated comma-separated list by UUID" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/abc-uuid"
    _seed_jobs "abc-uuid" "running"
    _stub_hostfile
    _knit_job_record_hostnames
    [ "$(_hostnames_of "abc-uuid")" = "nodeA,nodeB" ]
}

# ---------- _knit_job_before_cb ----------

@test "job before callback fails when KNIT_JOB_PREFIX is not set" {
    unset KNIT_JOB_PREFIX
    run _knit_job_before_cb
    [ "$status" -ne 0 ]
}

@test "job before callback marks running and records hosts without re-sourcing the setup env" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    export KNIT_SETUP_PREFIX="${_KNIT_TEST_TMPDIR}"
    # The jobscript already sources .activate.sh before re-entering the experiment
    # (see _knit_sched_write_jobscript), so the before-callback must NOT source it
    # again: a second source would double composable env_append/env_prepend entries.
    # The canary must therefore stay unset.
    printf 'export _KNIT_JOB_CANARY=activated\n' > "${KNIT_SETUP_PREFIX}/.activate.sh"
    _seed_jobs "job" "submitted"
    _stub_hostfile
    _knit_job_before_cb
    [ -z "${_KNIT_JOB_CANARY:-}" ]
    [ "$(_state_of "job")" = "running" ]
    [ "$(_hostnames_of "job")" = "nodeA,nodeB" ]
}

@test "job before callback marks running without sourcing when there is no setup" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    unset KNIT_SETUP_PREFIX
    _seed_jobs "job" "submitted"
    _stub_hostfile
    run _knit_job_before_cb
    [ "$status" -eq 0 ]
    [ "$(_state_of "job")" = "running" ]
}

@test "job before callback installs the kill trap on HUP, TERM and USR1" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    export KNIT_SETUP_PREFIX="${_KNIT_TEST_TMPDIR}"
    : > "${KNIT_SETUP_PREFIX}/.activate.sh"
    _seed_jobs "job" "submitted"
    _stub_hostfile
    _knit_job_before_cb
    trap -p HUP | grep -q _knit_job_killed_trap
    trap -p TERM | grep -q _knit_job_killed_trap
    trap -p USR1 | grep -q _knit_job_killed_trap
}

# ---------- _knit_job_killed_trap ----------

@test "kill trap records the job as killed and exits non-zero" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    _seed_jobs "job" "running"
    run _knit_job_killed_trap
    [ "$status" -eq 143 ]
    [ "$(_state_of "job")" = "killed" ]
}

# ---------- _knit_job_fatal_record ----------

@test "fatal record is a no-op when KNIT_JOB_PREFIX is not set" {
    unset KNIT_JOB_PREFIX
    run _knit_job_fatal_record
    [ "$status" -eq 0 ]
}

@test "fatal record marks a running job as failed" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    _seed_jobs "job" "running"
    _knit_job_fatal_record
    [ "$(_state_of "job")" = "failed" ]
}

@test "fatal record marks a submitted job as failed" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    _seed_jobs "job" "submitted"
    _knit_job_fatal_record
    [ "$(_state_of "job")" = "failed" ]
}

@test "fatal record does not overwrite a killed job" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    _seed_jobs "job" "killed"
    _knit_job_fatal_record
    [ "$(_state_of "job")" = "killed" ]
}

@test "fatal record does not overwrite a completed job" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    _seed_jobs "job" "completed"
    _knit_job_fatal_record
    [ "$(_state_of "job")" = "completed" ]
}

@test "job before callback registers the on-fatal state recorder" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    unset KNIT_SETUP_PREFIX
    _seed_jobs "job" "submitted"
    _stub_hostfile
    _KNIT_ON_FATAL=()
    _knit_job_before_cb
    printf '%s\n' "${_KNIT_ON_FATAL[@]}" | grep -q _knit_job_fatal_record
}

# ---------- _knit_job_after_cb ----------

@test "job after callback marks the job completed on a zero exit status" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    _seed_jobs "job" "running"
    _KNIT_INVOCATION_EXIT_STATUS="0"
    _knit_job_after_cb
    [ "$(_state_of "job")" = "completed" ]
}

@test "job after callback marks the job failed on a non-zero exit status" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    _seed_jobs "job" "running"
    _KNIT_INVOCATION_EXIT_STATUS="7"
    _knit_job_after_cb
    [ "$(_state_of "job")" = "failed" ]
}

@test "job after callback treats an unset exit status as success" {
    export KNIT_JOB_PREFIX="${_KNIT_TEST_TMPDIR}/job"
    _seed_jobs "job" "running"
    unset _KNIT_INVOCATION_EXIT_STATUS
    _knit_job_after_cb
    [ "$(_state_of "job")" = "completed" ]
}

@test "job after callback is a no-op when not running as a job" {
    unset KNIT_JOB_PREFIX
    run _knit_job_after_cb
    [ "$status" -eq 0 ]
}

# ---------- .submit metadata round-trip (M1) ----------

@test ".submit meta write emits a backend line and one opt line per option" {
    declare -A opts=([nodes]="2" [queue]="debug" [account]="")
    _knit_submit_meta_write "${_KNIT_TEST_TMPDIR}/.submit" "slurm" opts
    grep -Fxq "backend=slurm"  "${_KNIT_TEST_TMPDIR}/.submit"
    grep -Fxq "opt:nodes=2"    "${_KNIT_TEST_TMPDIR}/.submit"
    grep -Fxq "opt:queue=debug" "${_KNIT_TEST_TMPDIR}/.submit"
    # An empty value is still written, as a bare "key=".
    grep -Fxq "opt:account="   "${_KNIT_TEST_TMPDIR}/.submit"
}

@test ".submit meta read restores the backend and every option" {
    declare -A opts=([nodes]="2" [queue]="debug" [account]="")
    _knit_submit_meta_write "${_KNIT_TEST_TMPDIR}/.submit" "slurm" opts

    local backend
    declare -A got
    _knit_submit_meta_read "${_KNIT_TEST_TMPDIR}/.submit" backend got
    [ "${backend}" = "slurm" ]
    [ "${got[nodes]}" = "2" ]
    [ "${got[queue]}" = "debug" ]
    [ -v got[account] ]
    [ "${got[account]}" = "" ]
}

@test ".submit meta round-trips values containing '=' and spaces" {
    # extra-args carries site-mandatory scheduler flags verbatim, which may hold
    # both spaces and '=' (e.g. "--foo=bar"); the value is the rest of the line.
    declare -A opts=([extra-args]="-A proj -q debug --foo=bar")
    _knit_submit_meta_write "${_KNIT_TEST_TMPDIR}/.submit" "pbs" opts

    local backend
    declare -A got
    _knit_submit_meta_read "${_KNIT_TEST_TMPDIR}/.submit" backend got
    [ "${backend}" = "pbs" ]
    [ "${got[extra-args]}" = "-A proj -q debug --foo=bar" ]
}
