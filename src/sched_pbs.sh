#!/bin/bash

## @file sched_pbs.sh

# ------------------------------------------------------------------------------
# @fn _knit_sched_pbs_directives()
#
# Emit the #PBS directive lines for a resolved job. Knit allocates whole nodes
# exclusively: the resource request is one chunk per node (-l select=<nodes>)
# with -l place=excl. When the per-node core count is known it pins ncpus and
# mpiprocs on the chunk (mpiprocs is what populates $PBS_NODEFILE, i.e. the
# launchable slots); otherwise the chunk takes the site defaults. Job
# stdout/stderr are fixed to <jobdir>/.stdout and <jobdir>/.stderr. Optional
# fields (account, project, queue, gpus) are emitted only when set.
#
# @param[in] arr_name Name of the resolved-options associative array.
# @param[in] jobdir   Job directory (for the -o/-e paths).
# ------------------------------------------------------------------------------
_knit_sched_pbs_directives() {
    local -n resolved="$1"
    local jobdir="$2"

    printf '#PBS -N %s\n' "${resolved[job-name]}"
    if [[ -n "${resolved[account]}" ]]; then
        printf '#PBS -A %s\n' "${resolved[account]}"
    fi
    if [[ -n "${resolved[project]}" ]]; then
        printf '#PBS -P %s\n' "${resolved[project]}"
    fi
    if [[ -n "${resolved[queue]}" ]]; then
        printf '#PBS -q %s\n' "${resolved[queue]}"
    fi

    local chunk="select=${resolved[nodes]}"
    if [[ -n "${resolved[cpus-per-node]}" ]]; then
        chunk+=":ncpus=${resolved[cpus-per-node]}:mpiprocs=${resolved[cpus-per-node]}"
    fi
    if [[ "${resolved[gpus-per-node]}" != "0" ]]; then
        chunk+=":ngpus=${resolved[gpus-per-node]}"
    fi
    printf '#PBS -l %s\n' "${chunk}"

    printf '#PBS -l walltime=%s\n' "${resolved[walltime]}"
    printf '#PBS -l place=excl\n'
    printf '#PBS -o %s\n' "${jobdir}/.stdout"
    printf '#PBS -e %s\n' "${jobdir}/.stderr"
    if [[ -n "${resolved[extra-args]}" ]]; then
        printf '#PBS %s\n' "${resolved[extra-args]}"
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_pbs_parse_jobid()
#
# Reduce a qsub job id to its bare sequence number by keeping the first output
# line and stripping the server suffix, e.g. "98765.pbsserver" -> "98765".
#
# @param[in] raw Raw stdout captured from qsub.
# ------------------------------------------------------------------------------
_knit_sched_pbs_parse_jobid() {
    local raw="$1"
    raw="${raw%%$'\n'*}"
    printf '%s\n' "${raw%%.*}"
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_pbs_submit()
#
# Submit an already-written batch script with qsub and print the resulting job
# id. When the resolved "wait" flag is "true", qsub is run with "-W block=true"
# so it blocks until the job completes (its exit status becomes qsub's). The
# -o/-e redirection is carried by the script's directives, so the job directory
# is not needed here.
#
# @param[in] arr_name Name of the resolved-options associative array.
# @param[in] script   Path to the batch script to submit.
# @param[in] jobdir   Job directory (unused; redirection is set via directives).
# ------------------------------------------------------------------------------
_knit_sched_pbs_submit() {
    local arr_name="$1"
    local script="$2"

    local -a cmd=()
    _knit_sched_pbs_submit_cmdline cmd "${arr_name}" "${script}"

    local out
    out="$("${cmd[@]}")" || return 1
    _knit_sched_pbs_parse_jobid "${out}"
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_pbs_submit_cmdline()
#
# Build the qsub submission command into a caller-provided array, passed by name:
# "qsub [-W block=true] <script>". The "-W block=true" arguments are added when
# the resolved "wait" option is "true" (see _knit_sched_pbs_submit for its
# effect).
#
# @param[out] argv_name Name of the array to fill with the submission argv.
# @param[in] arr_name  Name of the resolved-options associative array.
# @param[in] script    Path to the batch script to submit.
# ------------------------------------------------------------------------------
_knit_sched_pbs_submit_cmdline() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n _submit_argv="$1"
    local -n resolved="$2"
    local script="$3"

    _submit_argv=(qsub)
    [[ "${resolved[wait]}" == "true" ]] && _submit_argv+=(-W block=true)
    _submit_argv+=("${script}")
}

# ------------------------------------------------------------------------------
# @var _KNIT_SCHED_PBS_REGISTER_GRACE_POLLS
#
# How many consecutive "job not visible in qstat" polls _knit_sched_pbs_wait
# tolerates before it concludes a never-seen job is unknown or aged out of
# history (and returns). This guards the just-submitted race: `qsub` can return a
# job id before `qstat` exposes the job, so an inline `submit --wait` may poll
# before the job registers; without a grace window an empty first result would be
# mistaken for completion. Overridable, chiefly so tests can drive it quickly.
# ------------------------------------------------------------------------------
declare _KNIT_SCHED_PBS_REGISTER_GRACE_POLLS
_KNIT_SCHED_PBS_REGISTER_GRACE_POLLS="${_KNIT_SCHED_PBS_REGISTER_GRACE_POLLS:-6}"

# ------------------------------------------------------------------------------
# @fn _knit_sched_pbs_wait()
#
# Block until PBS no longer runs the job. OpenPBS ships no `qwait`, so poll
# `qstat` every _KNIT_SCHED_POLL_INTERVAL seconds. `-x` also reports finished
# jobs from history when it is enabled. A job whose job_state is "E" (exiting,
# its Exit_status is already set) or "F" (finished) is terminal. "E" is treated
# as terminal because a job can linger in it after its script has stopped
# running, and waiting for "F" would then block far longer than the job runs.
#
# An empty result (no job_state line) is ambiguous: the job is either not yet
# registered or already gone. `qsub` can return before `qstat` exposes a fresh
# job, so an inline `submit --wait` polls almost immediately after submission and
# must not mistake that registration lag for completion. The wait therefore only
# treats "gone" as finished once the job has been seen at least once; a job never
# seen is polled up to _KNIT_SCHED_PBS_REGISTER_GRACE_POLLS times (covering the
# registration window) before it is concluded unknown/aged-out and the wait
# returns. The job's knit terminal state is read from the DB by the caller.
#
# @param[in] jobid PBS job id (from the job's .job.id).
# ------------------------------------------------------------------------------
_knit_sched_pbs_wait() {
    local jobid="$1"
    local state seen="false" invisible=0
    while true; do
        state="$(qstat -x -f "${jobid}" 2>/dev/null \
            | awk -F'=' '/job_state/ { gsub(/ /, "", $2); print $2; exit }')"
        if [[ -n "${state}" ]]; then
            seen="true"
            [[ "${state}" == "E" || "${state}" == "F" ]] && return 0
        elif [[ "${seen}" == "true" ]]; then
            # Was visible, now gone from the server records: the job has finished.
            return 0
        else
            # Never seen yet: the job may still be registering. Give up only after
            # a bounded grace so a genuinely unknown/aged-out id cannot hang.
            invisible=$(( invisible + 1 ))
            (( invisible >= _KNIT_SCHED_PBS_REGISTER_GRACE_POLLS )) && return 0
        fi
        sleep "${_KNIT_SCHED_POLL_INTERVAL}"
    done
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_pbs_cancel()
#
# Cancel a PBS job with qdel. qdel sends SIGTERM then SIGKILL, letting the batch
# shell's pre-termination handler record the job "killed" (see
# _knit_job_killed_trap). A qdel of an already-finished/unknown job may print a
# diagnostic; that is not treated as a knit-level failure since the job is gone.
#
# @param[in] jobid PBS job id (from the job's .job.id).
# ------------------------------------------------------------------------------
_knit_sched_pbs_cancel() {
    local jobid="$1"
    qdel "${jobid}" 2>/dev/null || true
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_pbs_status()
#
# Ask PBS for the true state of a submitted job and return a normalized verdict
# (one of: running, completed, killed, failed, unknown). Uses qstat -x -f to
# query finished-job history (requires job_history_enable on the server, which
# the test cluster enables). Parses job_state and Exit_status with the same
# awk -F'=' style used by _knit_sched_pbs_wait.
#
# This verdict feeds reconcile only (via _knit_sched_status), so a job in the
# transient "E" (exiting) state is treated as terminal when its Exit_status is
# already set: PBS reports a just-finished job as E for a short window before F,
# and reconcile must not mistake that for a still-running job. An E job whose
# Exit_status is not yet populated stays "running" (a later reconcile catches
# it). The wait path (_knit_sched_pbs_wait) keeps its own E handling.
#
# State mapping from job_state / Exit_status:
#   R Q H W T S B                            -> running  (active or queued)
#   E with Exit_status absent                -> running  (still exiting, no code)
#   F with Exit_status absent                -> killed   (history truncated or OOM)
#   E or F with Exit_status = 0              -> completed
#   E or F with Exit_status >= 128 (signal)  -> killed
#   E or F with other non-zero Exit_status   -> failed
#   no record at all                         -> unknown
#
# @param[out] __knit_ret Name of the variable to hold the verdict string.
# @param[in]  jobid      PBS job id (from the job's .job.id).
# ------------------------------------------------------------------------------
_knit_sched_pbs_status() {
    local -n __knit_ret=$1; shift
    local jobid="$1"
    local out
    out="$(qstat -x -f "${jobid}" 2>/dev/null)"
    if [[ -z "${out}" ]]; then
        __knit_ret="unknown"
        return 0
    fi
    local pbs_state
    pbs_state="$(awk -F'=' '/job_state/ { gsub(/ /, "", $2); print $2; exit }' \
        <<< "${out}")"
    if [[ -z "${pbs_state}" ]]; then
        __knit_ret="unknown"
        return 0
    fi
    case "${pbs_state}" in
        R|Q|H|W|T|S|B)
            __knit_ret="running"
            ;;
        E|F)
            local exit_status
            exit_status="$(awk -F'=' '/Exit_status/ { gsub(/ /, "", $2); print $2; exit }' \
                <<< "${out}")"
            if [[ -z "${exit_status}" ]]; then
                # No exit code yet. An F with none means truncated history (the
                # job is gone, outcome unrecoverable) -> killed; an E is still
                # exiting and will carry a code shortly -> leave it running.
                [[ "${pbs_state}" == "E" ]] && __knit_ret="running" \
                    || __knit_ret="killed"
            elif [[ "${exit_status}" == "0" ]]; then
                __knit_ret="completed"
            elif [[ "${exit_status}" =~ ^[0-9]+$ ]] && (( exit_status >= 128 )); then
                __knit_ret="killed"
            else
                __knit_ret="failed"
            fi
            ;;
        *)
            __knit_ret="unknown"
            ;;
    esac
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_pbs_hostfile()
#
# Print the host list for a PBS job. PBS writes the allocated slots to the file
# named by $PBS_NODEFILE, one hostname per line, each repeated once per launchable
# slot (mpiprocs) on that node. Print its contents verbatim. If $PBS_NODEFILE is
# unset or unreadable (e.g. not running inside a PBS job), warn and fall back to
# this machine's hostname.
# ------------------------------------------------------------------------------
_knit_sched_pbs_hostfile() {
    if [[ -n "${PBS_NODEFILE:-}" && -r "${PBS_NODEFILE}" ]]; then
        cat "${PBS_NODEFILE}"
    else
        knit_warning "\$PBS_NODEFILE is unavailable; reporting the local hostname only."
        hostname
    fi
}
