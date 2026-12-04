#!/bin/bash

## @file remove.sh

# ------------------------------------------------------------------------------
# The `remove` command group erases recorded entities (a setup, a resource, a
# job, a run, an app invocation, a plain command invocation, an artifact, or a
# recorded claim evaluation) together with their provenance edges and,
# transitively, everything downstream of them. A claim evaluation is a special
# case: a claim is out of the campaign graph (it carries no call/produced edges),
# so erasing one is a plain row delete with no downstream closure. It reads and
# writes the experiment database, so every subcommand is a
# post-bootstrap builtin: it is NOT marked knit_usable_before_bootstrap (the
# central runtime guard refuses it until the experiment is bootstrapped, which is
# also what makes the --when selector constraints legal), it declares no table
# with knit_with_table (remove must never record a row it is meant to be
# deleting), and it runs knit_without_provenance so it emits no `call` edge of
# its own.
#
# This file currently provides the command surface, selection resolution, both
# closure modes, and the erase-set mapping: registration, the shared selector/flag
# declarations, the resolvers that turn a selector into the set of starting row
# ids, the fixed-point downward closure over the provenance graph, the
# callee/artifact refusal check that rejects erasing a callee (or artifact) whose
# caller (or producer) is kept, the whole-lineage closure that --from-root selects
# (the connected component over call/produced edges, traversed both directions,
# with no refusal check), the mapping that resolves every erase-set id to its
# (table, kind) and reads each artifact's on-disk path and type before the row is
# gone, the collector that finds the plain (non-artifact) file/directory outputs
# remove leaves on disk, the non-terminal-job refusal that rejects erasing a job
# that has not finished, the report builder and printer that render the itemized
# plan (the data rows, the provenance edges, the on-disk directories and artifact
# entries to remove, and what is left on disk), and bodies that validate the
# exactly-one-selector contract, resolve the selection, compute whichever closure
# the flags request, run the refusal check in the default mode, map the erase set,
# refuse a non-terminal job, and either print the report and stop under --dry-run,
# print the report and delete the rows and files under --yes, or print the
# resulting erase set. The deletion transaction removes, in one atomic
# BEGIN...COMMIT, every provenance edge touching the erase set and then the data
# rows table by table. After a successful commit the filesystem phase removes, best
# effort, each erased job/setup/resource instance directory (setups and resources
# only when their on-disk marker still names the erased row) and -- unless
# --keep-artifacts -- each artifact entry under the artifact root, and then reports
# the files it deliberately left on disk (a command's plain outputs, and kept
# artifact entries) and exits non-zero listing anything a removal could not clear.
# --keep-files is stronger: it erases only the database rows and edges and makes no
# filesystem changes at all (every directory, artifact, and output stays on disk).
# Unless
# --yes or --dry-run is given the report is printed and the user is prompted before
# anything is deleted (a non-interactive stdin without --yes is a fatal refusal), so
# a removal never happens without either explicit confirmation or --yes.
# ------------------------------------------------------------------------------

# ------------------------------------------------------------------------------
# @fn _knit_remove_declare_selectors()
#
# Declare a remove subcommand's selector parameters, each as an optional string
# with a --when constraint that enforces mutual exclusion: a selector applies
# only when every other selector of the same subcommand is empty, so providing
# two at once is fatal. This makes the exactly-one contract's exclusion half
# declarative; the presence half (rejecting zero selectors) is a body check
# (_knit_remove_require_one_selector). Call it between knit_register and
# knit_done, so the knit_with_optional calls attach to the command being
# registered.
#
# @param[in] kind The entity kind, used in the parameter descriptions.
# @param[in] ... The selector names to declare (a subset of id, name, type,
#        group, path).
# ------------------------------------------------------------------------------
_knit_remove_declare_selectors() {
    local kind="$1"; shift
    local -a selectors=("$@")
    local sel other clause desc
    for sel in "${selectors[@]}"; do
        clause=""
        for other in "${selectors[@]}"; do
            [[ "${other}" == "${sel}" ]] && continue
            [[ -n "${clause}" ]] && clause+=" and "
            clause+=".${other} == \"\""
        done
        case "${sel}" in
            id)    desc="Erase the ${kind} with this row id." ;;
            name)  desc="Erase the ${kind} with this instance name." ;;
            type)
                if [[ "${kind}" == "run" ]]; then
                    desc="Erase every run that launched this app."
                elif [[ "${kind}" == "claim" ]]; then
                    desc="Erase every recorded evaluation of this claim."
                else
                    desc="Erase every ${kind} of this type."
                fi
                ;;
            group) desc="Erase every job in this group." ;;
            path)  desc="Erase the artifact at this artifacts-relative path." ;;
            *)     desc="Erase the ${kind} selected by --${sel}." ;;
        esac
        knit_with_optional "${sel}:string" "" "${desc}" --when "${clause}"
    done
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_declare_flags()
#
# Declare the flags shared by every remove subcommand. Call it between
# knit_register and knit_done.
# ------------------------------------------------------------------------------
_knit_remove_declare_flags() {
    knit_with_flag "yes" \
        "Proceed without the confirmation prompt (the report is still printed)."
    knit_with_flag "dry-run" \
        "Print what would be erased and exit without prompting or deleting."
    knit_with_flag "keep-artifacts" \
        "Erase the database rows and edges and remove job/setup/resource directories, but leave recorded artifact entries on disk."
    knit_with_flag "keep-files" \
        "Erase the database rows and edges only; make no filesystem changes (keep every directory, artifact, and output on disk)."
    knit_with_flag "from-root" \
        "Widen the erase set to the whole call/produced lineage of the selection."
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_declare_failed_flag()
#
# Declare the --failed filter flag. It is separate from _knit_remove_declare_flags
# because it is offered only by the kinds that carry an exit status (setup,
# resource, job, run, command) and NOT by "remove artifact" (an artifact is
# produced, not invoked, so it has no exit status). Call it between knit_register
# and knit_done.
# ------------------------------------------------------------------------------
_knit_remove_declare_failed_flag() {
    knit_with_flag "failed" \
        "Restrict the removal to failed invocations (a non-zero recorded exit status); combine with a selector to narrow, or use alone to select every failed one. Add --from-root to also erase the jobs that contain them."
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_require_one_selector()
#
# Enforce the presence half of the exactly-one-selector contract: at least one
# of the named selectors must be provided. On a subcommand that offers the
# --failed filter, --failed also satisfies presence on its own (it selects every
# failed row of the kind), so the all-empty case is refused only when --failed is
# absent too. The mutual-exclusion half (at most one selector) is enforced
# declaratively by the --when constraints the selectors carry, and --failed is
# orthogonal to it (a plain flag with no --when), so a selector together with
# --failed is allowed. The selector names are given as leading arguments up to a
# literal "--", after which come the command invocation arguments.
#
# @param[in] ... The selector names, then "--", then the invocation arguments.
# @return Fatal if neither a selector nor --failed was provided; otherwise 0.
# ------------------------------------------------------------------------------
_knit_remove_require_one_selector() {
    local -a selectors=()
    while [[ $# -gt 0 && "$1" != "--" ]]; do
        selectors+=("$1"); shift
    done
    shift  # drop the "--"
    local sel value count=0
    for sel in "${selectors[@]}"; do
        value="$(knit_get_parameter "${sel}" "$@")" || value=""
        [[ -n "${value}" ]] && count=$((count + 1))
    done
    (( count > 0 )) && return 0
    # No selector. If this subcommand offers --failed (knit_get_parameter succeeds
    # only when the flag is declared, and flags are always materialized to
    # --flag true|false) and it was set, that satisfies presence.
    local failed
    if failed="$(knit_get_parameter "failed" "$@")"; then
        [[ "${failed}" == "true" ]] && return 0
        knit_fatal "remove: name a selector (one of: ${selectors[*]/#/--}) or --failed."
    fi
    knit_fatal "remove: exactly one selector is required (one of: ${selectors[*]/#/--})."
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_table_kind()
#
# Resolve a table name to the remove entity kind of the rows it holds, returned
# through a caller-named variable. The framework tables map directly (jobs -> job,
# runs -> run, artifacts -> artifact); any other table maps through its owning
# command's _KNIT_CMD_<cmd>_type marker (setup / resource / app, or command for a
# plain command). A wrapper table is reported as "command" because remove:command
# covers wrappers. An unregistered table (no owning command) yields the empty
# string.
#
# @param[out] __knit_ret Name of the variable to hold the kind (empty if unknown).
# @param[in] table The table name to classify.
# ------------------------------------------------------------------------------
_knit_remove_table_kind() {
    local -n __knit_ret=$1; shift
    local table="$1"
    case "${table}" in
        "${_KNIT_JOBS_TABLE}")      __knit_ret="job";      return 0 ;;
        "${_KNIT_RUNS_TABLE}")      __knit_ret="run";      return 0 ;;
        "${_KNIT_ARTIFACTS_TABLE}") __knit_ret="artifact"; return 0 ;;
    esac
    if [[ ! -v _KNIT_DB_REGISTERED_TABLES["${table}"] ]]; then
        __knit_ret=""
        return 0
    fi
    local owner mangled type_var kind
    owner="${_KNIT_DB_REGISTERED_TABLES["${table}"]}"
    _knit_command_mangle mangled "${owner}"
    type_var="_KNIT_CMD_${mangled}_type"
    kind="${!type_var:-command}"
    [[ "${kind}" == "wrapper" ]] && kind="command"
    __knit_ret="${kind}"
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_id_table()
#
# Find which table a row id lives in, returned through a caller-named variable, by
# probing every registered table for the id. Row ids are globally unique across
# tables, so the first hit is authoritative. A table that was registered but never
# created is probed harmlessly (the error is silenced). The empty string means the
# id was not found in any table.
#
# @param[out] __knit_ret Name of the variable to hold the table name (empty if none).
# @param[in] id The row id to locate.
# ------------------------------------------------------------------------------
_knit_remove_id_table() {
    local -n __knit_ret=$1; shift
    local id="$1"
    __knit_ret=""
    local id_esc; _knit_sql_escape id_esc "${id}"
    # __-prefixed against a nameref-shadow collision: a caller passes its own
    # "table" temp as the output nameref, so the loop variable must not be "table".
    local __table ident hit
    for __table in "${!_KNIT_DB_REGISTERED_TABLES[@]}"; do
        _knit_db_sql_ident ident "${__table}"
        hit="$(_knit_sqlite3 \
            "SELECT 1 FROM ${ident} WHERE id='${id_esc}' LIMIT 1;" 2>/dev/null)" \
            || hit=""
        if [[ -n "${hit}" ]]; then
            __knit_ret="${__table}"
            return 0
        fi
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_append_ids()
#
# Run a read-only SELECT and append each non-empty result line to a caller-named
# array. Errors (e.g. a table that was registered but never created) are silenced
# and simply yield no rows, so a probe against a not-yet-materialized table is a
# no-op rather than a failure. The array is appended to, never reset, so several
# calls can accumulate matches (used when a selector spans more than one table).
#
# @param[out] __knit_ret Name of the array to append the selected ids to.
# @param[in] sql The SELECT statement to run.
# ------------------------------------------------------------------------------
_knit_remove_append_ids() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local sql="$1"
    local line
    while IFS= read -r line; do
        [[ -n "${line}" ]] && __knit_ret+=("${line}")
    done < <(_knit_sqlite3 "${sql}" 2>/dev/null)
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_tables_of_kind()
#
# Fill a caller-named array with every table that holds rows of a given entity
# kind. The framework kinds resolve to a single table each (job -> jobs, run ->
# runs, artifact -> artifacts); the other kinds (setup, resource, app, command)
# are gathered from the live table registry, skipping the framework tables (which
# carry their own kinds) and keeping only those whose owning command's kind
# matches. This is what lets a setup/resource --name scan every table of that
# kind.
#
# @param[out] __knit_ret Name of the array to fill with table names.
# @param[in] kind The entity kind to gather tables for.
# ------------------------------------------------------------------------------
_knit_remove_tables_of_kind() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local kind="$1"
    __knit_ret=()
    case "${kind}" in
        job)      __knit_ret=("${_KNIT_JOBS_TABLE}");      return 0 ;;
        run)      __knit_ret=("${_KNIT_RUNS_TABLE}");      return 0 ;;
        artifact) __knit_ret=("${_KNIT_ARTIFACTS_TABLE}"); return 0 ;;
    esac
    # __-prefixed: passed straight down as another function's output nameref.
    local -a __knit_scan_tables=()
    _knit_remove_registry_tables_of_kind __knit_scan_tables "${kind}"
    __knit_ret=("${__knit_scan_tables[@]}")
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_registry_tables_of_kind()
#
# Fill a caller-named array with every NON-framework table in the live registry
# whose owning command's kind matches. This is the registry-scan half of
# _knit_remove_tables_of_kind (which short-circuits the framework kinds to their
# single table); it is exposed on its own so the --failed path can enumerate the
# per-body tables that carry the exit status: the per-job body tables (kind "job",
# the jobs framework table excluded) and the per-app body tables (kind "app").
#
# @param[out] __knit_ret Name of the array to fill with table names.
# @param[in] kind The owning-command kind to match.
# ------------------------------------------------------------------------------
_knit_remove_registry_tables_of_kind() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local kind="$1"
    __knit_ret=()
    local table tk
    for table in "${!_KNIT_DB_REGISTERED_TABLES[@]}"; do
        case "${table}" in
            "${_KNIT_JOBS_TABLE}"|"${_KNIT_RUNS_TABLE}"|"${_KNIT_ARTIFACTS_TABLE}")
                continue ;;
        esac
        _knit_remove_table_kind tk "${table}"
        [[ "${tk}" == "${kind}" ]] && __knit_ret+=("${table}")
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_resolve_by_id()
#
# Resolve a --id selector to a one-element starting id set, verifying the id
# exists and belongs to the expected kind. A missing id is fatal; an id that
# exists but in a table of a different kind is fatal with a hint to use the right
# subcommand (e.g. remove:setup --id given a job id).
#
# A run is one unit: its launch row (kind "run") and the app row it called (kind
# "app") are both valid targets of "remove run --id", mirroring how a job's
# submission and body rows are both kind "job". So an app id is accepted for the
# run kind. The "app" kind has no subcommand of its own (it is erased through
# "remove run"), so a wrong-kind hint that would otherwise name "remove app" names
# "remove run" instead.
#
# @param[out] __knit_ret Name of the array to fill with the starting id.
# @param[in] kind The expected entity kind.
# @param[in] id The row id to resolve.
# ------------------------------------------------------------------------------
_knit_remove_resolve_by_id() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local kind="$1" id="$2"
    __knit_ret=()
    local table
    _knit_remove_id_table table "${id}"
    if [[ -z "${table}" ]]; then
        knit_fatal "remove ${kind}: no row with id \"${id}\"."
    fi
    local found_kind
    _knit_remove_table_kind found_kind "${table}"
    if [[ "${found_kind}" == "${kind}" ]] \
        || { [[ "${kind}" == "run" ]] && [[ "${found_kind}" == "app" ]]; }; then
        __knit_ret=("${id}")
        return 0
    fi
    local suggest="${found_kind}"
    [[ "${suggest}" == "app" ]] && suggest="run"
    knit_fatal "remove ${kind}: id \"${id}\" is a ${found_kind}, not a ${kind}; use \"remove ${suggest} --id ${id}\"."
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_resolve_by_name()
#
# Resolve a --name selector (the instance name given at creation) to a starting
# id set. For setup/resource the name is scanned across every table of that kind
# via the "name" column, so it resolves from the database even after the instance
# directory is gone. For a job the name is the "jobs.name" alias. Only the kinds
# with a genuine instance name use --name; run and command have no instance name
# and select by --type instead (the launched app / the command's own table),
# resolved in _knit_remove_resolve_by_type. No match is fatal.
#
# @param[out] __knit_ret Name of the array to fill with the starting ids.
# @param[in] kind The entity kind.
# @param[in] name The instance/command name to resolve.
# ------------------------------------------------------------------------------
_knit_remove_resolve_by_name() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local kind="$1" name="$2"
    __knit_ret=()
    local name_esc; _knit_sql_escape name_esc "${name}"
    local -a out=()
    case "${kind}" in
        setup|resource)
            local -a tables=()
            _knit_remove_tables_of_kind tables "${kind}"
            local t ident
            for t in "${tables[@]}"; do
                _knit_db_sql_ident ident "${t}"
                _knit_remove_append_ids out \
                    "SELECT id FROM ${ident} WHERE name='${name_esc}';"
            done
            ;;
        job)
            _knit_remove_append_ids out \
                "SELECT id FROM ${_KNIT_JOBS_TABLE} WHERE name='${name_esc}';"
            ;;
    esac
    if (( ${#out[@]} == 0 )); then
        knit_fatal "remove ${kind}: no ${kind} named \"${name}\"."
    fi
    __knit_ret=("${out[@]}")
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_resolve_by_type()
#
# Resolve a --type selector (every instance of a type) to a starting id set. For
# setup/resource the type is the per-command table (setup:<type> / resource:<type>),
# so this selects every row in it. For a job the starting ids are the submissions
# (jobs rows) whose recorded "job" type matches, read straight from the jobs table:
# every submission has an eager jobs row, so this also reaches a job that died
# before recording a body row (and so has no "call" edge to walk up). For a run the
# type is the launched app: the runs rows whose "app" column matches (their app
# body rows follow through the run -> run:<app> call edge in the closure). For a
# plain command the type is the command's own table, selected whole. For a claim
# the type is the claim name, whose per-claim table (named after the claim) is
# selected whole -- every recorded evaluation of that claim. No match is fatal.
#
# The type is normalized (hyphens folded to underscores) before use, because every
# storage site (job/app/setup/resource/command) records its type under that
# canonical form, so "--type sweep-pilot" resolves the same as "--type sweep_pilot".
#
# @param[out] __knit_ret Name of the array to fill with the starting ids.
# @param[in] kind The entity kind (setup, resource, job, run, or command).
# @param[in] type The type to resolve.
# ------------------------------------------------------------------------------
_knit_remove_resolve_by_type() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local kind="$1"
    local type; _knit_name_normalize type "$2"
    __knit_ret=()
    local -a out=()
    local ident
    case "${kind}" in
        setup)
            _knit_db_sql_ident ident "setup:${type}"
            _knit_remove_append_ids out "SELECT id FROM ${ident};"
            ;;
        resource)
            _knit_db_sql_ident ident "resource:${type}"
            _knit_remove_append_ids out "SELECT id FROM ${ident};"
            ;;
        job)
            local type_esc; _knit_sql_escape type_esc "${type}"
            _knit_remove_append_ids out \
                "SELECT id FROM ${_KNIT_JOBS_TABLE} WHERE job='${type_esc}';"
            ;;
        run)
            local type_esc; _knit_sql_escape type_esc "${type}"
            _knit_remove_append_ids out \
                "SELECT id FROM ${_KNIT_RUNS_TABLE} WHERE app='${type_esc}';"
            ;;
        command)
            local tk
            _knit_remove_table_kind tk "${type}"
            if [[ "${tk}" == "command" ]]; then
                _knit_db_sql_ident ident "${type}"
                _knit_remove_append_ids out "SELECT id FROM ${ident};"
            fi
            ;;
        claim)
            local tk
            _knit_remove_table_kind tk "${type}"
            if [[ "${tk}" == "claim" ]]; then
                _knit_db_sql_ident ident "${type}"
                _knit_remove_append_ids out "SELECT id FROM ${ident};"
            fi
            ;;
    esac
    if (( ${#out[@]} == 0 )); then
        knit_fatal "remove ${kind}: no ${kind} of type \"${type}\"."
    fi
    __knit_ret=("${out[@]}")
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_resolve_by_path()
#
# Resolve a --path selector (remove:artifact) to a starting id set. The artifacts
# "path" column is UNIQUE, so at most one row matches. No match is fatal.
#
# @param[out] __knit_ret Name of the array to fill with the starting id.
# @param[in] path The artifacts-relative path to resolve.
# ------------------------------------------------------------------------------
_knit_remove_resolve_by_path() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local path="$1"
    __knit_ret=()
    local -a out=()
    local path_esc; _knit_sql_escape path_esc "${path}"
    _knit_remove_append_ids out \
        "SELECT id FROM ${_KNIT_ARTIFACTS_TABLE} WHERE path='${path_esc}';"
    if (( ${#out[@]} == 0 )); then
        knit_fatal "remove artifact: no artifact at path \"${path}\"."
    fi
    __knit_ret=("${out[@]}")
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_resolve_by_group()
#
# Resolve a --group selector (remove:job) to a starting id set: every job whose
# "group" column equals the given name (a whole prepare batch). The reserved
# "group" identifier is quoted. No match is fatal.
#
# @param[out] __knit_ret Name of the array to fill with the starting ids.
# @param[in] group The group name to resolve.
# ------------------------------------------------------------------------------
_knit_remove_resolve_by_group() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local group="$1"
    __knit_ret=()
    local -a out=()
    local group_esc; _knit_sql_escape group_esc "${group}"
    local group_ident; _knit_db_sql_ident group_ident "group"
    _knit_remove_append_ids out \
        "SELECT id FROM ${_KNIT_JOBS_TABLE} WHERE ${group_ident}='${group_esc}';"
    if (( ${#out[@]} == 0 )); then
        knit_fatal "remove job: no job in group \"${group}\"."
    fi
    __knit_ret=("${out[@]}")
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_resolve_selection()
#
# Resolve a remove subcommand's selection into its starting id set, returned
# through a caller-named array. Reads whichever selector was provided (the
# exactly-one contract is already enforced by the --when constraints and the body
# presence check) and dispatches to the per-selector resolver for the kind. Every
# resolver is fatal on zero matches; one or many matches all become starting ids.
#
# @param[out] __knit_ret Name of the array to fill with the starting ids.
# @param[in] kind The entity kind of the subcommand.
# @param[in] ... The command invocation arguments (the selectors are read here).
# ------------------------------------------------------------------------------
_knit_remove_resolve_selection() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local kind="$1"; shift
    __knit_ret=()

    local id name type path group
    id="$(knit_get_parameter "id" "$@")"       || id=""
    name="$(knit_get_parameter "name" "$@")"   || name=""
    type="$(knit_get_parameter "type" "$@")"   || type=""
    path="$(knit_get_parameter "path" "$@")"   || path=""
    group="$(knit_get_parameter "group" "$@")" || group=""

    local -a resolved=()
    if [[ -n "${id}" ]]; then
        _knit_remove_resolve_by_id resolved "${kind}" "${id}"
    elif [[ -n "${name}" ]]; then
        _knit_remove_resolve_by_name resolved "${kind}" "${name}"
    elif [[ -n "${type}" ]]; then
        _knit_remove_resolve_by_type resolved "${kind}" "${type}"
    elif [[ -n "${path}" ]]; then
        _knit_remove_resolve_by_path resolved "${path}"
    elif [[ -n "${group}" ]]; then
        _knit_remove_resolve_by_group resolved "${group}"
    fi
    __knit_ret=("${resolved[@]}")
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_closure_downward()
#
# Compute the default downward erase set from a set of starting ids, returned
# through a caller-named array. Starting from each id, the closure follows every
# outgoing provenance edge (source -> target) of the three edge types to a fixed
# point: a "call" edge (a caller owns its callees), a "produced" edge (a producer
# owns its artifacts), and a "used_by" edge from a provider (a setup or resource
# owns its consumers). Because the walk only follows edges where the current id is
# the SOURCE, a "used_by" edge is never followed backward into a provider (which
# would be the target), so erasing a consumer leaves its setup/resource intact.
# An associative visited set guards against revisiting an id (and against any
# accidental cycle from bad data), so each reachable id appears once.
#
# @param[out] __knit_ret Name of the array to fill with the erase-set ids.
# @param[in] ... The starting ids.
# ------------------------------------------------------------------------------
_knit_remove_closure_downward() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    __knit_ret=()
    local -A visited=()
    local -a worklist=("$@")
    local x x_esc target
    while (( ${#worklist[@]} > 0 )); do
        x="${worklist[-1]}"
        unset 'worklist[-1]'
        [[ -z "${x}" ]] && continue
        [[ -v visited["${x}"] ]] && continue
        visited["${x}"]=1
        __knit_ret+=("${x}")
        _knit_sql_escape x_esc "${x}"
        while IFS= read -r target; do
            [[ -n "${target}" ]] && worklist+=("${target}")
        done < <(_knit_sqlite3 \
            "SELECT target_id FROM ${_KNIT_PROV_TABLE} WHERE source_id='${x_esc}' AND edge_type IN ('call','used_by','produced');" \
            2>/dev/null)
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_check_refusal()
#
# Enforce the callee/artifact refusal for the default (downward) closure. For each
# originally selected id, walk the incoming "call"/"produced" edges BACKWARD from
# it and refuse the whole operation on reaching a caller or producer that is kept
# (not in the erase set) AND owns a data row -- a persistent entity whose recorded
# provenance would otherwise be left referring to a row that is gone. Erasing a
# callee while such a caller stays (or an artifact while its producer stays) is
# rejected.
#
# The walk passes THROUGH table-less dispatcher frames: the "setup", "fetch", and
# "submit" dispatchers each record a "call" edge into the body row they create but
# own no table of their own, so such a frame is not itself a kept caller and the
# walk continues up from it. A branch that reaches the root (an empty source) or an
# ancestor already in the erase set first is not a refusal. This is what lets
# "remove setup"/"remove resource" work by default: the only "call" edge into a
# freshly built setup or resource body comes from its dispatcher, above which sits
# the root. It still refuses when a user's own table-backed command (e.g. one that
# itself calls "knit setup" to build several setups) is the kept caller, because
# that command opted into provenance by declaring a table -- the walk climbs past
# the dispatcher to it and points the user at removing THAT command or passing
# --from-root. A table-less helper command, by contrast, is walked through like a
# dispatcher, so setups it created can be removed independently.
#
# A "call" refusal points the user at removing the caller (with the caller's own
# remove subcommand) or passing --from-root; a "produced" refusal (a bare
# remove:artifact) points at --from-root, which pulls the producer in and erases the
# whole lineage.
#
# @param[in] __knit_selected Name of the array of originally selected ids.
# @param[in] __knit_erase    Name of the array holding the full erase set.
# @return Fatal on the first refusal; otherwise 0.
# ------------------------------------------------------------------------------
_knit_remove_check_refusal() {
    local -n __knit_selected=$1
    local -n __knit_erase=$2
    local -A in_set=()
    local e
    for e in "${__knit_erase[@]}"; do in_set["${e}"]=1; done
    local x
    for x in "${__knit_selected[@]}"; do
        # Backward walk over call/produced edges, skipping table-less dispatcher
        # frames, until a kept table-owning caller/producer (refuse), the root, or
        # an in-set ancestor is reached on every branch.
        local -A seen=()
        local -a worklist=("${x}")
        local victim_name=""
        local y y_esc src src_name etype tgt_name caller_table caller_kind hint
        while (( ${#worklist[@]} > 0 )); do
            y="${worklist[-1]}"
            unset 'worklist[-1]'
            [[ -v seen["${y}"] ]] && continue
            seen["${y}"]=1
            _knit_sql_escape y_esc "${y}"
            while IFS='|' read -r src src_name etype tgt_name; do
                [[ -z "${src}" ]] && continue
                [[ -v in_set["${src}"] ]] && continue
                # The name of the selected row comes from the edge directly into it.
                [[ "${y}" == "${x}" ]] && victim_name="${tgt_name}"
                _knit_remove_id_table caller_table "${src}"
                if [[ -z "${caller_table}" ]]; then
                    # A table-less dispatcher frame: keep climbing above it.
                    worklist+=("${src}")
                    continue
                fi
                if [[ "${etype}" == "produced" ]]; then
                    knit_fatal "remove: cannot erase artifact ${x}; it was produced by \"${src_name}\" (${src}), which is not being erased. Pass --from-root to erase the whole lineage."
                fi
                caller_kind=""
                _knit_remove_table_kind caller_kind "${caller_table}"
                # The "app" kind is erased through "remove run" (it has no
                # subcommand of its own), so a kept app caller points at run.
                [[ "${caller_kind}" == "app" ]] && caller_kind="run"
                if [[ -n "${caller_kind}" ]]; then
                    hint="Remove the caller instead (\"remove ${caller_kind} --id ${src}\") or pass --from-root to erase the whole lineage."
                else
                    hint="Remove the caller instead or pass --from-root to erase the whole lineage."
                fi
                knit_fatal "remove: cannot erase ${victim_name:-${x}} (${x}); it is called by \"${src_name}\" (${src}), which is not being erased. ${hint}"
            done < <(_knit_sqlite3 \
                "SELECT source_id, source_name, edge_type, target_name FROM ${_KNIT_PROV_TABLE} WHERE edge_type IN ('call','produced') AND target_id='${y_esc}';" \
                2>/dev/null)
        done
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_closure_from_root()
#
# Compute the whole-lineage erase set that --from-root selects, returned through a
# caller-named array: the connected component of the starting ids in the subgraph
# made of "call" and "produced" edges only, traversed in BOTH directions. From
# each id the walk adds every neighbour across a call/produced edge, backward
# (target -> source: the caller that invoked it, or the producer that made it) and
# forward (source -> target: everything it called or produced). Iterated to a
# fixed point, the two directions climb to the root of the tree and back down over
# the whole tree, so pointing at any row (a callee, a run, an app, or an artifact)
# names the same lineage. "used_by" edges are NEVER queried, in either direction,
# so a setup or resource used by the tree is left intact (it belongs to its own
# tree). An associative visited set guards against revisiting an id, so each id
# appears once. There is no refusal check in this mode: pulling in the kept
# caller/producer is exactly what --from-root is for.
#
# @param[out] __knit_ret Name of the array to fill with the erase-set ids.
# @param[in] ... The starting ids.
# ------------------------------------------------------------------------------
_knit_remove_closure_from_root() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    __knit_ret=()
    local -A visited=()
    local -a worklist=("$@")
    local x x_esc neighbor
    while (( ${#worklist[@]} > 0 )); do
        x="${worklist[-1]}"
        unset 'worklist[-1]'
        [[ -z "${x}" ]] && continue
        [[ -v visited["${x}"] ]] && continue
        visited["${x}"]=1
        __knit_ret+=("${x}")
        _knit_sql_escape x_esc "${x}"
        while IFS= read -r neighbor; do
            [[ -n "${neighbor}" ]] && worklist+=("${neighbor}")
        done < <(_knit_sqlite3 \
            "SELECT target_id FROM ${_KNIT_PROV_TABLE} WHERE source_id='${x_esc}' AND edge_type IN ('call','produced') UNION SELECT source_id FROM ${_KNIT_PROV_TABLE} WHERE target_id='${x_esc}' AND edge_type IN ('call','produced');" \
            2>/dev/null)
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_map_ids()
#
# Map every erase-set id to the table it lives in and the entity kind of that
# table, returned through two caller-named associative arrays (id -> table and
# id -> kind). For each id whose kind is "artifact" it additionally reads that
# row's on-disk path and type into two more caller-named associative arrays
# (id -> path and id -> type), because the filesystem phase needs them after the
# row itself has been deleted. An id whose table cannot be located (its owning
# command is not registered in the current script, so its table is absent from the
# registry _knit_remove_id_table probes) is skipped: it cannot be classified or
# grouped for deletion here. Row ids are globally unique across tables, so the
# id -> table map doubles as the group-by-table index the delete phase needs.
#
# @param[out] __knit_ret1 Name of the assoc array to fill (id -> table).
# @param[out] __knit_ret2 Name of the assoc array to fill (id -> kind).
# @param[out] __knit_ret3 Name of the assoc array to fill (artifact id -> path).
# @param[out] __knit_ret4 Name of the assoc array to fill (artifact id -> type).
# @param[in] ... The erase-set ids.
# ------------------------------------------------------------------------------
_knit_remove_map_ids() {
    # shellcheck disable=SC2178 # nameref to the caller's associative array
    local -n __knit_ret1=$1
    # shellcheck disable=SC2178 # nameref to the caller's associative array
    local -n __knit_ret2=$2
    # shellcheck disable=SC2178 # nameref to the caller's associative array
    local -n __knit_ret3=$3
    # shellcheck disable=SC2178 # nameref to the caller's associative array
    local -n __knit_ret4=$4
    shift 4
    __knit_ret1=()
    __knit_ret2=()
    __knit_ret3=()
    __knit_ret4=()
    local id tbl knd id_esc apath atype
    for id in "$@"; do
        [[ -z "${id}" ]] && continue
        _knit_remove_id_table tbl "${id}"
        [[ -z "${tbl}" ]] && continue
        _knit_remove_table_kind knd "${tbl}"
        __knit_ret1["${id}"]="${tbl}"
        __knit_ret2["${id}"]="${knd}"
        if [[ "${knd}" == "artifact" ]]; then
            _knit_sql_escape id_esc "${id}"
            apath="$(_knit_sqlite3 \
                "SELECT path FROM ${_KNIT_ARTIFACTS_TABLE} WHERE id='${id_esc}';" \
                2>/dev/null)" || apath=""
            atype="$(_knit_sqlite3 \
                "SELECT type FROM ${_KNIT_ARTIFACTS_TABLE} WHERE id='${id_esc}';" \
                2>/dev/null)" || atype=""
            __knit_ret3["${id}"]="${apath}"
            __knit_ret4["${id}"]="${atype}"
        fi
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_plain_outputs()
#
# Collect the plain (non-artifact) file/directory OUTPUTS of every erased row into
# a caller-named associative array (recorded path -> owning command name), reading
# the id -> table map _knit_remove_map_ids produced. A plain output is a
# file/directory output a command declared that is NOT an artifact: for each row,
# the owning command's _KNIT_CMD_<cmd>_fileparams entries whose marker direction is
# "output" and whose name is not in _KNIT_CMD_<cmd>_artifacts; the recorded path is
# that row's <name> column. Input file/directory parameters are ignored (they are
# the run's inputs, not its outputs), and so are artifacts (their on-disk entries
# are handled by the filesystem phase). The framework tables (jobs/runs/artifacts)
# carry no user-declared file outputs and are skipped, as is any row whose owning
# command is no longer registered in the current script -- its file-parameter
# markers are absent, so its columns cannot be classified. remove never deletes
# these paths; the caller lists them under "Left on disk".
#
# @param[out] __knit_ret    Name of the assoc array to fill (path -> command).
# @param[in]  __knit_tables Name of the assoc array mapping id -> table.
# @param[in]  ...           The erase-set ids.
# ------------------------------------------------------------------------------
_knit_remove_plain_outputs() {
    # shellcheck disable=SC2178 # nameref to the caller's associative array
    local -n __knit_ret=$1
    local -n __knit_tables=$2
    shift 2
    __knit_ret=()
    local id tbl owner mangled param marker tblident colident value id_esc
    for id in "$@"; do
        [[ -z "${id}" ]] && continue
        tbl="${__knit_tables["${id}"]:-}"
        [[ -z "${tbl}" ]] && continue
        # Framework tables have no user-declared plain file outputs.
        case "${tbl}" in
            "${_KNIT_JOBS_TABLE}"|"${_KNIT_RUNS_TABLE}"|"${_KNIT_ARTIFACTS_TABLE}")
                continue ;;
        esac
        owner="${_KNIT_DB_REGISTERED_TABLES["${tbl}"]:-}"
        [[ -z "${owner}" ]] && continue
        _knit_command_mangle mangled "${owner}"
        # No file-parameter markers means the command has no file outputs to
        # classify (or is no longer registered): nothing to list for this row.
        _knit_set_exists "_KNIT_CMD_${mangled}_fileparams" || continue
        _knit_db_sql_ident tblident "${tbl}"
        _knit_sql_escape id_esc "${id}"
        while IFS= read -r param; do
            [[ -z "${param}" ]] && continue
            marker="_KNIT_CMD_${mangled}_fileparam_${param}"
            [[ "${!marker:-}" == output:* ]] || continue
            _knit_set_find "_KNIT_CMD_${mangled}_artifacts" "${param}" && continue
            _knit_db_sql_ident colident "${param}"
            value="$(_knit_sqlite3 \
                "SELECT ${colident} FROM ${tblident} WHERE id='${id_esc}';" \
                2>/dev/null)" || value=""
            [[ -n "${value}" ]] && __knit_ret["${value}"]="${owner}"
        done < <(_knit_set_iter "_KNIT_CMD_${mangled}_fileparams")
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_check_terminal_jobs()
#
# Enforce that every job in the erase set has finished before anything is deleted.
# For each erase-set id whose table is the jobs table (read from the id -> table
# map _knit_remove_map_ids produced), the job's "state" column is read; a state
# other than "completed" or "killed" (that is, "submitted", "running", or
# "prepared") refuses the whole operation and points the user at "job cancel <id>"
# to stop or tear down the job first. There is no --force override: a live job must
# be cancelled before it can be erased. The refusal fires whether the job was named
# directly or pulled into the set by a cascade (a setup or resource it used being
# erased), because both reach it through the same erase-set membership.
#
# @param[in] __knit_tables Name of the assoc array mapping id -> table.
# @param[in] ...           The erase-set ids.
# @return Fatal on the first non-terminal job; otherwise 0.
# ------------------------------------------------------------------------------
_knit_remove_check_terminal_jobs() {
    local -n __knit_tables=$1; shift
    local id id_esc state
    for id in "$@"; do
        [[ -z "${id}" ]] && continue
        [[ "${__knit_tables["${id}"]:-}" == "${_KNIT_JOBS_TABLE}" ]] || continue
        _knit_sql_escape id_esc "${id}"
        state="$(_knit_sqlite3 \
            "SELECT state FROM ${_KNIT_JOBS_TABLE} WHERE id='${id_esc}';" \
            2>/dev/null)" || state=""
        case "${state}" in
            completed|failed|killed) ;;
            *)
                knit_fatal "remove: cannot erase job ${id}; its state is \"${state:-unknown}\" (not completed, failed, or killed). Run \"job cancel --id ${id}\" first."
                ;;
        esac
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_row_value()
#
# Read a single column of a single row, identified by id, into a caller-named
# variable (empty when the row, the column, or the table is absent -- the error
# is silenced). The report builder uses it to fetch a display field for one
# erase-set row: a setup or resource instance name, a job name or state, or a
# run's launched app.
#
# @param[out] __knit_ret Name of the variable to hold the column value.
# @param[in] table  The table to read from.
# @param[in] id     The row id.
# @param[in] column The column name to read.
# ------------------------------------------------------------------------------
_knit_remove_row_value() {
    # shellcheck disable=SC2178 # scalar nameref; the name is array-typed elsewhere in the file
    local -n __knit_ret=$1; shift
    local table="$1" id="$2" column="$3"
    local tblident colident id_esc
    _knit_db_sql_ident tblident "${table}"
    _knit_db_sql_ident colident "${column}"
    _knit_sql_escape id_esc "${id}"
    # shellcheck disable=SC2178 # scalar nameref (see above)
    __knit_ret="$(_knit_sqlite3 \
        "SELECT ${colident} FROM ${tblident} WHERE id='${id_esc}';" \
        2>/dev/null)"
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_id_in_list()
#
# Build a SQL IN-list -- a comma-separated sequence of single-quoted, escaped ids
# such as 'a','b','c' -- from a set of ids, returned through a caller-named
# variable (empty when no non-empty id is given). Every id is escaped with
# _knit_sql_escape, never interpolated raw. The report builder uses it to select
# the provenance edges touching the erase set; the deletion phase reuses it.
#
# @param[out] __knit_ret Name of the variable to hold the IN-list text.
# @param[in] ... The ids.
# ------------------------------------------------------------------------------
_knit_remove_id_in_list() {
    # shellcheck disable=SC2178 # scalar nameref; the name is array-typed elsewhere in the file
    local -n __knit_ret=$1; shift
    local -a quoted=()
    local id esc
    for id in "$@"; do
        [[ -z "${id}" ]] && continue
        _knit_sql_escape esc "${id}"
        quoted+=("'${esc}'")
    done
    local IFS=,
    # shellcheck disable=SC2178 # scalar nameref (see above)
    __knit_ret="${quoted[*]}"
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_build_report()
#
# Assemble the itemized removal report from the erase set and its maps, filling
# four caller-named arrays that _knit_remove_print_report lays out. All database
# reads and formatting happen here, so the printer is pure layout:
#   - the data-row lines, one per erase-set id in order, each "<kind> <label>
#     <id>" with a short annotation. A setup or resource shows "<type> (<name>)";
#     a job submission shows its state; a job body row is marked as such; a run
#     shows its launched app; an app or plain command shows its command name; an
#     artifact shows its path.
#   - the provenance-edge lines: every __provenance__ edge with an endpoint in the
#     set (exactly the edges the deletion removes, including a kept provider's
#     used_by edge into an erased consumer).
#   - the on-disk directories and artifact entries the removal deletes: when
#     keep_mode is not "files", each job directory and each setup/resource instance
#     directory, and -- when keep_mode is "none" -- each artifact entry under the
#     artifact root. Under "files" this list is empty: the removal deletes nothing
#     on disk.
#   - the "left on disk" lines: the plain non-artifact outputs (always, attributed
#     to the owning command); when keep_mode is "artifacts", the kept artifact
#     entries; and when keep_mode is "files", every job/setup/resource directory and
#     artifact entry too, each tagged by kind (nothing is removed).
#
# @param[out] __knit_ret1 Name of the array to fill with data-row lines.
# @param[out] __knit_ret2 Name of the array to fill with provenance-edge lines.
# @param[out] __knit_ret3 Name of the array to fill with removed dir/entry paths.
# @param[out] __knit_ret4 Name of the array to fill with "left on disk" lines.
# @param[in]  __knit_tables Name of the assoc array mapping id -> table.
# @param[in]  __knit_kinds  Name of the assoc array mapping id -> kind.
# @param[in]  __knit_apaths Name of the assoc array mapping artifact id -> path.
# @param[in]  __knit_plain  Name of the assoc array mapping plain output path -> command.
# @param[in]  keep_mode     Removal policy: "none" removes everything, "artifacts"
#                           keeps artifact entries, "files" keeps the whole tree.
# @param[in]  ...           The erase-set ids, in order.
# ------------------------------------------------------------------------------
_knit_remove_build_report() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret1=$1
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret2=$2
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret3=$3
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret4=$4
    local -n __knit_tables=$5
    local -n __knit_kinds=$6
    local -n __knit_apaths=$7
    local -n __knit_plain=$8
    shift 8
    local keep_mode="$1"; shift
    local -a ids=("$@")
    __knit_ret1=()
    __knit_ret2=()
    __knit_ret3=()
    __knit_ret4=()

    # Roots resolved lazily and cached (each reads metadata).
    local job_root="" setup_root="" resource_root="" artifact_root=""

    local id kind tbl label annot line
    local etype ename apath name state
    # Under keep_mode "files" the job/setup/resource directories are kept, not
    # removed; they are collected here (tagged by kind) and listed under "Left on
    # disk" below instead of under "Directories and artifacts removed".
    local -a left_dirs=()
    for id in "${ids[@]}"; do
        [[ -z "${id}" ]] && continue
        tbl="${__knit_tables["${id}"]:-}"
        [[ -z "${tbl}" ]] && continue
        kind="${__knit_kinds["${id}"]:-}"
        label=""
        annot=""
        case "${kind}" in
            setup)
                etype="${tbl#setup:}"
                _knit_remove_row_value name "${tbl}" "${id}" name
                label="${etype}"
                [[ -n "${name}" ]] && label="${etype} (${name})"
                if [[ -n "${name}" ]]; then
                    [[ -z "${setup_root}" ]] && _knit_setup_root setup_root
                    if [[ "${keep_mode}" == "files" ]]; then
                        left_dirs+=("${setup_root}/${name}   (setup directory, --keep-files)")
                    else
                        __knit_ret3+=("${setup_root}/${name}")
                    fi
                fi
                ;;
            resource)
                etype="${tbl#resource:}"
                _knit_remove_row_value name "${tbl}" "${id}" name
                label="${etype}"
                [[ -n "${name}" ]] && label="${etype} (${name})"
                if [[ -n "${name}" ]]; then
                    [[ -z "${resource_root}" ]] && _knit_resource_root resource_root
                    if [[ "${keep_mode}" == "files" ]]; then
                        left_dirs+=("${resource_root}/${name}   (resource directory, --keep-files)")
                    else
                        __knit_ret3+=("${resource_root}/${name}")
                    fi
                fi
                ;;
            job)
                if [[ "${tbl}" == "${_KNIT_JOBS_TABLE}" ]]; then
                    _knit_remove_row_value name "${tbl}" "${id}" name
                    _knit_remove_row_value state "${tbl}" "${id}" state
                    label="${name}"
                    annot="state: ${state}"
                    [[ -z "${job_root}" ]] && _knit_job_root job_root
                    if [[ "${keep_mode}" == "files" ]]; then
                        left_dirs+=("${job_root}/${id}   (job directory, --keep-files)")
                    else
                        __knit_ret3+=("${job_root}/${id}")
                    fi
                else
                    label="${tbl}"
                    annot="body row"
                fi
                ;;
            run)
                _knit_remove_row_value ename "${_KNIT_RUNS_TABLE}" "${id}" app
                label="${ename}"
                ;;
            app|command)
                label="${tbl}"
                ;;
            claim)
                # The per-claim table is named after the claim; show that name and
                # annotate with the recorded verdict (holds/refuted/insufficient).
                label="${tbl}"
                _knit_remove_row_value name "${tbl}" "${id}" \
                    "${_KNIT_CLAIM_VERDICT_COLUMN}"
                [[ -n "${name}" ]] && annot="verdict: ${name}"
                ;;
            artifact)
                apath="${__knit_apaths["${id}"]:-}"
                label="${apath}"
                # Only keep_mode "none" removes the artifact entry; "artifacts"
                # and "files" both keep it, so it is not listed as removed.
                if [[ "${keep_mode}" == "none" && -n "${apath}" ]]; then
                    [[ -z "${artifact_root}" ]] && _knit_artifact_root artifact_root
                    __knit_ret3+=("${artifact_root}/${apath}")
                fi
                ;;
        esac
        printf -v line '%-8s %-20s %s' "${kind}" "${label}" "${id}"
        [[ -n "${annot}" ]] && line+="  (${annot})"
        __knit_ret1+=("${line}")
    done

    # Provenance edges touching the set (an endpoint in the erase set).
    local in_list
    _knit_remove_id_in_list in_list "${ids[@]}"
    if [[ -n "${in_list}" ]]; then
        local sname sid tname tid lhs rhs eline
        while IFS='|' read -r sname sid etype tname tid; do
            lhs="${sname}"
            [[ -n "${sid}" ]] && lhs="${sname} ${sid}"
            # A root invocation has no source node (both name and id empty);
            # label it "<root>" so the edge reads "<root> --call--> ..." rather
            # than starting with blank whitespace.
            [[ -z "${sname}" && -z "${sid}" ]] && lhs="<root>"
            rhs="${tname}"
            [[ -n "${tid}" ]] && rhs="${tname} ${tid}"
            printf -v eline '%s --%s--> %s' "${lhs}" "${etype}" "${rhs}"
            __knit_ret2+=("${eline}")
        done < <(_knit_sqlite3 \
            "SELECT source_name, source_id, edge_type, target_name, target_id FROM ${_KNIT_PROV_TABLE} WHERE source_id IN (${in_list}) OR target_id IN (${in_list});" \
            2>/dev/null)
    fi

    # Left on disk: plain outputs, sorted for stable output. A plain output whose
    # path sits inside a directory this removal deletes is omitted here: its parent
    # already appears under "Directories and artifacts removed", so listing it as
    # "left on disk" would contradict that. Containment compares normalized paths
    # (realpath -m, so no on-disk existence is needed) with a trailing "/" so a
    # sibling with a shared name prefix is not a false match, mirroring
    # _knit_remove_rm_artifact.
    local -a removed_real=()
    local d d_real
    for d in "${__knit_ret3[@]}"; do
        [[ -z "${d}" ]] && continue
        d_real="$(realpath -m -- "${d}" 2>/dev/null)" || continue
        removed_real+=("${d_real}")
    done
    # Under keep_mode "files" the kept directories head the "Left on disk" list,
    # ahead of the plain outputs and artifacts below.
    if (( ${#left_dirs[@]} > 0 )); then
        __knit_ret4+=("${left_dirs[@]}")
    fi
    local -a paths=()
    local p lline p_real contained
    for p in "${!__knit_plain[@]}"; do paths+=("${p}"); done
    if (( ${#paths[@]} > 0 )); then
        mapfile -t paths < <(printf '%s\n' "${paths[@]}" | sort)
    fi
    for p in "${paths[@]}"; do
        p_real="$(realpath -m -- "${p}" 2>/dev/null)" || p_real="${p}"
        contained=""
        for d_real in "${removed_real[@]}"; do
            case "${p_real}/" in
                "${d_real}/"*) contained="yes"; break ;;
            esac
        done
        [[ -n "${contained}" ]] && continue
        printf -v lline '%s   (output of %s)' "${p}" "${__knit_plain["${p}"]}"
        __knit_ret4+=("${lline}")
    done
    # Kept artifact entries: under --keep-artifacts and under --keep-files the
    # artifact entry stays on disk, tagged with the flag that kept it.
    if [[ "${keep_mode}" == "artifacts" || "${keep_mode}" == "files" ]]; then
        local atag="--keep-artifacts"
        [[ "${keep_mode}" == "files" ]] && atag="--keep-files"
        [[ -z "${artifact_root}" ]] && _knit_artifact_root artifact_root
        for id in "${ids[@]}"; do
            [[ "${__knit_kinds["${id}"]:-}" == "artifact" ]] || continue
            apath="${__knit_apaths["${id}"]:-}"
            [[ -z "${apath}" ]] && continue
            printf -v lline '%s   (artifact, %s)' "${artifact_root}/${apath}" "${atag}"
            __knit_ret4+=("${lline}")
        done
    fi
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_print_report()
#
# Lay out the itemized report the erase set built. The header line is a parameter
# so the tense matches the mode ("The following will be permanently erased:"
# before a prompt or under --dry-run; "Erased:" after the fact under --yes). The
# data-row section is always printed (the erase set is never empty); the
# provenance-edge, removed, and "left on disk" sections are printed only when they
# have entries. Each section header carries its count.
#
# @param[in] header  The header line to print above the report.
# @param[in] __knit_rows    Name of the array of data-row lines.
# @param[in] __knit_edges   Name of the array of provenance-edge lines.
# @param[in] __knit_removed Name of the array of removed dir/entry paths.
# @param[in] __knit_left    Name of the array of "left on disk" lines.
# ------------------------------------------------------------------------------
_knit_remove_print_report() {
    local header="$1"; shift
    local -n __knit_rows=$1
    local -n __knit_edges=$2
    local -n __knit_removed=$3
    local -n __knit_left=$4
    local item
    printf '%s\n\n' "${header}"
    printf '  Data rows (%d):\n' "${#__knit_rows[@]}"
    for item in "${__knit_rows[@]}"; do printf '    %s\n' "${item}"; done
    if (( ${#__knit_edges[@]} > 0 )); then
        printf '\n  Provenance edges (%d):\n' "${#__knit_edges[@]}"
        for item in "${__knit_edges[@]}"; do printf '    %s\n' "${item}"; done
    fi
    if (( ${#__knit_removed[@]} > 0 )); then
        printf '\n  Directories and artifacts removed (%d):\n' "${#__knit_removed[@]}"
        for item in "${__knit_removed[@]}"; do printf '    %s\n' "${item}"; done
    fi
    if (( ${#__knit_left[@]} > 0 )); then
        printf '\n  Left on disk (%d):\n' "${#__knit_left[@]}"
        for item in "${__knit_left[@]}"; do printf '    %s\n' "${item}"; done
    fi
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_delete_rows()
#
# Delete the erase set from the database in one transaction: first every
# __provenance__ edge that touches the set, then the data rows table by table. The
# whole thing is a single ".bail on" BEGIN...COMMIT fed to _knit_sqlite3_write, so
# it runs under the advisory write lock and either the whole erase set goes or
# nothing does (a failing statement stops the CLI and rolls the open transaction
# back). Edges are deleted with "source_id IN (...) OR target_id IN (...)" over
# every erase-set id, which also clears a KEPT provider's used_by edge into an
# erased consumer (the edge is caught by its erased target even though its source
# stays). Data rows are grouped by table from the id -> table map so each table is
# cleared with one DELETE. Ids are escaped into the IN-lists by
# _knit_remove_id_in_list, never interpolated raw. Filesystem side effects (job,
# setup, and resource directories and artifact entries) are handled separately
# after a successful commit.
#
# @param[in] __knit_tables Name of the assoc array mapping id -> table.
# @param[in] ...           The erase-set ids.
# ------------------------------------------------------------------------------
_knit_remove_delete_rows() {
    local -n __knit_tables=$1; shift
    local -a ids=("$@")

    # Every edge touching the set is deleted from both ends by this one IN-list.
    local edge_list
    _knit_remove_id_in_list edge_list "${ids[@]}"
    [[ -z "${edge_list}" ]] && return 0

    # Group ids by table so each data table is cleared with a single DELETE.
    local -A by_table=()
    local id tbl
    for id in "${ids[@]}"; do
        [[ -z "${id}" ]] && continue
        tbl="${__knit_tables["${id}"]:-}"
        [[ -z "${tbl}" ]] && continue
        if [[ -v by_table["${tbl}"] ]]; then
            by_table["${tbl}"]+=$'\n'"${id}"
        else
            by_table["${tbl}"]="${id}"
        fi
    done

    # Assemble the statements: edges first (so a mid-transaction reader -- which
    # the write lock precludes anyway -- never sees a row without its edges), then
    # each data table.
    local prov_ident
    _knit_db_sql_ident prov_ident "${_KNIT_PROV_TABLE}"
    local sql
    printf -v sql 'DELETE FROM %s WHERE source_id IN (%s) OR target_id IN (%s);\n' \
        "${prov_ident}" "${edge_list}" "${edge_list}"

    local tblident row_list stmt
    local -a tids=()
    for tbl in "${!by_table[@]}"; do
        mapfile -t tids <<< "${by_table["${tbl}"]}"
        _knit_remove_id_in_list row_list "${tids[@]}"
        [[ -z "${row_list}" ]] && continue
        _knit_db_sql_ident tblident "${tbl}"
        printf -v stmt 'DELETE FROM %s WHERE id IN (%s);\n' "${tblident}" "${row_list}"
        sql+="${stmt}"
    done

    _knit_sqlite3_write <<EOF
.bail on
BEGIN;
${sql}COMMIT;
EOF
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_rmtree()
#
# Remove a single filesystem entry (a file, directory, or symlink) best-effort.
# An absent entry is a success (nothing to do). A symlink is removed as the link,
# never followed to its target (rm -rf never deletes a symlink's target). The
# return code reports the OUTCOME, not rm's exit status: 0 when the entry is gone
# afterward (or was never there), 1 when it still exists, so the caller can list a
# path it could not clear.
#
# @param[in] path The entry to remove.
# @return 0 if the entry is gone (or was absent); 1 if it remains.
# ------------------------------------------------------------------------------
_knit_remove_rmtree() {
    local path="$1"
    [[ -e "${path}" || -L "${path}" ]] || return 0
    rm -rf "${path}" 2>/dev/null
    [[ -e "${path}" || -L "${path}" ]] && return 1
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_rm_artifact()
#
# Remove one on-disk artifact entry at <root>/<rel> best-effort, with a
# containment guard and empty-parent pruning. An absent entry is a success. The
# entry itself is never resolved, so a --link-from artifact (a symlink under the
# artifact root) is removed as the link and a target outside the root is left
# untouched; only the entry's PARENT is resolved, and the removal is refused
# (silently, as a no-op) unless that parent stays inside the artifact root -- a
# cheap defense, since the recorded path is framework-written and always relative.
# After a successful removal, now-empty parent directories are pruned up to but not
# including the artifact root, so the root does not accumulate empty subtrees.
#
# @param[in] root The resolved artifact root.
# @param[in] rel  The artifacts-relative path recorded for the entry.
# @return 0 if the entry is gone (or was absent, or outside the root); 1 if it
#         remains.
# ------------------------------------------------------------------------------
_knit_remove_rm_artifact() {
    local root="$1" rel="$2"
    local entry="${root}/${rel}"
    [[ -e "${entry}" || -L "${entry}" ]] || return 0
    local root_real parent_real
    root_real="$(cd "${root}" 2>/dev/null && pwd -P)" || return 0
    parent_real="$(cd "$(dirname "${entry}")" 2>/dev/null && pwd -P)" || return 0
    case "${parent_real}/" in
        "${root_real}/"*) ;;   # inside the root (or the root itself)
        *) return 0 ;;         # outside: refuse as a no-op (defensive)
    esac
    rm -rf "${entry}" 2>/dev/null
    [[ -e "${entry}" || -L "${entry}" ]] && return 1
    local dir="${parent_real}"
    while [[ "${dir}" != "${root_real}" && "${dir}" == "${root_real}/"* ]]; do
        rmdir "${dir}" 2>/dev/null || break
        dir="$(dirname "${dir}")"
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_instance_names()
#
# Read the instance name of every setup and resource row in the erase set into a
# caller-named associative array (id -> name), from the "name" column each such row
# records. It must run BEFORE the rows are deleted, because the filesystem phase
# needs the names to locate the instance directories (setups/<name>,
# resources/<name>) after the rows are gone, exactly as the artifact path is read
# before deletion. Ids of other kinds are skipped (a job directory is named by its
# id, an artifact by its path), as is any row whose name column is empty.
#
# @param[out] __knit_ret    Name of the assoc array to fill (id -> instance name).
# @param[in]  __knit_kinds  Name of the assoc array mapping id -> kind.
# @param[in]  __knit_tables Name of the assoc array mapping id -> table.
# @param[in]  ...           The erase-set ids.
# ------------------------------------------------------------------------------
_knit_remove_instance_names() {
    # shellcheck disable=SC2178 # nameref to the caller's associative array
    local -n __knit_ret=$1
    local -n __knit_kinds=$2
    local -n __knit_tables=$3
    shift 3
    __knit_ret=()
    local id knd tbl name
    for id in "$@"; do
        [[ -z "${id}" ]] && continue
        knd="${__knit_kinds["${id}"]:-}"
        case "${knd}" in setup|resource) ;; *) continue ;; esac
        tbl="${__knit_tables["${id}"]:-}"
        [[ -z "${tbl}" ]] && continue
        _knit_remove_row_value name "${tbl}" "${id}" name
        [[ -n "${name}" ]] && __knit_ret["${id}"]="${name}"
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_filesystem()
#
# Remove the framework-managed on-disk state of the erase set, best-effort, after
# the deletion transaction has committed. For every erase-set id, by kind:
#   - job: its job directory <job-root>/<id> is removed;
#   - setup: its instance directory <setup-root>/<name> is removed ONLY when the
#     directory's .setup.id marker names this row -- so erasing an older historical
#     build never removes a newer kept build's live directory (both share the
#     instance name; only one owns the directory);
#   - resource: its instance directory <resource-root>/<name> and its sibling
#     sidecar markers (.<name>.resource.{type,source,id}) are removed under the
#     same owns-the-dir guard (the .<name>.resource.id sidecar names the row);
#   - artifact: when keep_mode is "none", its on-disk entry <artifact-root>/<path>
#     is removed (symlink-safe, containment-guarded, empty parents pruned -- see
#     _knit_remove_rm_artifact); "artifacts" keeps it.
# When keep_mode is "files" this function touches nothing on disk and returns at
# once: every directory and artifact entry is kept.
# A command's plain (non-artifact) file/directory outputs are NEVER removed here;
# the caller lists the surviving ones with _knit_remove_report_left. Each entry
# whose removal was ATTEMPTED but did not clear is logged and its path is appended
# to a caller-named failures array, so the caller can print a final "remove by
# hand" list and exit non-zero; a deliberately kept file (a plain output, or an
# artifact under a keep_mode that spares it) is not a failure. The setup/resource
# instance names
# come from the map _knit_remove_instance_names read before deletion, and the
# artifact paths from the map _knit_remove_map_ids read before deletion.
#
# @param[out] __knit_ret    Name of the array to append unremovable paths to.
# @param[in]  __knit_kinds  Name of the assoc array mapping id -> kind.
# @param[in]  __knit_apaths Name of the assoc array mapping artifact id -> path.
# @param[in]  __knit_names  Name of the assoc array mapping id -> instance name.
# @param[in]  keep_mode     Removal policy: "none" removes directories and artifact
#                           entries, "artifacts" keeps artifact entries, "files"
#                           touches nothing on disk.
# @param[in]  ...           The erase-set ids.
# ------------------------------------------------------------------------------
_knit_remove_filesystem() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1
    local -n __knit_kinds=$2
    local -n __knit_apaths=$3
    local -n __knit_names=$4
    shift 4
    local keep_mode="$1"; shift
    __knit_ret=()

    # Under --keep-files (keep_mode "files") nothing on disk is touched at all:
    # no directory is removed and no artifact entry is cleared.
    [[ "${keep_mode}" == "files" ]] && return 0

    # Roots resolved lazily and cached (each reads metadata).
    local job_root="" setup_root="" resource_root="" artifact_root=""
    local id knd name dir marker owner apath
    for id in "$@"; do
        [[ -z "${id}" ]] && continue
        knd="${__knit_kinds["${id}"]:-}"
        case "${knd}" in
            job)
                [[ -z "${job_root}" ]] && _knit_job_root job_root
                dir="${job_root}/${id}"
                if ! _knit_remove_rmtree "${dir}"; then
                    knit_error "remove: could not remove job directory \"${dir}\"."
                    __knit_ret+=("${dir}")
                fi
                ;;
            setup)
                name="${__knit_names["${id}"]:-}"
                [[ -z "${name}" ]] && continue
                [[ -z "${setup_root}" ]] && _knit_setup_root setup_root
                dir="${setup_root}/${name}"
                marker="${dir}/.setup.id"
                owner=""
                if [[ -f "${marker}" ]]; then
                    IFS= read -r owner < "${marker}" 2>/dev/null || owner=""
                fi
                [[ "${owner}" == "${id}" ]] || continue
                if ! _knit_remove_rmtree "${dir}"; then
                    knit_error "remove: could not remove setup directory \"${dir}\"."
                    __knit_ret+=("${dir}")
                fi
                ;;
            resource)
                name="${__knit_names["${id}"]:-}"
                [[ -z "${name}" ]] && continue
                [[ -z "${resource_root}" ]] && _knit_resource_root resource_root
                dir="${resource_root}/${name}"
                marker="${resource_root}/.${name}.resource.id"
                owner=""
                if [[ -f "${marker}" ]]; then
                    IFS= read -r owner < "${marker}" 2>/dev/null || owner=""
                fi
                [[ "${owner}" == "${id}" ]] || continue
                # Sidecar markers are siblings of the instance directory.
                rm -f "${resource_root}/.${name}.resource.type" \
                      "${resource_root}/.${name}.resource.source" \
                      "${marker}" 2>/dev/null
                if ! _knit_remove_rmtree "${dir}"; then
                    knit_error "remove: could not remove resource directory \"${dir}\"."
                    __knit_ret+=("${dir}")
                fi
                ;;
            artifact)
                # keep_mode "artifacts" spares artifact entries (directories are
                # still removed); "files" already returned above.
                [[ "${keep_mode}" == "artifacts" ]] && continue
                apath="${__knit_apaths["${id}"]:-}"
                [[ -z "${apath}" ]] && continue
                [[ -z "${artifact_root}" ]] && _knit_artifact_root artifact_root
                if ! _knit_remove_rm_artifact "${artifact_root}" "${apath}"; then
                    knit_error "remove: could not remove artifact entry \"${artifact_root}/${apath}\"."
                    __knit_ret+=("${artifact_root}/${apath}")
                fi
                ;;
        esac
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_report_left()
#
# Print the "NOT removed" report after an actual removal: the files and directories
# remove deliberately left in place that STILL EXIST. In order:
#   - when keep_mode is "files", every job/setup/resource directory the removal
#     left on disk, tagged by kind as "(<kind> directory, --keep-files)".
#   - every plain (non-artifact) file/directory output remove never deletes,
#     attributed to its owning command as "(output of <command>)". A plain output
#     that lived inside a removed job directory is already gone and is not listed.
#   - when keep_mode is "artifacts" or "files", every kept artifact entry
#     <artifact-root>/<path>, marked "(artifact, <flag>)" where <flag> is the flag
#     that kept it.
# Only entries that still exist are listed, so this is a truthful record of what
# survived. When nothing survived, nothing is printed. This report is informational
# and does not itself set the exit code; a removal that FAILED (as opposed to a
# deliberately kept file) is handled separately by the caller from the failures
# _knit_remove_filesystem collects.
#
# @param[in] __knit_kinds  Name of the assoc array mapping id -> kind.
# @param[in] __knit_apaths Name of the assoc array mapping artifact id -> path.
# @param[in] __knit_plain  Name of the assoc array mapping plain output path -> command.
# @param[in] __knit_names  Name of the assoc array mapping setup/resource id -> name.
# @param[in] keep_mode     Removal policy: "artifacts" kept artifact entries; "files"
#                          kept every directory and artifact on disk.
# @param[in] ...           The erase-set ids.
# ------------------------------------------------------------------------------
_knit_remove_report_left() {
    local -n __knit_kinds=$1
    local -n __knit_apaths=$2
    local -n __knit_plain=$3
    local -n __knit_names=$4
    shift 4
    local keep_mode="$1"; shift
    local -a lines=()
    local line

    # Directories left on disk under --keep-files (nothing was removed), tagged by
    # kind. Only those that still exist are listed, so the record stays truthful.
    if [[ "${keep_mode}" == "files" ]]; then
        local job_root="" setup_root="" resource_root="" id knd nm dir
        for id in "$@"; do
            [[ -z "${id}" ]] && continue
            knd="${__knit_kinds["${id}"]:-}"
            case "${knd}" in
                job)
                    [[ -z "${job_root}" ]] && _knit_job_root job_root
                    dir="${job_root}/${id}"
                    [[ -e "${dir}" || -L "${dir}" ]] || continue
                    printf -v line '%s   (job directory, --keep-files)' "${dir}"
                    lines+=("${line}")
                    ;;
                setup)
                    nm="${__knit_names["${id}"]:-}"
                    [[ -z "${nm}" ]] && continue
                    [[ -z "${setup_root}" ]] && _knit_setup_root setup_root
                    dir="${setup_root}/${nm}"
                    [[ -e "${dir}" || -L "${dir}" ]] || continue
                    printf -v line '%s   (setup directory, --keep-files)' "${dir}"
                    lines+=("${line}")
                    ;;
                resource)
                    nm="${__knit_names["${id}"]:-}"
                    [[ -z "${nm}" ]] && continue
                    [[ -z "${resource_root}" ]] && _knit_resource_root resource_root
                    dir="${resource_root}/${nm}"
                    [[ -e "${dir}" || -L "${dir}" ]] || continue
                    printf -v line '%s   (resource directory, --keep-files)' "${dir}"
                    lines+=("${line}")
                    ;;
            esac
        done
    fi

    # Plain outputs (always kept) that still exist, sorted for stable output.
    local -a paths=()
    local p
    for p in "${!__knit_plain[@]}"; do paths+=("${p}"); done
    if (( ${#paths[@]} > 0 )); then
        mapfile -t paths < <(printf '%s\n' "${paths[@]}" | sort)
    fi
    for p in "${paths[@]}"; do
        [[ -e "${p}" || -L "${p}" ]] || continue
        printf -v line '%s   (output of %s)' "${p}" "${__knit_plain["${p}"]}"
        lines+=("${line}")
    done

    # Kept artifact entries under --keep-artifacts or --keep-files that still exist,
    # tagged with the flag that kept them.
    if [[ "${keep_mode}" == "artifacts" || "${keep_mode}" == "files" ]]; then
        local atag="--keep-artifacts"
        [[ "${keep_mode}" == "files" ]] && atag="--keep-files"
        local artifact_root="" id apath entry
        for id in "$@"; do
            [[ "${__knit_kinds["${id}"]:-}" == "artifact" ]] || continue
            apath="${__knit_apaths["${id}"]:-}"
            [[ -z "${apath}" ]] && continue
            [[ -z "${artifact_root}" ]] && _knit_artifact_root artifact_root
            entry="${artifact_root}/${apath}"
            [[ -e "${entry}" || -L "${entry}" ]] || continue
            printf -v line '%s   (artifact, %s)' "${entry}" "${atag}"
            lines+=("${line}")
        done
    fi

    (( ${#lines[@]} == 0 )) && return 0
    printf 'The following files/directories were NOT removed:\n'
    for line in "${lines[@]}"; do printf '  %s\n' "${line}"; done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_confirm()
#
# Print the removal report and decide whether the erase may proceed. The report is
# always printed, so a run always leaves a record of what it did (or would do);
# the header tense matches the mode. With yes == "true" the past-tense header
# "Erased:" is printed and the function returns success without prompting.
# Otherwise the future-tense header "The following will be permanently erased:" is
# printed and the user is prompted: one line is read (read -r), and only "y", "Y",
# or "yes" proceeds; anything else (a bare Enter is the default No) prints
# "Aborted." and returns failure, which the caller treats as a clean decline
# (exit 0), not an error. When stdin is NOT an interactive terminal and yes was not
# given, the prompt cannot be answered, so rather than block on a read that never
# returns the function is a fatal refusal that tells the user to pass --yes for
# non-interactive use. The four report arrays are passed BY NAME and forwarded
# verbatim to _knit_remove_print_report.
#
# @param[in] yes         "true" to skip the prompt (the report is still printed).
# @param[in] rows_name    Name of the array of data-row lines.
# @param[in] edges_name   Name of the array of provenance-edge lines.
# @param[in] removed_name Name of the array of removed dir/entry paths.
# @param[in] left_name    Name of the array of "left on disk" lines.
# @return 0 to proceed; 1 on an interactive decline. Fatal on a non-terminal
#         stdin without --yes.
# ------------------------------------------------------------------------------
_knit_remove_confirm() {
    local yes="$1" rows_name="$2" edges_name="$3" removed_name="$4" left_name="$5"
    if [[ "${yes}" == "true" ]]; then
        _knit_remove_print_report "Erased:" \
            "${rows_name}" "${edges_name}" "${removed_name}" "${left_name}"
        return 0
    fi
    if ! _knit_stdin_is_terminal; then
        knit_fatal "remove: refusing to erase without confirmation on non-interactive stdin; pass --yes to erase non-interactively."
    fi
    _knit_remove_print_report "The following will be permanently erased:" \
        "${rows_name}" "${edges_name}" "${removed_name}" "${left_name}"
    local reply
    printf 'Erase these? [y/N] '
    IFS= read -r reply || reply=""
    case "${reply}" in
        y|Y|yes) return 0 ;;
        *) printf 'Aborted.\n'; return 1 ;;
    esac
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_dispatch()
#
# Shared body for every remove subcommand: enforce the exactly-one-selector
# contract, resolve the selection to its starting ids, compute the erase set, map
# each id to its table and kind, and refuse the operation if it would erase a
# non-terminal job. Which closure is computed depends on --from-root: without it,
# the default downward closure is taken and the callee/artifact refusal check runs
# (fatal before anything is printed or deleted); with it, the whole-lineage
# connected-component closure is taken and the refusal check is skipped by design.
# Under --dry-run the itemized report is built and printed and the command stops
# (no prompt, no deletion). Otherwise the report is printed and, unless --yes was
# given, the user is prompted to confirm (a non-interactive stdin without --yes is
# a fatal refusal; an interactive decline stops with exit 0). Once confirmed (or
# with --yes), the erase set is deleted from the database (edges and rows, in one
# transaction), the framework-managed on-disk state is removed best-effort
# (job/setup/resource directories and, unless --keep-artifacts, artifact entries;
# --keep-files removes nothing on disk), and the files left on disk are reported;
# the command exits non-zero if any attempted
# removal could not be cleared. --dry-run wins if both flags are given. The
# selector names are given as leading arguments up to a literal "--", after which
# come the command invocation arguments.
#
# The --failed filter, when the subcommand offers it, narrows the starting set:
# with a selector it keeps only the failed rows the selector chose (an
# intersection); on its own it starts from every failed row of the kind. A
# selector that matches nothing is still fatal (it is resolved before the filter);
# a non-empty selection with no failures, or --failed alone with no failures, is
# an info message and exit 0, never a deletion.
#
# @param[in] kind The entity kind of the subcommand.
# @param[in] ... The selector names, then "--", then the invocation arguments.
# ------------------------------------------------------------------------------
_knit_remove_dispatch() {
    local kind="$1"; shift
    local -a selectors=()
    while [[ $# -gt 0 && "$1" != "--" ]]; do
        selectors+=("$1"); shift
    done
    shift  # drop the "--"
    _knit_remove_require_one_selector "${selectors[@]}" -- "$@"

    # Is a selector present, is --failed present? require_one_selector has already
    # guaranteed at least one of the two.
    local failed
    failed="$(knit_get_parameter "failed" "$@")" || failed="false"
    local sel value has_selector="false"
    for sel in "${selectors[@]}"; do
        value="$(knit_get_parameter "${sel}" "$@")" || value=""
        [[ -n "${value}" ]] && has_selector="true"
    done

    local -a starting=()
    if [[ "${failed}" == "true" ]]; then
        local -a failed_ids=()
        _knit_remove_failed_ids_of_kind failed_ids "${kind}"
        if [[ "${has_selector}" == "true" ]]; then
            # selector ∩ failed. resolve_selection is fatal if the selector
            # matches nothing, so an empty starting set here means the selection
            # matched but none of its rows failed.
            # shellcheck disable=SC2034 # filled and read by name (resolve/intersect)
            local -a sel_ids=()
            _knit_remove_resolve_selection sel_ids "${kind}" "$@"
            _knit_remove_intersect starting sel_ids failed_ids
            if [[ ${#starting[@]} -eq 0 ]]; then
                knit_info "remove ${kind} --failed: no failed ${kind} among the selected; nothing to erase."
                return 0
            fi
        else
            starting=("${failed_ids[@]}")
            if [[ ${#starting[@]} -eq 0 ]]; then
                knit_info "remove ${kind} --failed: no failed ${kind} recorded; nothing to erase."
                return 0
            fi
        fi
    else
        _knit_remove_resolve_selection starting "${kind}" "$@"
    fi
    _knit_remove_erase_selection starting "$@"
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_intersect()
#
# Fill a caller-named array with the intersection of two id sets: the ids that
# appear in both. Order follows the first set; duplicates and empty ids are
# ignored. Used to combine a selector's rows with the failed rows of the kind.
#
# @param[out] __knit_ret Name of the array to fill with the intersection.
# @param[in]  __knit_a   Name of the first id array.
# @param[in]  __knit_b   Name of the second id array.
# ------------------------------------------------------------------------------
_knit_remove_intersect() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1
    local -n __knit_a=$2
    local -n __knit_b=$3
    __knit_ret=()
    local -A in_b=() seen=()
    local x
    for x in "${__knit_b[@]}"; do [[ -n "${x}" ]] && in_b["${x}"]=1; done
    for x in "${__knit_a[@]}"; do
        [[ -n "${x}" ]] || continue
        [[ -v seen["${x}"] ]] && continue
        if [[ -v in_b["${x}"] ]]; then
            seen["${x}"]=1
            __knit_ret+=("${x}")
        fi
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_erase_selection()
#
# The shared erase flow, given a set of starting ids and the invocation
# arguments. Used by every selector-based subcommand (through
# _knit_remove_dispatch) and by "remove --failed". It computes the erase set
# (downward by default, whole-lineage under --from-root, with the
# callee/artifact refusal check in the default mode), maps each id to its table
# and kind, refuses a non-terminal job, builds the itemized report, and --- unless
# --dry-run, or a declined prompt without --yes --- deletes the rows and edges in
# one transaction and clears the framework-managed files. Returns non-zero if any
# attempted filesystem removal could not be cleared.
#
# @param[in] ids_name Name of the array holding the starting ids.
# @param[in] ...      The command invocation arguments (flags read via
#                     knit_get_parameter).
# ------------------------------------------------------------------------------
_knit_remove_erase_selection() {
    local -n _ids_ref="$1"; shift
    local -a sel=("${_ids_ref[@]}")
    local from_root
    from_root="$(knit_get_parameter "from-root" "$@")" || from_root="false"
    local -a erase=()
    if [[ "${from_root}" == "true" ]]; then
        _knit_remove_closure_from_root erase "${sel[@]}"
    else
        _knit_remove_closure_downward erase "${sel[@]}"
        _knit_remove_check_refusal sel erase
    fi
    # These maps are written by _knit_remove_map_ids and read back by name (art_type
    # is captured for completeness but not consumed: the filesystem step removes
    # files, directories, and symlinks alike with one rm -rf); shellcheck cannot see
    # the by-name reads.
    # shellcheck disable=SC2034
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type "${erase[@]}"
    _knit_remove_check_terminal_jobs id_table "${erase[@]}"

    local keep_artifacts keep_files keep_mode dry_run yes
    keep_artifacts="$(knit_get_parameter "keep-artifacts" "$@")" || keep_artifacts="false"
    keep_files="$(knit_get_parameter "keep-files" "$@")"         || keep_files="false"
    dry_run="$(knit_get_parameter "dry-run" "$@")"               || dry_run="false"
    yes="$(knit_get_parameter "yes" "$@")"                       || yes="false"
    # Collapse the two keep flags into one policy. --keep-files (touch nothing on
    # disk) is a superset of --keep-artifacts (keep artifacts, still remove
    # job/setup/resource directories), so --keep-files wins when both are given;
    # with neither, everything is removed.
    keep_mode="none"
    [[ "${keep_artifacts}" == "true" ]] && keep_mode="artifacts"
    [[ "${keep_files}" == "true" ]] && keep_mode="files"

    # The itemized report is printed in every mode (under --dry-run, at the prompt,
    # and after the fact under --yes), so it is built here once.
    # shellcheck disable=SC2034 # filled by name for _knit_remove_build_report
    local -A plain_out=()
    _knit_remove_plain_outputs plain_out id_table "${erase[@]}"
    # shellcheck disable=SC2034 # filled by name by _knit_remove_build_report
    local -a rep_rows=() rep_edges=() rep_removed=() rep_left=()
    _knit_remove_build_report \
        rep_rows rep_edges rep_removed rep_left \
        id_table id_kind art_path plain_out \
        "${keep_mode}" "${erase[@]}"

    # --dry-run wins if both are given: report and stop, never prompt or delete.
    if [[ "${dry_run}" == "true" ]]; then
        _knit_remove_print_report \
            "The following will be permanently erased:" \
            rep_rows rep_edges rep_removed rep_left
        return 0
    fi

    # Print the report and, unless --yes, prompt. A non-terminal stdin without
    # --yes is a fatal refusal (inside _knit_remove_confirm); an interactive
    # decline stops here without touching the database or the disk -- a decline is
    # not a failure, so the exit is 0.
    if ! _knit_remove_confirm "${yes}" \
        rep_rows rep_edges rep_removed rep_left; then
        return 0
    fi

    # Capture setup/resource instance names before the rows go; the filesystem
    # phase needs them to locate the instance directories after deletion.
    # shellcheck disable=SC2034 # filled by name for _knit_remove_filesystem
    local -A inst_name=()
    _knit_remove_instance_names inst_name id_kind id_table "${erase[@]}"
    _knit_remove_delete_rows id_table "${erase[@]}"
    # Filesystem side effects run after a successful commit, best-effort.
    local -a fs_failures=()
    _knit_remove_filesystem fs_failures id_kind art_path inst_name \
        "${keep_mode}" "${erase[@]}"
    _knit_remove_report_left id_kind art_path plain_out inst_name \
        "${keep_mode}" "${erase[@]}"
    if (( ${#fs_failures[@]} > 0 )); then
        printf 'The following could not be removed and must be deleted by hand:\n' >&2
        local f
        for f in "${fs_failures[@]}"; do printf '  %s\n' "${f}" >&2; done
        return 1
    fi
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_append_failed_ids()
#
# Append the failed row ids found in the given tables to a caller-named array. A
# table without the reserved "__exit_status__" column is skipped; from the rest
# only the rows whose status is a non-zero integer are selected. NULL (outcome not
# recorded, e.g. an eager row) and the empty migration back-fill (unknown) are
# excluded, so only a genuine non-zero exit is selected. The array is appended to,
# never reset. Shared by _knit_remove_failed_ids (all tables) and
# _knit_remove_failed_ids_of_kind (one kind's tables).
#
# @param[out] __knit_ret Name of the array to append the failed row ids to.
# @param[in]  ...        The table names to scan.
# ------------------------------------------------------------------------------
_knit_remove_append_failed_ids() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local t t_esc t_ident rid
    for t in "$@"; do
        [[ -z "${t}" ]] && continue
        _knit_sql_escape t_esc "${t}"
        # Only a table carrying the reserved column can hold a failed row.
        _knit_sqlite3 "PRAGMA table_info('${t_esc}');" | cut -d'|' -f2 \
            | grep -qx "__exit_status__" || continue
        _knit_db_sql_ident t_ident "${t}"
        while IFS= read -r rid; do
            [[ -n "${rid}" ]] && __knit_ret+=("${rid}")
        done < <(_knit_sqlite3 \
            "SELECT id FROM ${t_ident} WHERE typeof(__exit_status__)='integer' AND __exit_status__ <> 0;")
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_failed_ids()
#
# Collect the row ids of every failed invocation across the database: every table
# that carries the reserved "__exit_status__" column, selecting the rows whose
# status is a non-zero integer. The ids are returned through the caller-named
# array; an experiment with no failures yields an empty array. Bootstrap-gated:
# with no database there is nothing to scan.
#
# @param[out] __knit_ret Name of the array to fill with the failed row ids.
# ------------------------------------------------------------------------------
_knit_remove_failed_ids() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1
    __knit_ret=()
    _knit_is_bootstrapped || return 0
    local -a tables=() out=()
    mapfile -t tables < <(_knit_sqlite3 \
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';")
    _knit_remove_append_failed_ids out "${tables[@]}"
    # The jobs table carries no exit status (it is carved out of exit-status
    # recording), so a submission stranded at state "failed" by reconcile is
    # invisible to the scan above; add those rows so "remove --failed" matches
    # "remove job --failed".
    _knit_remove_append_ids out \
        "SELECT id FROM ${_KNIT_JOBS_TABLE} WHERE state='failed';"
    __knit_ret=("${out[@]}")
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_failed_ids_of_kind()
#
# Collect the failed row ids of ONE kind: the failed rows found in the tables that
# hold rows of <kind> (via _knit_remove_tables_of_kind), so it is the per-kind
# restriction of _knit_remove_failed_ids. It works directly for the kinds whose
# own tables carry the exit status (setup, resource, command). The body-table
# kinds (job, run) whose exit status lives in a per-body table read through a
# different path (see the dispatch). Bootstrap-gated.
#
# @param[out] __knit_ret Name of the array to fill with the failed row ids.
# @param[in]  kind       The entity kind to scan.
# ------------------------------------------------------------------------------
_knit_remove_failed_ids_of_kind() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local kind="$1"
    __knit_ret=()
    _knit_is_bootstrapped || return 0
    # job and run carry the exit status in a per-body table, not the framework
    # launcher/submission table, so their failed ids come from a body-to-launcher
    # mapping (see _knit_remove_failed_ids_body_mapped): job bodies are kind "job",
    # run (app) bodies are kind "app".
    local -a mapped=()
    case "${kind}" in
        job)
            _knit_remove_failed_ids_body_mapped mapped job
            # A job hard-killed mid-body records no body row, so the exit-status
            # scan in _knit_remove_failed_ids_body_mapped cannot see it. Reconcile
            # honestly flips such a stranded submission to state "failed"; union
            # those rows in so "remove job --failed" reaches them too.
            local -a state_failed=()
            _knit_remove_append_ids state_failed \
                "SELECT id FROM ${_KNIT_JOBS_TABLE} WHERE state='failed';"
            __knit_ret=("${mapped[@]}" "${state_failed[@]}")
            return 0 ;;
        run)
            _knit_remove_failed_ids_body_mapped mapped app
            __knit_ret=("${mapped[@]}")
            return 0 ;;
    esac
    local -a tables=() out=()
    _knit_remove_tables_of_kind tables "${kind}"
    _knit_remove_append_failed_ids out "${tables[@]}"
    __knit_ret=("${out[@]}")
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_failed_ids_body_mapped()
#
# The failed launcher/submission ids for a body-table kind (job, run). The numeric
# exit status of a job or a run lives in its per-body table, not in the jobs/runs
# launcher table (which is carved out of exit-status recording), so this finds the
# failed rows in the body tables of the given body kind ("job" bodies for a job,
# "app" bodies for a run) and maps each up to the launcher/submission that called
# it, via the call edge (source invoked target). The mapping is the same one
# _knit_remove_resolve_by_type uses to turn a body table into its submissions. A
# job/run whose body returned zero (a tolerated failure inside it) is therefore not
# itself failed. Bootstrap-gated.
#
# @param[out] __knit_ret  Name of the array to fill with launcher/submission ids.
# @param[in]  body_kind   The owning-command kind of the body tables ("job"/"app").
# ------------------------------------------------------------------------------
_knit_remove_failed_ids_body_mapped() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1; shift
    local body_kind="$1"
    __knit_ret=()
    _knit_is_bootstrapped || return 0
    local -a body_tables=() failed_bodies=()
    _knit_remove_registry_tables_of_kind body_tables "${body_kind}"
    _knit_remove_append_failed_ids failed_bodies "${body_tables[@]}"
    (( ${#failed_bodies[@]} == 0 )) && return 0
    local in_list
    _knit_remove_id_in_list in_list "${failed_bodies[@]}"
    [[ -z "${in_list}" ]] && return 0
    local -a out=()
    _knit_remove_append_ids out \
        "SELECT DISTINCT source_id FROM ${_KNIT_PROV_TABLE} WHERE edge_type='call' AND source_id != '' AND target_id IN (${in_list});"
    __knit_ret=("${out[@]}")
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_toplevel()
#
# Body of the top-level "remove" command. With --failed it erases every failed
# invocation (a non-zero recorded exit status) and, under --from-root, the whole
# lineage that contains them --- so a job is erased because a run inside it failed.
# Without --failed there is nothing to do (a subcommand such as "remove job"
# dispatches before this body ever runs): point the user at the subcommands and
# the flag.
#
# @param[in] ... The command invocation arguments.
# ------------------------------------------------------------------------------
_knit_remove_toplevel() {
    local failed
    failed="$(knit_get_parameter "failed" "$@")" || failed="false"
    if [[ "${failed}" != "true" ]]; then
        knit_fatal "remove: name what to erase --- a subcommand (e.g. \"remove job --id ...\") or --failed. See \"remove --help\"."
    fi
    local -a starting=()
    _knit_remove_failed_ids starting
    if [[ ${#starting[@]} -eq 0 ]]; then
        knit_info "remove --failed: no failed invocations recorded; nothing to erase."
        return 0
    fi
    _knit_remove_erase_selection starting "$@"
}

# ------------------------------------------------------------------------------
# Registration of the remove command group. Its subcommands (setup / resource /
# job / run / command / artifact / claim) are registered lazily by
# _knit_remove_discover the first time any of them is reached.
# ------------------------------------------------------------------------------
knit_register remove _knit_remove_toplevel \
    "Erase recorded entities and their provenance from the database."
_knit_is_builtin
knit_without_provenance
knit_with_flag "failed" \
    "Erase every failed invocation (a non-zero recorded exit status); add --from-root to also erase the jobs that contain them."
_knit_remove_declare_flags
knit_with_subcommand_discovery _knit_remove_discover
knit_done

# ------------------------------------------------------------------------------
# @fn _knit_remove_setup()
#
# Body of 'remove setup': delegate to the shared dispatch (resolve, close, refuse,
# report, confirm, and delete) for the setup kind.
#
# @param[in] ... The command invocation arguments.
# ------------------------------------------------------------------------------
_knit_remove_setup() {
    _knit_remove_dispatch "setup" id name type -- "$@"
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_resource()
#
# Body of 'remove resource': delegate to the shared dispatch (resolve, close,
# refuse, report, confirm, and delete) for the resource kind.
#
# @param[in] ... The command invocation arguments.
# ------------------------------------------------------------------------------
_knit_remove_resource() {
    _knit_remove_dispatch "resource" id name type -- "$@"
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_job()
#
# Body of 'remove job': delegate to the shared dispatch (resolve, close, refuse,
# report, confirm, and delete) for the job kind. The setup and resource the job
# used are not followed (their used_by edges point INTO the job).
#
# @param[in] ... The command invocation arguments.
# ------------------------------------------------------------------------------
_knit_remove_job() {
    _knit_remove_dispatch "job" id name type group -- "$@"
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_run()
#
# Body of 'remove run': delegate to the shared dispatch (resolve, close, refuse,
# report, confirm, and delete) for the run kind. A run is one unit: the launch row
# (runs) and the app row it called (reached through the run -> run:<app> call edge
# in the downward closure), mirroring how 'remove job' erases the submission and
# its body. Selecting a run whose enclosing job is kept is refused (the job's call
# edge would dangle).
#
# @param[in] ... The command invocation arguments.
# ------------------------------------------------------------------------------
_knit_remove_run() {
    _knit_remove_dispatch "run" id type -- "$@"
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_command()
#
# Body of 'remove command': delegate to the shared dispatch (resolve, close,
# refuse, report, confirm, and delete) for the command kind (also covers wrappers).
#
# @param[in] ... The command invocation arguments.
# ------------------------------------------------------------------------------
_knit_remove_command() {
    _knit_remove_dispatch "command" id type -- "$@"
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_artifact()
#
# Body of 'remove artifact': delegate to the shared dispatch (resolve, close,
# refuse, report, confirm, and delete) for the artifact kind. Naming an artifact on
# its own is refused (its producer is kept); it is meaningful only with
# --from-root, which erases the whole lineage.
#
# @param[in] ... The command invocation arguments.
# ------------------------------------------------------------------------------
_knit_remove_artifact() {
    _knit_remove_dispatch "artifact" id path -- "$@"
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_claim()
#
# Body of 'remove claim': delegate to the shared dispatch (resolve, close,
# report, confirm, and delete) for the claim kind. A claim evaluation is out of
# the campaign graph (no call/produced edges), so the downward closure is just
# the selected rows and no refusal can fire; selecting by --type clears a whole
# claim's table (every recorded evaluation of that claim).
#
# @param[in] ... The command invocation arguments.
# ------------------------------------------------------------------------------
_knit_remove_claim() {
    _knit_remove_dispatch "claim" id type -- "$@"
}

# ------------------------------------------------------------------------------
# @fn _knit_remove_discover()
#
# Register the remove subcommands (setup / resource / job / run / command /
# artifact / claim). Called lazily by the framework the first time a remove
# subcommand is resolved, listed in "--help", or walked by "describe".
#
# @param[in] parent The parent command's display name (unused).
# ------------------------------------------------------------------------------
_knit_remove_discover() {
    knit_register "remove:setup" _knit_remove_setup \
        "Erase a setup instance and everything that used it."
    _knit_is_builtin
    knit_without_provenance
    _knit_remove_declare_selectors "setup" id name type
    _knit_remove_declare_flags
    _knit_remove_declare_failed_flag
    knit_done

    knit_register "remove:resource" _knit_remove_resource \
        "Erase a fetched resource instance and everything that used it."
    _knit_is_builtin
    knit_without_provenance
    _knit_remove_declare_selectors "resource" id name type
    _knit_remove_declare_flags
    _knit_remove_declare_failed_flag
    knit_done

    knit_register "remove:job" _knit_remove_job \
        "Erase a job (submission and body); the setup and resource it used stay."
    _knit_is_builtin
    knit_without_provenance
    _knit_remove_declare_selectors "job" id name type group
    _knit_remove_declare_flags
    _knit_remove_declare_failed_flag
    knit_done

    knit_register "remove:run" _knit_remove_run \
        "Erase a run (its launch row and the app row); the enclosing job stays."
    _knit_is_builtin
    knit_without_provenance
    _knit_remove_declare_selectors "run" id type
    _knit_remove_declare_flags
    _knit_remove_declare_failed_flag
    knit_done

    knit_register "remove:command" _knit_remove_command \
        "Erase a plain command invocation row (also covers wrapper rows)."
    _knit_is_builtin
    knit_without_provenance
    _knit_remove_declare_selectors "command" id type
    _knit_remove_declare_flags
    _knit_remove_declare_failed_flag
    knit_done

    knit_register "remove:artifact" _knit_remove_artifact \
        "Name a produced artifact directly; meaningful only with --from-root."
    _knit_is_builtin
    knit_without_provenance
    _knit_remove_declare_selectors "artifact" id path
    _knit_remove_declare_flags
    knit_done

    knit_register "remove:claim" _knit_remove_claim \
        "Erase a recorded claim evaluation (--id) or a whole claim's ledger (--type)."
    _knit_is_builtin
    knit_without_provenance
    _knit_remove_declare_selectors "claim" id type
    _knit_remove_declare_flags
    knit_done
}
