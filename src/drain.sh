#!/bin/bash

## @file drain.sh
##
## The `submit drain` command: release prepared jobs to the scheduler in a loop,
## until the matching prepared queue is drained (or a cap / stop condition is
## hit). It is pure orchestration over `submit next` — it records no row and no
## provenance node of its own (knit_without_provenance); every release still
## flows through `submit next`, which advances the existing "jobs" row.
##
## Pacing is selected by --max-inflight: 1 (default) releases one job at a time
## and waits for each (serial); 0 releases every matching job without waiting
## (no limit); values greater than 1 keep several jobs alive at once (throttled).
##
## With --retry <states>, the matching terminal-failed jobs (killed and/or
## failed) in this drain's scope are re-queued to "prepared" once at the start of
## the pass (via the shared _knit_job_reset_apply worker), so a drain that resumes
## a killed pilot also retries what the pilot left behind; --max-retries caps the
## per-job retry count.

# ------------------------------------------------------------------------------
# @fn _knit_drain_release_next()
#
# Release the next prepared job by re-executing the experiment as `submit next`
# (without --wait), then, when asked to wait, block on `job wait` for its outcome.
# This is the single, stubbable point through which draining releases a job, so
# the loop logic can be unit-tested against a simulated queue without a live
# scheduler.
#
# The released job's UUID is printed to stdout, and the exit status reflects its
# outcome when waiting: `submit next` prints the UUID and returns non-zero (empty
# stdout) once the queue is drained, so the caller distinguishes "drained" from
# "released" by an empty UUID; `job wait` then returns non-zero for a `failed` or
# `killed` job. `submit --wait` is deliberately not used — it returns 0 even for a
# job whose body failed, so it cannot detect failure (see features/submit-drain.md
# §4.2).
#
# @param[in] wait_flag "true" to wait for the released job's outcome (via
#                  `job wait`), else "false".
# @param[in] ... Filter arguments forwarded verbatim to `submit next` (for
#                  example --type / --group).
# ------------------------------------------------------------------------------
_knit_drain_release_next() {
    local wait_flag="$1"
    shift
    local uuid
    # Re-enter the experiment from the directory holding its script (and knit.sh).
    # A drain run from inside a pilot job body executes with the cwd set to that
    # job's directory, so a bare `source knit.sh` in the re-executed experiment
    # would not resolve from there; cd'ing to the script's directory first makes
    # the re-entry work regardless of the caller's cwd. KNIT_SCRIPT_DIR is the
    # as-invoked directory (where knit.sh sits beside exp.sh), not the
    # realpath-resolved one, so a symlinked exp.sh still finds knit.sh; it is
    # absolute, so the cd does not affect how the script (or the DB) is located.
    local script_dir
    script_dir="${KNIT_SCRIPT_DIR}"
    # Probe the queue quietly: on the loop's final (empty) call, submit next would
    # otherwise log "No prepared job to release." right before drain's own
    # end-of-run summary. _KNIT_SUBMIT_NEXT_QUIET suppresses only that benign
    # empty-queue line (a real dispatch error still fatals and prints).
    uuid="$(cd "${script_dir}" && _KNIT_SUBMIT_NEXT_QUIET=true \
        "${_KNIT_SCRIPT_PATH}" submit next "$@")" || true
    [[ -z "${uuid}" ]] && return 1
    printf '%s\n' "${uuid}"
    [[ "${wait_flag}" != "true" ]] && return 0
    ( cd "${script_dir}" && "${_KNIT_SCRIPT_PATH}" job wait --id "${uuid}" ) \
        >/dev/null 2>&1
}

# ------------------------------------------------------------------------------
# @fn _knit_drain_report()
#
# Print the end-of-run summary. The human-readable line always goes to stderr
# (via the logging system): with no jobs released it reports that the queue was
# empty; in "no-limit" mode it reports only the count (no per-job outcome was
# observed); otherwise it reports the completed / failed breakdown. When
# json_summary is "true" a machine-readable JSON object is additionally printed
# to stdout (see _knit_drain_emit_json). Always returns 0 so it does not disturb
# the caller's exit status.
#
# @param[in] mode         "no-limit" or "waiting".
# @param[in] json_summary "true" to also print the JSON object to stdout.
# @param[in] released     Number of jobs released this run.
# @param[in] completed    Number that completed successfully ("" in no-limit).
# @param[in] failed       Number that failed ("" in no-limit).
# @param[in] drained      "true" when the prepared queue was emptied.
# @param[in] stopped      "true" when a failure halted the drain early.
# ------------------------------------------------------------------------------
_knit_drain_report() {
    local mode="$1" json_summary="$2"
    local released="$3" completed="$4" failed="$5" drained="$6" stopped="$7"
    if (( released == 0 )); then
        knit_info "No prepared jobs to release."
    elif [[ "${mode}" == "no-limit" ]]; then
        knit_info "Released ${released} job(s)."
    else
        knit_info "Released ${released} job(s): ${completed} completed, ${failed} failed."
    fi
    if [[ "${json_summary}" == "true" ]]; then
        _knit_drain_emit_json "${mode}" "${released}" "${completed}" "${failed}" \
            "${drained}" "${stopped}"
    fi
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_drain_emit_json()
#
# Print the end-of-run summary as a single JSON object to stdout, built with
# knit_jq so it is always well-formed and correctly typed: released is a number,
# completed / failed are numbers in waiting modes and null in no-limit mode,
# drained / stopped / dry_run are booleans. dry_run is always false here (the
# dry-run path emits its own summary).
#
# @param[in] mode      "no-limit" or "waiting".
# @param[in] released  Number of jobs released this run.
# @param[in] completed Number that completed successfully ("" in no-limit).
# @param[in] failed    Number that failed ("" in no-limit).
# @param[in] drained   "true" when the prepared queue was emptied.
# @param[in] stopped   "true" when a failure halted the drain early.
# ------------------------------------------------------------------------------
_knit_drain_emit_json() {
    local mode="$1" released="$2" completed="$3" failed="$4" drained="$5" stopped="$6"
    local completed_json="${completed}" failed_json="${failed}"
    if [[ "${mode}" == "no-limit" ]]; then
        completed_json="null"
        failed_json="null"
    fi
    # shellcheck disable=SC2016 # $released etc. are jq variables, not shell
    knit_jq -nc \
        --argjson released "${released}" \
        --argjson completed "${completed_json}" \
        --argjson failed "${failed_json}" \
        --argjson drained "${drained}" \
        --argjson stopped "${stopped}" \
        --argjson dry_run "false" \
        '{released: $released, completed: $completed, failed: $failed, drained: $drained, stopped: $stopped, dry_run: $dry_run}'
}

# ------------------------------------------------------------------------------
# @fn _knit_drain_nolimit()
#
# No-limit draining (--max-inflight 0): release every matching prepared job,
# back to back, without waiting. Stops when the queue is drained or --count is
# reached. No per-job outcome is observed, so this always succeeds on a clean
# drain.
#
# No-limit never waits for an outcome, so with --show-progress the bar degrades to a
# *release* bar: it fills the completed (dark-purple) section by released-so-far and
# leaves running and failed at 0 (neither is observable here). It is an honest, cheap
# "how fast the backlog is being fired off" signal, not a success meter.
#
# @param[in] count        Maximum jobs to release, or "" for no cap.
# @param[in] json_summary "true" to also print the JSON summary to stdout.
# @param[in] show_progress "true" to draw a live release bar (TTY only).
# @param[in] total        Backlog size for the bar (jobs this pass will act on).
# @param[in] ...          Filter arguments forwarded to _knit_drain_release_next.
# ------------------------------------------------------------------------------
_knit_drain_nolimit() {
    local count="$1" json_summary="$2" show_progress="$3" total="$4"
    shift 4
    local -a filters=("$@")
    local released=0 uuid drained="false"
    # Initial baseline (all remaining; nothing released yet).
    [[ "${show_progress}" == "true" ]] && (( total > 0 )) \
        && knit_progress_bar "draining" 0 0 0 "${total}"
    while [[ -z "${count}" ]] || (( released < count )); do
        uuid="$(_knit_drain_release_next false "${filters[@]}")" || true
        if [[ -z "${uuid}" ]]; then
            drained="true"
            break
        fi
        released=$(( released + 1 ))
        if [[ "${show_progress}" == "true" ]] && (( total > 0 )); then
            local rem=$(( total - released ))
            (( rem < 0 )) && rem=0
            knit_progress_bar "draining" "${released}" 0 0 "${rem}"
        fi
    done
    [[ "${show_progress}" == "true" ]] && (( total > 0 )) && knit_progress_bar_finish
    _knit_drain_report "no-limit" "${json_summary}" "${released}" "" "" "${drained}" "false"
}

# ------------------------------------------------------------------------------
# @fn _knit_drain_serial()
#
# Serial draining (--max-inflight 1): release one job, wait for it, release the
# next, until the queue is drained or --count is reached. Counts completed and
# failed jobs; with stop_on_failure it stops releasing new jobs after the first
# failure. Returns 0 when every released job succeeded, 1 otherwise.
#
# @param[in] stop_on_failure "true" to stop after the first failed job.
# @param[in] count           Maximum jobs to release, or "" for no cap.
# @param[in] json_summary    "true" to also print the JSON summary to stdout.
# @param[in] show_progress   "true" to draw a live progress bar (TTY only).
# @param[in] total           Backlog size for the bar (jobs this pass will act on).
# @param[in] ...             Filter arguments forwarded to
#                        _knit_drain_release_next.
# ------------------------------------------------------------------------------
_knit_drain_serial() {
    local stop_on_failure="$1"
    local count="$2"
    local json_summary="$3"
    local show_progress="$4"
    local total="$5"
    shift 5
    local -a filters=("$@")
    local released=0 completed=0 failed=0 uuid rc
    local drained="false" stopped="false"
    # Draw the resumed/initial baseline (one running job once a release begins; here
    # nothing in flight yet, so all remaining).
    [[ "${show_progress}" == "true" ]] && (( total > 0 )) \
        && knit_progress_bar "draining" 0 0 0 "${total}"
    while [[ -z "${count}" ]] || (( released < count )); do
        uuid="$(_knit_drain_release_next true "${filters[@]}")" && rc=0 || rc=$?
        if [[ -z "${uuid}" ]]; then
            drained="true"
            break
        fi
        released=$(( released + 1 ))
        if (( rc == 0 )); then
            completed=$(( completed + 1 ))
        else
            failed=$(( failed + 1 ))
            if [[ "${stop_on_failure}" == "true" ]]; then
                stopped="true"
            fi
        fi
        # Serial mode waits for each release, so by the time we get here the job has
        # reached a terminal state: nothing is in flight. remaining is whatever of
        # the backlog has not yet been released.
        if [[ "${show_progress}" == "true" ]] && (( total > 0 )); then
            local rem=$(( total - completed - failed ))
            (( rem < 0 )) && rem=0
            knit_progress_bar "draining" "${completed}" 0 "${failed}" "${rem}"
        fi
        [[ "${stopped}" == "true" ]] && break
    done
    [[ "${show_progress}" == "true" ]] && (( total > 0 )) && knit_progress_bar_finish
    _knit_drain_report "waiting" "${json_summary}" "${released}" "${completed}" \
        "${failed}" "${drained}" "${stopped}"
    (( failed == 0 ))
}

# ------------------------------------------------------------------------------
# @fn _knit_drain_pool_worker()
#
# A single pool worker: release one job (waiting for it) and write its outcome as
# a "<uuid>\t<rc>" line to the given result file. Run in the background by
# _knit_drain_pool; the result file is how the pool reaps the worker and learns
# whether it claimed a job (non-empty uuid) and how it fared (rc). A worker
# always writes a result, so the pool never blocks on a worker that produced
# nothing.
#
# @param[in] result_file Path the worker writes its "<uuid>\t<rc>" line to.
# @param[in] ...         Filter arguments forwarded to _knit_drain_release_next.
# ------------------------------------------------------------------------------
_knit_drain_pool_worker() {
    local result_file="$1"
    shift
    local uuid rc
    uuid="$(_knit_drain_release_next true "$@")" && rc=0 || rc=$?
    printf '%s\t%s\n' "${uuid}" "${rc}" > "${result_file}"
}

# ------------------------------------------------------------------------------
# @fn _knit_drain_pool()
#
# Throttled draining (--max-inflight N > 1): keep at most N jobs alive at once.
# The pool tops up to N background workers, then blocks on "wait -n" until any
# worker finishes and reaps every worker whose result file is ready. A worker
# that claimed no job marks the queue drained; a worker whose job failed bumps
# the failure count and, with stop_on_failure, stops further top-ups. The top-up
# guard "released + inflight < count" caps total claims at --count (each worker
# claims at most one job). All in-flight workers are drained before returning.
# Returns 0 when every released job succeeded, 1 otherwise.
#
# @param[in] max_inflight   Maximum concurrent workers (> 1).
# @param[in] stop_on_failure "true" to stop topping up after the first failure.
# @param[in] count          Maximum jobs to release, or "" for no cap.
# @param[in] json_summary   "true" to also print the JSON summary to stdout.
# @param[in] show_progress  "true" to draw a live progress bar (TTY only).
# @param[in] total          Backlog size for the bar (jobs this pass will act on).
# @param[in] ...            Filter arguments forwarded to the workers.
# ------------------------------------------------------------------------------
_knit_drain_pool() {
    local max_inflight="$1"
    local stop_on_failure="$2"
    local count="$3"
    local json_summary="$4"
    local show_progress="$5"
    local total="$6"
    shift 6
    local -a filters=("$@")

    local workdir
    workdir="$(mktemp -d)"

    local inflight=0 released=0 completed=0 failed=0 next_id=0
    local drained="false" stop="false"
    local -A worker_file=()

    # Redraw the bar from the pool's live counters: running is the current in-flight
    # worker count, remaining is the rest of the backlog.
    _knit_drain_pool_draw() {
        [[ "${show_progress}" == "true" ]] && (( total > 0 )) || return 0
        local rem=$(( total - completed - failed - inflight ))
        (( rem < 0 )) && rem=0
        knit_progress_bar "draining" "${completed}" "${inflight}" "${failed}" "${rem}"
    }

    _knit_drain_pool_draw   # initial baseline (all remaining)

    while true; do
        # Top up to max_inflight, respecting --count and the drained/stop flags.
        while (( inflight < max_inflight )) \
            && [[ "${drained}" == "false" && "${stop}" == "false" ]] \
            && { [[ -z "${count}" ]] || (( released + inflight < count )); }; do
            local rf="${workdir}/w${next_id}"
            next_id=$(( next_id + 1 ))
            _knit_drain_pool_worker "${rf}" "${filters[@]}" &
            worker_file["$!"]="${rf}"
            inflight=$(( inflight + 1 ))
        done

        (( inflight == 0 )) && break

        _knit_drain_pool_draw   # reflect the topped-up in-flight count

        # Block until at least one worker finishes, then reap every worker whose
        # result file is ready (a worker writes its file just before exiting).
        wait -n 2>/dev/null || true

        local pid rf line uuid rc
        for pid in "${!worker_file[@]}"; do
            rf="${worker_file[${pid}]}"
            [[ -s "${rf}" ]] || continue
            wait "${pid}" 2>/dev/null || true
            unset 'worker_file[${pid}]'
            inflight=$(( inflight - 1 ))
            line=""
            IFS= read -r line < "${rf}" || line=""
            rm -f "${rf}"
            uuid="${line%%$'\t'*}"
            rc="${line#*$'\t'}"
            if [[ -z "${uuid}" ]]; then
                drained="true"
            else
                released=$(( released + 1 ))
                if [[ "${rc}" == "0" ]]; then
                    completed=$(( completed + 1 ))
                else
                    failed=$(( failed + 1 ))
                    [[ "${stop_on_failure}" == "true" ]] && stop="true"
                fi
            fi
        done

        _knit_drain_pool_draw   # reflect the reaped outcomes
    done

    unset -f _knit_drain_pool_draw
    [[ "${show_progress}" == "true" ]] && (( total > 0 )) && knit_progress_bar_finish

    rm -rf "${workdir}"
    _knit_drain_report "waiting" "${json_summary}" "${released}" "${completed}" \
        "${failed}" "${drained}" "${stop}"
    [[ "${failed}" == "0" ]]
}

# ------------------------------------------------------------------------------
# @fn _knit_drain_dry_run_json()
#
# Print the dry-run peek as a JSON object to stdout: {dry_run, count, jobs}, where
# jobs is the array sqlite emits in -json mode (id / job / group per row). An
# empty result set yields an empty array. Built with knit_jq so the wrapper
# object is well-formed.
#
# @param[in] sql The read-only SELECT to run in sqlite -json mode.
# ------------------------------------------------------------------------------
_knit_drain_dry_run_json() {
    local sql="$1"
    local rows
    rows="$(_knit_sqlite3 -json "${sql}")"
    [[ -z "${rows}" ]] && rows="[]"
    # shellcheck disable=SC2016 # $jobs is a jq variable, not shell
    knit_jq -nc --argjson jobs "${rows}" \
        '{dry_run: true, count: ($jobs | length), jobs: $jobs}'
}

# ------------------------------------------------------------------------------
# @fn _knit_drain_dry_run()
#
# List the prepared jobs that would be released, in release order, without
# claiming or releasing anything. The peek mirrors _knit_prepare_claim_next: the
# same state='prepared' filter (plus optional job / group), the same
# ORDER BY rowid ASC, and --count applied as a LIMIT. It is a read-only SELECT (no
# write lock), so it never advances a job's state. Each matching job prints as
# "<uuid>  <job>" (with "  [<group>]" appended when the job has a group); with
# json_summary the peeked list is printed as JSON instead. A count of matches is
# reported to stderr.
#
# @param[in] count        Maximum jobs to list, or "" for no cap.
# @param[in] json_summary "true" to print the JSON list instead of the table.
# @param[in] job          Optional job-name filter (empty means any).
# @param[in] group        Optional group filter (empty means any).
# ------------------------------------------------------------------------------
_knit_drain_dry_run() {
    local count="$1" json_summary="$2" job="$3" group="$4"

    # Same releasable filter as the claim (state 'prepared', ambient backend,
    # optional type/group), so the peek lists exactly what the loop would claim.
    local where
    _knit_prepare_releasable_where where "${job}" "${group}"
    local group_ident
    _knit_db_sql_ident group_ident "group"

    local jobs_ident id_ident
    _knit_db_sql_ident jobs_ident "${_KNIT_JOBS_TABLE}"
    _knit_db_sql_ident id_ident "id"
    local limit=""
    [[ -n "${count}" ]] && limit=" LIMIT ${count}"
    # Order by rowid (insertion order), matching _knit_prepare_claim_next: the
    # uuidv7 id is wall-clock derived and not a reliable proxy for prepare order.
    local sql="SELECT ${id_ident}, job, ${group_ident} FROM ${jobs_ident} WHERE ${where} ORDER BY rowid ASC${limit};"

    if [[ "${json_summary}" == "true" ]]; then
        _knit_drain_dry_run_json "${sql}"
        return 0
    fi

    local id job_name grp listed=0
    while IFS=$'\x1f' read -r id job_name grp; do
        [[ -z "${id}" ]] && continue
        if [[ -n "${grp}" ]]; then
            printf '%s  %s  [%s]\n' "${id}" "${job_name}" "${grp}"
        else
            printf '%s  %s\n' "${id}" "${job_name}"
        fi
        listed=$(( listed + 1 ))
    done < <(_knit_sqlite3 -separator $'\x1f' "${sql}")
    knit_info "${listed} prepared job(s) would be released (dry run)."
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_drain_total()
#
# Count the prepared jobs this drain pass will act on and return the count by
# nameref. Uses the same state='prepared' (+ optional job / group) filter as
# _knit_drain_dry_run, capped at --count when set, so it anchors the progress bar
# to exactly the backlog the loop will release. A single read-only SELECT COUNT(*);
# it advances no state. Run after any --reconcile / --retry pass so re-queued rows
# are already counted. Returns 0 when there is nothing to drain.
#
# @param[out] __knit_ret Name of the variable to receive the count.
# @param[in] count Maximum jobs this run, or "" for no cap.
# @param[in] job   Optional job-name filter (empty means any).
# @param[in] group Optional group filter (empty means any).
# ------------------------------------------------------------------------------
_knit_drain_total() {
    local -n __knit_ret=$1
    local count="$2" job="$3" group="$4"

    # Same releasable filter as the claim/dry-run (state 'prepared', ambient
    # backend, optional type/group), so the bar is anchored to exactly the backlog
    # the loop will release.
    local where
    _knit_prepare_releasable_where where "${job}" "${group}"

    local jobs_ident
    _knit_db_sql_ident jobs_ident "${_KNIT_JOBS_TABLE}"
    # Count the matching rows; --count caps the backlog the loop will act on, so
    # apply it as an upper bound on the reported total.
    local matched
    matched="$(_knit_sqlite3 "SELECT COUNT(*) FROM ${jobs_ident} WHERE ${where};")"
    [[ "${matched}" =~ ^[0-9]+$ ]] || matched=0
    if [[ -n "${count}" ]] && (( matched > count )); then
        matched="${count}"
    fi
    __knit_ret="${matched}"
}

# ------------------------------------------------------------------------------
# @fn _knit_drain_validate_retry_states()
#
# Check that a --retry list names only states drain may re-queue, and abort
# (knit_fatal) otherwise. Drain retries only the terminal-failed states "killed"
# and "failed"; the non-terminal "running"/"submitting" are never reclaimed
# (orphan detection is a separate feature) and "completed" is never redone from a
# drain. Any other value, or an empty list, is rejected.
#
# @param[in] csv The comma-separated --retry list (non-empty).
# ------------------------------------------------------------------------------
_knit_drain_validate_retry_states() {
    local csv="$1"
    local -a parts
    IFS=',' read -ra parts <<< "${csv}"
    local part saw=0
    for part in "${parts[@]}"; do
        part="${part//[[:space:]]/}"
        [[ -z "${part}" ]] && continue
        saw=1
        case "${part}" in
            killed|failed) ;;
            *)
                knit_fatal "submit drain: invalid --retry state \"%s\" (allowed: killed, failed)." \
                    "${part}"
                ;;
        esac
    done
    (( saw )) || knit_fatal "submit drain: --retry must name at least one state (killed and/or failed)."
}

# ------------------------------------------------------------------------------
# Release prepared jobs in a loop until the queue drains.
# ------------------------------------------------------------------------------
knit_register "submit:drain" _knit_submit_drain \
    "Release prepared jobs in a loop until the prepared queue drains."
_knit_is_builtin
# Like `submit next`, draining records no row and no provenance node of its own;
# each release advances an existing "jobs" row through `submit next`.
knit_without_provenance
knit_with_optional "type:string" "" "Only release jobs of this type (the job name)."
knit_with_optional "group:string" "" "Only release jobs in this group."
knit_with_optional "max-inflight:integer" "1" \
    "Maximum jobs kept alive in the scheduler at once (0 = no limit, no waiting; 1 = serial)."
knit_with_optional "count:integer" "" \
    "Release at most this many jobs this run (default: all matching)."
knit_with_optional "retry:string" "" \
    "Re-queue jobs in these states (comma list from killed, failed) to prepared before draining."
knit_with_optional "max-retries:integer" "" \
    "With --retry, skip a job whose retries count already reached this value."
knit_with_flag "reconcile" \
    "Correct stuck running, submitting, or submitted jobs to their true terminal state before retrying and draining."
knit_with_flag "stop-on-failure" \
    "Stop releasing new jobs after the first failed job." \
    --when '.max_inflight > 0'
knit_with_flag "json-summary" \
    "Print a machine-readable JSON summary object to stdout at the end."
knit_with_flag "dry-run" \
    "List the prepared jobs that would be released, without releasing any."
knit_with_flag "show-progress" \
    "Show a live full-width progress bar while draining (TTY only; ignored under --dry-run)."
# ------------------------------------------------------------------------------
# @fn _knit_submit_drain()
#
# Entry point for the `submit drain` CLI command. Validates the pacing options
# and dispatches to the mode selected by --max-inflight: 0 drains without
# waiting (_knit_drain_nolimit), 1 drains serially (_knit_drain_serial), and a
# value greater than 1 drains through a bounded worker pool (_knit_drain_pool).
# With --dry-run it only lists what would be released (_knit_drain_dry_run) and
# claims nothing. The exit status reflects whether any released job failed
# (waiting modes).
#
# With --reconcile, jobs stuck at running, submitting, or submitted (for example
# because a hard SIGKILL prevented the kill trap from recording the terminal
# state, or the scheduler flushed a queued job without running it) are first
# corrected to their true terminal state by querying the scheduler
# (_knit_job_reconcile_apply), scoped to this drain's --type/--group. This runs
# before --retry so newly-killed rows are eligible for re-queueing in the same
# pass. --reconcile is skipped under --dry-run.
#
# With --retry <states>, every job in those terminal-failed states (killed and/or
# failed) within this drain's --type/--group scope is re-queued to "prepared"
# ONCE at the start of the pass (a snapshot, via the shared _knit_job_reset_apply
# worker), then drained with the prepared backlog. --max-retries caps how many
# times a repeatedly-failing job is re-queued across invocations. A job that
# fails again during the same pass is left terminal for the next drain, so one
# pass cannot spin in an immediate retry loop. The reset is skipped under
# --dry-run, which mutates nothing.
#
# Usage:
# ```
# ./exp.sh submit drain [--type <t>] [--group <g>] [--max-inflight <n>] \
#     [--count <n>] [--reconcile] [--retry <states>] [--max-retries <n>] \
#     [--stop-on-failure] [--json-summary] [--dry-run]
# ```
# ------------------------------------------------------------------------------
_knit_submit_drain() {
    if ! _knit_is_bootstrapped; then
        [[ "${_KNIT_IS_BOOTSTRAPPING}" == "true" ]] && return 0
        knit_fatal "This command requires a bootstrapped experiment. Run: ./${KNIT_SCRIPT_NAME} bootstrap"
    fi
    local type group max_inflight count stop_on_failure json_summary dry_run
    local retry max_retries reconcile show_progress
    type=$(knit_get_parameter "type" "$@") || type=""
    group=$(knit_get_parameter "group" "$@") || group=""
    max_inflight=$(knit_get_parameter "max-inflight" "$@") || max_inflight="1"
    count=$(knit_get_parameter "count" "$@") || count=""
    retry=$(knit_get_parameter "retry" "$@") || retry=""
    max_retries=$(knit_get_parameter "max-retries" "$@") || max_retries=""
    reconcile=$(knit_get_parameter "reconcile" "$@") || reconcile="false"
    stop_on_failure=$(knit_get_parameter "stop-on-failure" "$@") || stop_on_failure="false"
    json_summary=$(knit_get_parameter "json-summary" "$@") || json_summary="false"
    dry_run=$(knit_get_parameter "dry-run" "$@") || dry_run="false"
    show_progress=$(knit_get_parameter "show-progress" "$@") || show_progress="false"

    # The framework already enforced integer-ness; only the ranges remain.
    if (( max_inflight < 0 )); then
        knit_fatal "submit drain: --max-inflight must be 0 or greater (got \"${max_inflight}\")."
    fi
    if [[ -n "${count}" ]] && (( count < 1 )); then
        knit_fatal "submit drain: --count must be 1 or greater (got \"${count}\")."
    fi
    if [[ -n "${retry}" ]]; then
        _knit_drain_validate_retry_states "${retry}"
    fi
    if [[ -n "${max_retries}" ]] && (( max_retries < 1 )); then
        knit_fatal "submit drain: --max-retries must be 1 or greater (got \"${max_retries}\")."
    fi

    # A dry run only lists what would be released; it claims nothing, re-queues
    # nothing, and ignores the pacing options.
    if [[ "${dry_run}" == "true" ]]; then
        _knit_drain_dry_run "${count}" "${json_summary}" "${type}" "${group}"
        return 0
    fi

    # Reconcile pass: correct jobs stuck at running/submitting/submitted to their true
    # terminal state. Runs first so that newly-killed rows are eligible for
    # --retry in the same pass. Drop stdout; only drain's own output reaches the
    # caller.
    if [[ "${reconcile}" == "true" ]]; then
        _knit_job_reconcile_apply false "" "${group}" "${type}" >/dev/null
    fi

    # Retry pass (snapshot): re-queue the matching terminal-failed jobs in this
    # drain's scope to "prepared" once, before the loop claims anything, so they
    # join the prepared backlog this pass. Reset ids go to the reset worker's own
    # stderr count; drop its stdout so only drain's own output reaches the caller.
    if [[ -n "${retry}" ]]; then
        _knit_job_reset_apply "${retry}" "${max_retries}" "" "${group}" "${type}" \
            >/dev/null
    fi

    local -a filters=()
    [[ -n "${type}" ]] && filters+=(--type "${type}")
    [[ -n "${group}" ]] && filters+=(--group "${group}")

    # With --show-progress, anchor the bar to the backlog this pass will act on by
    # counting it once here, after any --reconcile/--retry pass has moved rows into
    # "prepared". A total of 0 means nothing to drain, so no bar is drawn.
    local total=0
    if [[ "${show_progress}" == "true" ]]; then
        _knit_drain_total total "${count}" "${type}" "${group}"
    fi

    local drain_rc=0
    if (( max_inflight == 0 )); then
        _knit_drain_nolimit "${count}" "${json_summary}" "${show_progress}" \
            "${total}" "${filters[@]}" || drain_rc=$?
    elif (( max_inflight == 1 )); then
        _knit_drain_serial "${stop_on_failure}" "${count}" "${json_summary}" \
            "${show_progress}" "${total}" "${filters[@]}" || drain_rc=$?
    else
        _knit_drain_pool "${max_inflight}" "${stop_on_failure}" "${count}" \
            "${json_summary}" "${show_progress}" "${total}" "${filters[@]}" || drain_rc=$?
    fi

    # Report jobs this environment could not release: those frozen for a different
    # backend (for example a queue prepared on the login node, drained inside a
    # pilot). The claim never grabs them, so they stay "prepared" for a later
    # drain where their backend is active. A bulk drain skips them with a warning
    # and a count rather than aborting, so one mismatched job does not stop the
    # pass (unlike a single `submit next` / `submit prepared`, which is fatal).
    local skipped skipped_backends ambient
    _knit_prepare_mismatched skipped skipped_backends "${type}" "${group}"
    if (( skipped > 0 )); then
        _knit_sched_backend ambient
        knit_warning "Skipped %s prepared job(s) frozen for \"%s\" (this is the \"%s\" backend); release them where that backend is active, or re-prepare them." \
            "${skipped}" "${skipped_backends}" "${ambient}"
    fi
    return "${drain_rc}"
}
knit_done
