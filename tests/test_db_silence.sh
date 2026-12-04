#!/usr/bin/env bats

source "${BATS_TEST_DIRNAME}/setup_teardown.sh"

setup() {
    knit_test_source_knit

    # The resolver reads launcher-native rank variables; start every test with
    # all of them unset and the cache cleared so a value inherited from the host
    # environment cannot steer the decision.
    unset OMPI_COMM_WORLD_RANK PMI_RANK SLURM_PROCID PALS_RANKID FLUX_TASK_RANK
    _KNIT_DB_SILENT=""
}

teardown() {
    _KNIT_DB_SILENT=""
}

# ==========================================================================
# M1 — load-time non-primary-rank detection.
# ==========================================================================

@test "db-silent: no launcher rank variable is primary (not silent)" {
    run _knit_process_is_db_silent
    [ "${status}" -ne 0 ]
}

@test "db-silent: OMPI_COMM_WORLD_RANK non-zero is silent" {
    OMPI_COMM_WORLD_RANK=1 run _knit_process_is_db_silent
    [ "${status}" -eq 0 ]
}

@test "db-silent: OMPI_COMM_WORLD_RANK zero is primary" {
    OMPI_COMM_WORLD_RANK=0 run _knit_process_is_db_silent
    [ "${status}" -ne 0 ]
}

@test "db-silent: PMI_RANK non-zero is silent" {
    PMI_RANK=7 run _knit_process_is_db_silent
    [ "${status}" -eq 0 ]
}

@test "db-silent: PMI_RANK zero is primary" {
    PMI_RANK=0 run _knit_process_is_db_silent
    [ "${status}" -ne 0 ]
}

@test "db-silent: SLURM_PROCID non-zero is silent" {
    SLURM_PROCID=3 run _knit_process_is_db_silent
    [ "${status}" -eq 0 ]
}

@test "db-silent: SLURM_PROCID zero is primary" {
    SLURM_PROCID=0 run _knit_process_is_db_silent
    [ "${status}" -ne 0 ]
}

@test "db-silent: PALS_RANKID non-zero is silent" {
    PALS_RANKID=42 run _knit_process_is_db_silent
    [ "${status}" -eq 0 ]
}

@test "db-silent: PALS_RANKID zero is primary" {
    PALS_RANKID=0 run _knit_process_is_db_silent
    [ "${status}" -ne 0 ]
}

@test "db-silent: FLUX_TASK_RANK non-zero is silent" {
    FLUX_TASK_RANK=5 run _knit_process_is_db_silent
    [ "${status}" -eq 0 ]
}

@test "db-silent: FLUX_TASK_RANK zero is primary" {
    FLUX_TASK_RANK=0 run _knit_process_is_db_silent
    [ "${status}" -ne 0 ]
}

@test "db-silent: precedence takes the first variable that is set" {
    # OMPI is set to 0 (primary) and wins over a later non-zero variable: the
    # resolver reads the first non-empty variable by precedence, not whichever
    # is non-zero.
    OMPI_COMM_WORLD_RANK=0 SLURM_PROCID=9 run _knit_process_is_db_silent
    [ "${status}" -ne 0 ]
}

@test "db-silent: an empty high-precedence variable falls through to the next" {
    OMPI_COMM_WORLD_RANK="" PMI_RANK=2 run _knit_process_is_db_silent
    [ "${status}" -eq 0 ]
}

@test "db-silent: the decision is cached for the process" {
    SLURM_PROCID=4 _knit_process_is_db_silent
    [ "${_KNIT_DB_SILENT}" = "yes" ]
    # Once cached, clearing the variable does not change the answer.
    unset SLURM_PROCID
    run _knit_process_is_db_silent
    [ "${status}" -eq 0 ]
}
