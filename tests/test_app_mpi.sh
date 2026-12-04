#!/usr/bin/env bats

source "${BATS_TEST_DIRNAME}/setup_teardown.sh"

setup() {
    knit_test_source_knit
    # The worker tests invoke "run" with no real ".knit/"; stand the pre-bootstrap
    # guard down (as during bootstrap itself) while leaving _knit_is_bootstrapped
    # false, so recording stays a no-op. See test_app.sh for the fuller note.
    _KNIT_IS_BOOTSTRAPPING="true"
    # Start each test from a known-empty MPI environment: clear every
    # launcher-native variable the host environment might carry, plus any
    # KNIT_MPI_* left over from a previous normalization.
    unset OMPI_COMM_WORLD_RANK OMPI_COMM_WORLD_SIZE OMPI_COMM_WORLD_LOCAL_RANK
    unset PMI_RANK PMI_SIZE PMI_LOCAL_RANK
    unset SLURM_PROCID SLURM_NTASKS SLURM_LOCALID
    unset PALS_RANKID PALS_LOCAL_RANKID
    unset FLUX_TASK_RANK FLUX_JOB_SIZE FLUX_TASK_LOCAL_ID
    unset KNIT_MPI_RANK KNIT_MPI_SIZE KNIT_MPI_LOCAL_RANK KNIT_RUN_WORLD_SIZE
}

teardown() {
    unset KNIT_JOB_PREFIX
    _KNIT_RECORDING_SUPPRESSED=""
}

# ---------- none backend (no launcher variables) ----------

@test "mpi env: no launcher variables -> rank 0, size 1, local rank 0" {
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_RANK}" = "0" ]
    [ "${KNIT_MPI_SIZE}" = "1" ]
    [ "${KNIT_MPI_LOCAL_RANK}" = "0" ]
}

# ---------- per-launcher rank / local-rank normalization ----------
# Size is not a launcher variable (see the size section below); these pin the
# per-rank identity each launcher reports, with KNIT_RUN_WORLD_SIZE supplying size.

@test "mpi env: OpenMPI rank/local-rank are normalized" {
    export OMPI_COMM_WORLD_RANK=3
    export OMPI_COMM_WORLD_LOCAL_RANK=1
    export KNIT_RUN_WORLD_SIZE=8
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_RANK}" = "3" ]
    [ "${KNIT_MPI_SIZE}" = "8" ]
    [ "${KNIT_MPI_LOCAL_RANK}" = "1" ]
}

@test "mpi env: MPICH/PMI rank/local-rank are normalized" {
    export PMI_RANK=5
    export PMI_LOCAL_RANK=2
    export KNIT_RUN_WORLD_SIZE=16
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_RANK}" = "5" ]
    [ "${KNIT_MPI_SIZE}" = "16" ]
    [ "${KNIT_MPI_LOCAL_RANK}" = "2" ]
}

@test "mpi env: Slurm srun rank/local-rank are normalized" {
    export SLURM_PROCID=7
    export SLURM_LOCALID=3
    export KNIT_RUN_WORLD_SIZE=32
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_RANK}" = "7" ]
    [ "${KNIT_MPI_SIZE}" = "32" ]
    [ "${KNIT_MPI_LOCAL_RANK}" = "3" ]
}

@test "mpi env: PALS rank/local-rank are normalized (no world-size env var)" {
    export PALS_RANKID=4
    export PALS_LOCAL_RANKID=1
    export KNIT_RUN_WORLD_SIZE=64
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_RANK}" = "4" ]
    [ "${KNIT_MPI_SIZE}" = "64" ]
    [ "${KNIT_MPI_LOCAL_RANK}" = "1" ]
}

@test "mpi env: Flux rank/local-rank are normalized" {
    export FLUX_TASK_RANK=6
    export FLUX_TASK_LOCAL_ID=2
    export KNIT_RUN_WORLD_SIZE=12
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_RANK}" = "6" ]
    [ "${KNIT_MPI_SIZE}" = "12" ]
    [ "${KNIT_MPI_LOCAL_RANK}" = "2" ]
}

# ---------- rank / local-rank precedence ----------

@test "mpi env: OpenMPI rank takes precedence over PMI and Slurm" {
    export OMPI_COMM_WORLD_RANK=1
    export PMI_RANK=9
    export SLURM_PROCID=9
    export OMPI_COMM_WORLD_LOCAL_RANK=0
    export PMI_LOCAL_RANK=9
    export KNIT_RUN_WORLD_SIZE=4
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_RANK}" = "1" ]
    [ "${KNIT_MPI_SIZE}" = "4" ]
    [ "${KNIT_MPI_LOCAL_RANK}" = "0" ]
}

@test "mpi env: PMI rank takes precedence over Slurm when OpenMPI is absent" {
    export PMI_RANK=2
    export SLURM_PROCID=9
    export PMI_LOCAL_RANK=1
    export SLURM_LOCALID=9
    export KNIT_RUN_WORLD_SIZE=6
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_RANK}" = "2" ]
    [ "${KNIT_MPI_SIZE}" = "6" ]
    [ "${KNIT_MPI_LOCAL_RANK}" = "1" ]
}

# ---------- size comes from KNIT_RUN_WORLD_SIZE, never the launcher env ----------

@test "mpi env: size is read from KNIT_RUN_WORLD_SIZE, ignoring launcher size vars" {
    export OMPI_COMM_WORLD_RANK=0
    export OMPI_COMM_WORLD_SIZE=99
    export PMI_SIZE=99
    export SLURM_NTASKS=99
    export KNIT_RUN_WORLD_SIZE=8
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_SIZE}" = "8" ]
}

@test "mpi env: size falls back to 1 when unset, even under a launcher" {
    export OMPI_COMM_WORLD_RANK=2
    export OMPI_COMM_WORLD_SIZE=99
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_RANK}" = "2" ]
    [ "${KNIT_MPI_SIZE}" = "1" ]
}

# ---------- fail closed on an undeterminable rank ----------
# A size above 1 means a real launcher started the ranks, so the per-rank identity
# must come from a recognized variable; a silent rank-0 fallback would make every
# rank record, duplicating rows.

@test "mpi env: multi-rank world with no recognized rank variable is fatal" {
    export KNIT_RUN_WORLD_SIZE=4
    run _knit_run_normalize_mpi_env
    [ "$status" -ne 0 ]
    [[ "$output" == *"no recognized launcher rank variable"* ]]
}

@test "mpi env: a rank at or beyond the requested world is fatal" {
    export OMPI_COMM_WORLD_RANK=5
    export KNIT_RUN_WORLD_SIZE=2
    run _knit_run_normalize_mpi_env
    [ "$status" -ne 0 ]
    [[ "$output" == *"outside the requested world"* ]]
}

@test "mpi env: a recognized rank variable passes a multi-rank world" {
    export PALS_RANKID=3
    export KNIT_RUN_WORLD_SIZE=4
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_RANK}" = "3" ]
    [ "${KNIT_MPI_SIZE}" = "4" ]
}

@test "mpi env: a single-process world needs no rank variable (rank 0)" {
    export KNIT_RUN_WORLD_SIZE=1
    _knit_run_normalize_mpi_env
    [ "${KNIT_MPI_RANK}" = "0" ]
    [ "${KNIT_MPI_SIZE}" = "1" ]
}

# ---------- export ----------

@test "mpi env: normalized values are exported to child processes" {
    export OMPI_COMM_WORLD_RANK=2
    export OMPI_COMM_WORLD_LOCAL_RANK=1
    export KNIT_RUN_WORLD_SIZE=5
    _knit_run_normalize_mpi_env
    run bash -c 'printf "%s/%s/%s\n" "${KNIT_MPI_RANK}" "${KNIT_MPI_LOCAL_RANK}" "${KNIT_MPI_SIZE}"'
    [ "$output" = "2/1/5" ]
}

# ---------- worker integration ----------

@test "worker normalizes the MPI env before running the app body" {
    _app_fn() {
        printf '%s/%s/%s\n' \
            "${KNIT_MPI_RANK}" "${KNIT_MPI_LOCAL_RANK}" "${KNIT_MPI_SIZE}" \
            > "${BATS_TEST_TMPDIR}/out"
    }
    knit_register_app "myapp" "_app_fn" "A test app."
    knit_done
    export KNIT_JOB_PREFIX="${BATS_TEST_TMPDIR}/job"
    export OMPI_COMM_WORLD_RANK=6
    export OMPI_COMM_WORLD_LOCAL_RANK=2
    export KNIT_RUN_WORLD_SIZE=12
    _knit_run_worker -- myapp
    [ "$(cat "${BATS_TEST_TMPDIR}/out")" = "6/2/12" ]
}

# ---------- rank-0 recording gating ----------

@test "worker suppresses recording on non-root ranks (output ignored)" {
    _app_fn() { knit_output "result" "42"; }
    knit_register_app "myapp" "_app_fn" "A test app."
    knit_with_output "result:integer" "The result." --unset "0"
    knit_done
    export KNIT_JOB_PREFIX="${BATS_TEST_TMPDIR}/job"
    export OMPI_COMM_WORLD_RANK=1
    export OMPI_COMM_WORLD_SIZE=4
    _knit_run_worker -- myapp
    # Non-root rank: knit_output is a no-op, so nothing was recorded.
    [ -z "${_KNIT_CMD_run__1__myapp_output_value[result]:-}" ]
    [ -n "${_KNIT_RECORDING_SUPPRESSED}" ]
}

@test "worker records on rank 0 (output kept)" {
    _app_fn() { knit_output "result" "42"; }
    knit_register_app "myapp" "_app_fn" "A test app."
    knit_with_output "result:integer" "The result." --unset "0"
    knit_done
    export KNIT_JOB_PREFIX="${BATS_TEST_TMPDIR}/job"
    export OMPI_COMM_WORLD_RANK=0
    export OMPI_COMM_WORLD_SIZE=4
    _knit_run_worker -- myapp
    # Rank 0: recording is not suppressed, so the output is kept.
    [ "${_KNIT_CMD_run__1__myapp_output_value[result]}" = "42" ]
    [ -z "${_KNIT_RECORDING_SUPPRESSED}" ]
}

# ---------- direct-invocation guard ----------

@test "app before-callback fatals when invoked outside a job" {
    unset KNIT_JOB_PREFIX
    run _knit_app_before_cb
    [ "$status" -ne 0 ]
    [[ "$output" == *"knit run"* ]]
}
