#!/bin/bash

## @file sched.sh

# ------------------------------------------------------------------------------
# @var _KNIT_SCHED_KILL_WARNING_SEC
#
# Seconds before the walltime limit at which a scheduler is asked to warn the
# job (Slurm --signal). The warning lets the job record itself as "killed"
# before it is hard-killed (see _knit_job_killed_trap).
# ------------------------------------------------------------------------------
declare -g _KNIT_SCHED_KILL_WARNING_SEC
_KNIT_SCHED_KILL_WARNING_SEC="60"

# ------------------------------------------------------------------------------
# @var _KNIT_SCHED_POLL_INTERVAL
#
# Seconds between polls when a backend has to wait for a job by polling its
# scheduler (Slurm squeue, PBS qstat — neither offers a reliable blocking
# "wait for completion" primitive). Overridable, chiefly so tests can drive the
# poll loops quickly.
# ------------------------------------------------------------------------------
declare _KNIT_SCHED_POLL_INTERVAL
_KNIT_SCHED_POLL_INTERVAL="${_KNIT_SCHED_POLL_INTERVAL:-5}"

# ------------------------------------------------------------------------------
# @fn _knit_uuidv7()
#
# Generate a version-7 UUID (RFC 9562) and print it to stdout.
#
# A uuidv7 encodes a 48-bit big-endian Unix millisecond timestamp in its leading
# bits, so lexically sorting uuidv7 strings orders them by creation time. This is
# why job directories are named with one: they sort chronologically.
#
# Layout (hex digits, formatted 8-4-4-4-12):
#   - digits  1-12 : 48-bit millisecond timestamp
#   - digit  13    : version nibble, always "7"
#   - digits 14-16 : random
#   - digit  17    : variant nibble, one of 8, 9, a, b
#   - digits 18-32 : random
#
# Randomness comes from /dev/urandom when available, falling back to the bash
# ${RANDOM} generator; the timestamp prefix guarantees ordering and near
# uniqueness even in the fallback case. The millisecond clock falls back to
# whole-second precision when `date` lacks nanosecond (%N) support.
# ------------------------------------------------------------------------------
_knit_uuidv7() {
    local ms
    ms="$(date +%s%3N 2>/dev/null)"
    if [[ ! "${ms}" =~ ^[0-9]+$ ]]; then
        ms=$(( $(date +%s) * 1000 ))
    fi

    local ts_hex
    ts_hex="$(printf '%012x' "${ms}")"
    # Keep the low 48 bits (12 hex digits) in case of an unexpectedly wide value.
    ts_hex="${ts_hex: -12}"

    local rand=""
    # Test-only: when _KNIT_UUIDV7_MONOTONIC is set, place the sub-millisecond
    # part of the current time (nanoseconds within the millisecond) into the high
    # random bits instead of using /dev/urandom. uuidv7 sorts lexically and the
    # 48-bit millisecond already orders ids across milliseconds; the sub-ms field
    # orders ids generated within the same one, so "ORDER BY id" equals creation
    # order for tests that assert it. This is stateless (no counter), so it works
    # even though _knit_uuidv7 is always called in a command-substitution
    # subshell. Falls through to the random path when nanosecond time is
    # unavailable (e.g. a date(1) without %N); real runs always take that path.
    if [[ -n "${_KNIT_UUIDV7_MONOTONIC:-}" ]]; then
        local ns
        ns="$(date +%s%N 2>/dev/null)"
        if [[ "${ns}" =~ ^[0-9]{11,}$ ]]; then
            # Sub-ms nanoseconds (0..999999) in the first five hex (rand[0:5]),
            # the rest zero, so ids order by (millisecond, sub-ms).
            printf -v rand '%05x%027d' "$(( 10#${ns} % 1000000 ))" 0
        fi
    fi
    if [[ -z "${rand}" ]]; then
        rand="$(head -c 16 /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null \
            | tr -d ' \n')"
        while [[ "${#rand}" -lt 32 ]]; do
            rand+="$(printf '%04x' "$(( RANDOM ))")"
        done
    fi

    # Variant nibble: top two bits "10" -> one of 8, 9, a, b.
    local variant
    variant=$(( (16#${rand:3:1} & 0x3) | 0x8 ))

    printf '%s-%s-7%s-%x%s-%s\n' \
        "${ts_hex:0:8}" "${ts_hex:8:4}" "${rand:0:3}" \
        "${variant}" "${rand:4:3}" "${rand:7:12}"
}

# ------------------------------------------------------------------------------
# @fn _knit_timestamp_now()
#
# Return the current UTC date-time in SQLite's canonical form
# "YYYY-MM-DD HH:MM:SS.sss": a space separator, millisecond precision, no "Z"
# suffix, always UTC by convention.
#
# This form is used for the job lifecycle timestamp columns (prepared_at,
# submitted_at, started_at, ended_at). It is fixed-width and zero-padded, so it
# sorts lexically in time order and compares byte-by-byte on any SQLite version;
# datetime()/julianday()/strftime() also parse it for duration arithmetic. The
# trailing "Z" is dropped on purpose: SQLite accepts it only since 3.42.0, and
# bootstrap --use-system-sqlite can symlink an older login-node sqlite where
# julianday('… Z') returns NULL.
#
# The millisecond clock falls back to whole-second precision when `date` lacks
# nanosecond (%N) support, mirroring _knit_uuidv7.
#
# @param[out] __knit_ret Name of the variable to hold the timestamp string.
# ------------------------------------------------------------------------------
_knit_timestamp_now() {
    # Assign straight to the nameref with no intermediate local: a caller that
    # names its variable "now" (or any plain name) would otherwise be shadowed by
    # an internal "local now" here (the nameref-shadow-collision gotcha).
    local -n __knit_ret=$1
    __knit_ret="$(date -u +'%Y-%m-%d %H:%M:%S.%3N' 2>/dev/null)"
    # A date(1) without %N leaves the literal "%3N" (or an "N") in the string;
    # fall back to second precision with a ".000" millisecond field.
    if [[ ! "${__knit_ret}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}$ ]]; then
        __knit_ret="$(date -u +'%Y-%m-%d %H:%M:%S').000"
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_profile_field()
#
# Return a field from the bootstrapped experiment's machine profile, or the
# empty string when no profile is configured. The value comes from the profile
# JSON frozen at bootstrap (__profile_json__ metadata), read via
# knit_get_profile_field. The profile argument is retained as a gate so callers
# can request a field unconditionally.
#
# @param[out] __knit_ret Name of the variable to hold the field value.
# @param[in] profile Profile label (may be empty; empty means "no profile").
# @param[in] jq_path jq path expression, e.g. '.scheduler.default_queue'.
# ------------------------------------------------------------------------------
_knit_sched_profile_field() {
    local -n __knit_ret=$1
    local __profile="$2"
    local __jq_path="$3"
    __knit_ret=""
    if [[ -n "${__profile}" ]]; then
        __knit_ret="$(knit_get_profile_field "${__jq_path}")"
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_pick_queue()
#
# Select a queue automatically for the "--queue auto" strategy, choosing the
# first queue declared in the machine profile that would accept the job as the
# user specified it. Queues are read from the profile's .scheduler.queues object
# in declaration order (jq preserves object key order), and the first one that
# violates none of its declared constraints is returned by nameref.
#
# The constraints checked are the node count (min_nodes/max_nodes) and, only when
# the user gave a concrete walltime, the walltime bounds (min_walltime/
# max_walltime, compared in seconds). A "none" walltime (no wall-clock limit) does
# not filter on walltime, the same as an unspecified one. A constraint the profile
# omits — or a profile walltime that does not parse — is not an obstacle
# (permissive). The
# walltime argument is the raw user request, so this must run before walltime is
# defaulted (the default itself is queue-derived, which is why auto resolves the
# queue first).
#
# Outcomes:
#   - no queues declared in the profile -> empty selection, return 0 (the caller
#     then submits with no queue directive, i.e. the scheduler's own default);
#   - a queue accepts the job                -> that queue's name, return 0;
#   - queues are declared but none accept it -> knit_fatal with a per-queue
#     rejection diagnostic (this runs at build time, before any submission).
#
# @param[out] __knit_ret Name of the variable to hold the selected queue name.
# @param[in] nodes    Requested node count.
# @param[in] walltime Requested walltime (HH:MM:SS), "none" for no limit, or
#                     empty when unspecified. Only a concrete HH:MM:SS filters.
# ------------------------------------------------------------------------------
_knit_sched_pick_queue() {
    local -n __knit_ret=$1
    local nodes="$2"
    local walltime="$3"
    __knit_ret=""

    local json
    _knit_metadata_get json "__profile_json__"

    # One jq pass yields the queues as ordered rows, one per line, five fields
    #   name, min_nodes, max_nodes, min_walltime, max_walltime
    # joined by an ASCII Unit Separator (0x1f). A non-whitespace delimiter is
    # required: a tab IFS would collapse the empty fields an omitted bound produces
    # (tab is IFS-whitespace), shifting every field after the gap.
    local jq_prog
    jq_prog='(.scheduler.queues // {}) | to_entries[] | [ .key,'
    jq_prog+=' (.value.min_nodes // ""), (.value.max_nodes // ""),'
    jq_prog+=' (.value.min_walltime // ""), (.value.max_walltime // "") ]'
    jq_prog+=' | map(tostring) | join("\u001f")'
    local rows
    rows="$(printf '%s' "${json}" | knit_jq -r "${jq_prog}" 2>/dev/null)"

    # No queues declared: nothing to select from (D9). The caller submits with no
    # queue directive and lets the scheduler apply its own default.
    if [[ -z "${rows}" ]]; then
        return 0
    fi

    # The requested walltime in seconds, but only when the user asked for a
    # concrete one and it parses; otherwise walltime does not filter. An empty
    # request and the "none" sentinel (no wall-clock limit) are both unconstrained
    # here: "none" is never fed to the HH:MM:SS parser.
    local want_secs=""
    if [[ -n "${walltime}" && "${walltime}" != "none" ]]; then
        want_secs="$(_knit_walltime_to_seconds "${walltime}")" || want_secs=""
    fi

    local -a rejects=()
    local name min_nodes max_nodes min_wt max_wt lo hi
    while IFS=$'\x1f' read -r name min_nodes max_nodes min_wt max_wt; do
        [[ -z "${name}" ]] && continue

        # Node-count bounds.
        if [[ "${min_nodes}" =~ ^[0-9]+$ ]] && (( nodes < min_nodes )); then
            rejects+=("${name}"$'\t'"min_nodes=${min_nodes} (need ${nodes})")
            continue
        fi
        if [[ "${max_nodes}" =~ ^[0-9]+$ ]] && (( nodes > max_nodes )); then
            rejects+=("${name}"$'\t'"max_nodes=${max_nodes} (need ${nodes})")
            continue
        fi

        # Walltime bounds, only when the user specified a parseable walltime. An
        # unset or unparseable profile bound is skipped (permissive).
        if [[ -n "${want_secs}" ]]; then
            if lo="$(_knit_walltime_to_seconds "${min_wt}")" \
               && (( want_secs < lo )); then
                rejects+=("${name}"$'\t'"min_walltime=${min_wt} (need ${walltime})")
                continue
            fi
            if hi="$(_knit_walltime_to_seconds "${max_wt}")" \
               && (( want_secs > hi )); then
                rejects+=("${name}"$'\t'"max_walltime=${max_wt} (need ${walltime})")
                continue
            fi
        fi

        # First queue that violates nothing wins (first-fit, declaration order).
        __knit_ret="${name}"
        return 0
    done <<< "${rows}"

    # Queues are declared but none accept the job as specified (D8): fail with a
    # per-queue diagnostic before any scheduler command is issued.
    local msg="--queue auto found no queue that accepts this job (nodes=${nodes}"
    [[ -n "${walltime}" ]] && msg+=", walltime=${walltime}"
    msg+="):"
    local r qname reason
    for r in "${rejects[@]}"; do
        qname="${r%%$'\t'*}"
        reason="${r#*$'\t'}"
        msg+=$'\n'"  ${qname}: rejected: ${reason}"
    done
    msg+=$'\n'"hint: request fewer nodes / less walltime, or name a queue explicitly with --queue <name>."
    knit_fatal '%s' "${msg}"
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_resolve()
#
# Resolve the submission options for a job into a caller-provided associative
# array. For each option the value is resolved by precedence:
#
#   explicit CLI argument -> bootstrap metadata -> machine profile -> hard-coded
#
# The array is keyed by canonical option name (job-name, account, project,
# queue, nodes, cpus-per-node, walltime, gpus-per-node, wait) plus "extra-args"
# for the site-mandatory scheduler arguments captured at bootstrap,
# "walltime-defaulted" ("true"/"false") recording whether the walltime was
# chosen by knit rather than requested (so the submit path can warn), and
# "queue-as" (a space-separated list of Slurm directive names the queue value is
# emitted as, see the queue_as resolution below). The per-node
# core count (cpus-per-node) is derived rather than requested (knit allocates
# whole nodes). Job stdout/stderr are fixed to <job-dir>/.stdout and
# <job-dir>/.stderr by the backend, so they are not resolved here.
#
# @param[out] out_array Name of an associative array to populate (passed by name).
# @param[in] ...       The submission CLI arguments (everything before "--").
# ------------------------------------------------------------------------------
_knit_sched_resolve() {
    local -n resolved="$1"
    shift
    local -a cli=("$@")

    local profile
    _knit_metadata_get profile "__profile__"

    local v

    # Resolve the target backend first: the queue and walltime resolution below
    # branch on it. `prepare --backend pilot` forces the pilot target; "native" and
    # the empty default (a direct `submit` never sets --backend) detect the
    # platform backend. A pilot sub-job runs inside an allocation with no site queue
    # and no separate wall-clock cap, so it resolves without a queue default and
    # with an unbounded walltime.
    local backend
    backend="$(knit_get_parameter "backend" "${cli[@]}")" || backend=""
    [[ -z "${backend}" || "${backend}" == "native" ]] && _knit_sched_backend backend

    # Identity ------------------------------------------------------------------
    v="$(knit_get_parameter "job-name" "${cli[@]}")" || v=""
    [[ -z "${v}" ]] && v="${KNIT_SCRIPT_NAME}"
    resolved["job-name"]="${v}"

    v="$(knit_get_parameter "account" "${cli[@]}")" || v=""
    [[ -z "${v}" ]] && _knit_metadata_get v "__account__"
    resolved["account"]="${v}"

    v="$(knit_get_parameter "project" "${cli[@]}")" || v=""
    [[ -z "${v}" ]] && _knit_metadata_get v "__project__"
    resolved["project"]="${v}"

    # The pilot backend ignores the queue (it launches sub-jobs itself, emitting
    # no queue directive), so recording a site queue for it would be misinformation:
    # keep the queue empty unless the user named one explicitly.
    v="$(knit_get_parameter "queue" "${cli[@]}")" || v=""
    if [[ -z "${v}" && "${backend}" != "pilot" ]]; then
        _knit_metadata_get v "__default_queue__"
        [[ -z "${v}" ]] && _knit_sched_profile_field v "${profile}" '.scheduler.default_queue'
    fi
    resolved["queue"]="${v}"

    # Resources -----------------------------------------------------------------
    v="$(knit_get_parameter "nodes" "${cli[@]}")" || v=""
    [[ -z "${v}" ]] && v="1"
    resolved["nodes"]="${v}"

    # Per-node core count is derived, not requested: knit allocates whole nodes,
    # so this comes from the bootstrap-detected/profile value. It drives ncpus and
    # mpiprocs on PBS and --ntasks-per-node on Slurm. Empty when unknown (no
    # profile and no detection); the backend then omits the per-node CPU directive.
    _knit_metadata_get v "__node_ncpus__"
    [[ -z "${v}" ]] && _knit_sched_profile_field v "${profile}" '.hardware.cores_per_node'
    resolved["cpus-per-node"]="${v}"

    v="$(knit_get_parameter "gpus-per-node" "${cli[@]}")" || v=""
    [[ -z "${v}" ]] && v="0"
    resolved["gpus-per-node"]="${v}"

    # Automatic queue selection -------------------------------------------------
    # Resolve the "auto" strategy (an explicit --queue auto, or a site default of
    # "auto" arriving through the precedence above) to a concrete queue now,
    # before walltime is defaulted: the default walltime is derived from the
    # selected queue, so the queue must be chosen first. Selection uses only what
    # the user specified — the node count, and the walltime only when it was given
    # explicitly. The concrete name replaces "auto", so every downstream consumer
    # (directives, native-cmd, the recorded row) sees the real queue, never "auto".
    if [[ "${resolved["queue"]}" == "auto" ]]; then
        if [[ "${backend}" == "local" || "${backend}" == "none" \
              || "${backend}" == "pilot" ]]; then
            # These backends ignore the queue entirely (they emit no queue
            # directive), so there is nothing to select.
            resolved["queue"]=""
        else
            local user_walltime picked
            user_walltime="$(knit_get_parameter "walltime" "${cli[@]}")" \
                || user_walltime=""
            _knit_sched_pick_queue picked "${resolved["nodes"]}" "${user_walltime}"
            resolved["queue"]="${picked}"
        fi
    fi

    # Walltime is resolved queue-aware, and we record whether the value was
    # picked by knit rather than requested (walltime-defaulted). An explicit
    # "--walltime none" on a backend without a queue walltime cap (local, none,
    # pilot) is honored verbatim as "no wall-clock limit" and bypasses the chain
    # below. Otherwise the precedence is:
    #   1. --walltime CLI argument               (explicit; not defaulted)
    #   2. __default_walltime__ metadata          (explicit; the project-wide
    #      default the user set with `bootstrap --default-walltime`; not defaulted)
    #   3. the selected queue's default_walltime  (profile; defaulted)
    #   4. the selected queue's max_walltime      (profile; defaulted; a safety
    #      fallback for profiles that predate default_walltime — the value is
    #      still valid for the queue)
    #   5. one hour                                (defaulted)
    # Note: __default_walltime__ is queue-agnostic on purpose; when it is set the
    # user has chosen a single project default, so knit does not second-guess it
    # per queue. It is only populated when the bootstrap flag was given (knit no
    # longer auto-fills it from the default queue's cap).
    local defaulted="false"
    v="$(knit_get_parameter "walltime" "${cli[@]}")" || v=""
    # An explicit "--walltime none" asks for no wall-clock limit. Backends that run
    # jobs without a queue walltime cap (local, none, pilot) honor it as-is: record
    # the literal "none" and short-circuit the default chain so a project or queue
    # default cannot silently re-impose a limit. The request is explicit, so it is
    # never "defaulted". Batch backends always run under a queue walltime cap and
    # have no portable "unlimited" value to request, so "none" is rejected there
    # rather than silently clamped to the queue maximum (which would record "none"
    # for a job that is actually bounded).
    if [[ "${v}" == "none" ]]; then
        case "${backend}" in
            local | none | pilot) ;;
            *)
                knit_fatal "--walltime none is not supported on the \"%s\" scheduler; batch jobs run under a queue walltime cap. Pass --walltime HH:MM:SS." \
                    "${backend}"
                ;;
        esac
        v="none"
    else
        # A pilot sub-job runs for as long as the pilot allocation lasts; it has no
        # queue wall-clock cap of its own. With no explicit --walltime, record no
        # limit rather than guessing a site/profile default.
        if [[ -z "${v}" && "${backend}" == "pilot" ]]; then
            v="none"
        fi
        if [[ -z "${v}" ]]; then
            _knit_metadata_get v "__default_walltime__"
        fi
        if [[ -z "${v}" && -n "${resolved["queue"]}" ]]; then
            _knit_sched_profile_field v "${profile}" \
                ".scheduler.queues.\"${resolved["queue"]}\".default_walltime"
            defaulted="true"
        fi
        if [[ -z "${v}" && -n "${resolved["queue"]}" ]]; then
            _knit_sched_profile_field v "${profile}" \
                ".scheduler.queues.\"${resolved["queue"]}\".max_walltime"
            defaulted="true"
        fi
        if [[ -z "${v}" ]]; then
            v="01:00:00"
            defaulted="true"
        fi
    fi
    resolved["walltime"]="${v}"
    resolved["walltime-defaulted"]="${defaulted}"

    # Behaviour -----------------------------------------------------------------
    v="$(knit_get_parameter "wait" "${cli[@]}")" || v="false"
    resolved["wait"]="${v}"

    # Site-mandatory scheduler arguments captured at bootstrap ------------------
    _knit_metadata_get v "__default_scheduler_args__"
    [[ -z "${v}" ]] && _knit_sched_profile_field v "${profile}" \
        '(.scheduler.default_args // []) | join(" ")'
    resolved["extra-args"]="${v}"

    # Slurm queue directive flavour ---------------------------------------------
    # The abstract queue value is written to one or more Slurm directives named
    # here. A profile declares .scheduler.queue_as as a directive name or a list
    # of them; the jq below normalizes a scalar, a list, or an absent field to a
    # space-separated token string, defaulting to "partition" (today's behaviour).
    # Consumed only by the Slurm emitter; harmless for other backends.
    _knit_sched_profile_field v "${profile}" \
        '[(.scheduler.queue_as // "partition")] | flatten | join(" ")'
    [[ -z "${v}" ]] && v="partition"
    local flag
    # shellcheck disable=SC2086 # word-split the resolved token list intentionally
    for flag in ${v}; do
        case "${flag}" in
            partition|qos) ;;
            *) knit_fatal 'invalid scheduler.queue_as value "%s" in the machine profile; expected "partition" or "qos".' \
                "${flag}" ;;
        esac
    done
    resolved["queue-as"]="${v}"
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_directives()
#
# Dispatch to the configured backend's directive generator, printing the batch
# scheduler directive lines (e.g. "#SBATCH ..." / "#PBS ...") for the resolved
# options. The local and none backends print nothing.
#
# @param[in] backend  Scheduler backend name ("local", "none", "slurm", "pbs", "flux").
# @param[in] arr_name Name of the resolved-options associative array.
# @param[in] jobdir   Job directory (used by backends for --output/--error paths).
# ------------------------------------------------------------------------------
_knit_sched_directives() {
    local backend="$1"
    local arr_name="$2"
    local jobdir="$3"
    case "${backend}" in
        local) _knit_sched_local_directives "${arr_name}" "${jobdir}" ;;
        none)  _knit_sched_none_directives "${arr_name}" "${jobdir}" ;;
        pilot) _knit_sched_pilot_directives "${arr_name}" "${jobdir}" ;;
        slurm) _knit_sched_slurm_directives "${arr_name}" "${jobdir}" ;;
        pbs)   _knit_sched_pbs_directives "${arr_name}" "${jobdir}" ;;
        flux)  _knit_sched_flux_directives "${arr_name}" "${jobdir}" ;;
        *) knit_fatal "Scheduler backend not implemented: ${backend}" ;;
    esac
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_submit_cmdline()
#
# Dispatch to the configured backend's submission-command builder, which fills a
# caller-provided array (passed by name) with the argv the backend runs to submit
# the batch script (e.g. "sbatch <script>", "qsub <script>", "bash <script>").
# This is built separately from _knit_sched_submit so the resolved submission
# command can be recorded in the jobs table and logged before it is issued.
#
# @param[in] backend   Scheduler backend name ("local", "none", "slurm", "pbs", "flux").
# @param[in] arr_name  Name of the resolved-options associative array.
# @param[in] script    Path to the batch script to submit.
# @param[in] argv_name Name of the array to fill with the submission argv.
# ------------------------------------------------------------------------------
_knit_sched_submit_cmdline() {
    local backend="$1"
    local arr_name="$2"
    local script="$3"
    local argv_name="$4"
    case "${backend}" in
        local) _knit_sched_local_submit_cmdline "${argv_name}" "${arr_name}" "${script}" ;;
        none)  _knit_sched_none_submit_cmdline "${argv_name}" "${arr_name}" "${script}" ;;
        pilot) _knit_sched_pilot_submit_cmdline "${argv_name}" "${arr_name}" "${script}" ;;
        slurm) _knit_sched_slurm_submit_cmdline "${argv_name}" "${arr_name}" "${script}" ;;
        pbs)   _knit_sched_pbs_submit_cmdline "${argv_name}" "${arr_name}" "${script}" ;;
        flux)  _knit_sched_flux_submit_cmdline "${argv_name}" "${arr_name}" "${script}" ;;
        *) knit_fatal "Scheduler backend not implemented: ${backend}" ;;
    esac
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_submit()
#
# Dispatch to the configured backend's submission function, which submits the
# already-written batch script and prints the resulting scheduler job id (or, for
# the local/none backend, the process id) to stdout.
#
# @param[in] backend  Scheduler backend name ("local", "none", "slurm", "pbs", "flux").
# @param[in] arr_name Name of the resolved-options associative array.
# @param[in] script   Path to the batch script to submit.
# @param[in] jobdir   Job directory (holds .stdout/.stderr for local/none backends).
# ------------------------------------------------------------------------------
_knit_sched_submit() {
    local backend="$1"
    local arr_name="$2"
    local script="$3"
    local jobdir="$4"
    case "${backend}" in
        local) _knit_sched_local_submit "${arr_name}" "${script}" "${jobdir}" ;;
        none)  _knit_sched_none_submit "${arr_name}" "${script}" "${jobdir}" ;;
        pilot) _knit_sched_pilot_submit "${arr_name}" "${script}" "${jobdir}" ;;
        slurm) _knit_sched_slurm_submit "${arr_name}" "${script}" "${jobdir}" ;;
        pbs)   _knit_sched_pbs_submit "${arr_name}" "${script}" "${jobdir}" ;;
        flux)  _knit_sched_flux_submit "${arr_name}" "${script}" "${jobdir}" ;;
        *) knit_fatal "Scheduler backend not implemented: ${backend}" ;;
    esac
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_cancel()
#
# Dispatch to the configured backend's cancel function, which asks the scheduler
# to terminate a running job. Each backend uses its native primitive (local:
# kill, slurm: scancel, pbs: qdel). Cancelling a job that is already gone is not
# an error. Knit's terminal state (killed) is recorded by the caller.
#
# @param[in] backend Scheduler backend name ("local", "none", "slurm", "pbs", "flux").
# @param[in] jobid   Backend job id (scheduler id, or a PID for local/none backends).
# ------------------------------------------------------------------------------
_knit_sched_cancel() {
    local backend="$1"
    local jobid="$2"
    case "${backend}" in
        local) _knit_sched_local_cancel "${jobid}" ;;
        none)  _knit_sched_none_cancel "${jobid}" ;;
        pilot) _knit_sched_pilot_cancel "${jobid}" ;;
        slurm) _knit_sched_slurm_cancel "${jobid}" ;;
        pbs)   _knit_sched_pbs_cancel "${jobid}" ;;
        flux)  _knit_sched_flux_cancel "${jobid}" ;;
        *) knit_fatal "Scheduler backend not implemented: ${backend}" ;;
    esac
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_real_backend()
#
# Resolve the machine's real scheduler backend, ignoring any active pilot:
# bootstrap metadata (__scheduler__), else live detection. Detection's
# "<unknown>" (no batch scheduler present) means the workstation case and maps to
# the local background-process backend. An explicit "none" in metadata is a real,
# deliberate backend (a user-owned cluster driven without a scheduler) and flows
# through untouched. Returns one of "local", "none", "slurm", "pbs", "flux".
#
# @param[out] __knit_ret Name of the variable to hold the resolved backend name.
# ------------------------------------------------------------------------------
_knit_sched_real_backend() {
    local -n __knit_ret=$1
    local __backend
    _knit_metadata_get __backend "__scheduler__"
    [[ -z "${__backend}" ]] && __backend="$(_knit_detect_job_manager)"
    [[ "${__backend}" == "<unknown>" ]] && __backend="local"
    __knit_ret="${__backend}"
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_backend()
#
# Resolve which scheduler backend a submission targets. Inside a pilot job
# (KNIT_PILOT set) the backend is "pilot": `knit submit` is retargeted to the
# in-allocation knit-pilotd daemon rather than the machine scheduler. Otherwise
# it is the machine's real backend (see _knit_sched_real_backend). Returns one of
# "pilot", "local", "none", "slurm", "pbs", "flux".
#
# @param[out] __knit_ret Name of the variable to hold the resolved backend name.
# ------------------------------------------------------------------------------
_knit_sched_backend() {
    local -n __knit_ret=$1
    if [[ -n "${KNIT_PILOT:-}" ]]; then
        __knit_ret="pilot"
        return 0
    fi
    local tmp
    _knit_sched_real_backend tmp
    __knit_ret="${tmp}"
}

# ------------------------------------------------------------------------------
# @fn _knit_jobid_read()
#
# Read a job's recorded launcher id from <jobdir>/.job.id and resolve both the
# scheduler backend that minted it and the backend-specific id. The file is
# written tagged as "<backend>:<payload>" (see _knit_job_submit), so the backend
# travels with the id and every reader routes by the id's true namespace rather
# than the ambient backend of wherever the command runs. For a pilot sub-job the
# payload is itself "<parent-uuid>:<sub-job-id>"; this returns it whole and the
# pilot layer splits it.
#
# A file with no recognised "<backend>:" prefix is a legacy raw id (written
# before tagging): the whole content is the id and the backend falls back to the
# ambient _knit_sched_backend, preserving the old behaviour. The prefix counts as
# a tag only when it names a known backend, so a legacy id that happens to carry
# a colon is not misparsed.
#
# The caller is responsible for checking that <jobdir>/.job.id exists; this does
# not.
#
# @param[out] __knit_ret1 Name of the variable to hold the backend name.
# @param[out] __knit_ret2 Name of the variable to hold the backend-specific id.
# @param[in]  jobdir      Job directory holding the .job.id file.
# ------------------------------------------------------------------------------
_knit_jobid_read() {
    local -n __knit_ret1=$1
    local -n __knit_ret2=$2
    local jobdir="$3"
    local content prefix
    IFS= read -r content < "${jobdir}/.job.id"
    prefix="${content%%:*}"
    case "${prefix}" in
        local|none|pilot|slurm|pbs|flux)
            if [[ "${content}" == *:* ]]; then
                __knit_ret1="${prefix}"
                __knit_ret2="${content#*:}"
                return 0
            fi
            ;;
    esac
    # Legacy untagged id: resolve the backend from the ambient environment.
    local __knit_backend
    _knit_sched_backend __knit_backend
    __knit_ret1="${__knit_backend}"
    __knit_ret2="${content}"
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_wait()
#
# Dispatch to the configured backend's blocking wait, which returns once the
# scheduler no longer considers the job active. Each backend blocks using the
# native mechanism its scheduler actually provides (see the per-backend
# functions); knit's own terminal state (completed/killed) is read from the jobs
# table afterwards, so this only has to unblock when the job stops running.
#
# @param[in] backend Scheduler backend name ("local", "none", "slurm", "pbs", "flux").
# @param[in] jobid   Backend job id (scheduler id, or a PID for local/none backends).
# ------------------------------------------------------------------------------
_knit_sched_wait() {
    local backend="$1"
    local jobid="$2"
    case "${backend}" in
        local) _knit_sched_local_wait "${jobid}" ;;
        none)  _knit_sched_none_wait "${jobid}" ;;
        pilot) _knit_sched_pilot_wait "${jobid}" ;;
        slurm) _knit_sched_slurm_wait "${jobid}" ;;
        pbs)   _knit_sched_pbs_wait "${jobid}" ;;
        flux)  _knit_sched_flux_wait "${jobid}" ;;
        *) knit_fatal "Scheduler backend not implemented: ${backend}" ;;
    esac
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_status()
#
# Dispatch to the configured backend's status query, which asks the scheduler
# for the true current state of a submitted job and returns a normalized verdict.
# Used by job reconcile to correct job rows that are stuck at
# running/submitting/submitted because a hard SIGKILL prevented the compute-side
# kill trap from recording the terminal state, or the scheduler flushed a queued
# job without running it (see src/job_cli.sh _knit_job_reconcile_apply).
#
# The verdict is one of: running (job is still active), completed (job exited
# cleanly), killed (job was terminated by a signal or timeout, or the scheduler
# has no record of it), failed (job exited with a non-signal non-zero exit code).
# Callers treat "unknown" as "killed" per the agreed policy; backends that cannot
# determine the outcome return "unknown" directly.
#
# @param[out] __knit_ret Name of the variable to hold the verdict string.
# @param[in]  backend    Scheduler backend name ("local", "none", "slurm", "pbs", "flux").
# @param[in]  jobid      Backend job id (scheduler id, or a PID for local/none backends).
# ------------------------------------------------------------------------------
_knit_sched_status() {
    local -n __knit_ret=$1; shift
    local backend="$1"
    local jobid="$2"
    local tmp
    case "${backend}" in
        local) _knit_sched_local_status tmp "${jobid}" ;;
        none)  _knit_sched_none_status  tmp "${jobid}" ;;
        pilot) _knit_sched_pilot_status tmp "${jobid}" ;;
        slurm) _knit_sched_slurm_status tmp "${jobid}" ;;
        pbs)   _knit_sched_pbs_status   tmp "${jobid}" ;;
        flux)  _knit_sched_flux_status  tmp "${jobid}" ;;
        *) knit_fatal "Scheduler backend not implemented: ${backend}" ;;
    esac
    __knit_ret="${tmp}"
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_hostfile()
#
# Print, one per line, the raw host entries a job is running on, as the current
# backend's scheduler reports them. Unlike the other dispatchers this resolves
# the backend itself (via _knit_sched_backend): it is meant to be called at
# runtime from inside a job body, where no backend has been resolved by a caller.
#
# The output is the "raw" host list: hostnames may be repeated (once per slot,
# e.g. PBS's $PBS_NODEFILE) or carry trailing ":N" info. Callers that want a
# deduplicated, cleaned list post-process it (see knit_job_hostnames).
# ------------------------------------------------------------------------------
_knit_sched_hostfile() {
    # A pilot sub-job is fork/exec'd by the daemon with its assigned node subset
    # in KNIT_PILOT_HOSTFILE (and no pilot environment of its own), so read that
    # directly: placement stays within the sub-job's subset. Otherwise host
    # listing is always about the machine's real allocation — even inside a pilot
    # job body, whose own knit_job_hostnames reports its full allocation — so
    # resolve the real backend rather than "pilot".
    if [[ -n "${KNIT_PILOT_HOSTFILE:-}" ]]; then
        _knit_sched_pilot_hostfile
        return
    fi
    local backend
    _knit_sched_real_backend backend
    case "${backend}" in
        local) _knit_sched_local_hostfile ;;
        none)  _knit_sched_none_hostfile ;;
        slurm) _knit_sched_slurm_hostfile ;;
        pbs)   _knit_sched_pbs_hostfile ;;
        flux)  _knit_sched_flux_hostfile ;;
        *) knit_fatal "Scheduler backend not implemented: ${backend}" ;;
    esac
}

# ------------------------------------------------------------------------------
# @fn _knit_sched_write_jobscript()
#
# Write the batch script that a scheduler runs on the compute node. The script
# carries the backend's directives, exports the job/setup prefixes, cd's into the
# job directory, and re-enters the experiment script to run the job body via
# `exp.sh submit <job-name> <args>`. Arguments are %q-quoted so they survive the
# round-trip through the batch script unchanged.
#
# @param[in] script_path Path of the batch script to create.
# @param[in] backend     Scheduler backend name.
# @param[in] arr_name    Name of the resolved-options associative array.
# @param[in] setup_path  Setup directory (exported as KNIT_SETUP_PREFIX; empty for
#                    a setup-less job, in which case KNIT_SETUP_PREFIX is not
#                    exported).
# @param[in] jobdir      Job directory (exported as KNIT_JOB_PREFIX; the cd target).
# @param[in] source_id   Submitting invocation's row id (exported as KNIT_SOURCE_ID
#                    so the compute-side job body records a call edge back to the
#                    submitter; empty to omit the export).
# @param[in] source_command Submitting invocation's command name (exported as
#                    KNIT_SOURCE_COMMAND; emitted only when source_id is set).
# @param[in] job_name    Registered job name to run.
# @param[in] ...         Arguments to pass to the job.
# ------------------------------------------------------------------------------
_knit_sched_write_jobscript() {
    local script_path="$1"
    local backend="$2"
    local arr_name="$3"
    local setup_path="$4"
    local jobdir="$5"
    local source_id="$6"
    local source_command="$7"
    local job_name="$8"
    shift 8
    local -a job_args=("$@")

    {
        printf '#!/bin/bash\n'
        _knit_sched_directives "${backend}" "${arr_name}" "${jobdir}"
        printf 'export KNIT_JOB_PREFIX=%q\n' "${jobdir}"
        # Carry the submitter's provenance context across the scheduler boundary.
        # The compute-side job body has no in-process caller, so it reads these
        # exports to record a `call` edge submit -> submit:<name>. They survive
        # the exec below because they are exported.
        if [[ -n "${source_id}" ]]; then
            printf 'export KNIT_SOURCE_ID=%q\n' "${source_id}"
            printf 'export KNIT_SOURCE_COMMAND=%q\n' "${source_command}"
        fi
        # Setup-less jobs (no knit_with_setup) carry no setup directory.
        if [[ -n "${setup_path}" ]]; then
            printf 'export KNIT_SETUP_PREFIX=%q\n' "${setup_path}"
            # Source the setup environment once, here, before re-entering the
            # experiment. This is the sole activation of the setup for a job: the
            # job's before-callback deliberately does not source it again (a second
            # source would double composable env_append/env_prepend entries). It
            # must happen here rather than in the before-callback because optional
            # parameter defaults written as ENV[...] are resolved during argument
            # expansion, which runs before any before-callback, so the setup's
            # exported variables must already be present in this shell. They survive
            # the exec below because they are exported.
            printf 'source %q\n' "${setup_path}/.activate.sh"
        fi
        # Pass the experiment's .knit down: the jump below moves the compute-side
        # cwd away from the experiment root, so it can no longer be derived.
        printf 'export _KNIT_PREFIX=%q\n' "${_KNIT_PREFIX}"
        # Carry the as-invoked experiment directory across the scheduler boundary
        # (the scheduler does not inherit the login environment). The job re-execs
        # the experiment by its RESOLVED path, so the re-entered script's own $0
        # is the symlink target and can no longer derive this directory; the
        # export lets global.sh keep the original value, which a nested `knit run`
        # launch then cd's into so its MPI workers find knit.sh too.
        printf 'export KNIT_SCRIPT_DIR=%q\n' "${KNIT_SCRIPT_DIR}"
        # Re-enter from the directory the experiment was invoked from (where
        # knit.sh sits beside it) so a bare `source knit.sh` resolves, then have
        # the framework jump to the job directory once sourcing completes (see
        # _KNIT_JUMP_TO_DIR). KNIT_SCRIPT_DIR is the as-invoked directory, not
        # `dirname KNIT_SCRIPT_PATH`, so a symlinked exp.sh still finds knit.sh.
        printf 'cd %q\n' "${KNIT_SCRIPT_DIR}"
        printf 'export _KNIT_JUMP_TO_DIR=%q\n' "${jobdir}"
        printf 'exec %q submit %q' "${KNIT_SCRIPT_PATH}" "${job_name}"
        local arg
        for arg in "${job_args[@]}"; do
            printf ' %q' "${arg}"
        done
        printf '\n'
    } > "${script_path}"
}
