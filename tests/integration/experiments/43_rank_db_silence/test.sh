#!/usr/bin/env bash
# Integration test 43_rank_db_silence.
#
# Verifies rank-db-silence against a real scheduler and a real MPI launcher
# (OpenMPI on Slurm, MPICH on PBS, flux on Flux): a non-primary MPI rank performs
# NO database access.
#
#   - The "silence" setup exports _KNIT_SQLITE_ACCESS_LOG, pointing every rank at
#     one shared log file. Every _knit_sqlite3 call appends the calling process's
#     launcher-native MPI rank to that file (the permanent test seam), so the log
#     is a complete record of which ranks reached the database.
#   - submit --nodes 2 --wait runs the "launch" job on two compute nodes; its body
#     calls `knit run --procs 4 --procs-per-node 2 -- noop` (submit -> run
#     nesting), so the launcher spreads 4 empty-body ranks, 2 per node, across
#     both nodes — remote ranks are genuinely exercised.
#   - The driver asserts:
#       * the access log exists and records at least one access from rank 0 (so
#         the seam is wired and the primary rank keeps full access)
#       * no line in the access log names a rank other than 0 — no rank > 0 ever
#         touched the database, on either the local or the remote node
#
# Because the dispatcher (the compute-side job body that runs `knit run`) records
# the run itself, it reaches the database and logs as rank 0. If a launcher
# backend leaked its rank variable into that dispatcher's environment it would be
# wrongly silenced — and would log a non-zero rank here — so this test is also
# the per-backend confirmation that the dispatcher inherits no rank variable.
#
# Run from inside the cluster login node as hpcuser:
#   bash /shared/knit/tests/integration/experiments/43_rank_db_silence/test.sh
# ------------------------------------------------------------------------------
set -euo pipefail

source /shared/knit/tests/integration/lib/assert.sh

WORKDIR=$(mktemp -d /shared/runs/43-rank-db-silence-XXXXXX)
trap 'rm -rf "${WORKDIR}"' EXIT

cp /shared/knit/tests/integration/experiments/43_rank_db_silence/experiment.sh \
    "${WORKDIR}/experiment.sh"
chmod +x "${WORKDIR}/experiment.sh"
# The experiment uses a bare `source knit.sh`, so knit.sh must sit beside it.
cp /shared/knit/knit.sh "${WORKDIR}/knit.sh"
cd "${WORKDIR}"

# The shared access log every rank appends to. It must be on the shared file
# system (WORKDIR is) so ranks on remote compute nodes can write to it.
ACCESS_LOG="${WORKDIR}/access.log"
export KNIT_ACCESS_LOG="${ACCESS_LOG}"

# --------------------------------------------------------------------------
# Bootstrap + setup
# --------------------------------------------------------------------------
./experiment.sh bootstrap --project "integration-test-43" --use-system-sqlite --use-system-jq
export __ASSERT_SQLITE3="${WORKDIR}/.knit/sqlite/bin/sqlite3"

./experiment.sh setup --name silence -- silence
check_file "setups/silence/.activate.sh" "setup produced .activate.sh"
check_grep "_KNIT_SQLITE_ACCESS_LOG" "setups/silence/.activate.sh" \
    "the setup bakes the access-log path into .activate.sh"

# The login-side submit must not pollute the log with its own (rank 0) accesses:
# the only accesses we want recorded are the compute-side ones under the
# launcher. Start from a clean log just before the run.
: > "${ACCESS_LOG}"

# ==========================================================================
# Launch 4 empty-body ranks, 2 per node, across both allocated nodes.
# ==========================================================================
launch_uuid=$(./experiment.sh submit --setup silence --nodes 2 --wait \
    -- launch --procs 4 --procs-per-node 2)

launch_dir="${WORKDIR}/jobs/${launch_uuid}"
check_dir "${launch_dir}" "launch job directory created"
check_sqlite ".knit/knit.db" \
    "SELECT state FROM jobs WHERE id='${launch_uuid}';" \
    "completed" \
    "launch job advanced to completed after --wait"

# --------------------------------------------------------------------------
# The access log is the record of every database access, each line the rank of
# the accessing process.
# --------------------------------------------------------------------------
check_file "${ACCESS_LOG}" "access log was written"

# Rank 0 records the run, so it keeps full access: the log must show it. This
# also proves the seam is wired (an empty log would make the next assertion pass
# vacuously).
zero_accesses=$(grep -c '^0$' "${ACCESS_LOG}" || true)
if [[ "${zero_accesses:-0}" -ge 1 ]]; then
    __assert_pass "rank 0 kept full database access (${zero_accesses} access(es) logged)"
else
    fail "no rank-0 access recorded; the access-log seam is not wired"
fi

# The whole point: no rank but the primary one ever reached the database.
nonzero=$(grep -v '^0$' "${ACCESS_LOG}" | sort -u | tr '\n' ' ' | sed 's/ $//' || true)
check_eq "${nonzero}" "" \
    "no database access from any rank > 0 (ranks that accessed: 0 ${nonzero})"

assert_summary
