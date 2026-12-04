#!/usr/bin/env bats

setup() {
    source "${BATS_TEST_DIRNAME}/setup_teardown.sh"
    knit_test_require_sqlite
    knit_test_db_setup
    # _knit_job_dir resolves the job root from __job_path__ metadata against the
    # experiment root (each test pins _KNIT_PREFIX to its own temp dir).
    _knit_create_metadata_table
}

teardown() {
    knit_test_db_teardown
}

# Create a jobs table and insert one row with the given id/setup/job/state.
_seed_job() {
    local id="$1" setup="$2" job="$3" state="$4"
    sqlite3 "${_KNIT_DATABASE}" \
        "CREATE TABLE IF NOT EXISTS jobs (id TEXT, setup TEXT, job TEXT, state TEXT);"
    sqlite3 "${_KNIT_DATABASE}" \
        "INSERT INTO jobs (id, setup, job, state) VALUES ('${id}', '${setup}', '${job}', '${state}');"
}

# ---------- job wait ----------

@test "job wait returns 0 for an already-completed job" {
    _seed_job "id1" "" "alpha" "completed"
    run _knit_job_wait --id "id1"
    [ "$status" -eq 0 ]
    [ "$output" = "completed" ]
}

@test "job wait returns non-zero for a killed job" {
    _seed_job "id1" "" "alpha" "killed"
    run _knit_job_wait --id "id1"
    [ "$status" -ne 0 ]
    [ "$output" = "killed" ]
}

@test "job wait returns non-zero for a failed job" {
    _seed_job "id1" "" "alpha" "failed"
    run _knit_job_wait --id "id1"
    [ "$status" -ne 0 ]
    [ "$output" = "failed" ]
}

@test "job wait fails for an unknown id" {
    _seed_job "id1" "" "alpha" "completed"
    run _knit_job_wait --id "does-not-exist"
    [ "$status" -ne 0 ]
    [[ "$output" == *"No job found"* ]]
}

@test "job wait errors when a running job has no recorded launcher id" {
    _seed_job "id1" "" "alpha" "running"
    _KNIT_PREFIX="$(mktemp -d)/.knit"
    run _knit_job_wait --id "id1"
    [ "$status" -ne 0 ]
    [[ "$output" == *"launcher id"* ]]
}

@test "job wait blocks on the scheduler, then reports the recorded state" {
    _seed_job "id1" "" "alpha" "running"
    local root
    root="$(mktemp -d)"
    _KNIT_PREFIX="${root}/.knit"
    mkdir -p "${root}/jobs/id1"
    echo "999" > "${root}/jobs/id1/.job.id"
    _KNIT_SCHED_POLL_INTERVAL="0.1"
    # Force the local backend and stub its wait to flip the state, standing in
    # for the scheduler unblocking + the compute-side terminal-state write.
    _knit_sched_backend() { local -n __r=$1; __r='local'; }
    _knit_sched_local_wait() {
        sqlite3 "${_KNIT_DATABASE}" \
            "UPDATE jobs SET state = 'completed' WHERE id = 'id1';"
    }
    run _knit_job_wait --id "id1"
    [ "$status" -eq 0 ]
    [ "$output" = "completed" ]
}

@test "job wait returns non-zero when the scheduler wait ends on killed" {
    _seed_job "id1" "" "alpha" "running"
    local root
    root="$(mktemp -d)"
    _KNIT_PREFIX="${root}/.knit"
    mkdir -p "${root}/jobs/id1"
    echo "999" > "${root}/jobs/id1/.job.id"
    _KNIT_SCHED_POLL_INTERVAL="0.1"
    _knit_sched_backend() { local -n __r=$1; __r='local'; }
    _knit_sched_local_wait() {
        sqlite3 "${_KNIT_DATABASE}" \
            "UPDATE jobs SET state = 'killed' WHERE id = 'id1';"
    }
    run _knit_job_wait --id "id1"
    [ "$status" -ne 0 ]
    [ "$output" = "killed" ]
}

@test "job wait returns non-zero when the scheduler wait ends on failed" {
    _seed_job "id1" "" "alpha" "running"
    local root
    root="$(mktemp -d)"
    _KNIT_PREFIX="${root}/.knit"
    mkdir -p "${root}/jobs/id1"
    echo "999" > "${root}/jobs/id1/.job.id"
    _KNIT_SCHED_POLL_INTERVAL="0.1"
    _knit_sched_backend() { local -n __r=$1; __r='local'; }
    _knit_sched_local_wait() {
        sqlite3 "${_KNIT_DATABASE}" \
            "UPDATE jobs SET state = 'failed' WHERE id = 'id1';"
    }
    run _knit_job_wait --id "id1"
    [ "$status" -ne 0 ]
    [ "$output" = "failed" ]
}

@test "job wait accepts a comma-separated list and returns 0 when all completed" {
    _seed_job "id1" "" "alpha" "completed"
    _seed_job "id2" "" "beta" "completed"
    _seed_job "id3" "" "gamma" "completed"
    run _knit_job_wait --id "id1,id2,id3"
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "completed" ]
    [ "${lines[1]}" = "completed" ]
    [ "${lines[2]}" = "completed" ]
}

@test "job wait over a list returns non-zero if any job ended killed" {
    _seed_job "id1" "" "alpha" "completed"
    _seed_job "id2" "" "beta" "killed"
    _seed_job "id3" "" "gamma" "completed"
    run _knit_job_wait --id "id1,id2,id3"
    [ "$status" -ne 0 ]
}

@test "job wait over a list reports each state in the given order" {
    _seed_job "id1" "" "alpha" "failed"
    _seed_job "id2" "" "beta" "completed"
    run _knit_job_wait --id "id2,id1"
    [ "${lines[0]}" = "completed" ]
    [ "${lines[1]}" = "failed" ]
}

@test "job wait over a list is fatal when any id is unknown" {
    _seed_job "id1" "" "alpha" "completed"
    run _knit_job_wait --id "id1,does-not-exist"
    [ "$status" -ne 0 ]
    [[ "$output" == *"No job found"* ]]
}

@test "job wait is a no-op when bootstrapping and not yet bootstrapped" {
    _KNIT_IS_BOOTSTRAPPED=""
    _KNIT_PREFIX="/nonexistent/path"
    _KNIT_IS_BOOTSTRAPPING="true"
    run _knit_job_wait --id "id1"
    [ "$status" -eq 0 ]
}

@test "job wait fails when not bootstrapped and not bootstrapping" {
    _KNIT_IS_BOOTSTRAPPED=""
    _KNIT_PREFIX="/nonexistent/path"
    _KNIT_IS_BOOTSTRAPPING="false"
    run _knit_job_wait --id "id1"
    [ "$status" -ne 0 ]
}

# ---------- backend tag routing (the .job.id tag beats the ambient backend) ----------

@test "job wait routes by the .job.id backend tag, not the ambient backend" {
    _seed_job "id1" "" "alpha" "running"
    local root
    root="$(mktemp -d)"
    _KNIT_PREFIX="${root}/.knit"
    mkdir -p "${root}/jobs/id1"
    # Tagged for pbs, while the ambient backend would resolve to local: the wait
    # must go to the pbs primitive with the untagged id.
    echo "pbs:12345.server" > "${root}/jobs/id1/.job.id"
    _KNIT_SCHED_POLL_INTERVAL="0.1"
    _knit_sched_backend() { local -n __r=$1; __r='local'; }
    _knit_sched_local_wait() { echo "local" > "${root}/which"; }
    _knit_sched_pbs_wait() {
        echo "pbs:$1" > "${root}/which"
        sqlite3 "${_KNIT_DATABASE}" \
            "UPDATE jobs SET state = 'completed' WHERE id = 'id1';"
    }
    run _knit_job_wait --id "id1"
    [ "$status" -eq 0 ]
    [ "$(cat "${root}/which")" = "pbs:12345.server" ]
}

@test "job cancel routes a pilot-tagged id to the pilot backend, not the ambient one" {
    _seed_job "id1" "" "alpha" "running"
    local root
    root="$(mktemp -d)"
    _KNIT_PREFIX="${root}/.knit"
    mkdir -p "${root}/jobs/id1"
    # Tagged pilot, ambient would be local: cancel must reach the pilot primitive
    # with the pilot payload, and the local primitive must not fire.
    echo "pilot:parent-uuid:subjob-uuid" > "${root}/jobs/id1/.job.id"
    _knit_sched_backend() { local -n __r=$1; __r='local'; }
    _knit_sched_local_cancel() { echo "local" > "${root}/which"; }
    _knit_sched_pilot_cancel() { echo "pilot:$1" > "${root}/which"; }
    run _knit_job_cancel --id "id1"
    [ "$status" -eq 0 ]
    [ "$(cat "${root}/which")" = "pilot:parent-uuid:subjob-uuid" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='id1';")" = "killed" ]
}

# ---------- job cancel ----------

@test "job cancel terminates a running job and marks it killed" {
    _seed_job "id1" "" "alpha" "running"
    local root
    root="$(mktemp -d)"
    _KNIT_PREFIX="${root}/.knit"
    mkdir -p "${root}/jobs/id1"
    echo "999" > "${root}/jobs/id1/.job.id"
    # Force the local backend and capture the id handed to its cancel primitive
    # instead of really killing a process.
    _knit_sched_backend() { local -n __r=$1; __r='local'; }
    _knit_sched_local_cancel() { echo "$1" > "${root}/cancelled"; }
    run _knit_job_cancel --id "id1"
    [ "$status" -eq 0 ]
    [ "$(cat "${root}/cancelled")" = "999" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='id1';")" = "killed" ]
}

@test "job cancel skips an already-completed job" {
    _seed_job "id1" "" "alpha" "completed"
    run _knit_job_cancel --id "id1"
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped 1"* ]]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='id1';")" = "completed" ]
}

@test "job cancel skips an already-killed job" {
    _seed_job "id1" "" "alpha" "killed"
    run _knit_job_cancel --id "id1"
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped 1"* ]]
}

@test "job cancel on an unknown id matches nothing (no error)" {
    _seed_job "id1" "" "alpha" "running"
    run _knit_job_cancel --id "does-not-exist"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Cancelled 0 job(s)"* ]]
    # The real job is untouched.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='id1';")" = "running" ]
}

@test "job cancel with no selector is refused" {
    _seed_job "id1" "" "alpha" "running"
    run _knit_job_cancel
    [ "$status" -ne 0 ]
    [[ "$output" == *"at least one selector"* ]]
    # Nothing was cancelled.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='id1';")" = "running" ]
}

@test "job cancel warns and skips a running job with no recorded launcher id" {
    _seed_job "id1" "" "alpha" "running"
    _KNIT_PREFIX="$(mktemp -d)/.knit"
    run _knit_job_cancel --id "id1"
    # A bulk cancel does not abort on one uncancellable row: it warns and skips.
    [ "$status" -eq 0 ]
    [[ "$output" == *"launcher id"* ]]
    [[ "$output" == *"skipped 1"* ]]
    # The state must not have moved: no cancellation actually happened.
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='id1';")" = "running" ]
}

@test "job cancel resolves through the dispatcher" {
    _seed_job "id1" "" "alpha" "running"
    local root
    root="$(mktemp -d)"
    _KNIT_PREFIX="${root}/.knit"
    mkdir -p "${root}/jobs/id1"
    echo "999" > "${root}/jobs/id1/.job.id"
    _knit_sched_backend() { local -n __r=$1; __r='local'; }
    _knit_sched_local_cancel() { :; }
    run _knit_invoke_command "job__1__cancel" --id "id1"
    [ "$status" -eq 0 ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT state FROM jobs WHERE id='id1';")" = "killed" ]
}

@test "job cancel --group cancels every active job in the group, skipping terminals and other groups" {
    # Seed a jobs table with a group column: two running jobs in group beta, one
    # completed in beta, and one running in gamma.
    sqlite3 "${_KNIT_DATABASE}" \
        "CREATE TABLE IF NOT EXISTS jobs (id TEXT, setup TEXT, job TEXT, state TEXT, \"group\" TEXT);"
    sqlite3 "${_KNIT_DATABASE}" \
        "INSERT INTO jobs (id, setup, job, state, \"group\") VALUES
            ('b1','','myjob','running','beta'),
            ('b2','','myjob','running','beta'),
            ('b3','','myjob','completed','beta'),
            ('g1','','myjob','running','gamma');"
    local root
    root="$(mktemp -d)"
    _KNIT_PREFIX="${root}/.knit"
    mkdir -p "${root}/jobs/b1" "${root}/jobs/b2" "${root}/jobs/g1"
    echo "111" > "${root}/jobs/b1/.job.id"
    echo "222" > "${root}/jobs/b2/.job.id"
    echo "999" > "${root}/jobs/g1/.job.id"
    _knit_sched_backend() { local -n __r=$1; __r='local'; }
    _knit_sched_local_cancel() { echo "$1" >> "${root}/cancelled"; }

    run _knit_job_cancel --group beta
    [ "$status" -eq 0 ]
    [[ "$output" == *"2 active cancelled"* ]]
    [[ "$output" == *"skipped 1"* ]]
    # Both running beta jobs were cancelled; the completed beta job and the gamma
    # job are untouched.
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT state FROM jobs WHERE id='b1';")" = "killed" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT state FROM jobs WHERE id='b2';")" = "killed" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT state FROM jobs WHERE id='b3';")" = "completed" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT state FROM jobs WHERE id='g1';")" = "running" ]
    # The backend cancel fired once per running beta job (two launcher ids).
    [ "$(sort "${root}/cancelled" | tr '\n' ' ')" = "111 222 " ]
}

@test "job cancel --type cancels only jobs of that type" {
    sqlite3 "${_KNIT_DATABASE}" \
        "CREATE TABLE IF NOT EXISTS jobs (id TEXT, setup TEXT, job TEXT, state TEXT, \"group\" TEXT);"
    sqlite3 "${_KNIT_DATABASE}" \
        "INSERT INTO jobs (id, setup, job, state, \"group\") VALUES
            ('t1','','train','running','g'),
            ('t2','','eval','running','g');"
    local root
    root="$(mktemp -d)"
    _KNIT_PREFIX="${root}/.knit"
    mkdir -p "${root}/jobs/t1" "${root}/jobs/t2"
    echo "111" > "${root}/jobs/t1/.job.id"
    echo "222" > "${root}/jobs/t2/.job.id"
    _knit_sched_backend() { local -n __r=$1; __r='local'; }
    _knit_sched_local_cancel() { :; }

    run _knit_job_cancel --type train
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 active cancelled"* ]]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT state FROM jobs WHERE id='t1';")" = "killed" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT state FROM jobs WHERE id='t2';")" = "running" ]
}

@test "job cancel is a no-op when bootstrapping and not yet bootstrapped" {
    _KNIT_IS_BOOTSTRAPPED=""
    _KNIT_PREFIX="/nonexistent/path"
    _KNIT_IS_BOOTSTRAPPING="true"
    run _knit_job_cancel --id "id1"
    [ "$status" -eq 0 ]
}

@test "job cancel fails when not bootstrapped and not bootstrapping" {
    _KNIT_IS_BOOTSTRAPPED=""
    _KNIT_PREFIX="/nonexistent/path"
    _KNIT_IS_BOOTSTRAPPING="false"
    run _knit_job_cancel --id "id1"
    [ "$status" -ne 0 ]
}

# ---------- backend wait primitives ----------

@test "local wait blocks until a process exits" {
    _KNIT_SCHED_POLL_INTERVAL="0.1"
    sleep 0.4 &
    local pid=$!
    local start end
    start=$(date +%s)
    run _knit_sched_local_wait "${pid}"
    end=$(date +%s)
    [ "$status" -eq 0 ]
    # Should have blocked at least until the process finished.
    [ "$(( end - start ))" -ge 0 ]
    ! kill -0 "${pid}" 2>/dev/null
}

@test "local wait returns immediately for a non-numeric id" {
    _KNIT_SCHED_POLL_INTERVAL="5"
    run _knit_sched_local_wait "not-a-pid"
    [ "$status" -eq 0 ]
}

@test "slurm wait polls squeue until the job leaves the queue" {
    _KNIT_SCHED_POLL_INTERVAL="0.1"
    local counter
    counter="$(mktemp)"
    echo 0 > "${counter}"
    # Fake squeue: report the job present for two polls, then gone (empty).
    squeue() {
        local n
        n=$(cat "${counter}")
        n=$(( n + 1 ))
        echo "${n}" > "${counter}"
        [[ "${n}" -le 2 ]] && printf 'RUNNING\n'
        return 0
    }
    run _knit_sched_slurm_wait 123
    [ "$status" -eq 0 ]
    [ "$(cat "${counter}")" -ge 3 ]
    rm -f "${counter}"
}

@test "pbs wait polls qstat until the job reaches a terminal state" {
    _KNIT_SCHED_POLL_INTERVAL="0.1"
    local counter
    counter="$(mktemp)"
    echo 0 > "${counter}"
    # Fake qstat: running for two polls, then exiting (E), which is terminal.
    qstat() {
        local n
        n=$(cat "${counter}")
        n=$(( n + 1 ))
        echo "${n}" > "${counter}"
        if [[ "${n}" -le 2 ]]; then
            printf '    job_state = R\n'
        else
            printf '    job_state = E\n'
        fi
    }
    run _knit_sched_pbs_wait 123
    [ "$status" -eq 0 ]
    [ "$(cat "${counter}")" -ge 3 ]
    rm -f "${counter}"
}

@test "pbs wait treats an unknown job as finished" {
    _KNIT_SCHED_POLL_INTERVAL="0.1"
    qstat() { return 0; }  # no job_state line -> job gone
    run _knit_sched_pbs_wait 123
    [ "$status" -eq 0 ]
}

