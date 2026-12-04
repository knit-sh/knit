#!/usr/bin/env bash
# Integration test experiment 43_rank_db_silence.
#
# Exercises rank-db-silence against a real scheduler and a real MPI launcher
# (OpenMPI on Slurm, MPICH on PBS, flux on Flux): a non-primary MPI rank must
# perform NO database access at all, not even a read, so a large multi-rank run
# does not storm the shared parallel-file-system `.knit/knit.db` with metadata
# traffic.
#
#   - Setup "silence" exports _KNIT_SQLITE_ACCESS_LOG, pointing every rank at one
#     shared log file (its path comes from the KNIT_ACCESS_LOG environment
#     variable the test sets before instantiating the setup). The launcher
#     forwards this environment to every rank, so each rank — on the local and on
#     the remote compute node — records any database access it makes to the same
#     file, both while sourcing knit.sh and while running.
#
#   - App "noop" has an empty body: a rank needs nothing from the database, so a
#     correct rank makes zero accesses. Rank 0 still records the run, so it keeps
#     full access; every other rank must be silent.
#
#   - Job "launch" is submitted with knit submit and calls
#     `knit run --procs N --procs-per-node P -- noop` from its body, spreading
#     ranks across the allocation's nodes so remote ranks are genuinely
#     exercised.
#
# The test reads the shared access log and asserts no line names a rank other
# than 0.

source knit.sh

knit_set_program_description "rank-db-silence integration test experiment."

knit_register_setup "silence" __silence_setup_fn \
    "Point every rank's database access log at one shared file."
__silence_setup_fn() {
    # KNIT_ACCESS_LOG is an absolute path on the shared file system, set by the
    # test before this setup is instantiated. Baking it into .activate.sh makes
    # every dependent job (and, through the launcher, every rank) export it.
    knit_setup_env_set _KNIT_SQLITE_ACCESS_LOG "${KNIT_ACCESS_LOG}"
}
knit_done

knit_register_app "noop" __noop_app_fn "Do nothing (empty body)."
__noop_app_fn() {
    :
}
knit_done

knit_register_job "launch" __launch_job_fn "Launch the empty app across the allocation."
knit_with_setup "silence"
knit_with_optional "procs:integer" "4" "Total ranks to launch."
knit_with_optional "procs-per-node:integer" "2" "Ranks per node."
__launch_job_fn() {
    local procs ppn
    procs=$(knit_get_parameter "procs" "$@")
    ppn=$(knit_get_parameter "procs-per-node" "$@")
    knit run --procs "${procs}" --procs-per-node "${ppn}" -- noop
}
knit_done

knit "$@"
