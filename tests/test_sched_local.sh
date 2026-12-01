#!/usr/bin/env bats

setup() {
    source "${BATS_TEST_DIRNAME}/setup_teardown.sh"
    knit_test_require_sqlite
    knit_test_require_jq

    # Absolute path to the built framework, baked into the generated exp.sh for
    # the end-to-end test (the compute-side script cd's away from the repo root).
    KNIT_SH="$(realpath knit.sh)"

    knit_test_db_setup

    _KNIT_JQ_EXE="jq"
    _KNIT_TEST_TMPDIR="$(mktemp -d)"

    # Pin the experiment root so a --setup name resolves deterministically under
    # <experiment-root>/setups (the __setup_path__ fallback).
    _KNIT_PREFIX="${_KNIT_TEST_TMPDIR}/.knit"
    mkdir -p "${_KNIT_PREFIX}"
    _KNIT_TEST_SETUP_ROOT="${_KNIT_TEST_TMPDIR}/setups"

    # Force the local backend regardless of what scheduler happens to be
    # installed on the test host: detection's "<unknown>" degrades to local.
    _KNIT_DETECTED_JOB_MANAGER="<unknown>"

    _knit_create_metadata_table
}

teardown() {
    rm -rf "${_KNIT_TEST_TMPDIR}"
    _KNIT_DETECTED_JOB_MANAGER=""
    knit_test_db_teardown
}

# ---------- _knit_sched_local_directives ----------

@test "_knit_sched_local_directives prints nothing" {
    local out
    out="$(_knit_sched_local_directives ignored)"
    [ -z "${out}" ]
}

# ---------- _knit_sched_write_jobscript ----------

@test "write_jobscript emits shebang, prefixes, cd and exec lines" {
    KNIT_SCRIPT_PATH="/fake/exp.sh"
    KNIT_SCRIPT_DIR="/fake"
    local jobdir="${_KNIT_TEST_TMPDIR}/jd"
    mkdir -p "${jobdir}"
    declare -A o
    local script="${jobdir}/.job.sh"

    _knit_sched_write_jobscript "${script}" local o \
        "/setups/s1" "${jobdir}" job-uuid-1 submit myjob arg1 arg2

    [ "$(head -n1 "${script}")" = "#!/bin/bash" ]
    grep -Fxq "export KNIT_JOB_PREFIX=${jobdir}" "${script}"
    grep -Fxq "export KNIT_SOURCE_ID=job-uuid-1" "${script}"
    grep -Fxq "export KNIT_SOURCE_COMMAND=submit" "${script}"
    grep -Fxq "export KNIT_SETUP_PREFIX=/setups/s1" "${script}"
    grep -Fxq "export _KNIT_PREFIX=${_KNIT_PREFIX}" "${script}"
    # Carry the as-invoked script directory so the re-entered experiment (and a
    # nested `knit run`) keeps resolving a bare `source knit.sh`.
    grep -Fxq "export KNIT_SCRIPT_DIR=/fake" "${script}"
    # Re-enter from the script's directory (where knit.sh sits) and jump to the
    # job directory once the framework has been sourced.
    grep -Fxq "cd /fake" "${script}"
    grep -Fxq "export _KNIT_JUMP_TO_DIR=${jobdir}" "${script}"
    grep -Fxq "exec /fake/exp.sh submit myjob arg1 arg2" "${script}"
}

@test "write_jobscript omits source exports when source id is empty" {
    KNIT_SCRIPT_PATH="/fake/exp.sh"
    KNIT_SCRIPT_DIR="/fake"
    local jobdir="${_KNIT_TEST_TMPDIR}/jd_nosrc"
    mkdir -p "${jobdir}"
    declare -A o
    local script="${jobdir}/.job.sh"

    _knit_sched_write_jobscript "${script}" local o \
        "/setups/s1" "${jobdir}" "" "" myjob

    ! grep -q '^export KNIT_SOURCE_ID=' "${script}"
    ! grep -q '^export KNIT_SOURCE_COMMAND=' "${script}"
}

@test "write_jobscript %q-quotes arguments containing spaces" {
    KNIT_SCRIPT_PATH="/fake/exp.sh"
    KNIT_SCRIPT_DIR="/fake"
    local jobdir="${_KNIT_TEST_TMPDIR}/jd2"
    mkdir -p "${jobdir}"
    declare -A o
    local script="${jobdir}/.job.sh"

    _knit_sched_write_jobscript "${script}" local o \
        "/setups/s1" "${jobdir}" job-uuid-2 submit myjob "hello world"

    grep -Fxq 'exec /fake/exp.sh submit myjob hello\ world' "${script}"
}

@test "write_jobscript emits no scheduler directives for the local backend" {
    KNIT_SCRIPT_PATH="/fake/exp.sh"
    KNIT_SCRIPT_DIR="/fake"
    local jobdir="${_KNIT_TEST_TMPDIR}/jd3"
    mkdir -p "${jobdir}"
    declare -A o
    local script="${jobdir}/.job.sh"

    _knit_sched_write_jobscript "${script}" local o \
        "/setups/s1" "${jobdir}" job-uuid-3 submit myjob

    ! grep -q '^#SBATCH' "${script}"
    ! grep -q '^#PBS' "${script}"
}

# ---------- _knit_sched_local_submit ----------

@test "local_submit redirects stdout and stderr into the job directory" {
    local jobdir="${_KNIT_TEST_TMPDIR}/run"
    mkdir -p "${jobdir}"
    local script="${jobdir}/run.sh"
    {
        echo '#!/bin/bash'
        echo 'echo to-out'
        echo 'echo to-err >&2'
    } > "${script}"

    declare -A o
    o[wait]="true"
    o[walltime]=""

    _knit_sched_local_submit o "${script}" "${jobdir}"

    grep -Fq "to-out" "${jobdir}/.stdout"
    grep -Fq "to-err" "${jobdir}/.stderr"
}

@test "local_submit forwards walltime and waits when requested" {
    local args="${_KNIT_TEST_TMPDIR}/args"
    local waited="${_KNIT_TEST_TMPDIR}/waited"
    _knit_submit_local() { printf '%s\n' "$*" > "${args}"; printf '4242\n'; }
    _knit_wait_local()   { printf '%s\n' "$1" > "${waited}"; }

    declare -A o
    o[wait]="true"
    o[walltime]="00:10:00"

    local out
    out="$(_knit_sched_local_submit o "/tmp/x/run.sh" "/tmp/x")"

    [ "${out}" = "4242" ]
    grep -Fq -- "--walltime 00:10:00" "${args}"
    grep -Fq -- "--stdout /tmp/x/.stdout" "${args}"
    grep -Fq -- "--stderr /tmp/x/.stderr" "${args}"
    grep -Fq -- "-- bash /tmp/x/run.sh" "${args}"
    [ "$(cat "${waited}")" = "4242" ]
}

@test "local_submit omits walltime and does not wait when not requested" {
    local args="${_KNIT_TEST_TMPDIR}/args2"
    _knit_submit_local() { printf '%s\n' "$*" > "${args}"; printf '7\n'; }
    _knit_wait_local()   { printf 'waited\n' > "${_KNIT_TEST_TMPDIR}/should-not-exist"; }

    declare -A o
    o[wait]="false"
    o[walltime]=""

    _knit_sched_local_submit o "/tmp/x/run.sh" "/tmp/x" >/dev/null

    ! grep -Fq -- "--walltime" "${args}"
    [ ! -f "${_KNIT_TEST_TMPDIR}/should-not-exist" ]
}

@test "local_submit forwards no walltime for a none walltime (unbounded run)" {
    local args="${_KNIT_TEST_TMPDIR}/args3"
    _knit_submit_local() { printf '%s\n' "$*" > "${args}"; printf '13\n'; }

    declare -A o
    o[wait]="false"
    o[walltime]="none"

    _knit_sched_local_submit o "/tmp/x/run.sh" "/tmp/x" >/dev/null

    # "none" means no wall-clock limit: no --walltime is forwarded, so
    # _knit_submit_local builds no timeout wrapper and the process runs unbounded.
    ! grep -Fq -- "--walltime" "${args}"
}

# ---------- _knit_submit : full end-to-end ----------

@test "_knit_submit returns the job UUID and records the launcher id" {
    # Stub the launcher so the submission side is exercised end-to-end without
    # spawning a compute-side process (which would need its own bootstrapped
    # experiment). The real compute-side execution is covered by the integration
    # tests.
    _knit_submit_local() { printf '9999\n'; }

    local setup="${_KNIT_TEST_SETUP_ROOT}/setup"
    mkdir -p "${setup}"
    printf 'mcenv\n' > "${setup}/.setup.type"
    KNIT_SCRIPT_PATH="/fake/exp.sh"
    KNIT_SCRIPT_DIR="/fake"

    _submit_myjob_fn() { :; }
    knit_register_job "myjob" _submit_myjob_fn "test job"
    knit_with_setup "mcenv"
    knit_done

    # Ensure the jobs table exists so the eager submission record lands
    # (normally created lazily by _knit_invoke_command on first submit).
    _knit_db_setup_table "submit" "jobs"

    # _knit_submit is normally run via _knit_invoke_command; calling it directly
    # here, simulate the executing-command context (both parallel stacks, as the
    # invoker pushes them together) so its knit_output / knit_set_row_id calls
    # resolve to the "submit" command.
    _KNIT_EXECUTING_COMMAND=("submit")
    _KNIT_EXECUTING_ROW_ID=("$(_knit_resolve_row_id submit)")

    local out
    out="$(_knit_submit --setup "setup" --nodes 2 -- myjob)"

    # The job lands in the unified job root (<experiment-root>/jobs), not under
    # the setup it uses.
    local jobdir
    jobdir="$(find "${_KNIT_TEST_TMPDIR}/jobs" -mindepth 1 -maxdepth 1 -type d)"
    [ -n "${jobdir}" ]

    # _knit_submit returns the job UUID (the jobdir basename), not the launcher id.
    [ "${out}" = "$(basename "${jobdir}")" ]
    knit_type_check "uuid" "${out}"

    # The submission is recorded (before dispatch) as a jobs row keyed by
    # the UUID, capturing the job name and initial "submitted" state.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT job FROM jobs WHERE id='${out}';")" = "myjob" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${out}';")" = "submitted" ]

    # .job.id holds the implementation-dependent launcher id, backend-tagged.
    [ "$(cat "${jobdir}/.job.id")" = "local:9999" ]
    [ -f "${jobdir}/.job.sh" ]

    # Generated script re-enters the experiment to run the job.
    [ "$(head -n1 "${jobdir}/.job.sh")" = "#!/bin/bash" ]
    grep -Fxq "exec /fake/exp.sh submit myjob" "${jobdir}/.job.sh"

    # The resolved backend and options are frozen next to the script.
    [ -f "${jobdir}/.submit" ]
    grep -Fxq "backend=local" "${jobdir}/.submit"
    grep -Fxq "opt:nodes=2"   "${jobdir}/.submit"
}

# ---------- _knit_prepare_build / _knit_submit_dispatch : the M1 split ----------

@test "_knit_prepare_build records the target state and does not dispatch" {
    # Fail loudly if the build phase reaches the scheduler.
    _knit_submit_local() { printf 'DISPATCHED\n' >&2; return 1; }

    local setup="${_KNIT_TEST_SETUP_ROOT}/setup"
    mkdir -p "${setup}"
    printf 'mcenv\n' > "${setup}/.setup.type"
    KNIT_SCRIPT_PATH="/fake/exp.sh"
    KNIT_SCRIPT_DIR="/fake"

    _submit_myjob_fn() { :; }
    knit_register_job "myjob" _submit_myjob_fn "test job"
    knit_with_setup "mcenv"
    knit_done
    _knit_db_setup_table "submit" "jobs"

    _KNIT_EXECUTING_COMMAND=("submit")
    _KNIT_EXECUTING_ROW_ID=("$(_knit_resolve_row_id submit)")

    # Output names deliberately avoid _knit_prepare_build's internal locals
    # (uuid/jobdir/alias_link/job_name) so the nameref outputs are not shadowed.
    local ret_uuid ret_jobdir ret_alias ret_jobname
    _knit_prepare_build ret_uuid ret_jobdir ret_alias ret_jobname \
        "prepared" --setup "setup" --nodes 2 -- myjob

    knit_type_check "uuid" "${ret_uuid}"
    [ "${ret_jobname}" = "myjob" ]
    [ "${ret_alias}" = "" ]

    # The build wrote the script and froze the submission spec, but never issued
    # a scheduler command: there is no .job.id.
    [ -f "${ret_jobdir}/.job.sh" ]
    [ -f "${ret_jobdir}/.submit" ]
    [ ! -f "${ret_jobdir}/.job.id" ]
    grep -Fxq "backend=local" "${ret_jobdir}/.submit"
    grep -Fxq "opt:nodes=2"   "${ret_jobdir}/.submit"

    # The row is recorded in the requested state, with native-cmd still empty
    # (filled only on release).
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${ret_uuid}';")" = "prepared" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT job FROM jobs WHERE id='${ret_uuid}';")" = "myjob" ]
    [ -z "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT native_cmd FROM jobs WHERE id='${ret_uuid}';")" ]
}

@test "_knit_prepare_build with an empty state records the <unknown> default" {
    # The direct-submit case: build runs with an empty target state, so the row
    # must fall to the declared "<unknown>" fallback rather than claim "submitted"
    # before the scheduler has seen the job. _knit_submit_dispatch owns the
    # "submitted" transition.
    local setup="${_KNIT_TEST_SETUP_ROOT}/setup"
    mkdir -p "${setup}"
    printf 'mcenv\n' > "${setup}/.setup.type"
    KNIT_SCRIPT_PATH="/fake/exp.sh"
    KNIT_SCRIPT_DIR="/fake"

    _submit_myjob_fn() { :; }
    knit_register_job "myjob" _submit_myjob_fn "test job"
    knit_with_setup "mcenv"
    knit_done
    _knit_db_setup_table "submit" "jobs"

    _KNIT_EXECUTING_COMMAND=("submit")
    _KNIT_EXECUTING_ROW_ID=("$(_knit_resolve_row_id submit)")

    local ret_uuid ret_jobdir ret_alias ret_jobname
    _knit_prepare_build ret_uuid ret_jobdir ret_alias ret_jobname \
        "" --setup "setup" --nodes 2 -- myjob

    # The row exists (so a blocking --wait dispatch has something to transition)
    # but its state is the honest "<unknown>", not "submitted" or "prepared".
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='${ret_uuid}';")" = "<unknown>" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT job FROM jobs WHERE id='${ret_uuid}';")" = "myjob" ]
}

@test "_knit_submit_dispatch releases using the frozen .submit, not re-resolution" {
    _knit_db_setup_table "submit" "jobs"

    # A hand-written .submit standing in for a built submission, naming a backend
    # (slurm) that differs from what live detection would pick here (local), so a
    # dispatch that re-resolved instead of reading the file would be caught.
    local jobdir="${_KNIT_TEST_TMPDIR}/jobs/abc"
    mkdir -p "${jobdir}"
    printf '#!/bin/bash\n' > "${jobdir}/.job.sh"
    cat > "${jobdir}/.submit" <<'EOF'
backend=slurm
opt:nodes=3
opt:queue=debug
EOF
    sqlite3 "${_KNIT_DATABASE}" \
        "INSERT INTO jobs (id, job, state) VALUES ('abc', 'myjob', 'prepared');"

    # Capture the backend and options the scheduler layer is handed.
    local seen="${_KNIT_TEST_TMPDIR}/seen"
    _knit_sched_submit_cmdline() {
        local backend="$1" arr_name="$2" script="$3" argv_name="$4"
        local -n _o="${arr_name}"
        local -n _argv="${argv_name}"
        printf 'backend=%s nodes=%s queue=%s\n' \
            "${backend}" "${_o[nodes]}" "${_o[queue]}" > "${seen}"
        _argv=(fake-submit "${script}")
    }
    _knit_sched_submit() {
        local backend="$1"
        printf 'submit-backend=%s\n' "${backend}" >> "${seen}"
        printf '1234\n'
    }

    _KNIT_EXECUTING_COMMAND=("submit")

    _knit_submit_dispatch "abc" "${jobdir}" "myjob" ""

    # The frozen backend and options drove the release.
    grep -Fxq "backend=slurm nodes=3 queue=debug" "${seen}"
    grep -Fxq "submit-backend=slurm" "${seen}"

    # The row advanced to submitted and recorded the resolved native-cmd; the
    # launcher id landed in .job.id.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='abc';")" = "submitted" ]
    # submitted_at was written in the same update as state=submitted.
    [[ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT submitted_at FROM jobs WHERE id='abc';")" \
        =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}$ ]]
    local recorded_cmd
    recorded_cmd="$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT native_cmd FROM jobs WHERE id='abc';")"
    [[ "${recorded_cmd}" == *"fake-submit"* ]]
    # .job.id is tagged with the frozen backend that minted the id.
    [ "$(cat "${jobdir}/.job.id")" = "slurm:1234" ]
}

@test "_knit_submit_dispatch reports the scheduler's error on a rejection" {
    _knit_db_setup_table "submit" "jobs"

    local jobdir="${_KNIT_TEST_TMPDIR}/jobs/rej"
    mkdir -p "${jobdir}"
    printf '#!/bin/bash\n' > "${jobdir}/.job.sh"
    cat > "${jobdir}/.submit" <<'EOF'
backend=slurm
opt:nodes=3
EOF
    sqlite3 "${_KNIT_DATABASE}" \
        "INSERT INTO jobs (id, job, state) VALUES ('rej', 'myjob', 'prepared');"

    _knit_sched_submit_cmdline() {
        local argv_name="$4"; local -n _argv="${argv_name}"
        _argv=(sbatch "$3")
    }
    # Stand in for a scheduler that rejects the request: write its reason to
    # stderr (as sbatch/qsub do) and exit non-zero.
    _knit_sched_submit() {
        printf 'sbatch: error: QOSMaxNodePerUserLimit\n' >&2
        return 1
    }

    _KNIT_EXECUTING_COMMAND=("submit")

    run _knit_submit_dispatch "rej" "${jobdir}" "myjob" ""
    [ "$status" -ne 0 ]
    # The fatal names the job, the issued command, and the scheduler's own reason.
    [[ "$output" == *"the scheduler rejected the request"* ]]
    [[ "$output" == *"The scheduler reported:"* ]]
    [[ "$output" == *"QOSMaxNodePerUserLimit"* ]]
    # The rejected submission left no trace: row and job dir are gone.
    [ -z "$(sqlite3 "${_KNIT_DATABASE}" "SELECT id FROM jobs WHERE id='rej';")" ]
    [ ! -d "${jobdir}" ]
}

# ---------- _knit_sched_local_cancel ----------

@test "_knit_sched_local_cancel signals a running process" {
    local pid
    pid="$(_knit_submit_local -- bash -c 'sleep 5')"
    _knit_sched_local_cancel "${pid}"
    # SIGTERM stops the sleeper; give it a moment, then it must be gone.
    sleep 0.3
    run kill -0 "${pid}"
    [ "$status" -ne 0 ]
}

@test "_knit_sched_local_cancel is a no-op for an already-finished process" {
    local pid
    pid="$(_knit_submit_local -- true)"
    sleep 0.2
    run _knit_sched_local_cancel "${pid}"
    [ "$status" -eq 0 ]
}

@test "_knit_sched_local_cancel is a no-op for a non-numeric pid" {
    run _knit_sched_local_cancel "notapid"
    [ "$status" -eq 0 ]
}

# ---------- _knit_sched_local_status ----------

@test "_knit_sched_local_status reports running for a live process" {
    bash -c 'sleep 5' &
    local pid=$!
    local v; _knit_sched_local_status v "${pid}"
    kill "${pid}" 2>/dev/null || true
    [ "${v}" = "running" ]
}

@test "_knit_sched_local_status reports killed for a dead process" {
    bash -c 'exit 0' &
    local pid=$!
    wait "${pid}" 2>/dev/null || true
    local v; _knit_sched_local_status v "${pid}"
    [ "${v}" = "killed" ]
}

@test "_knit_sched_local_status reports unknown for a non-integer id" {
    local v; _knit_sched_local_status v "not-a-pid"
    [ "${v}" = "unknown" ]
}
