#!/usr/bin/env bats

# Unit tests for the `prepare` dispatcher (src/prepare.sh) and the --group option
# shared with `submit`. prepare mirrors submit but records a job with state
# "prepared" and never contacts the scheduler.

setup() {
    source "${BATS_TEST_DIRNAME}/setup_teardown.sh"
    knit_test_require_sqlite
    knit_test_require_jq

    knit_test_db_setup

    _KNIT_JQ_EXE="jq"
    _KNIT_TEST_TMPDIR="$(mktemp -d)"

    # Pin the experiment root so a --setup name resolves deterministically under
    # <experiment-root>/setups (the __setup_path__ fallback), and jobs land in
    # <experiment-root>/jobs.
    _KNIT_PREFIX="${_KNIT_TEST_TMPDIR}/.knit"
    mkdir -p "${_KNIT_PREFIX}"
    _KNIT_TEST_SETUP_ROOT="${_KNIT_TEST_TMPDIR}/setups"

    # Force the local backend regardless of the host scheduler: detection's
    # "<unknown>" degrades to local, so no scheduler is contacted.
    _KNIT_DETECTED_JOB_MANAGER="<unknown>"

    KNIT_SCRIPT_PATH="/fake/exp.sh"

    _knit_create_metadata_table
    # The jobs table is normally created lazily by submit's first invocation;
    # prepare records into it but does not own it, so create it up front here.
    _knit_db_setup_table "submit" "jobs"

    # Fail loudly if a test ever reaches the local launcher: prepare must not
    # dispatch.
    _knit_submit_local() { printf 'DISPATCHED\n' >&2; return 1; }
}

teardown() {
    rm -rf "${_KNIT_TEST_TMPDIR}"
    _KNIT_DETECTED_JOB_MANAGER=""
    knit_test_db_teardown
}

# Register a job "myjob" requiring an "mcenv" setup, and build that setup
# instance (with the provenance id marker so a used_by edge is recorded).
_register_myjob_with_setup() {
    local setup="${_KNIT_TEST_SETUP_ROOT}/setup"
    mkdir -p "${setup}"
    printf 'mcenv\n'        > "${setup}/.setup.type"
    printf 'setup-uuid-1\n' > "${setup}/.setup.id"

    _submit_myjob_fn() { :; }
    knit_register_job "myjob" _submit_myjob_fn "test job"
    knit_with_setup "mcenv"
    knit_done
}

# ---------- prepare : build without dispatch ----------

@test "prepare records a prepared job and does not dispatch" {
    _register_myjob_with_setup

    local uuid
    uuid="$(_knit_invoke_command prepare \
        --setup setup --nodes 2 --group sweep -- myjob)"

    knit_type_check "uuid" "${uuid}"

    # The job lands in the unified job root.
    local jobdir
    jobdir="$(find "${_KNIT_TEST_TMPDIR}/jobs" -mindepth 1 -maxdepth 1 -type d)"
    [ -n "${jobdir}" ]
    [ "${uuid}" = "$(basename "${jobdir}")" ]

    # The build wrote the script and froze the submission spec, but issued no
    # scheduler command: there is no .job.id.
    [ -f "${jobdir}/.job.sh" ]
    [ -f "${jobdir}/.submit" ]
    [ ! -f "${jobdir}/.job.id" ]
    grep -Fxq "backend=local" "${jobdir}/.submit"
    grep -Fxq "opt:nodes=2"   "${jobdir}/.submit"

    # The row is recorded with state "prepared" and native-cmd/hostnames empty
    # (filled only on release / at run time).
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${uuid}';")" = "prepared" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT job FROM jobs WHERE id='${uuid}';")" = "myjob" ]
    [ -z "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT native_cmd FROM jobs WHERE id='${uuid}';")" ]
    [ -z "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT hostnames FROM jobs WHERE id='${uuid}';")" ]
}

@test "prepare records a well-formed prepared_at and leaves the other timestamps NULL" {
    _register_myjob_with_setup

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"

    # prepared_at is written at build in SQLite-canonical UTC with ms precision.
    local prepared_at
    prepared_at="$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT prepared_at FROM jobs WHERE id='${uuid}';")"
    [[ "${prepared_at}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}$ ]]

    # The downstream lifecycle timestamps are NULL until their transition happens.
    [ -z "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT submitted_at FROM jobs WHERE id='${uuid}';")" ]
    [ -z "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT started_at FROM jobs WHERE id='${uuid}';")" ]
    [ -z "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT ended_at FROM jobs WHERE id='${uuid}';")" ]
}

@test "_knit_timestamp_now returns a SQLite-canonical UTC millisecond string" {
    local ts
    _knit_timestamp_now ts
    [[ "${ts}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}$ ]]
}

@test "prepare records the --group and submission columns" {
    _register_myjob_with_setup

    local uuid
    uuid="$(_knit_invoke_command prepare \
        --setup setup --nodes 3 --group julia-sweep -- myjob)"

    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT \"group\" FROM jobs WHERE id='${uuid}';")" = "julia-sweep" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT nodes FROM jobs WHERE id='${uuid}';")" = "3" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT setup FROM jobs WHERE id='${uuid}';")" = "setup" ]
}

@test "prepare records resolved queue and walltime, not the raw request" {
    _register_myjob_with_setup

    # A batch backend (so --queue auto resolves) plus a profile declaring queues.
    _knit_metadata_store --key "__scheduler__"     --value "slurm"
    _knit_metadata_store --key "__profile__"       --value "custom"
    _knit_metadata_store --key "__profile_json__"  --value \
        '{"scheduler":{"type":"slurm","queues":{"tiny":{"max_nodes":1},"big":{"min_nodes":1,"max_nodes":8}}}}'
    _knit_metadata_store --key "__default_queue__" --value "auto"

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup --nodes 4 -- myjob)"

    # --queue auto (from the default) resolved to the first fitting queue, skipping
    # the one-node "tiny": the row records the concrete queue, never "auto".
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT queue FROM jobs WHERE id='${uuid}';")" = "big" ]
    # No --walltime was given; the row records the resolved (defaulted) value, not
    # the empty request.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT walltime FROM jobs WHERE id='${uuid}';")" = "01:00:00" ]
}

@test "prepare records the detected backend when no --backend is given" {
    _register_myjob_with_setup

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"
    # The setup forces detection to "<unknown>" -> local.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT backend FROM jobs WHERE id='${uuid}';")" = "local" ]
}

@test "prepare --backend pilot records the pilot backend and no queue" {
    _register_myjob_with_setup

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup --backend pilot -- myjob)"
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT backend FROM jobs WHERE id='${uuid}';")" = "pilot" ]
    # A pilot sub-job carries no site queue and an unbounded walltime.
    [ -z "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT queue FROM jobs WHERE id='${uuid}';")" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT walltime FROM jobs WHERE id='${uuid}';")" = "none" ]
}

@test "prepare rejects an unknown --backend" {
    _register_myjob_with_setup

    run _knit_invoke_command prepare --setup setup --backend bogus -- myjob
    [ "$status" -ne 0 ]
    [[ "$output" == *"Unknown --backend"* ]]
    [[ "$output" == *"native, pilot"* ]]
}

@test "prepare records a used_by edge labelled for the submit table owner" {
    _register_myjob_with_setup

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"

    # The edge target is the "submit" command (which owns the jobs table), not
    # "prepare"; the source is the setup instance.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT target_name FROM __provenance__ \
         WHERE target_id='${uuid}' AND edge_type='used_by';")" = "submit" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT source_id FROM __provenance__ \
         WHERE target_id='${uuid}' AND edge_type='used_by';")" = "setup-uuid-1" ]
}

@test "prepare twice in one process records two distinct prepared rows" {
    _register_myjob_with_setup

    local uuid1 uuid2
    uuid1="$(_knit_invoke_command prepare --setup setup -- myjob)"
    uuid2="$(_knit_invoke_command prepare --setup setup -- myjob)"

    [ "${uuid1}" != "${uuid2}" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM jobs WHERE state='prepared';")" = "2" ]
}

# ---------- submit : --group ----------

@test "submit records the --group column" {
    _register_myjob_with_setup
    _knit_submit_local() { printf '9999\n'; }

    local uuid
    uuid="$(_knit_invoke_command submit \
        --setup setup --group release-a -- myjob)"

    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT \"group\" FROM jobs WHERE id='${uuid}';")" = "release-a" ]
    # A direct submit still dispatches: the launcher id is recorded, tagged with
    # the backend that minted it.
    local jobdir
    jobdir="$(_knit_job_dir "${uuid}")"
    [ "$(cat "${jobdir}/.job.id")" = "local:9999" ]
}

# ---------- knit_register_job : reserved names ----------

@test "knit_register_job rejects the reserved name prepared" {
    _reserved_fn() { :; }
    run knit_register_job "prepared" _reserved_fn "d"
    [ "$status" -ne 0 ]
    [[ "$output" == *"reserved"* ]]
}

@test "knit_register_job rejects the reserved name next" {
    _reserved_fn() { :; }
    run knit_register_job "next" _reserved_fn "d"
    [ "$status" -ne 0 ]
    [[ "$output" == *"reserved"* ]]
}

@test "knit_register_job rejects the reserved name from" {
    _reserved_fn() { :; }
    run knit_register_job "from" _reserved_fn "d"
    [ "$status" -ne 0 ]
    [[ "$output" == *"reserved"* ]]
}

# ---------- submit prepared / submit next : release ----------

# Make the local backend "dispatch" succeed by returning a fake launcher pid, so
# a release advances the row and writes .job.id without a real scheduler.
_stub_dispatch_ok() {
    _knit_submit_local() { printf '4242\n'; }
}

@test "submit prepared --id releases a prepared job" {
    _register_myjob_with_setup
    _stub_dispatch_ok

    local uuid released
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"
    released="$(_knit_invoke_command submit prepared --id "${uuid}")"

    # The release echoes the job UUID and advances the row to "submitted".
    [ "${released}" = "${uuid}" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${uuid}';")" = "submitted" ]
    # The launcher id from the successful dispatch is recorded, backend-tagged.
    local jobdir
    jobdir="$(_knit_job_dir "${uuid}")"
    [ "$(cat "${jobdir}/.job.id")" = "local:4242" ]
    # native-cmd is filled at release (empty while prepared).
    [ -n "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT native_cmd FROM jobs WHERE id='${uuid}';")" ]
}

@test "submit prepared --id on a non-prepared row is fatal" {
    _register_myjob_with_setup
    _stub_dispatch_ok

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"
    _knit_invoke_command submit prepared --id "${uuid}"

    # A second release finds the row already "submitted": fatal, no re-dispatch.
    run _knit_invoke_command submit prepared --id "${uuid}"
    [ "$status" -ne 0 ]
    [[ "$output" == *"not prepared"* ]]
}

@test "submit prepared --id with an unknown id is fatal" {
    _register_myjob_with_setup

    run _knit_invoke_command submit prepared --id "does-not-exist"
    [ "$status" -ne 0 ]
    [[ "$output" == *"No job found"* ]]
}

@test "submit prepared without --id is fatal" {
    _register_myjob_with_setup

    run _knit_invoke_command submit prepared
    [ "$status" -ne 0 ]
    [[ "$output" == *"requires --id"* ]]
}

@test "submit next releases prepared jobs in prepare order" {
    _register_myjob_with_setup
    _stub_dispatch_ok

    local u1 u2 u3
    u1="$(_knit_invoke_command prepare --setup setup -- myjob)"
    u2="$(_knit_invoke_command prepare --setup setup -- myjob)"
    u3="$(_knit_invoke_command prepare --setup setup -- myjob)"

    # Claim order is the table's rowid (insertion order), so the oldest-prepared
    # job releases first regardless of the uuidv7 ids' wall-clock ordering.
    [ "$(_knit_invoke_command submit next)" = "${u1}" ]
    [ "$(_knit_invoke_command submit next)" = "${u2}" ]
    [ "$(_knit_invoke_command submit next)" = "${u3}" ]
}

@test "submit next returns non-zero when no prepared job remains" {
    _register_myjob_with_setup
    _stub_dispatch_ok

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"
    _knit_invoke_command submit next >/dev/null

    run _knit_invoke_command submit next
    [ "$status" -ne 0 ]
}

@test "submit next reports the empty queue by default" {
    _register_myjob_with_setup

    run _knit_invoke_command submit next
    [ "$status" -ne 0 ]
    [[ "$output" == *"No prepared job to release."* ]]
}

@test "submit next stays silent on an empty queue when _KNIT_SUBMIT_NEXT_QUIET=true" {
    _register_myjob_with_setup

    # Drain sets this around its probe so the loop's final (empty) call does not
    # print a contradictory line before drain's own summary.
    _KNIT_SUBMIT_NEXT_QUIET=true run _knit_invoke_command submit next
    [ "$status" -ne 0 ]
    [[ "$output" != *"No prepared job to release."* ]]
}

@test "submit next --type filters by job type" {
    _register_myjob_with_setup
    _stub_dispatch_ok
    _submit_other_fn() { :; }
    knit_register_job "other" _submit_other_fn "another test job"
    knit_with_setup "mcenv"
    knit_done

    local u_my u_other
    u_my="$(_knit_invoke_command prepare --setup setup -- myjob)"
    u_other="$(_knit_invoke_command prepare --setup setup -- other)"

    # Selecting --type other skips the older myjob and releases the other job.
    [ "$(_knit_invoke_command submit next --type other)" = "${u_other}" ]
    # myjob is still prepared afterwards.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${u_my}';")" = "prepared" ]
}

@test "submit next --group filters by group" {
    _register_myjob_with_setup
    _stub_dispatch_ok

    local u_a u_b
    u_a="$(_knit_invoke_command prepare --setup setup --group a -- myjob)"
    u_b="$(_knit_invoke_command prepare --setup setup --group b -- myjob)"

    [ "$(_knit_invoke_command submit next --group b)" = "${u_b}" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${u_a}';")" = "prepared" ]
}

@test "submit next claims exactly one prepared row" {
    _register_myjob_with_setup
    _stub_dispatch_ok

    _knit_invoke_command prepare --setup setup -- myjob >/dev/null
    _knit_invoke_command prepare --setup setup -- myjob >/dev/null

    _knit_invoke_command submit next >/dev/null

    # One row released (submitted), one still prepared: the claim moved a single
    # row, not both.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM jobs WHERE state='submitted';")" = "1" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM jobs WHERE state='prepared';")" = "1" ]
}

@test "submit prepared --id is fatal on a backend mismatch and leaves the job prepared" {
    _register_myjob_with_setup
    _stub_dispatch_ok

    # Prepared for the pilot, but this environment's backend is local.
    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup --backend pilot -- myjob)"

    run _knit_invoke_command submit prepared --id "${uuid}"
    [ "$status" -ne 0 ]
    [[ "$output" == *"prepared for the \"pilot\" backend"* ]]
    [[ "$output" == *"local"* ]]
    # The row is untouched: still claimable where the pilot backend is active.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${uuid}';")" = "prepared" ]
}

@test "submit next skips a backend-mismatched job and releases a matching one" {
    _register_myjob_with_setup
    _stub_dispatch_ok

    # Oldest is a pilot job (not releasable here); next is a native/local one.
    local u_pilot u_local
    u_pilot="$(_knit_invoke_command prepare --setup setup --backend pilot -- myjob)"
    u_local="$(_knit_invoke_command prepare --setup setup -- myjob)"

    # submit next skips the mismatched pilot job and releases the local one.
    [ "$(_knit_invoke_command submit next)" = "${u_local}" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${u_local}';")" = "submitted" ]
    # The pilot job stays prepared (never claimed here, never stranded).
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${u_pilot}';")" = "prepared" ]
}

@test "submit next is fatal when only backend-mismatched jobs remain" {
    _register_myjob_with_setup
    _stub_dispatch_ok

    _knit_invoke_command prepare --setup setup --backend pilot -- myjob >/dev/null

    run _knit_invoke_command submit next
    [ "$status" -ne 0 ]
    [[ "$output" == *"No prepared job to release on the \"local\" backend"* ]]
    [[ "$output" == *"pilot"* ]]
}

@test "submit prepared --wait threads the wait flag to the backend" {
    _register_myjob_with_setup
    _stub_dispatch_ok
    # The release now blocks via _knit_job_wait_one (the same seam `job wait` and
    # `submit drain` use), which reads the terminal state back and returns its
    # code. Record that it was called, and report success.
    _knit_job_wait_one() { printf 'waited\n' > "${_KNIT_TEST_TMPDIR}/.waited"; return 0; }

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"
    _knit_invoke_command submit prepared --id "${uuid}" --wait >/dev/null

    # A prepared job freezes wait=false; the release --wait must override it so the
    # release blocks (calls _knit_job_wait_one).
    [ -f "${_KNIT_TEST_TMPDIR}/.waited" ]
}

@test "submit next without --wait does not block" {
    _register_myjob_with_setup
    _stub_dispatch_ok
    _knit_job_wait_one() { printf 'waited\n' > "${_KNIT_TEST_TMPDIR}/.waited"; return 0; }

    _knit_invoke_command prepare --setup setup -- myjob >/dev/null
    _knit_invoke_command submit next >/dev/null

    [ ! -f "${_KNIT_TEST_TMPDIR}/.waited" ]
}

@test "submit prepared --wait prints the UUID and keeps stdout to the UUID alone" {
    _register_myjob_with_setup
    _stub_dispatch_ok
    # The wait's printed state is discarded by the release so `submit`'s stdout
    # stays the one UUID line. If the wait leaked to stdout, a second line would
    # appear.
    _knit_job_wait_one() { printf 'LEAKED\n'; return 0; }

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"

    run _knit_invoke_command submit prepared --id "${uuid}" --wait
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "${uuid}" ]
    [ "${#lines[@]}" -eq 1 ]
}

@test "submit prepared --wait exits non-zero when the job fails" {
    _register_myjob_with_setup
    _stub_dispatch_ok
    # _knit_job_wait_one returns non-zero for a failed/killed job; the release must
    # propagate that as its exit status and warn, pointing at the job's stderr.
    _knit_job_wait_one() { printf 'failed\n'; return 1; }

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"

    run _knit_invoke_command submit prepared --id "${uuid}" --wait
    [ "$status" -ne 0 ]
    [ "${lines[0]}" = "${uuid}" ]
    [[ "$output" == *"did not complete successfully"* ]]
}

@test "submit prepared --wait exits zero when the job completes" {
    _register_myjob_with_setup
    _stub_dispatch_ok
    _knit_job_wait_one() { printf 'completed\n'; return 0; }

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"

    run _knit_invoke_command submit prepared --id "${uuid}" --wait
    [ "$status" -eq 0 ]
    [[ "$output" != *"did not complete successfully"* ]]
}

# ---------- job cancel : prepared jobs ----------

@test "job cancel removes a prepared job (row, dir and alias)" {
    _register_myjob_with_setup

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup --name myalias -- myjob)"

    local jobdir alias_link
    jobdir="$(_knit_job_dir "${uuid}")"
    local job_root
    _knit_job_root job_root
    alias_link="${job_root}/myalias"
    [ -d "${jobdir}" ]
    [ -L "${alias_link}" ]

    _knit_invoke_command job cancel --id "${uuid}"

    # Row, directory and alias are all gone.
    [ -z "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT id FROM jobs WHERE id='${uuid}';")" ]
    [ ! -d "${jobdir}" ]
    [ ! -L "${alias_link}" ]
}

@test "job cancel on a prepared job does not contact the scheduler" {
    _register_myjob_with_setup
    _knit_sched_cancel() { printf 'CANCELLED\n' > "${_KNIT_TEST_TMPDIR}/.cancelled"; }

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"
    _knit_invoke_command job cancel --id "${uuid}"

    # A prepared job has no launcher id, so the backend cancel is never called.
    [ ! -f "${_KNIT_TEST_TMPDIR}/.cancelled" ]
}

@test "job cancel on a submitted job still cancels through the scheduler" {
    _register_myjob_with_setup
    _stub_dispatch_ok
    _knit_sched_cancel() { printf 'CANCELLED %s\n' "$2" > "${_KNIT_TEST_TMPDIR}/.cancelled"; }

    local uuid
    uuid="$(_knit_invoke_command submit --setup setup -- myjob)"
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${uuid}';")" = "submitted" ]

    _knit_invoke_command job cancel --id "${uuid}"

    # The backend cancel was asked to stop the recorded launcher id, and the row
    # transitioned to killed (unchanged pre-M4 behaviour).
    [ "$(cat "${_KNIT_TEST_TMPDIR}/.cancelled")" = "CANCELLED 4242" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${uuid}';")" = "killed" ]
}

@test "job cancel on a completed job is skipped, not removed" {
    _register_myjob_with_setup
    _knit_sched_cancel() { printf 'CANCELLED\n' > "${_KNIT_TEST_TMPDIR}/.cancelled"; }

    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"
    sqlite3 "${_KNIT_DATABASE}" \
        "UPDATE jobs SET state='completed' WHERE id='${uuid}';"

    run _knit_invoke_command job cancel --id "${uuid}"
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped 1"* ]]
    # The row survives and the scheduler was not contacted.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${uuid}';")" = "completed" ]
    [ ! -f "${_KNIT_TEST_TMPDIR}/.cancelled" ]
}

@test "job cancel --group removes every prepared job in that group" {
    _register_myjob_with_setup

    # Two prepared jobs in group beta and one in group gamma.
    local b1 b2 g1
    b1="$(_knit_invoke_command prepare --setup setup --group beta -- myjob)"
    b2="$(_knit_invoke_command prepare --setup setup --group beta -- myjob)"
    g1="$(_knit_invoke_command prepare --setup setup --group gamma -- myjob)"

    run _knit_invoke_command job cancel --group beta
    [ "$status" -eq 0 ]
    [[ "$output" == *"2 prepared removed"* ]]

    # Both beta rows and directories are gone; the gamma job is untouched.
    [ -z "$(sqlite3 "${_KNIT_DATABASE}" "SELECT id FROM jobs WHERE id='${b1}';")" ]
    [ -z "$(sqlite3 "${_KNIT_DATABASE}" "SELECT id FROM jobs WHERE id='${b2}';")" ]
    [ ! -d "$(_knit_job_dir "${b1}")" ]
    [ ! -d "$(_knit_job_dir "${b2}")" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT state FROM jobs WHERE id='${g1}';")" = "prepared" ]
}

@test "job cancel with no selector is refused and removes nothing" {
    _register_myjob_with_setup
    local uuid
    uuid="$(_knit_invoke_command prepare --setup setup -- myjob)"

    run _knit_invoke_command job cancel
    [ "$status" -ne 0 ]
    [[ "$output" == *"at least one selector"* ]]
    # The prepared job survives.
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT state FROM jobs WHERE id='${uuid}';")" = "prepared" ]
}

# ---------- submit/prepare : setup role matching ----------
#
# The job-side setup validation in _knit_prepare_build goes through the shared
# _knit_setup_check_type, so a job declaring knit_with_setup "<role>" accepts any
# built instance providing that role, not only one of the exact type.

@test "prepare accepts a --setup whose provided role matches the job's requirement" {
    # The built instance is type cnnenv_xpu and provides role cnnenv.
    local inst="${_KNIT_TEST_SETUP_ROOT}/xpu"
    mkdir -p "${inst}"
    printf 'cnnenv_xpu\n'   > "${inst}/.setup.type"
    printf 'cnnenv\n'       > "${inst}/.setup.roles"
    printf 'setup-uuid-x\n' > "${inst}/.setup.id"

    _train_fn() { :; }
    knit_register_job "train" _train_fn "train job"
    knit_with_setup "cnnenv"
    knit_done

    local uuid
    uuid="$(_knit_invoke_command prepare --setup xpu --nodes 1 -- train)"
    knit_type_check "uuid" "${uuid}"
}

@test "prepare rejects a --setup that neither matches the type nor provides the role" {
    local inst="${_KNIT_TEST_SETUP_ROOT}/other"
    mkdir -p "${inst}"
    printf 'otherenv\n' > "${inst}/.setup.type"
    printf 'somerole\n' > "${inst}/.setup.roles"

    _train_fn() { :; }
    knit_register_job "train" _train_fn "train job"
    knit_with_setup "cnnenv"
    knit_done

    run _knit_invoke_command prepare --setup other --nodes 1 -- train
    [ "$status" -ne 0 ]
    [[ "$output" == *"cnnenv"* ]]
}
