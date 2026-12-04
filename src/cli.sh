#!/bin/bash

## @file cli.sh

# ------------------------------------------------------------------------------
# List of registered commands.
# ------------------------------------------------------------------------------
declare -gA _KNIT_COMMANDS

# ------------------------------------------------------------------------------
# Top-level commands (those with no parent), in registration order. Together
# with the per-command "_KNIT_CMD_<cmd>_subcommands" arrays this forms an
# explicit command-tree adjacency so help/describe can traverse the tree in
# declaration order without deriving it from prefix-matching _KNIT_COMMANDS.
# ------------------------------------------------------------------------------
declare -ga _KNIT_ROOT_COMMANDS=()

# ------------------------------------------------------------------------------
# Set of defined parameter set names (normalized).
# ------------------------------------------------------------------------------
declare -gA _KNIT_PARAMETER_SETS

# ------------------------------------------------------------------------------
# Stack of currently-executing command names (mangled). Used by knit_output.
# ------------------------------------------------------------------------------
declare -ga _KNIT_EXECUTING_COMMAND=()

# ------------------------------------------------------------------------------
# Stack of resolved row ids, parallel to _KNIT_EXECUTING_COMMAND: entry i holds
# the id that frame i's invocation will record. The id is resolved when the frame
# is pushed (so a nested callee can read its caller's id while the caller's body
# still runs) and read back by _knit_record_invocation, so the id a callee saw as
# its edge source is exactly the id the caller records. knit_set_row_id updates
# the top entry so an explicit id and the recorded id never diverge.
# ------------------------------------------------------------------------------
declare -ga _KNIT_EXECUTING_ROW_ID=()

# ------------------------------------------------------------------------------
# Stack of start timestamps, parallel to _KNIT_EXECUTING_COMMAND: entry i holds
# the epoch seconds captured when frame i was pushed (before its body ran).
# _knit_record_invocation reads the top entry as the call edge's start_time and
# pairs it with an end_time captured at record time (after the body and
# after-callbacks), so an invocation's duration is a plain subtraction.
# ------------------------------------------------------------------------------
declare -ga _KNIT_EXECUTING_START_TIME=()

# ------------------------------------------------------------------------------
# Completion timestamp of the current invocation, captured after its body and
# after-callbacks but before any output checksum is computed, so hashing a
# (possibly large) output is excluded from the recorded duration. When non-empty
# _knit_record_invocation uses it as the call edge's end_time instead of reading
# the clock itself; it is read once and cleared, so the eager and wrapper record
# paths (which never set it) keep capturing the clock at record time.
# ------------------------------------------------------------------------------
declare -g _KNIT_INVOCATION_END_TIME=""

# ------------------------------------------------------------------------------
# Exit status of the current invocation's body, captured after it returns. When
# non-empty _knit_record_invocation writes it into the row's reserved
# "__exit_status__" column (for a command whose table has that column); it is read
# once and cleared, so the eager record path (which never sets it) leaves the
# column NULL until the outcome is known and updated separately.
# ------------------------------------------------------------------------------
declare -g _KNIT_INVOCATION_EXIT_STATUS=""

# ------------------------------------------------------------------------------
# Raw (pre-expansion) arguments of the current command invocation. Set by
# _knit_invoke_command from the exact tokens the user typed, before optional
# defaults and flag values are spliced in, so a command body can tell an option
# the user typed apart from one that took its default. Read it with
# _knit_arg_was_provided.
#
# The array is overwritten at the start of every invocation, including nested
# ones. A command body that runs nested commands (for example "bootstrap", which
# calls "knit setup" and "metadata store") MUST copy this global into a local at
# the very top of its body, before any nested call, or the nested call overwrites
# it. This is the copy-immediately contract.
# ------------------------------------------------------------------------------
declare -ga _KNIT_INVOCATION_RAW_ARGS=()

# ------------------------------------------------------------------------------
# @var _KNIT_INVOCATION_ARGS
#
# The editable, EXPANDED argument list (defaults and flag values spliced in) of
# the command whose before-callbacks are currently running. The invoker publishes
# it just before the before-callback phase of a normal command and reads any edit
# back into the args it then passes to the body (and records), so a before-callback
# can edit what the body sees via knit_set_invocation_args / knit_set_parameter.
# Saved and restored around every invocation so a nested command does not corrupt
# an enclosing edit; empty outside a before-callback. Distinct from
# _KNIT_INVOCATION_RAW_ARGS (the raw, pre-expansion, read-only tokens).
# ------------------------------------------------------------------------------
declare -ga _KNIT_INVOCATION_ARGS=()

# ------------------------------------------------------------------------------
# @var _KNIT_INVOCATION_CMD
#
# The mangled name of the command whose before-callbacks are currently running,
# published alongside _KNIT_INVOCATION_ARGS. knit_set_parameter reads it to
# validate that a name is a declared parameter of that command. Empty outside a
# (non-wrapper) command's before-callback phase.
# ------------------------------------------------------------------------------
declare -g _KNIT_INVOCATION_CMD=""

# ------------------------------------------------------------------------------
# Stack of call-site aliases, parallel to _KNIT_EXECUTING_COMMAND: entry i holds
# the alias knit_as named frame i's invocation with, or empty for a plain call.
# Captured when the frame is pushed (from _KNIT_CALL_ALIAS, which knit_as sets
# just before delegating) and read back by _knit_record_invocation, which writes
# it to the frame's "call" edge alias column. Per-frame, so an alias on a
# dispatcher call never leaks onto the nested edges its body records.
# ------------------------------------------------------------------------------
declare -ga _KNIT_EXECUTING_ALIAS=()

# ------------------------------------------------------------------------------
# One-shot call-site alias for the next command invocation. knit_as sets it (to
# the user-supplied alias) immediately before delegating to knit; the first
# _knit_invoke_command it reaches captures it into _KNIT_EXECUTING_ALIAS and
# clears it, so exactly one edge — the directly named call — carries the alias.
# ------------------------------------------------------------------------------
declare -g _KNIT_CALL_ALIAS=""

# ------------------------------------------------------------------------------
# Set of call-site aliases already used within each invocation, so knit_as can
# reject a reused alias (which would make two edges indistinguishable in a
# query). Keyed by "<parent-row-id>:<alias>", where the parent row id scopes the
# alias to the calling invocation (empty for a root-level call).
# ------------------------------------------------------------------------------
declare -gA _KNIT_USED_ALIASES=()

# ------------------------------------------------------------------------------
# Row id of the most recently recorded invocation. Exposed so a dispatcher can
# learn the id resolved for a body it invoked, after that body returns and its
# entry has been popped off _KNIT_EXECUTING_ROW_ID. knit setup uses it to write
# the setup body's row id to .setup.id, so a later consumer can record a "used_by"
# edge to the setup by id rather than by matching directory paths.
# ------------------------------------------------------------------------------
declare -g _KNIT_LAST_ROW_ID=""

# ------------------------------------------------------------------------------
# Single-use row ids injected for a command about to be invoked, keyed by mangled
# command name. _knit_resolve_row_id consumes (and removes) the entry when it
# pushes that command's frame, so the frame adopts the given id. Unlike
# _KNIT_CMD_<cmd>_row_id (which _knit_invoke_command unsets per invocation to
# clear stale state, so it cannot carry an id in from outside the frame), this map
# is untouched by that reset. The `knit run` worker uses it on rank 0 to make the
# per-app row record under the id the dispatcher pre-minted (KNIT_RUN_APP_ROW_ID).
# ------------------------------------------------------------------------------
declare -gA _KNIT_INJECTED_ROW_ID=()

# ------------------------------------------------------------------------------
# @var KNIT_LAST_COMMAND_UUID
#
# Id of the data row the most recent command recorded in this process. Set by any
# command that writes a data row (a command that declared a table): after a
# `knit submit` it names the "jobs" row, after a `knit run` the "runs" row, after
# a `metadata store` the "metadata" row, and so on. Together with
# KNIT_LAST_COMMAND_TABLE it lets a caller address the row a command it just
# invoked recorded. A table-less (provenance-only) command leaves it untouched.
# Plain shell global, not exported.
# ------------------------------------------------------------------------------
declare -g KNIT_LAST_COMMAND_UUID=""

# ------------------------------------------------------------------------------
# @var KNIT_LAST_COMMAND_TABLE
#
# Table the most recent command recorded its data row in (see
# KNIT_LAST_COMMAND_UUID). Plain shell global, not exported.
# ------------------------------------------------------------------------------
declare -g KNIT_LAST_COMMAND_TABLE=""

# ------------------------------------------------------------------------------
# When non-empty, output recording is suppressed: knit_output discards its value
# (with a warning) and _knit_record_invocation records no row. This is a generic
# recording concept (the CLI layer stays unaware of MPI); the `knit run` per-rank
# worker sets it on every rank but rank 0, so a run's outputs and per-app row are
# recorded exactly once even though every rank re-enters the app command.
# ------------------------------------------------------------------------------
declare -g _KNIT_RECORDING_SUPPRESSED=""

# ------------------------------------------------------------------------------
# @fn knit_empty()
#
# Empty function to register commands with no behaviors.
# ------------------------------------------------------------------------------
knit_empty() {
    :
}

# ------------------------------------------------------------------------------
# @fn _knit_command_mangle()
#
# Mangles a command, i.e. converts "command:subcommand:subcommand" into
# "command__1__subcommand__1__subcommand" so the name can be used in variable
# names. Also converts spaces into __1__.
#
# Hyphens are folded to underscores first, so a hyphen and an underscore in a
# command name name the same command (the canonical, Bash-safe identity uses the
# underscore), the same way hyphens and underscores are interchangeable in
# parameter names.
#
# The result is returned through a caller-named variable (nameref) so the
# registration hot path pays no subshell fork. The body is pure Bash (no sed),
# which is far cheaper: this runs once per command and parameter at load time.
#
# @param[out] __knit_ret Name of the variable to hold the mangled command.
# @param[in] cmd Command to mangle (remaining arguments are joined with spaces).
# ------------------------------------------------------------------------------
_knit_command_mangle() {
    local -n __knit_ret=$1; shift
    local __knit_mangle="$*"
    __knit_mangle="${__knit_mangle//-/_}"
    # Collapse runs of ":" and space separators into a single "__1__", the same
    # as the previous "s/[: ]+/__1__/g": fold ":" to space, then split on
    # whitespace (which drops empty fields) and rejoin with "__1__".
    __knit_mangle="${__knit_mangle//:/ }"
    local -a __knit_parts
    read -ra __knit_parts <<< "${__knit_mangle}"
    local __knit_out="" __knit_part
    for __knit_part in "${__knit_parts[@]}"; do
        __knit_out+="${__knit_out:+__1__}${__knit_part}"
    done
    __knit_ret="${__knit_out}"
}

# ------------------------------------------------------------------------------
# @fn _knit_command_demangle()
#
# Demangles a command, i.e. converts "command__1__subcommand__1__subcommand"
# back into "command:subcommand:subcommand".
#
# @param[in] cmd Command to demangle.
# ------------------------------------------------------------------------------
_knit_command_demangle() {
    local cmd="$1"
    local demangled="${cmd//__1__/:}"
    printf "%s" "${demangled}"
}

# ------------------------------------------------------------------------------
# @fn _knit_command_display()
#
# Rebuilds the human-readable name of a command from the registered spelling of
# each of its segments. Unlike _knit_command_demangle, which returns the
# canonical (underscore) identity, this restores the spelling the user wrote at
# registration (which may contain a hyphen), the same way a parameter keeps its
# registered spelling in "--help".
#
# The mangled name is split into its "__1__"-separated prefixes; each prefix's
# stored display basename (_KNIT_CMD_<prefix>_display) is looked up and the
# basenames are joined with ":". A prefix with no stored basename (which should
# not happen, since a parent is always registered before its child) falls back
# to its canonical segment.
#
# The result is returned through a caller-named variable (nameref) so the
# registration and "--help" paths pay no subshell fork.
#
# @param[out] __knit_ret Name of the variable to hold the display name.
# @param[in] cmd Command to render (mangled name).
# ------------------------------------------------------------------------------
_knit_command_display() {
    local -n __knit_ret=$1; shift
    local cmd="$1"
    # "__knit_display" is prefixed because a caller may pass its own "display"
    # variable as the output argument; a plain "display" local would shadow it.
    local __knit_display="" prefix="" rest="${cmd}"
    local seg basename_var seg_display
    while [[ -n "${rest}" ]]; do
        if [[ "${rest}" == *"__1__"* ]]; then
            seg="${rest%%__1__*}"
            rest="${rest#*__1__}"
        else
            seg="${rest}"
            rest=""
        fi
        if [[ -n "${prefix}" ]]; then
            prefix="${prefix}__1__${seg}"
        else
            prefix="${seg}"
        fi
        basename_var="_KNIT_CMD_${prefix}_display"
        seg_display="${!basename_var:-${seg}}"
        if [[ -n "${__knit_display}" ]]; then
            __knit_display="${__knit_display}:${seg_display}"
        else
            __knit_display="${seg_display}"
        fi
    done
    __knit_ret="${__knit_display}"
}

# ------------------------------------------------------------------------------
# @fn _knit_command_with_space()
#
# Prints a mangled command (or a command with ":" in it) with spaces between
# subcommands.
#
# @param[in] cmd Command to print with spaces.
# ------------------------------------------------------------------------------
_knit_command_with_space() {
    local cmd="${1//__1__/ }"
    printf "%s\n" "${cmd//:/ }"
}

# ------------------------------------------------------------------------------
# @fn _knit_name_normalize()
#
# Normalizes a parameter or command name, i.e. converts its hyphens into
# underscores.
#
# The result is returned through a caller-named variable (nameref) so the
# registration hot path (this runs once per parameter and command) pays no
# subshell fork. A plain temp holds the delegated result rather than passing the
# output nameref straight through, which would risk a circular name reference.
#
# @param[out] __knit_ret Name of the variable to hold the normalized name.
# @param[in] name Name to normalize.
# ------------------------------------------------------------------------------
_knit_name_normalize() {
    local -n __knit_ret=$1
    local __knit_norm
    _knit_str_hyphens_to_underscores __knit_norm "$2"
    __knit_ret="${__knit_norm}"
}

# ------------------------------------------------------------------------------
# @fn _knit_arg_name()
#
# Extract the normalized parameter name from a command-line token into a nameref
# output. The token may be given as "--name" or "--name=value"; the leading "--"
# and any "=value" suffix are stripped and hyphens are converted to underscores.
# This is the single place where the "=value" form is recognized, so registered
# commands and plain helper functions (via knit_get_parameter /
# knit_check_arguments) accept it consistently.
#
# The caller is responsible for only passing tokens that start with "--"; bare
# values must not be passed, otherwise they may be mistaken for parameter names.
#
# Returns through a nameref rather than stdout: it is called once per scanned
# argument on hot paths (registration, argument expansion), so the stdout form
# forked a subshell per call.
#
# @param[out] __knit_ret Variable receiving the normalized name.
# @param[in]  token      A raw argument token starting with "--".
# ------------------------------------------------------------------------------
_knit_arg_name() {
    # Write directly to the nameref with no intermediate local: a caller may pass
    # an output variable named "name" (knit_check_arguments and
    # __knit_expand_command_arguments do), which an internal "local name" would
    # shadow — the nameref would then alias our own local, not the caller's.
    local -n __knit_ret=$1
    __knit_ret="${2#--}"
    __knit_ret="${__knit_ret%%=*}"
    __knit_ret="${__knit_ret//-/_}"
}

# ------------------------------------------------------------------------------
# @fn _knit_arg_was_provided()
#
# Report whether a named option appears among a command invocation's raw
# arguments. Used to tell an option the user typed apart from one that took its
# default: the CLI engine splices optional defaults and flag values into the
# argument list before a command body runs, so the body cannot see the raw
# command line except through the tokens _knit_invoke_command publishes in
# _KNIT_INVOCATION_RAW_ARGS.
#
# The bare-flag form ("--name"), the separate-value form ("--name value"), and
# the joined form ("--name=value") are all recognized: only tokens starting with
# "--" are compared, by normalized name, so a following value token is never
# mistaken for the option. Hyphens and underscores in the option name are
# interchangeable. Scanning stops at a "--" token, so an option name that appears
# only after "--" (as an extra) does not count as provided.
#
# @param[in] name Option name, with or without the leading "--".
# @param[in] ...  Raw argument tokens to scan (typically "${_KNIT_INVOCATION_RAW_ARGS[@]}").
# ------------------------------------------------------------------------------
_knit_arg_was_provided() {
    local wanted
    _knit_str_hyphens_to_underscores wanted "${1#--}"
    shift
    local a
    for a in "$@"; do
        [[ "${a}" == "--" ]] && break
        [[ "${a}" == --* ]] || continue
        local aname; _knit_arg_name aname "${a}"
        [[ "${aname}" == "${wanted}" ]] && return 0
    done
    return 1
}

# ------------------------------------------------------------------------------
# @fn _knit_name_is_valid()
#
# Checks that a parameter or command name is valid, i.e. it has to start with a
# letter, followed by any number of alphanumerical characters and hyphens and
# underscores. The names "true", "false", "null", "and", "or", and "not" are
# reserved for use in --when constraint expressions and are not allowed.
#
# @param[in] param Parameter name to normalize.
# ------------------------------------------------------------------------------
_knit_name_is_valid() {
    if [[ ! "$1" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]*$ ]]; then
        return 1
    fi
    case "$1" in
        true|false|null|and|or|not) return 1 ;;
    esac
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_reserve_name()
#
# Reserve a declared name in a command's (or parameter set's) name space, failing
# if the name is already taken. Parameters, outputs, artifacts, and synthesized
# checksum columns all share one name space per command: a parameter and an output
# map to the same table column, an artifact is referred to by name at runtime, and
# every declared name must be unambiguous. This is the single place that enforces
# that, so a new kind of declaration only has to call it rather than test every
# other declaration set by hand.
#
# The name space lives in the associative array <ns>_names, mapping a normalized
# name to the lowercased kind that claimed it ("parameter", "output", "artifact",
# or "checksum column"). The map is created together with the command / parameter
# set, so it always exists here. On a clash the message distinguishes a same-kind
# redeclaration ("already declared") from a cross-kind collision ("collides with a
# declared <kind>").
#
# @param[in] ns           Namespace prefix ("_KNIT_CMD_<cmd>" or
#                         "_KNIT_PSET_<name>").
# @param[in] context_name Human-readable command / parameter set name for messages.
# @param[in] kind         Capitalized kind of the incoming name ("Parameter",
#                         "Output", "Artifact", or "Checksum column").
# @param[in] display      Un-normalized name as written, for messages.
# @param[in] normalized   Normalized name to reserve.
# ------------------------------------------------------------------------------
_knit_reserve_name() {
    local ns="$1"
    local context_name="$2"
    local kind="$3"
    local display="$4"
    local normalized="$5"
    # "__exit_status__" is a framework-reserved column (the per-invocation exit
    # status recorded for every eligible command; see _knit_db_setup_table), so a
    # user declaration cannot claim it. ("id" is not reserved here: it is a valid
    # parameter name for table-less commands such as "knit job status --id".)
    if [[ "${normalized}" == "__exit_status__" ]]; then
        knit_fatal "${kind} \"${display}\" uses the reserved name \"__exit_status__\" for \"${context_name}\"."
    fi
    # shellcheck disable=SC2178 # nameref to associative array
    local -n _knit_names_map="${ns}_names"
    if [[ -v _knit_names_map["${normalized}"] ]]; then
        local existing="${_knit_names_map["${normalized}"]}"
        if [[ "${kind,,}" == "${existing}" ]]; then
            knit_fatal "${kind} \"${display}\" already declared for \"${context_name}\"."
        fi
        knit_fatal "${kind} \"${display}\" collides with a declared ${existing} of \"${context_name}\"."
    fi
    _knit_names_map["${normalized}"]="${kind,,}"
}

# ------------------------------------------------------------------------------
# @fn _knit_param_check_declaration()
#
# This function carries out all the checks for a parameter to be declared by
# knit_with_required/optional/flag. The parameter name must include a type
# annotation in the form "name:type" (e.g. "width:integer").
#
# @param[in] suffix Suffix ("required", "optional", or "flag") to use for variables.
# @param[in] param Parameter name followed by ":type".
# @param[in] description Description of the parameter.
# ------------------------------------------------------------------------------
_knit_param_check_declaration() {
    local suffix="$1"
    local param="$2"
    local description="$3"

    if [[ ! -v _KNIT_CURRENT_COMMAND ]] && [[ ! -v _KNIT_CURRENT_PARAMETER_SET ]]; then
        knit_fatal "knit_with_${suffix} should be used after a call to \"knit_register\" or \"knit_parameter_set\"."
    fi
    knit_reject_if_wrapper "knit_with_${suffix}"

    # Extract name and type from "name:type" format (flags are implicitly boolean)
    local param_name param_type
    if [[ "${suffix}" == "flag" ]]; then
        param_name="${param}"
        param_type="boolean"
    elif [[ "${param}" == *:* ]]; then
        param_name="${param%%:*}"
        param_type="${param#*:}"
    else
        knit_fatal "Parameter \"${param}\" is missing a type annotation (expected \"name:type\")."
    fi

    if ! _knit_name_is_valid "${param_name}"; then
        knit_fatal "Parameter \"${param_name}\" does not have a valid name."
    fi

    if ! knit_type_exists "${param_type}"; then
        knit_fatal "Parameter \"${param_name}\" has unknown type \"${param_type}\"."
    fi

    if [ -z "${description}" ]; then
        knit_warning "Not describing parameter \"${param_name}\" undermines its understandability."
    fi

    local context_name ns
    if [[ -v _KNIT_CURRENT_PARAMETER_SET ]]; then
        context_name="${_KNIT_CURRENT_PARAMETER_SET}"
        ns="_KNIT_PSET_${_KNIT_CURRENT_PARAMETER_SET}"
    else
        _knit_command_display context_name "${_KNIT_CURRENT_COMMAND}"
        ns="_KNIT_CMD_${_KNIT_CURRENT_COMMAND}"
    fi
    local normalized
    _knit_name_normalize normalized "${param_name}"

    # Every declared name (parameter, output, artifact, or synthesized checksum
    # column) shares one name space, so a single reservation both rejects a
    # duplicate parameter and rejects a clash with an output, an artifact, or a
    # checksum column. A parameter set has only parameters, but the shared name
    # space handles that case with no special casing.
    _knit_reserve_name "${ns}" "${context_name}" "Parameter" "${param_name}" "${normalized}"
}

# ------------------------------------------------------------------------------
# @fn _knit_param_description()
#
# This function returns the description of a parameter for a given command.
#
# @param[out] __knit_ret Name of the variable to hold the description.
# @param[in] cmd Command to which the parameter belongs (must be mangled).
# @param[in] param Name of the parameter (must be normalized).
# ------------------------------------------------------------------------------
_knit_param_description() {
    local -n __knit_ret=$1
    # Build the backing variable name inline (mirrors the registration scheme)
    # so this stays fork-free on the describe hot path.
    local __var="_KNIT_CMD_${2}_2_${3}_description"
    __knit_ret="${!__var}"
}

# ------------------------------------------------------------------------------
# @fn _knit_param_default()
#
# This function returns the default value of a parameter for a given command.
#
# @param[out] __knit_ret Name of the variable to hold the default value.
# @param[in] cmd Command to which the parameter belongs (must be mangled).
# @param[in] param Name of the parameter (must be normalized).
# ------------------------------------------------------------------------------
_knit_param_default() {
    local -n __knit_ret=$1
    local __var="_KNIT_CMD_${2}_2_${3}_default"
    __knit_ret="${!__var}"
}

# ------------------------------------------------------------------------------
# @fn _knit_resolve_default()
#
# Resolve a declared default value into the value actually used when an optional
# parameter is not provided. A default written as "ENV[NAME]" means "fall back to
# the value of the NAME environment variable"; it resolves to that variable's
# current value (the empty string when the variable is unset). Any other string,
# including one that merely looks like ENV[...] but does not name a valid shell
# variable, is returned unchanged, so ordinary defaults keep their literal value.
#
# @param[in] raw Raw default value as declared with knit_with_optional.
# ------------------------------------------------------------------------------
_knit_resolve_default() {
    local raw="$1"
    if [[ "${raw}" =~ ^ENV\[([A-Za-z_][A-Za-z0-9_]*)\]$ ]]; then
        local name="${BASH_REMATCH[1]}"
        printf "%s" "${!name-}"
    else
        printf "%s" "${raw}"
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_param_type()
#
# This function returns the type of a parameter for a given command.
#
# @param[out] __knit_ret Name of the variable to hold the type.
# @param[in] cmd Command to which the parameter belongs (must be mangled).
# @param[in] param Name of the parameter (must be normalized).
# ------------------------------------------------------------------------------
_knit_param_type() {
    local -n __knit_ret=$1
    local __var="_KNIT_CMD_${2}_2_${3}_type"
    __knit_ret="${!__var}"
}

# ------------------------------------------------------------------------------
# @fn knit_parameter_type()
#
# Public accessor for the declared type of a command's parameter. The parameter
# name is normalized (hyphens and underscores are interchangeable). Returns the
# empty string and status 1 when the command has no such parameter. This is the
# stable surface the search proposers (and any plugin) use instead of reaching
# into the _KNIT_CMD_<cmd>_2_<param>_type internals.
#
# @param[out] __knit_ret Name of the variable to hold the type.
# @param[in] cmd Command the parameter belongs to (the mangled/registered name).
# @param[in] param Parameter name (hyphen or underscore spelling).
# @return 0 if the parameter exists, 1 otherwise.
# ------------------------------------------------------------------------------
knit_parameter_type() {
    local -n __knit_ret=$1
    local __knit_param
    _knit_name_normalize __knit_param "$3"
    local __var="_KNIT_CMD_${2}_2_${__knit_param}_type"
    if [[ ! -v "${__var}" ]]; then
        __knit_ret=""
        return 1
    fi
    __knit_ret="${!__var}"
}

# ------------------------------------------------------------------------------
# @fn knit_command_parameters()
#
# Public accessor listing a command's parameter names (normalized), in
# declaration order: required first, then optional, then flags. This is the
# stable surface the search proposers use to discover which parameters a command
# has, instead of iterating the _KNIT_CMD_<cmd>_{required,optional,flags} sets.
#
# @param[out] __knit_ret Name of the array variable to populate.
# @param[in] cmd Command to list (the mangled/registered name).
# ------------------------------------------------------------------------------
knit_command_parameters() {
    local -n __knit_ret_params=$1
    local cmd="$2"
    __knit_ret_params=()
    local __knit_tmp category
    for category in required optional flags; do
        _knit_set_array __knit_tmp "_KNIT_CMD_${cmd}_${category}"
        __knit_ret_params+=("${__knit_tmp[@]}")
    done
}

# ------------------------------------------------------------------------------
# @fn knit_command_outputs()
#
# Public accessor listing a command's declared output names, in declaration
# order. This is the stable surface plugins use to discover which outputs a
# command produces instead of reaching into the _KNIT_CMD_<cmd>_outputs set
# directly.
#
# @param[out] __knit_ret Name of the array variable to populate.
# @param[in] cmd Command to list (the mangled/registered name).
# ------------------------------------------------------------------------------
knit_command_outputs() {
    local -n __knit_ret_outputs=$1
    __knit_ret_outputs=()
    _knit_set_array __knit_ret_outputs "_KNIT_CMD_${2}_outputs"
}

# ------------------------------------------------------------------------------
# @fn knit_command_table()
#
# Public accessor returning the table name declared for a command via
# knit_with_table. Returns an empty string when the command declared no table.
# This is the stable surface plugins use to learn which SQLite table holds a
# command's recorded rows.
#
# @param[out] __knit_ret Name of the variable to hold the table name.
# @param[in] cmd Command to query (the mangled/registered name).
# ------------------------------------------------------------------------------
knit_command_table() {
    local -n __knit_ret_table=$1
    local __table_var="_KNIT_CMD_${2}_table"
    __knit_ret_table="${!__table_var}"
}

# ------------------------------------------------------------------------------
# @fn knit_output_type()
#
# Public accessor for the declared type of a command's output. The output name
# is normalized (hyphens and underscores are interchangeable). Returns the empty
# string and status 1 when the command has no such output. This is the stable
# surface plugins use instead of reaching into the _KNIT_CMD_<cmd>_3_<out>_type
# internals.
#
# @param[out] __knit_ret Name of the variable to hold the type.
# @param[in] cmd Command the output belongs to (the mangled/registered name).
# @param[in] output Output name (hyphen or underscore spelling).
# @return 0 if the output exists, 1 otherwise.
# ------------------------------------------------------------------------------
knit_output_type() {
    local -n __knit_ret=$1
    local __norm
    _knit_name_normalize __norm "$3"
    local __var="_KNIT_CMD_${2}_3_${__norm}_type"
    if [[ ! -v "${__var}" ]]; then
        __knit_ret=""
        return 1
    fi
    __knit_ret="${!__var}"
}

# ------------------------------------------------------------------------------
# @fn _knit_output_description()
#
# This function returns the description of an output for a given command.
#
# @param[out] __knit_ret Name of the variable to hold the description.
# @param[in] cmd Command to which the output belongs (must be mangled).
# @param[in] output Name of the output (must be normalized).
# ------------------------------------------------------------------------------
_knit_output_description() {
    local -n __knit_ret=$1
    local __var="_KNIT_CMD_${2}_3_${3}_description"
    __knit_ret="${!__var}"
}

# ------------------------------------------------------------------------------
# @fn _knit_output_has_unset()
#
# Return 0 when an output declared an explicit "--unset <value>" fallback, 1 when
# it did not (in which case an unset output records SQL NULL). Only the recording
# path needs to tell these apart; a reader that just wants the fallback value uses
# _knit_output_unset_value, which yields the empty string when none was declared.
#
# @param[in] cmd Command to which the output belongs (must be mangled).
# @param[in] output Name of the output (must be normalized).
# ------------------------------------------------------------------------------
_knit_output_has_unset() {
    local __has_var="_KNIT_CMD_${1}_3_${2}_has_unset"
    [[ "${!__has_var}" == "true" ]]
}

# ------------------------------------------------------------------------------
# @fn _knit_output_unset_value()
#
# This function returns the "--unset <value>" fallback of an output for a given
# command — the value to record when the body did not set the output. When the
# output declared no fallback the result is the empty string; use
# _knit_output_has_unset to tell "no fallback" (record NULL) apart from an empty
# fallback.
#
# @param[out] __knit_ret Name of the variable to hold the fallback value.
# @param[in] cmd Command to which the output belongs (must be mangled).
# @param[in] output Name of the output (must be normalized).
# ------------------------------------------------------------------------------
_knit_output_unset_value() {
    local -n __knit_ret=$1
    local __val_var="_KNIT_CMD_${2}_3_${3}_unset"
    __knit_ret="${!__val_var}"
}

# ------------------------------------------------------------------------------
# @fn _knit_output_type()
#
# This function returns the type of an output for a given command.
#
# @param[out] __knit_ret Name of the variable to hold the output type.
# @param[in] cmd Command to which the output belongs (must be mangled).
# @param[in] output Name of the output (must be normalized).
# ------------------------------------------------------------------------------
_knit_output_type() {
    local -n __knit_ret=$1
    # Build the backing variable name inline (mirrors the registration scheme)
    # so this stays fork-free on the describe hot path (it is iterated over
    # every output of every command).
    local __type_var="_KNIT_CMD_${2}_3_${3}_type"
    __knit_ret="${!__type_var}"
}

# ------------------------------------------------------------------------------
# @fn _knit_command_get_parents()
#
# Takes a command in the form "aaa:bbb:ccc" or "aaa bbb ccc" or
# "aaa__1__bbb__1__cccc" and return the parent commands (e.g. "aaa:bbb" or
# "aaa bbb" or "aaa__1__bbb".
#
# @param[out] __knit_ret Name of the variable to hold the parent commands.
# @param[in] cmd Command name (colon/space/mangled).
# ------------------------------------------------------------------------------
_knit_command_get_parents() {
    local -n __knit_ret=$1; shift
    local __cmd="$*"
    __knit_ret=""
    if [[ "$__cmd" =~ ^(.*)([[:space:]]|:|__1__)[^[:space:]:]*$ ]]; then
        __knit_ret="${BASH_REMATCH[1]}"
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_command_get_last()
#
# Takes a command in the form "aaa:bbb:ccc" or "aaa bbb ccc" or
# "aaa__1__bbb__1__cccc" and return the last command (e.g. "ccc" in all the
# cases above).
#
# @param[out] __knit_ret Name of the variable to hold the last command.
# @param[in] cmd Command name (colon/space/mangled).
# ------------------------------------------------------------------------------
_knit_command_get_last() {
    local -n __knit_ret=$1; shift
    local __cmd="$*"
    if [[ "$__cmd" =~ (.*)([[:space:]]|:|__1__)([^[:space:]:]+)$ ]]; then
        __knit_ret="${BASH_REMATCH[3]}"
    else
        __knit_ret="${__cmd}"
    fi
}

# ------------------------------------------------------------------------------
# @fn knit_register()
#
# Register a function for use with a CLI. A call to this function should be
# followed by any number of knit_with_* calls, followed by the declaration of
# the function to register, then a call to knit_done.
#
# @param[in] cmd Command (demangled).
# @param[in] name Name of the function to register.
# @param[in] description Description of the command.
# ------------------------------------------------------------------------------
knit_register() {
    local demangled_cmd="$1"  # e.g. "command:subcommand"
    local name=$2 # e.g. "myfunction"
    if [[ -v _KNIT_CURRENT_COMMAND ]]; then
        knit_done
        knit_warning "You forgot to call \"knit_done\" after registering the previous command."
    fi
    knit_trace "Registering function \"${name}\" with command \"${demangled_cmd}\"."
    # A hyphen is accepted as input and folded to an underscore by the mangle
    # (see _knit_command_mangle); the first character must be a letter, digit, or
    # underscore. Colons separate nested command segments.
    if [[ ! "${demangled_cmd}" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_:-]*$ ]]; then
        knit_fatal "Invalid character found in command name \"${demangled_cmd}\"."
    fi
    local cmd
    _knit_command_mangle cmd "${demangled_cmd}"
    local parent_cmd
    _knit_command_get_parents parent_cmd "$cmd"
    if [ -n "${parent_cmd}" ]  &&  ! _knit_set_find _KNIT_COMMANDS "${parent_cmd}"; then
        knit_fatal "Cannot register command \"${demangled_cmd}\" because its parent has not been registered."
    fi
    if _knit_set_find _KNIT_COMMANDS "${cmd}"; then
        knit_fatal "Command \"${demangled_cmd}\" is already registered."
    fi
    _knit_set_add _KNIT_COMMANDS "${cmd}"
    # Record the command in the tree adjacency (registration order). Every
    # command gets an empty children array; each non-root command is appended to
    # its parent's array (which exists because the parent was registered first,
    # enforced above), and each parentless command to _KNIT_ROOT_COMMANDS. The
    # hidden "__main__" root is included there too (help filters it out; describe
    # lists it only under --include-hidden), so the top-level command list is
    # simply every parentless command.
    declare -ga "_KNIT_CMD_${cmd}_subcommands=()"
    if [[ -n "${parent_cmd}" ]]; then
        local -n _knit_parent_subs="_KNIT_CMD_${parent_cmd}_subcommands"
        _knit_parent_subs+=("${cmd}")
    else
        _KNIT_ROOT_COMMANDS+=("${cmd}")
    fi
    _knit_set_new "_KNIT_CMD_${cmd}_required"
    _knit_set_new "_KNIT_CMD_${cmd}_optional"
    _knit_set_new "_KNIT_CMD_${cmd}_flags"
    _knit_set_new "_KNIT_CMD_${cmd}_outputs"
    # The shared name space (normalized name -> claiming kind) behind
    # _knit_reserve_name; every declared parameter, output, artifact, and checksum
    # column reserves its name here.
    declare -gA "_KNIT_CMD_${cmd}_names=()"
    declare -gA "_KNIT_CMD_${cmd}_output_value"
    printf -v "_KNIT_CMD_${cmd}_function"        '%s' "${name}"
    printf -v "_KNIT_CMD_${cmd}_description"     '%s' "$3"
    printf -v "_KNIT_CMD_${cmd}_extra"           '%s' ''
    printf -v "_KNIT_CMD_${cmd}_dispatch"        '%s' ''
    printf -v "_KNIT_CMD_${cmd}_is_hidden"       '%s' 'false'
    printf -v "_KNIT_CMD_${cmd}_type"            '%s' 'command'
    printf -v "_KNIT_CMD_${cmd}_is_builtin"      '%s' 'false'
    printf -v "_KNIT_CMD_${cmd}_usable_before_bootstrap" '%s' 'false'
    printf -v "_KNIT_CMD_${cmd}_provenance"      '%s' ''
    declare -ga "_KNIT_CMD_${cmd}_before_cb"
    declare -ga "_KNIT_CMD_${cmd}_after_cb"
    declare -ga "_KNIT_CMD_${cmd}_notes"
    printf -v "_KNIT_CMD_${cmd}_subcommand_title" '%s' 'Subcommands'
    # Display basename: the command's own leaf segment as it was written (it may
    # contain a hyphen). _knit_command_display joins these across a nested path
    # to render the registered spelling, while the identity stays the underscore
    # form used for variable names, tables, and provenance labels.
    local display_basename
    _knit_command_get_last display_basename "${demangled_cmd}"
    printf -v "_KNIT_CMD_${cmd}_display" '%s' "${display_basename}"
    _KNIT_DONE_CBS=()
    _KNIT_CURRENT_FUNCTION="${name}"
    _KNIT_CURRENT_COMMAND="${cmd}"
    # Canonical (underscore) demangled name. The registered spelling, which may
    # contain hyphens, is preserved separately for display.
    _KNIT_CURRENT_COMMAND_DEMANGLED="${cmd//__1__/:}"
}

# ------------------------------------------------------------------------------
# @fn knit_done()
#
# Finishes to register a function or a parameter set.
# ------------------------------------------------------------------------------
knit_done() {
    if [[ -v _KNIT_CURRENT_PARAMETER_SET ]]; then
        unset _KNIT_CURRENT_PARAMETER_SET
        return 0
    fi
    # An enum-edit context (opened by knit_extend on an enum) carries no function
    # to validate and no done-callbacks to run; closing it just clears the state.
    if [[ -v _KNIT_CURRENT_ENUM ]]; then
        unset _KNIT_CURRENT_ENUM
        return 0
    fi
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_warning "\"knit_done\" called without a matching \"knit_register\"."
    fi
    local name="${_KNIT_CURRENT_FUNCTION}"
    if ! declare -F "${name}" > /dev/null; then
        knit_fatal "Function \"${name}\" being registered is not defined."
    fi
    local i
    for (( i=${#_KNIT_DONE_CBS[@]}-1; i>=0; i-- )); do
        # shellcheck disable=SC2209 # callback string pre-escaped with printf %q by knit_push_done_cb
        eval "${_KNIT_DONE_CBS[$i]}"
    done
    unset _KNIT_DONE_CBS
    unset _KNIT_CURRENT_FUNCTION
    unset _KNIT_CURRENT_COMMAND
    unset _KNIT_CURRENT_COMMAND_DEMANGLED
}

# ------------------------------------------------------------------------------
# @fn knit_extend()
#
# Reopen the registration context of an already-registered entity so the
# ordinary decorators apply to it again, then close the block with knit_done.
# This is the general primitive for growing an entity a plugin (or the core)
# already defined:
#
#   - A command, setup, job, app, or wrapper (all registered through
#     knit_register and sharing the same _KNIT_CMD_<name>_* state): the command
#     context (_KNIT_CURRENT_COMMAND / _FUNCTION / _DEMANGLED) is re-established
#     and _KNIT_DONE_CBS is reset, so subsequent knit_with_* / knit_run_* calls
#     append to the existing parameter sets and callback arrays. Any done
#     callbacks pushed in the extend block run at the closing knit_done; they
#     must be idempotent (knit_with_table's _knit_db_setup_table is — it is
#     create-or-migrate).
#   - An enum: an enum-edit context is established (see _KNIT_CURRENT_ENUM) so
#     knit_enum_value appends values to the existing enum.
#
# Example:
# ```
# knit_extend "bootstrap"                 # add an option + body hook to a command
# knit_with_optional "spack:string" "" "Spack ref to provision."
# knit_run_after _spack_bootstrap_after
# knit_done
#
# knit_extend "__scheduler__"             # add a value to an enum
# knit_enum_value "flux-nested"
# knit_done
# ```
#
# A name that resolves to neither a registered enum nor a registered command is
# a fatal. The enum namespace is consulted first, by the raw name, so an enum
# name that would be altered by command-name mangling is matched as written.
#
# @param[in] name Demangled command name or enum name to reopen.
# ------------------------------------------------------------------------------
knit_extend() {
    local name="$1"
    if [[ -v _KNIT_CURRENT_COMMAND ]] \
        || [[ -v _KNIT_CURRENT_ENUM ]] \
        || [[ -v _KNIT_CURRENT_PARAMETER_SET ]]; then
        knit_done
        knit_warning "You forgot to call \"knit_done\" after the previous registration."
    fi
    if [[ -v _KNIT_ENUMS["${name}"] ]]; then
        knit_trace "Reopening enum \"${name}\" for extension."
        _KNIT_CURRENT_ENUM="${name}"
        return 0
    fi
    local cmd
    _knit_command_mangle cmd "${name}"
    if _knit_set_find _KNIT_COMMANDS "${cmd}"; then
        knit_trace "Reopening command \"${name}\" for extension."
        _KNIT_DONE_CBS=()
        local -n _knit_fn_ref="_KNIT_CMD_${cmd}_function"
        _KNIT_CURRENT_FUNCTION="${_knit_fn_ref}"
        _KNIT_CURRENT_COMMAND="${cmd}"
        _KNIT_CURRENT_COMMAND_DEMANGLED="${cmd//__1__/:}"
        return 0
    fi
    knit_fatal "Cannot extend \"${name}\": no command or enum with that name is registered."
}

# ------------------------------------------------------------------------------
# @fn _knit_command_is_wrapper()
#
# Test whether a command is a wrapper, i.e. it was registered with
# knit_register_wrapper. A wrapper forwards its arguments verbatim to the
# underlying command and declares no parameters or outputs. Reads the command
# kind from the _KNIT_CMD_<cmd>_type field (see knit_register), which records the
# mutually-exclusive kind: "command" (plain, the default), "wrapper", "setup",
# "job", "app", or "resource".
#
# @param[in] cmd Command (mangled name) to test.
# @return 0 if the command is a wrapper, 1 otherwise.
# ------------------------------------------------------------------------------
_knit_command_is_wrapper() {
    local var="_KNIT_CMD_${1}_type"
    [[ "${!var:-}" == "wrapper" ]]
}

# ------------------------------------------------------------------------------
# @fn _knit_ensure_discovered()
#
# Run a command's subcommand discovery function (see
# knit_with_subcommand_discovery) if it has one and it has not run yet. A no-op
# for a command without a discovery function or whose function has already run,
# so every trigger (the resolver, "--help", "describe") may call it freely
# before reading the command's subcommands.
#
# The "_discovered" guard is set to "true" BEFORE the function is called, so a
# discovery function that (directly or through a callback) causes the same
# command to be resolved again does not run the function a second time.
#
# The function name is checked with "declare -F" when it is called (not at
# declaration time), because the function may be defined after the decorator. It
# is called in the current shell (never a subshell) with the command's display
# name as its first argument.
#
# @param[in] cmd Command (mangled name) whose discovery to ensure.
# ------------------------------------------------------------------------------
_knit_ensure_discovered() {
    local cmd="$1"
    local disc_var="_KNIT_CMD_${cmd}_subcommand_discovery"
    [[ -n "${!disc_var:-}" ]] || return 0            # no discovery function
    local done_var="_KNIT_CMD_${cmd}_discovered"
    [[ "${!done_var:-}" == "true" ]] && return 0     # already discovered
    printf -v "${done_var}" '%s' 'true'
    local fn="${!disc_var}"
    local display
    _knit_command_display display "${cmd}"
    if ! declare -F "${fn}" > /dev/null; then
        knit_fatal "Subcommand discovery function \"${fn}\" for command \"${display}\" is not defined."
    fi
    knit_trace "Discovering subcommands of \"${display}\" via \"${fn}\"."
    "${fn}" "${display}"
}

# ------------------------------------------------------------------------------
# @fn _knit_discover_ancestors()
#
# Ensure lazy subcommand discovery has run for every ancestor of a command, so
# the command resolves even when it arrives as a single pre-mangled (or colon)
# token rather than as separate tokens. The per-token resolver walk
# (_knit_invoke_command) already discovers along a separate-token path; this is
# the fallback for an internal caller that passes a whole command name in one
# argument, e.g. _knit_invoke_command "job__1__show__1__stdout".
#
# Walks the mangled prefix chain top-down (job -> job:show -> ...), running each
# existing ancestor's discovery function; each step may register the next level.
# A no-op for a top-level command (no ancestors) and for ancestors without a
# discovery function.
#
# @param[in] cmd Command (mangled name) whose ancestors to discover.
# ------------------------------------------------------------------------------
_knit_discover_ancestors() {
    local rest="$1"
    local prefix="" seg
    while [[ "${rest}" == *"__1__"* ]]; do
        seg="${rest%%__1__*}"
        rest="${rest#*__1__}"
        prefix="${prefix:+${prefix}__1__}${seg}"
        _knit_ensure_discovered "${prefix}"
    done
}

# ------------------------------------------------------------------------------
# @fn knit_register_wrapper()
#
# Register a wrapper command: a command that forwards all of its arguments
# verbatim to an underlying command (e.g. "knit spack ..." forwarding to the
# knit-installed spack). A wrapper differs from a regular command in that it:
#
#   1. cannot declare parameters or outputs (knit_with_required/optional/flag/
#      output/dispatch/parameter_set are fatal);
#   2. performs no argument validation, expansion, or --when checking;
#   3. forwards "$@" verbatim to <fn>, including "--help" and "--";
#   4. may declare a table with knit_with_table, in which case the whole
#      forwarded command line is recorded in a single "args" column;
#   5. may install before/after callbacks, which still run around <fn>.
#
# A call to this function must be followed by the definition of <fn>, an
# optional knit_with_table, and a call to knit_done.
#
# @param[in] name        Command name (used as the wrapper's invocation name).
# @param[in] fn          Name of the Bash function the wrapper forwards to.
# @param[in] description One-line description shown in "--help".
#
# Example:
# ```
# knit_register_wrapper "spack" "_knit_spack" "Wrapper for the spack command"
# _knit_spack() { spack "$@"; }
# knit_done
# ```
# ------------------------------------------------------------------------------
knit_register_wrapper() {
    local name="$1"
    local fn="$2"
    local description="$3"
    knit_register "${name}" "${fn}" "${description}"
    printf -v "_KNIT_CMD_${_KNIT_CURRENT_COMMAND}_type" '%s' 'wrapper'
}

# ------------------------------------------------------------------------------
# @fn knit_reject_if_wrapper()
#
# Fatal if the command currently being registered is a wrapper. Called by the
# declaration functions that a wrapper is not allowed to use (parameters,
# outputs, dispatch, parameter sets). A parameter-set definition is never a
# wrapper, so the check is skipped when no command is being registered.
#
# @param[in] directive Name of the calling directive (for the error message).
# ------------------------------------------------------------------------------
knit_reject_if_wrapper() {
    if [[ -v _KNIT_CURRENT_COMMAND ]] \
        && _knit_command_is_wrapper "${_KNIT_CURRENT_COMMAND}"; then
        knit_fatal "$1 cannot be used with a wrapper command (registered with knit_register_wrapper)."
    fi
}

# ------------------------------------------------------------------------------
# @fn knit_parameter_set()
#
# Begins the definition of a named parameter set. A call to this function should
# be followed by any number of knit_with_required, knit_with_optional, and
# knit_with_flag calls, then a call to knit_done. The resulting set can then be
# imported into one or more commands with knit_with_parameter_set.
#
# @param[in] name Name of the parameter set (letters, digits, hyphens, underscores).
# ------------------------------------------------------------------------------
knit_parameter_set() {
    local set_name="$1"
    if [[ -v _KNIT_CURRENT_COMMAND ]]; then
        knit_done
        knit_warning "You forgot to call \"knit_done\" before defining a parameter set."
    fi
    if [[ -v _KNIT_CURRENT_PARAMETER_SET ]]; then
        knit_fatal "Cannot define parameter set \"${set_name}\" inside another parameter set definition."
    fi
    if ! _knit_name_is_valid "${set_name}"; then
        knit_fatal "Parameter set name \"${set_name}\" is not valid."
    fi
    local normalized
    _knit_name_normalize normalized "${set_name}"
    if [[ -v "_KNIT_PARAMETER_SETS[${normalized}]" ]]; then
        knit_fatal "Parameter set \"${set_name}\" is already defined."
    fi
    _KNIT_PARAMETER_SETS["${normalized}"]=1
    _knit_set_new "_KNIT_PSET_${normalized}_required"
    _knit_set_new "_KNIT_PSET_${normalized}_optional"
    _knit_set_new "_KNIT_PSET_${normalized}_flags"
    # The shared name space behind _knit_reserve_name (see knit_register); a
    # parameter set holds only parameters, but reserves them the same way.
    declare -gA "_KNIT_PSET_${normalized}_names=()"
    _KNIT_CURRENT_PARAMETER_SET="${normalized}"
}

# ------------------------------------------------------------------------------
# @fn knit_hidden()
#
# Mark a command as hidden, i.e. it will not appear in usage help messages. This
# is the static, unconditional hide flag (the "_is_hidden" boolean), also read by
# _knit_provenance_enabled and describe, and it stands apart from the dynamic
# knit_hidden_if predicates.
#
# knit_hidden and knit_hidden_if are mutually exclusive per command (last-writer
# wins with a warning): calling knit_hidden after one or more knit_hidden_if
# statements shadows them, so it emits a warning, sets the static flag, and drops
# the collected dynamic predicates.
# ------------------------------------------------------------------------------
knit_hidden() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_hidden should be used after a call to \"knit_register\"."
    fi
    knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} as hidden."
    local cmd="${_KNIT_CURRENT_COMMAND}"
    local hidden_pred_name="_KNIT_CMD_${cmd}_hidden_pred"
    if [[ -v "${hidden_pred_name}" ]]; then
        knit_warning "knit_hidden on command \"${_KNIT_CURRENT_COMMAND_DEMANGLED}\" shadows the previous knit_hidden_if statement(s); the dynamic hide predicates are dropped."
        unset "${hidden_pred_name}"
    fi
    local cmd_hidden_name="_KNIT_CMD_${cmd}_is_hidden"
    printf -v "${cmd_hidden_name}" '%s' 'true'
}

# ------------------------------------------------------------------------------
# @fn knit_usable_before_bootstrap()
#
# Mark the command currently being registered as usable before bootstrap, i.e. it
# may be invoked (and appears in "--help") on a fresh checkout where no ".knit/"
# directory exists yet. Commands are not usable before bootstrap by default.
#
# A command usable before bootstrap must not declare a database table
# (knit_with_table) nor carry any "--when" constraint on its parameters (both
# rely on binaries that bootstrap provisions), and a subcommand may only be
# usable before bootstrap if its parent is too. These rules are enforced at
# knit_done time by _knit_usable_before_bootstrap_validate (registered here as a
# knit_done callback), so that they see the final command definition regardless
# of the order in which knit_with_table / knit_with_* / this decorator are
# called.
#
# Calling it more than once on the same command is harmless (idempotent): the
# validation callback is registered only on the first call.
# ------------------------------------------------------------------------------
knit_usable_before_bootstrap() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_usable_before_bootstrap should be used after a call to \"knit_register\"."
    fi
    knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} as usable before bootstrap."
    local cmd="${_KNIT_CURRENT_COMMAND}"
    if ! _knit_command_is_usable_before_bootstrap "${cmd}"; then
        knit_push_done_cb _knit_usable_before_bootstrap_validate "${cmd}"
    fi
    printf -v "_KNIT_CMD_${cmd}_usable_before_bootstrap" '%s' 'true'
}

# ------------------------------------------------------------------------------
# @fn _knit_usable_before_bootstrap_validate()
#
# knit_done callback registered by knit_usable_before_bootstrap. Enforces the
# three rules a command usable before bootstrap must satisfy. Each rule guards a
# behavior that would otherwise degrade silently (not crash) before bootstrap, so
# the point is to guarantee correct pre-bootstrap behavior, not to avoid a crash:
#
#   1. No database table: table row recording is skipped before bootstrap, so a
#      usable command declaring a table would silently record nothing.
#   2. No "--when" constraint on any parameter: constraint evaluation (via jq) is
#      skipped before bootstrap, so a usable command's constraint would be
#      silently ignored.
#   3. Parent must also be usable before bootstrap: keeps the usable set a
#      connected subtree rooted at the top level, which is what makes the
#      "--help" filtering and runtime guard correct without extra reachability
#      logic.
#
# Any violation is fatal, naming the command and the specific reason.
#
# @param[in] cmd Command (mangled name) being validated.
# ------------------------------------------------------------------------------
_knit_usable_before_bootstrap_validate() {
    local cmd="$1"
    local demangled
    _knit_command_display demangled "${cmd}"

    # Rule 1: no database table.
    local table_var="_KNIT_CMD_${cmd}_table"
    if [[ -n "${!table_var:-}" ]]; then
        knit_fatal "Command \"${demangled}\" is usable before bootstrap and cannot declare a table (knit_with_table): before bootstrap its invocations would silently record nothing."
    fi

    # Rule 2: no "--when" constraint on any parameter.
    local set_name param when_var
    local -a params
    for set_name in required optional flags; do
        _knit_set_array params "_KNIT_CMD_${cmd}_${set_name}"
        for param in "${params[@]}"; do
            when_var="_KNIT_CMD_${cmd}_2_${param}_when"
            if [[ -v "${when_var}" ]]; then
                knit_fatal "Command \"${demangled}\" is usable before bootstrap and cannot use --when (on parameter \"${param}\"): before bootstrap the constraint would be silently skipped."
            fi
        done
    done

    # Rule 3: parent must also be usable before bootstrap.
    local parent
    _knit_command_get_parents parent "${cmd}"
    if [[ -n "${parent}" ]] && ! _knit_command_is_usable_before_bootstrap "${parent}"; then
        local parent_demangled
        _knit_command_display parent_demangled "${parent}"
        knit_fatal "Command \"${demangled}\" is usable before bootstrap but its parent \"${parent_demangled}\" is not."
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_command_is_usable_before_bootstrap()
#
# Test whether a command is usable before bootstrap, i.e. it was marked with
# knit_usable_before_bootstrap during its registration.
#
# @param[in] cmd Command (mangled name) to test.
# @return 0 if the command is usable before bootstrap, 1 otherwise.
# ------------------------------------------------------------------------------
_knit_command_is_usable_before_bootstrap() {
    local var="_KNIT_CMD_${1}_usable_before_bootstrap"
    [[ "${!var:-}" == "true" ]]
}

# ------------------------------------------------------------------------------
# @fn knit_usable_if()
#
# Declare that the command currently being registered may be used only when
# <predicate> returns 0. <predicate> is the name of a user-defined shell function
# that receives the demangled command name as its single argument and returns 0
# ("usable") or non-zero ("not usable"). <description> is a human-readable string
# explaining why the command cannot run; it is shown as a fatal error if the user
# invokes the command while the predicate is false.
#
# Repeatable: multiple calls register multiple predicates. At invocation time the
# predicates are evaluated in declaration order, stopping at the first that
# returns non-zero (whose <description> becomes the error message); a command is
# usable only if all of its predicates pass.
#
# The predicate is not called here — only its name and description are recorded.
# Enforcement happens at invocation time via _knit_command_check_usable. The
# per-command storage arrays (_usable_pred / _usable_desc) are declared lazily on
# first use so commands that do not use this decorator pay no registration cost.
#
# @param[in] predicate   Name of the predicate function.
# @param[in] description Message shown if the command is invoked while not usable.
# ------------------------------------------------------------------------------
knit_usable_if() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_usable_if should be used after a call to \"knit_register\"."
    fi
    if [[ $# -ne 2 ]]; then
        knit_fatal "knit_usable_if requires a predicate and a description."
    fi
    local predicate="$1"
    local description="$2"
    knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} usable if \"${predicate}\"."
    local cmd="${_KNIT_CURRENT_COMMAND}"
    local pred_name="_KNIT_CMD_${cmd}_usable_pred"
    local desc_name="_KNIT_CMD_${cmd}_usable_desc"
    if [[ ! -v "${pred_name}" ]]; then
        declare -ga "${pred_name}=()"
        declare -ga "${desc_name}=()"
    fi
    # shellcheck disable=SC2178 # nameref to the command's predicate array
    local -n pred_ref="${pred_name}"
    # shellcheck disable=SC2178 # nameref to the command's description array
    local -n desc_ref="${desc_name}"
    pred_ref+=("${predicate}")
    desc_ref+=("${description}")
}

# ------------------------------------------------------------------------------
# @fn _knit_command_check_usable()
#
# Evaluate the usability predicates registered for a command (via knit_usable_if)
# in declaration order. On the first predicate that returns non-zero, set the
# reason output (nameref) to that predicate's parallel description and return 1.
# Return 0 if all predicates pass, or if the command declared none.
#
# Each predicate is called as "<predicate> <demangled-cmd>" in the current shell
# (no subshell fork), so only its exit status is used. A predicate whose function
# does not exist is fatal: a usability guard that silently vanished would let an
# unusable command run.
#
# @param[out] __knit_ret Name of the variable to receive the failure reason (nameref).
# @param[in] cmd        Command (mangled name) to check.
# @return 0 if usable, 1 if a predicate failed (with the reason set).
# ------------------------------------------------------------------------------
_knit_command_check_usable() {
    local -n __knit_ret=$1
    local cmd="$2"
    local pred_name="_KNIT_CMD_${cmd}_usable_pred"
    if [[ ! -v "${pred_name}" ]]; then
        return 0
    fi
    # shellcheck disable=SC2178 # nameref to the command's predicate array
    local -n pred_ref="${pred_name}"
    # shellcheck disable=SC2178 # nameref to the command's description array
    local -n desc_ref="_KNIT_CMD_${cmd}_usable_desc"
    local demangled="${cmd//__1__/:}"
    local i predicate
    for i in "${!pred_ref[@]}"; do
        predicate="${pred_ref[$i]}"
        if ! declare -F "${predicate}" >/dev/null 2>&1; then
            knit_fatal "Command \"${demangled}\" declares usability predicate \"${predicate}\", which is not a defined function."
        fi
        if ! "${predicate}" "${demangled}"; then
            __knit_ret="${desc_ref[$i]}"
            return 1
        fi
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn knit_hidden_if()
#
# Declare that the command currently being registered is hidden from its parent's
# "--help" whenever <predicate> returns 0. <predicate> is the name of a
# user-defined shell function that receives the demangled command name as its
# single argument and returns 0 ("hide") or non-zero ("show"). Unlike knit_hidden
# this is a dynamic, "--help"-only hide: the command remains fully invokable and
# is still visible to _knit_provenance_enabled and describe.
#
# Repeatable: multiple calls register multiple predicates and the command is
# hidden if any of them returns 0 (logical OR).
#
# knit_hidden and knit_hidden_if are mutually exclusive per command: if the
# command is already statically hidden (knit_hidden was called first), the dynamic
# predicate would be meaningless, so this call emits a warning and is ignored. The
# per-command storage array (_hidden_pred) is declared lazily on first use.
#
# @param[in] predicate Name of the predicate function.
# ------------------------------------------------------------------------------
knit_hidden_if() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_hidden_if should be used after a call to \"knit_register\"."
    fi
    if [[ $# -ne 1 ]]; then
        knit_fatal "knit_hidden_if requires a predicate."
    fi
    local predicate="$1"
    local cmd="${_KNIT_CURRENT_COMMAND}"
    local is_hidden_name="_KNIT_CMD_${cmd}_is_hidden"
    if [[ "${!is_hidden_name}" == "true" ]]; then
        knit_warning "knit_hidden_if on command \"${_KNIT_CURRENT_COMMAND_DEMANGLED}\" is meaningless: the command is already unconditionally hidden by knit_hidden; ignoring."
        return 0
    fi
    knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} hidden if \"${predicate}\"."
    local pred_name="_KNIT_CMD_${cmd}_hidden_pred"
    if [[ ! -v "${pred_name}" ]]; then
        declare -ga "${pred_name}=()"
    fi
    # shellcheck disable=SC2178 # nameref to the command's hide-predicate array
    local -n pred_ref="${pred_name}"
    pred_ref+=("${predicate}")
}

# ------------------------------------------------------------------------------
# @fn knit_hidden_if_not_usable()
#
# Shorthand for a knit_hidden_if whose predicate hides the command from "--help"
# exactly when at least one of its knit_usable_if predicates is false. Takes no
# arguments. Backed by the internal predicate _knit_hidden_if_not_usable_pred,
# appended to the command's _hidden_pred array; a command with no knit_usable_if
# predicates is always usable, hence never hidden by this shorthand.
#
# Subject to the same mutual exclusion with knit_hidden as knit_hidden_if.
# ------------------------------------------------------------------------------
knit_hidden_if_not_usable() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_hidden_if_not_usable should be used after a call to \"knit_register\"."
    fi
    knit_hidden_if _knit_hidden_if_not_usable_pred
}

# ------------------------------------------------------------------------------
# @fn _knit_hidden_if_not_usable_pred()
#
# Internal hide predicate backing knit_hidden_if_not_usable. Receives the
# demangled command name, runs the command's usability check, and inverts it:
# returns 0 ("hide") when the command is not usable, and non-zero ("show") when it
# is usable (or declares no usability predicates).
#
# @param[in] demangled Demangled command name passed by _knit_command_hidden.
# @return 0 if the command is not usable (hide it), non-zero otherwise.
# ------------------------------------------------------------------------------
_knit_hidden_if_not_usable_pred() {
    local demangled="$1"
    local mangled="${demangled//:/__1__}"
    # shellcheck disable=SC2034 # set by _knit_command_check_usable via nameref
    local reason
    if _knit_command_check_usable reason "${mangled}"; then
        return 1
    fi
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_command_hidden()
#
# The "--help" visibility test for a command. Return 0 (hidden) if the static
# _is_hidden boolean is true, or if any of the command's dynamic _hidden_pred
# predicates returns 0; return non-zero (shown) otherwise. Because knit_hidden and
# knit_hidden_if are mutually exclusive, at most one of the two arms is ever
# non-trivial for a given command.
#
# Each dynamic predicate is called as "<predicate> <demangled-cmd>" in the current
# shell (no fork). A predicate whose function does not exist is a warning (not
# fatal): hiding is guidance, not access control, so a vanished predicate is
# treated as "no" (do not hide) and "--help" still renders.
#
# @param[in] cmd Command (mangled name) to test.
# @return 0 if the command should be hidden from "--help", non-zero otherwise.
# ------------------------------------------------------------------------------
_knit_command_hidden() {
    local cmd="$1"
    local is_hidden_name="_KNIT_CMD_${cmd}_is_hidden"
    if [[ "${!is_hidden_name}" == "true" ]]; then
        return 0
    fi
    local pred_name="_KNIT_CMD_${cmd}_hidden_pred"
    if [[ ! -v "${pred_name}" ]]; then
        return 1
    fi
    # shellcheck disable=SC2178 # nameref to the command's hide-predicate array
    local -n pred_ref="${pred_name}"
    local demangled="${cmd//__1__/:}"
    local predicate
    for predicate in "${pred_ref[@]}"; do
        if ! declare -F "${predicate}" >/dev/null 2>&1; then
            knit_warning "Command \"${demangled}\" declares hide predicate \"${predicate}\", which is not a defined function; not hiding."
            continue
        fi
        if "${predicate}" "${demangled}"; then
            return 0
        fi
    done
    return 1
}

# ------------------------------------------------------------------------------
# @fn knit_highlight_if()
#
# Declare that the command currently being registered has its name highlighted
# (bold) in its parent's "--help" whenever <predicate> returns 0 and the output
# is a terminal. <predicate> is the name of a user-defined shell function that
# receives the demangled command name as its single argument and returns 0
# ("highlight") or non-zero ("plain"). Highlighting is purely cosmetic: it never
# affects invokability, provenance, or describe.
#
# Repeatable: multiple calls register multiple predicates and the command is
# highlighted if any of them returns 0 (logical OR). The per-command storage
# array (_highlight_pred) is declared lazily on first use.
#
# @param[in] predicate Name of the predicate function.
# ------------------------------------------------------------------------------
knit_highlight_if() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_highlight_if should be used after a call to \"knit_register\"."
    fi
    if [[ $# -ne 1 ]]; then
        knit_fatal "knit_highlight_if requires a predicate."
    fi
    local predicate="$1"
    local cmd="${_KNIT_CURRENT_COMMAND}"
    knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} highlighted if \"${predicate}\"."
    local pred_name="_KNIT_CMD_${cmd}_highlight_pred"
    if [[ ! -v "${pred_name}" ]]; then
        declare -ga "${pred_name}=()"
    fi
    # shellcheck disable=SC2178 # nameref to the command's highlight-predicate array
    local -n pred_ref="${pred_name}"
    pred_ref+=("${predicate}")
}

# ------------------------------------------------------------------------------
# @fn _knit_command_highlighted()
#
# The "--help" highlight test for a command. Return 0 (highlight) if any of the
# command's dynamic _highlight_pred predicates returns 0; return non-zero (plain)
# otherwise, including when the command declares no highlight predicates.
#
# Each predicate is called as "<predicate> <demangled-cmd>" in the current shell
# (no fork). A predicate whose function does not exist is a warning (not fatal):
# highlighting is cosmetic, so a vanished predicate is treated as "no" (do not
# highlight) and "--help" still renders.
#
# @param[in] cmd Command (mangled name) to test.
# @return 0 if the command name should be highlighted, non-zero otherwise.
# ------------------------------------------------------------------------------
_knit_command_highlighted() {
    local cmd="$1"
    local pred_name="_KNIT_CMD_${cmd}_highlight_pred"
    if [[ ! -v "${pred_name}" ]]; then
        return 1
    fi
    # shellcheck disable=SC2178 # nameref to the command's highlight-predicate array
    local -n pred_ref="${pred_name}"
    local demangled="${cmd//__1__/:}"
    local predicate
    for predicate in "${pred_ref[@]}"; do
        if ! declare -F "${predicate}" >/dev/null 2>&1; then
            knit_warning "Command \"${demangled}\" declares highlight predicate \"${predicate}\", which is not a defined function; not highlighting."
            continue
        fi
        if "${predicate}" "${demangled}"; then
            return 0
        fi
    done
    return 1
}

# ------------------------------------------------------------------------------
# @fn _knit_is_builtin()
#
# Mark the item currently being defined as a framework builtin. This is called by
# knit's own source files immediately after a registration or enum definition, so
# that "describe" (and --exclude-builtins) can tell knit's own commands/enums
# apart from user-declared ones. It has two behaviors:
#
#   - Inside a command registration (_KNIT_CURRENT_COMMAND set, i.e. between
#     knit_register/knit_register_wrapper/... and knit_done), it marks the current
#     command by setting _KNIT_CMD_<cmd>_is_builtin=true.
#   - Otherwise it marks the most recently defined enum (_KNIT_LAST_ENUM) by
#     adding it to the _KNIT_BUILTIN_ENUMS set.
# ------------------------------------------------------------------------------
_knit_is_builtin() {
    if [[ -v _KNIT_CURRENT_COMMAND ]]; then
        knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} as builtin."
        printf -v "_KNIT_CMD_${_KNIT_CURRENT_COMMAND}_is_builtin" '%s' 'true'
    elif [[ -n "${_KNIT_LAST_ENUM}" ]]; then
        knit_trace "Marking enum ${_KNIT_LAST_ENUM} as builtin."
        _knit_set_add _KNIT_BUILTIN_ENUMS "${_KNIT_LAST_ENUM}"
    else
        knit_fatal "_knit_is_builtin called with no command being registered and no enum defined."
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_command_is_builtin()
#
# Test whether a command is a framework builtin, i.e. it was marked with
# _knit_is_builtin during its registration.
#
# @param[in] cmd Command (mangled name) to test.
# @return 0 if the command is a builtin, 1 otherwise.
# ------------------------------------------------------------------------------
_knit_command_is_builtin() {
    local var="_KNIT_CMD_${1}_is_builtin"
    [[ "${!var:-}" == "true" ]]
}

# ------------------------------------------------------------------------------
# @fn knit_with_provenance()
#
# Mark the command being registered as participating in the provenance graph: an
# invocation of it records a "call" edge and acts as an in-process parent frame
# for the commands it invokes. This is an explicit override of the default
# (which is by visibility — see _knit_provenance_enabled), so it forces a hidden
# command into the graph. The mark also propagates to unmarked lexical
# descendants (e.g. "a" marked "with" makes an unmarked "a:b" participate).
# ------------------------------------------------------------------------------
knit_with_provenance() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_with_provenance should be used after a call to \"knit_register\"."
    fi
    knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} as recording provenance."
    printf -v "_KNIT_CMD_${_KNIT_CURRENT_COMMAND}_provenance" '%s' 'with'
}

# ------------------------------------------------------------------------------
# @fn knit_without_provenance()
#
# Mark the command being registered as excluded from the provenance graph: an
# invocation of it records no "call" edge and is transparent when a command it
# invokes resolves its parent (the child links to the nearest participating
# ancestor instead). This is an explicit override of the default, so it silences
# a visible command. The mark also propagates to unmarked lexical descendants
# (e.g. "a" marked "without" silences an unmarked "a:b"). Data-row recording
# (knit_with_table) is orthogonal and still happens.
# ------------------------------------------------------------------------------
knit_without_provenance() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_without_provenance should be used after a call to \"knit_register\"."
    fi
    knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} as not recording provenance."
    printf -v "_KNIT_CMD_${_KNIT_CURRENT_COMMAND}_provenance" '%s' 'without'
}

# ------------------------------------------------------------------------------
# @fn knit_with_history()
#
# Mark the command being registered as eligible for the replayable command
# history: a top-level (root) user invocation of it is recorded in the
# "__history__" table. This is an explicit override of the default (every
# command is history-eligible unless marked otherwise — see
# _knit_history_enabled), so it restores eligibility to a command whose lexical
# ancestor opted out. The mark also propagates to unmarked lexical descendants
# (e.g. "a" marked "with" makes an unmarked "a:b" eligible).
#
# History eligibility is independent of provenance (knit_with_provenance) and of
# data-row recording (knit_with_table): the three are orthogonal recording axes.
# ------------------------------------------------------------------------------
knit_with_history() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_with_history should be used after a call to \"knit_register\"."
    fi
    knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} as history-eligible."
    printf -v "_KNIT_CMD_${_KNIT_CURRENT_COMMAND}_history" '%s' 'with'
}

# ------------------------------------------------------------------------------
# @fn knit_without_history()
#
# Mark the command being registered as excluded from the replayable command
# history: no "__history__" row is recorded for it, even as a root user
# invocation. This is an explicit override of the default (every command is
# history-eligible — see _knit_history_enabled), so it silences a command that
# only reads, inspects, or repairs. The mark also propagates to unmarked lexical
# descendants (e.g. "a" marked "without" silences an unmarked "a:b").
#
# History eligibility is independent of provenance (knit_without_provenance) and
# of data-row recording (knit_with_table): the three are orthogonal recording
# axes.
# ------------------------------------------------------------------------------
knit_without_history() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_without_history should be used after a call to \"knit_register\"."
    fi
    knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} as not history-eligible."
    printf -v "_KNIT_CMD_${_KNIT_CURRENT_COMMAND}_history" '%s' 'without'
}

# ------------------------------------------------------------------------------
# @fn _knit_without_exit_status()
#
# Mark the command being registered so its table does not get the reserved
# "__exit_status__" column. Used for a table whose status is tracked another way:
# the submissions "jobs" table records a job's lifecycle in its "state" column
# (written asynchronously, compute-side), so a numeric exit status recorded
# eagerly on the login node would be meaningless there. This is a framework
# internal, not part of the user-facing decorator surface.
# ------------------------------------------------------------------------------
_knit_without_exit_status() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "_knit_without_exit_status should be used after a call to \"knit_register\"."
    fi
    printf -v "_KNIT_CMD_${_KNIT_CURRENT_COMMAND}_no_exit_status" '%s' 'true'
}

# ------------------------------------------------------------------------------
# @fn knit_no_record_on_failure()
#
# Mark the command currently being registered so that a failed invocation records
# no database row. By default a command with a table (knit_with_table) records a
# row after its body runs, whatever the body's exit status; with this directive a
# non-zero body exit skips recording, so a failed run leaves no data row behind.
# Use it for a command that removes its own partial output on failure (as
# `knit fetch` removes a partial resource instance), where a dangling row would
# misrepresent a run that produced nothing.
#
# Must be called between a knit_register* call and knit_done. It is not valid on a
# job (knit_register_job): a job's row carries a "state" column written from its
# callbacks and signal traps (running / killed / completed), which suppressing a
# failed job's row would drop. It is not valid on a wrapper (knit_register_wrapper)
# either, which forwards its arguments verbatim and has no body of its own.
# Calling it more than once on the same command is harmless.
# ------------------------------------------------------------------------------
knit_no_record_on_failure() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_no_record_on_failure should be used after a call to \"knit_register\"."
    fi
    knit_reject_if_wrapper "knit_no_record_on_failure"
    local cmd="${_KNIT_CURRENT_COMMAND}"
    if _knit_command_is_job "${cmd}"; then
        knit_fatal "knit_no_record_on_failure cannot be used with a job (registered with knit_register_job): a job's row records its state (running / killed / completed), which suppressing a failed job's row would drop."
    fi
    knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} to record no row on failure."
    printf -v "_KNIT_CMD_${cmd}_no_record_on_failure" '%s' 'true'
}

# ------------------------------------------------------------------------------
# @fn knit_with_subcommand_title()
#
# Change the title of subcommands for the command being registered
# (default subcommand name is "Subcommands"). This is the title displayed when
# calling --help.
# ------------------------------------------------------------------------------
knit_with_subcommand_title() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_with_subcommand_name should be used after a call to \"knit_register\"."
    fi
    knit_trace "Changing subcommand title from '${_KNIT_CURRENT_COMMAND_DEMANGLED}' to '$1'."
    local cmd="${_KNIT_CURRENT_COMMAND}"
    printf -v "_KNIT_CMD_${cmd}_subcommand_title" '%s' "$1"
}

# ------------------------------------------------------------------------------
# @fn knit_with_subcommand_discovery()
#
# Name a discovery function for the command currently being registered. The
# command's subcommands are then registered lazily: instead of running their
# "knit_register ... knit_done" blocks at load time, the framework calls the
# named function at most once, and only when it must know the command's
# subcommands (the resolver reaches for a subcommand, "--help" lists them, or
# "describe" walks into the command). This keeps "source knit.sh" and every
# command start cheaper by not building command subtrees a run never touches.
#
# The named function registers the command's immediate subcommands, each as a
# full "knit_register ... knit_done" block. It runs in the main shell (never a
# subshell) and receives the parent command's display name as its first
# argument. It must be fast and side-effect free (registration only): it runs on
# the resolution and help paths, which must stay cheap.
#
# State stored on the command:
#   - _KNIT_CMD_<cmd>_subcommand_discovery : the function name.
#   - _KNIT_CMD_<cmd>_discovered           : "true" after the function has run.
#
# Must be called between a knit_register* call and knit_done. It is not valid on
# a wrapper (knit_register_wrapper), which forwards its arguments verbatim and
# has no subcommands. A command may name at most one discovery function; a second
# call is fatal. The function name must be a non-empty token; its existence is
# checked when it is called (it may be defined after this decorator).
# ------------------------------------------------------------------------------
knit_with_subcommand_discovery() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_with_subcommand_discovery should be used after a call to \"knit_register\"."
    fi
    knit_reject_if_wrapper "knit_with_subcommand_discovery"
    local cmd="${_KNIT_CURRENT_COMMAND}"
    local fn="$1"
    if [[ -z "${fn}" ]]; then
        knit_fatal "knit_with_subcommand_discovery on command \"${_KNIT_CURRENT_COMMAND_DEMANGLED}\" requires a function name."
    fi
    local disc_var="_KNIT_CMD_${cmd}_subcommand_discovery"
    if [[ -n "${!disc_var:-}" ]]; then
        knit_fatal "Command \"${_KNIT_CURRENT_COMMAND_DEMANGLED}\" already has a subcommand discovery function (\"${!disc_var}\")."
    fi
    knit_trace "Marking command ${_KNIT_CURRENT_COMMAND_DEMANGLED} for lazy subcommand discovery via \"${fn}\"."
    printf -v "${disc_var}" '%s' "${fn}"
    printf -v "_KNIT_CMD_${cmd}_discovered" '%s' 'false'
}

# ------------------------------------------------------------------------------
# @fn _knit_decl_flag_present()
#
# Return 0 if a bare declaration flag (e.g. "--no-checksum") appears among the
# remaining declaration arguments, 1 otherwise. Used to parse boolean flags such
# as --no-checksum that carry no value, so knit_get_parameter (which would read
# the following token as a value) is not suitable. Hyphens and underscores in the
# flag name are interchangeable, and anything from "--" onwards is ignored.
#
# @param[in] flag Flag name without the leading "--".
# @param[in] ...  Declaration arguments to scan.
# ------------------------------------------------------------------------------
_knit_decl_flag_present() {
    local flag
    _knit_str_hyphens_to_underscores flag "$1"
    shift
    local a
    for a in "$@"; do
        [[ "${a}" == "--" ]] && break
        [[ "${a}" == --* ]] || continue
        local aname; _knit_arg_name aname "${a}"
        [[ "${aname}" == "${flag}" ]] && return 0
    done
    return 1
}

# ------------------------------------------------------------------------------
# @fn _knit_declare_domain()
#
# Record the search domain declared for a parameter by the "--domain <descriptor>"
# flag (and its companion "--log" scale hint) on knit_with_required /
# knit_with_optional. The raw descriptor token and the log flag are stored
# verbatim under the parameter's own namespace (${ns}_2_<param>_domain and
# _domain_log), beside the description/type/default fields. The descriptor is
# only parsed and validated against the parameter type later, on demand, by the
# parameter-space accessors — so registration does not pay to parse every
# parameter's domain. A cheap shape check rejects a gross typo here; a parameter
# with no "--domain" stores nothing, and "--log" with no "--domain" is a fatal.
#
# @param[in] ns Parameter namespace prefix (e.g. "_KNIT_CMD_<cmd>").
# @param[in] param Normalized parameter name.
# @param[in] log "true" when the --log scale hint was given, otherwise "false".
# @param[in] domain The descriptor token, or empty when --domain was not given.
# ------------------------------------------------------------------------------
_knit_declare_domain() {
    local ns="$1" param="$2" log="$3" domain="$4"
    if [[ -z "${domain}" ]]; then
        if [[ "${log}" == "true" ]]; then
            knit_fatal "--log requires --domain."
        fi
        return 0
    fi
    if ! _knit_search_is_descriptor "${domain}"; then
        knit_fatal "'%s' is not a valid domain descriptor ({...}, [lo..hi], @glob:..., or @file:...)." "${domain}"
    fi
    printf -v "${ns}_2_${param}_domain"     '%s' "${domain}"
    printf -v "${ns}_2_${param}_domain_log" '%s' "${log}"
}

# ------------------------------------------------------------------------------
# @fn _knit_param_is_norecord()
#
# Test whether a parameter or flag was declared with "--no-record": parsed,
# validated, and shown in "--help" as an ordinary option, but kept out of the
# command's table (no column) and out of every recorded row. This lets a command
# carry control options the user sets at the call site without widening its
# table schema. The marker lives in the parameter's own namespace
# (_KNIT_CMD_<cmd>_2_<param>_norecord), set by knit_with_required /
# knit_with_optional / knit_with_flag.
#
# @param[in] cmd   Mangled command name (as used in _KNIT_CMD_* variables).
# @param[in] param Normalized (underscored) parameter name.
# @return 0 if the parameter is marked no-record, 1 otherwise.
# ------------------------------------------------------------------------------
_knit_param_is_norecord() {
    local marker="_KNIT_CMD_${1}_2_${2}_norecord"
    [[ "${!marker:-}" == "true" ]]
}

# ------------------------------------------------------------------------------
# @fn _knit_register_fileparam()
#
# Record the per-parameter existence/checksum marker for a "file"/"directory"
# declaration of the command being registered: a _KNIT_CMD_<cmd>_fileparams set
# plus _KNIT_CMD_<cmd>_fileparam_<param> holding "<direction>:<kind>:<checksum>"
# (e.g. "input:file:yes" or "output:directory:no"). The runtime reads it to
# enforce direction-aware existence and to know whether and how to hash. The type
# alias is resolved to its canonical kind before storing.
#
# This is the marker half of a file/directory declaration. _knit_register_checksum
# calls it and then also adds a companion "<name>-checksum" column;
# knit_with_output_artifact calls it on its own, because an artifact records its digest
# in the artifacts table rather than in a column of the command's own table.
#
# @param[in] direction "input" (parameter) or "output".
# @param[in] type      The declared type (name or alias).
# @param[in] name      The declared (un-normalized) parameter/output name.
# @param[in] checksum  "yes" to also hash at runtime, "no" to only check existence.
# ------------------------------------------------------------------------------
_knit_register_fileparam() {
    local direction="$1"
    local type="$2"
    local name="$3"
    local checksum="$4"
    local cmd="${_KNIT_CURRENT_COMMAND}"
    local kind param
    _knit_type_resolve_alias kind "${type}"
    _knit_name_normalize param "${name}"
    # Create the set as associative on first use (knit_register does not, since
    # not every command has a file/directory declaration); a bare _knit_set_add
    # would otherwise make it an indexed array and collapse every key to index 0.
    _knit_set_exists "_KNIT_CMD_${cmd}_fileparams" \
        || _knit_set_new "_KNIT_CMD_${cmd}_fileparams"
    _knit_set_add "_KNIT_CMD_${cmd}_fileparams" "${param}"
    printf -v "_KNIT_CMD_${cmd}_fileparam_${param}" '%s' "${direction}:${kind}:${checksum}"
}

# ------------------------------------------------------------------------------
# @fn _knit_register_checksum()
#
# Wire up existence checking and content checksums for a "file"/"directory"
# parameter or output that was just declared for the command being registered.
#
# For every checksummable declaration (whether or not --no-checksum was given) it
# records a per-parameter marker — a _KNIT_CMD_<cmd>_fileparams set plus
# _KNIT_CMD_<cmd>_fileparam_<param> holding "<direction>:<kind>:<checksum>", e.g.
# "input:file:yes" or "output:directory:no" — that the runtime reads to enforce
# direction-aware existence and to know whether and how to hash. Existence is a
# property of the type, so it is enforced even under --no-checksum; only the
# digest is opted out.
#
# Unless --no-checksum was given it additionally registers an implicit recorded
# output column "<name>-checksum" (DB "<name>_checksum") of type string, so the
# digest is written by the normal row-recording machinery and appears in the
# command's table.
#
# Passing --no-checksum on a non-checksummable type is a fatal declaration error
# (there is nothing to checksum). A synthesized companion name that collides with
# an already-declared parameter, flag, or output is a fatal declaration error so
# the companion can never overwrite a user-declared column.
#
# Only meaningful in a command context; wiring is skipped in a parameter set
# (which has no outputs and no runtime existence hooks). The parameter must
# already have been added to its declaration set before this is called, so the
# collision check sees it.
#
# @param[in] direction "input" (parameter) or "output".
# @param[in] type      The declared type (name or alias) of the parameter/output.
# @param[in] name      The declared (un-normalized) parameter/output name.
# @param[in] no_checksum "true" if --no-checksum was given, "false" otherwise.
# ------------------------------------------------------------------------------
_knit_register_checksum() {
    local direction="$1"
    local type="$2"
    local name="$3"
    local no_checksum="$4"

    if ! _knit_type_is_checksummable "${type}"; then
        if [[ "${no_checksum}" == "true" ]]; then
            knit_fatal "The --no-checksum flag is only valid on a file or directory declaration, not on \"${name}\" of type \"${type}\"."
        fi
        return 0
    fi

    # The runtime existence hooks and the companion output column both exist only
    # for a command; a parameter set has neither.
    [[ -v _KNIT_CURRENT_COMMAND ]] || return 0

    local cmd="${_KNIT_CURRENT_COMMAND}"
    local demangled_cmd="${_KNIT_CURRENT_COMMAND_DEMANGLED}"

    # Record the existence/checksum marker for every file/directory declaration,
    # so existence is enforced even when the digest is opted out with
    # --no-checksum. The "checksum" field says whether to also hash.
    local checksum="yes"
    [[ "${no_checksum}" == "true" ]] && checksum="no"
    _knit_register_fileparam "${direction}" "${type}" "${name}" "${checksum}"

    # Opted out of the digest: no companion column, nothing more to wire.
    [[ "${checksum}" == "no" ]] && return 0

    local companion
    _knit_name_normalize companion "${name}-checksum"

    # Reserve the synthesized name against the command's whole name space so it can
    # never overwrite a user-declared parameter, output, or artifact.
    _knit_reserve_name "_KNIT_CMD_${cmd}" "${demangled_cmd}" \
        "Checksum column" "${name}-checksum" "${companion}"

    knit_trace "Adding checksum column \"${name}-checksum\" for ${direction} \"${name}\" of \"${demangled_cmd}\"."
    printf -v "_KNIT_CMD_${cmd}_3_${companion}_description" '%s' \
        "SHA-256 checksum of \"${name}\", recorded automatically."
    printf -v "_KNIT_CMD_${cmd}_3_${companion}_default" '%s' ""
    printf -v "_KNIT_CMD_${cmd}_3_${companion}_type"    '%s' "string"
    _knit_set_add "_KNIT_CMD_${cmd}_outputs" "${companion}"
}

# ------------------------------------------------------------------------------
# @fn _knit_register_result()
#
# Mark an output of the command being registered as a result: something that
# constitutes what the experiment was for, as opposed to an incidental output.
# The mark is importance only; it carries no runtime behavior beyond how the
# command is described. It is valid on an output of any type.
#
# The output is added to a per-command _KNIT_CMD_<cmd>_results set, created as
# associative on first use (knit_register does not create it, since not every
# command has a result).
#
# Only meaningful in a command context; a call in a parameter set is a no-op.
# The output must already have been added to the outputs set before this is
# called.
#
# @param[in] name The declared (un-normalized) output name.
# ------------------------------------------------------------------------------
_knit_register_result() {
    local name="$1"
    [[ -v _KNIT_CURRENT_COMMAND ]] || return 0
    local cmd="${_KNIT_CURRENT_COMMAND}"
    local output
    _knit_name_normalize output "${name}"
    _knit_set_exists "_KNIT_CMD_${cmd}_results" \
        || _knit_set_new "_KNIT_CMD_${cmd}_results"
    _knit_set_add "_KNIT_CMD_${cmd}_results" "${output}"
}

# ------------------------------------------------------------------------------
# @fn knit_with_required()
#
# This function should be called right after a call to knit_register (or one of
# its variants) to declare required parameters that the command expects. The
# parameter name may include a type annotation using the "name:type" syntax
# (e.g. "width:integer"). If no type is given, "string" is assumed.
#
# Example:
# ```
# knit_register "greet" "say_hello" "Say hello to someone"
# knit_with_required "name:string" "Name of the person to greet"
# knit_with_required "count:integer" "Number of times to greet"
# say_hello() {
#    ...
# }
# ```
# Indicates that the command "greet" requires a parameter --name (string) and
# --count (integer).
#
# @param[in] param Parameter name followed by ":type".
# @param[in] description Description of the parameter.
# @param[in] --when Optional boolean constraint expression (jq syntax referring to
#        the command's other parameters); the parameter only applies when the
#        expression evaluates to true.
# @param[in] --no-checksum Optional flag; for a file/directory parameter, disable the
#        content checksum and its companion column.
# @param[in] --domain Optional search domain descriptor ("{a,b,c}", "[lo..hi]",
#        "[lo..hi:step]", "@glob:<pat>", or "@file:<path>"; quote it). Its shape
#        is checked here and the token is stored verbatim; it is parsed and
#        validated against the parameter type on demand, when the parameter-sweep
#        or Bayesian-optimization search proposer reads it.
# @param[in] --log Optional flag; for a real "--domain [lo..hi]", mark the range
#        as log-scale (used by the optimization proposer, ignored by the sweep).
# @param[in] --no-record Optional flag; parse, validate, and show the parameter
#        in "--help" as usual, but keep it out of the command's table (no column)
#        and out of every recorded row. For a call-site control option that must
#        not widen the table schema.
# ------------------------------------------------------------------------------
knit_with_required() {
    _knit_param_check_declaration "required" "$1" "$2"
    knit_check_arguments "when domain" "no-checksum log no-record" "${@:3}" \
        || knit_fatal "knit_with_required takes a parameter, a description, and an optional --when, --no-checksum, --domain, --log and --no-record."
    local param_spec="$1"
    local param_name="${param_spec%%:*}"
    local param_type="${param_spec#*:}"
    local param
    _knit_name_normalize param "${param_name}"
    local ns demangled_cmd
    if [[ -v _KNIT_CURRENT_PARAMETER_SET ]]; then
        ns="_KNIT_PSET_${_KNIT_CURRENT_PARAMETER_SET}"
        demangled_cmd="${_KNIT_CURRENT_PARAMETER_SET}"
    else
        ns="_KNIT_CMD_${_KNIT_CURRENT_COMMAND}"
        demangled_cmd="${_KNIT_CURRENT_COMMAND_DEMANGLED}"
    fi
    knit_trace "Adding required parameter \"${param_name}\" (type: ${param_type}) to \"${demangled_cmd}\"."
    printf -v "${ns}_2_${param}_description" '%s' "$2"
    printf -v "${ns}_2_${param}_type"        '%s' "${param_type}"
    _knit_set_add "${ns}_required" "${param}"
    # Extract --when / --domain only when the option is present among the
    # declaration args (a plain parameter has neither), keeping the common
    # registration path free of extra work. Extraction is fork-free (nameref).
    local when_expr=""
    if _knit_decl_flag_present "when" "${@:3}"; then
        _knit_get_parameter_ref when_expr "when" "$@" || when_expr=""
    fi
    if [[ -n "${when_expr}" ]]; then
        printf -v "${ns}_2_${param}_when"     '%s' "${when_expr}"
        printf -v "${ns}_2_${param}_when_raw" '%s' "${when_expr}"
    fi
    local no_checksum="false"
    _knit_decl_flag_present "no-checksum" "${@:3}" && no_checksum="true"
    _knit_register_checksum "input" "${param_type}" "${param_name}" "${no_checksum}"
    local domain="" log="false"
    if _knit_decl_flag_present "domain" "${@:3}"; then
        _knit_get_parameter_ref domain "domain" "$@" || domain=""
    fi
    _knit_decl_flag_present "log" "${@:3}" && log="true"
    _knit_declare_domain "${ns}" "${param}" "${log}" "${domain}"
    if _knit_decl_flag_present "no-record" "${@:3}"; then
        printf -v "${ns}_2_${param}_norecord" '%s' "true"
    fi
}

# ------------------------------------------------------------------------------
# @fn knit_with_optional()
#
# This function should be called right after a call to knit_register (or one of
# its variants) to declare optional parameters for the command. The parameter
# name may include a type annotation using the "name:type" syntax (e.g.
# "count:integer"). If no type is given, "string" is assumed.
#
# Example:
# ```
# knit_register "greet" "say_hello" "Say hello to someone"
# knit_with_optional "name:string" "world" "Name of the person to greet"
# knit_with_optional "count:integer" "1" "Number of times to greet"
# say_hello() {
#    ...
# }
# ```
# Indicates that the command "greet" has an optional parameter --name (string,
# default "world") and --count (integer, default "1").
#
# The default may be written as "ENV[NAME]" to mean "fall back to the value of
# the NAME environment variable when the parameter is not provided". This is
# resolved when the parameter is filled in, so a job whose environment is set up
# by a `knit setup` (e.g. `knit_with_optional "seed:integer" "ENV[MC_SEED]" ...`)
# picks up the value exported by that setup.
#
# @param[in] param Parameter name followed by ":type".
# @param[in] default Default value (or "ENV[NAME]" to read the NAME env variable).
# @param[in] description Description of the parameter.
# @param[in] --when Optional boolean constraint expression (jq syntax referring to
#        the command's other parameters); the parameter only applies when the
#        expression evaluates to true.
# @param[in] --no-checksum Optional flag; for a file/directory parameter, disable the
#        content checksum and its companion column.
# @param[in] --domain Optional search domain descriptor ("{a,b,c}", "[lo..hi]",
#        "[lo..hi:step]", "@glob:<pat>", or "@file:<path>"; quote it). Its shape
#        is checked here and the token is stored verbatim; it is parsed and
#        validated against the parameter type on demand, when the parameter-sweep
#        or Bayesian-optimization search proposer reads it.
# @param[in] --log Optional flag; for a real "--domain [lo..hi]", mark the range
#        as log-scale (used by the optimization proposer, ignored by the sweep).
# @param[in] --no-record Optional flag; parse, validate, and show the parameter
#        in "--help" as usual, but keep it out of the command's table (no column)
#        and out of every recorded row. For a call-site control option that must
#        not widen the table schema.
# ------------------------------------------------------------------------------
knit_with_optional() {
    _knit_param_check_declaration "optional" "$1" "$3"
    knit_check_arguments "when domain" "no-checksum log no-record" "${@:4}" \
        || knit_fatal "knit_with_optional takes a parameter, a default, a description, and an optional --when, --no-checksum, --domain, --log and --no-record."
    local param_spec="$1"
    local param_name="${param_spec%%:*}"
    local param_type="${param_spec#*:}"
    local param
    _knit_name_normalize param "${param_name}"
    local ns demangled_cmd
    if [[ -v _KNIT_CURRENT_PARAMETER_SET ]]; then
        ns="_KNIT_PSET_${_KNIT_CURRENT_PARAMETER_SET}"
        demangled_cmd="${_KNIT_CURRENT_PARAMETER_SET}"
    else
        ns="_KNIT_CMD_${_KNIT_CURRENT_COMMAND}"
        demangled_cmd="${_KNIT_CURRENT_COMMAND_DEMANGLED}"
    fi
    knit_trace "Adding optional parameter \"${param_name}\" (type: ${param_type}) to \"${demangled_cmd}\"."
    printf -v "${ns}_2_${param}_description" '%s' "$3"
    printf -v "${ns}_2_${param}_default"     '%s' "$2"
    printf -v "${ns}_2_${param}_type"        '%s' "${param_type}"
    _knit_set_add "${ns}_optional" "${param}"
    # Extract --when / --domain only when the option is present among the
    # declaration args (a plain parameter has neither), keeping the common
    # registration path free of extra work. Extraction is fork-free (nameref).
    local when_expr=""
    if _knit_decl_flag_present "when" "${@:4}"; then
        _knit_get_parameter_ref when_expr "when" "$@" || when_expr=""
    fi
    if [[ -n "${when_expr}" ]]; then
        printf -v "${ns}_2_${param}_when"     '%s' "${when_expr}"
        printf -v "${ns}_2_${param}_when_raw" '%s' "${when_expr}"
    fi
    local no_checksum="false"
    _knit_decl_flag_present "no-checksum" "${@:4}" && no_checksum="true"
    _knit_register_checksum "input" "${param_type}" "${param_name}" "${no_checksum}"
    local domain="" log="false"
    if _knit_decl_flag_present "domain" "${@:4}"; then
        _knit_get_parameter_ref domain "domain" "$@" || domain=""
    fi
    _knit_decl_flag_present "log" "${@:4}" && log="true"
    _knit_declare_domain "${ns}" "${param}" "${log}" "${domain}"
    if _knit_decl_flag_present "no-record" "${@:4}"; then
        printf -v "${ns}_2_${param}_norecord" '%s' "true"
    fi
}

# ------------------------------------------------------------------------------
# @fn knit_with_flag()
#
# This function should be called right after a call to knit_register (or one of
# its variants) to declare flag parameters that the command may accept.
#
# Example:
# ```
# knit_register "greet" "say_hello" "Say hello to someone"
# knit_with_flag "capitalize" "Make the output upper-case"
# say_hello() {
#    ...
# }
# ```
#
# @param[in] param Parameter name.
# @param[in] description Description of the parameter.
# @param[in] --when Optional boolean constraint expression (jq syntax referring to
#        the command's other parameters); the parameter only applies when the
#        expression evaluates to true.
# @param[in] --no-record Optional flag; parse, validate, and show the flag in
#        "--help" as usual, but keep it out of the command's table (no column)
#        and out of every recorded row. For a call-site control flag that must
#        not widen the table schema.
# ------------------------------------------------------------------------------
knit_with_flag() {
    _knit_param_check_declaration "flag" "$1" "$2"
    knit_check_arguments "when" "no-record" "${@:3}" \
        || knit_fatal "knit_with_flag takes a flag name, a description, and an optional --when and --no-record."
    local param
    _knit_name_normalize param "$1"
    local ns demangled_cmd
    if [[ -v _KNIT_CURRENT_PARAMETER_SET ]]; then
        ns="_KNIT_PSET_${_KNIT_CURRENT_PARAMETER_SET}"
        demangled_cmd="${_KNIT_CURRENT_PARAMETER_SET}"
    else
        ns="_KNIT_CMD_${_KNIT_CURRENT_COMMAND}"
        demangled_cmd="${_KNIT_CURRENT_COMMAND_DEMANGLED}"
    fi
    knit_trace "Adding flag \"$1\" to \"${demangled_cmd}\"."
    printf -v "${ns}_2_${param}_description" '%s' "$2"
    _knit_set_add "${ns}_flags" "${param}"
    local when_expr=""
    _knit_get_parameter_ref when_expr "when" "$@" || when_expr=""
    if [[ -n "${when_expr}" ]]; then
        printf -v "${ns}_2_${param}_when"     '%s' "${when_expr}"
        printf -v "${ns}_2_${param}_when_raw" '%s' "${when_expr}"
    fi
    if _knit_decl_flag_present "no-record" "${@:3}"; then
        printf -v "${ns}_2_${param}_norecord" '%s' "true"
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_format_option_alternatives()
#
# Format the display spelling(s) of an option for a message. Options accept both
# hyphen and underscore spellings; this returns "--foo or --foo-bar" when the
# two spellings differ, and just "--foo" when they are identical (so a message
# about an option with no underscores does not read "--foo or --foo").
#
# @param[out] __knit_ret Name of the variable to hold the result.
# @param[in] option Parameter name (as declared).
# ------------------------------------------------------------------------------
_knit_format_option_alternatives() {
    local -n __knit_ret=$1
    local option="$2"
    local alt_format
    _knit_str_underscores_to_hyphens alt_format "${option}"
    if [[ "${option}" == "${alt_format}" ]]; then
        __knit_ret="--${option}"
    else
        __knit_ret="--${option} or --${alt_format}"
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_pset_filter_build()
#
# Build the set of normalized parameter names named by a filter list, failing if
# any name is not in the source parameter set. Prevents a typo from silently
# importing the whole set. Names are normalized (hyphens and underscores are
# interchangeable).
#
# @param[out] __knit_ret Associative array to populate with the normalized names.
# @param[in] pset_ns Namespace prefix of the source set (e.g. "_KNIT_PSET_foo").
# @param[in] set_name Original set name, for error messages.
# @param[in] mode Filter mode ("exclude" or "only"), for error messages.
# @param[in] list Comma-separated list of parameter names.
# ------------------------------------------------------------------------------
_knit_pset_filter_build() {
    local -n __knit_ret=$1; shift
    local pset_ns="$1" set_name="$2" mode="$3" list="$4"
    local raw name
    local IFS=','
    for raw in ${list}; do
        # Trim surrounding whitespace so "a, b" works like "a,b".
        raw="${raw#"${raw%%[![:space:]]*}"}"
        raw="${raw%"${raw##*[![:space:]]}"}"
        [[ -z "${raw}" ]] && continue
        _knit_name_normalize name "${raw}"
        if ! _knit_set_find "${pset_ns}_required" "${name}" \
           && ! _knit_set_find "${pset_ns}_optional" "${name}" \
           && ! _knit_set_find "${pset_ns}_flags" "${name}"; then
            knit_fatal "Parameter \"${raw}\" (--${mode}) is not in parameter set \"${set_name}\"."
        fi
        __knit_ret["${name}"]=1
    done
}

# ------------------------------------------------------------------------------
# @fn knit_with_parameter_set()
#
# Import parameters from a previously defined parameter set into the command
# currently being registered. May be called multiple times with different sets.
# Conflicts between the set's parameters and parameters already declared for the
# command are reported as fatal errors.
#
# By default every parameter the set declares is imported. The optional
# --exclude and --only options (mutually exclusive) narrow the import:
#
# - --exclude "a,b" imports the set minus the named parameters, freeing those
#   names so the command can declare them itself (e.g. with a different kind or
#   default).
# - --only "a,b" imports only the named parameters (an allow-list).
#
# Every name in either list must exist in the set, else the call is fatal.
#
# @param[in] name Name of the parameter set to import.
# @param[in] --exclude Optional comma-separated list of parameters to skip.
# @param[in] --only Optional comma-separated allow-list of parameters to import.
# ------------------------------------------------------------------------------
knit_with_parameter_set() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_with_parameter_set should be used after a call to \"knit_register\"."
    fi
    knit_reject_if_wrapper "knit_with_parameter_set"
    knit_check_arguments "exclude only" "" "${@:2}" \
        || knit_fatal "knit_with_parameter_set takes a set name and an optional --exclude or --only."
    local set_name="$1"
    local normalized
    _knit_name_normalize normalized "${set_name}"
    if [[ ! -v "_KNIT_PARAMETER_SETS[${normalized}]" ]]; then
        knit_fatal "Parameter set \"${set_name}\" is not defined."
    fi
    local cmd="${_KNIT_CURRENT_COMMAND}"
    local demangled_cmd="${_KNIT_CURRENT_COMMAND_DEMANGLED}"
    local pset_ns="_KNIT_PSET_${normalized}"
    local cmd_ns="_KNIT_CMD_${cmd}"
    local param

    # Resolve the optional --exclude / --only filter (mutually exclusive). The
    # filter set holds the normalized names; filter_mode selects how to read it.
    local exclude_list="" only_list="" filter_mode=""
    _knit_get_parameter_ref exclude_list "exclude" "${@:2}" || exclude_list=""
    _knit_get_parameter_ref only_list "only" "${@:2}" || only_list=""
    if [[ -n "${exclude_list}" && -n "${only_list}" ]]; then
        knit_fatal "knit_with_parameter_set accepts --exclude or --only, not both."
    fi
    # shellcheck disable=SC2034 # passed by name to the two helpers below
    local -A filter=()
    if [[ -n "${exclude_list}" ]]; then
        filter_mode="exclude"
        _knit_pset_filter_build filter "${pset_ns}" "${set_name}" "exclude" "${exclude_list}"
    elif [[ -n "${only_list}" ]]; then
        filter_mode="only"
        _knit_pset_filter_build filter "${pset_ns}" "${set_name}" "only" "${only_list}"
    fi

    while IFS= read -r param; do
        _knit_pset_import_skip "${filter_mode}" filter "${param}" && continue
        _knit_reserve_name "${cmd_ns}" "${demangled_cmd}" "Parameter" "${param}" "${param}"
        local _src_desc="${pset_ns}_2_${param}_description"
        local _src_type="${pset_ns}_2_${param}_type"
        printf -v "${cmd_ns}_2_${param}_description" '%s' "${!_src_desc}"
        printf -v "${cmd_ns}_2_${param}_type"        '%s' "${!_src_type}"
        if [[ -v "${pset_ns}_2_${param}_when" ]]; then
            local _src_when="${pset_ns}_2_${param}_when"
            local _src_raw="${pset_ns}_2_${param}_when_raw"
            printf -v "${cmd_ns}_2_${param}_when"     '%s' "${!_src_when}"
            printf -v "${cmd_ns}_2_${param}_when_raw" '%s' "${!_src_raw}"
        fi
        _knit_set_add "${cmd_ns}_required" "${param}"
    done < <(_knit_set_iter "${pset_ns}_required")

    while IFS= read -r param; do
        _knit_pset_import_skip "${filter_mode}" filter "${param}" && continue
        _knit_reserve_name "${cmd_ns}" "${demangled_cmd}" "Parameter" "${param}" "${param}"
        local _src_desc="${pset_ns}_2_${param}_description"
        local _src_type="${pset_ns}_2_${param}_type"
        local _src_dflt="${pset_ns}_2_${param}_default"
        printf -v "${cmd_ns}_2_${param}_description" '%s' "${!_src_desc}"
        printf -v "${cmd_ns}_2_${param}_type"        '%s' "${!_src_type}"
        printf -v "${cmd_ns}_2_${param}_default"     '%s' "${!_src_dflt}"
        if [[ -v "${pset_ns}_2_${param}_when" ]]; then
            local _src_when="${pset_ns}_2_${param}_when"
            local _src_raw="${pset_ns}_2_${param}_when_raw"
            printf -v "${cmd_ns}_2_${param}_when"     '%s' "${!_src_when}"
            printf -v "${cmd_ns}_2_${param}_when_raw" '%s' "${!_src_raw}"
        fi
        _knit_set_add "${cmd_ns}_optional" "${param}"
    done < <(_knit_set_iter "${pset_ns}_optional")

    while IFS= read -r param; do
        _knit_pset_import_skip "${filter_mode}" filter "${param}" && continue
        _knit_reserve_name "${cmd_ns}" "${demangled_cmd}" "Parameter" "${param}" "${param}"
        local _src_desc="${pset_ns}_2_${param}_description"
        printf -v "${cmd_ns}_2_${param}_description" '%s' "${!_src_desc}"
        if [[ -v "${pset_ns}_2_${param}_when" ]]; then
            local _src_when="${pset_ns}_2_${param}_when"
            local _src_raw="${pset_ns}_2_${param}_when_raw"
            printf -v "${cmd_ns}_2_${param}_when"     '%s' "${!_src_when}"
            printf -v "${cmd_ns}_2_${param}_when_raw" '%s' "${!_src_raw}"
        fi
        _knit_set_add "${cmd_ns}_flags" "${param}"
    done < <(_knit_set_iter "${pset_ns}_flags")
}

# ------------------------------------------------------------------------------
# @fn _knit_pset_import_skip()
#
# Decide whether a parameter should be skipped while importing a parameter set,
# given the active filter. Returns 0 (skip) when the mode is "exclude" and the
# parameter is in the filter, or when the mode is "only" and the parameter is
# NOT in the filter. Returns 1 (import) otherwise, including when no filter is
# active.
#
# @param[in] mode Filter mode ("exclude", "only", or "" for no filter).
# @param[in] filter_name Associative array holding the filter's normalized names.
# @param[in] param Normalized parameter name under consideration.
# @return 0 to skip the parameter, 1 to import it.
# ------------------------------------------------------------------------------
_knit_pset_import_skip() {
    local mode="$1"
    local -n _knit_filter="$2"
    local param="$3"
    case "${mode}" in
        exclude) [[ -v _knit_filter["${param}"] ]] ;;
        only)    [[ ! -v _knit_filter["${param}"] ]] ;;
        *)       return 1 ;;
    esac
}

# ------------------------------------------------------------------------------
# @fn knit_with_output()
#
# This function should be called right after a call to knit_register (or one of
# its variants) to declare an output that the command produces. The output name
# must include a type annotation using the "name:type" syntax (e.g.
# "result:integer").
#
# An output the command body never sets with knit_output records SQL NULL, the
# honest "never produced" state. The optional "--unset <value>" declares a
# fallback to record instead of NULL when the body does not set the output; the
# value must match the declared type. Prefer NULL (no --unset) over an optimistic
# fallback: a fallback is only honest when it genuinely holds for a body that
# measured nothing.
#
# Example:
# ```
# knit_register "compute" "compute" "Compute something."
# knit_with_output "result:real" "The computed result."
# compute() {
#    ...
#    knit_output result "${value}"
# }
# ```
#
# @param[in] param Output name followed by ":type".
# @param[in] description Description of the output.
# @param[in] --unset Optional "--unset <value>"; value to record when the body
#        does not set the output (default: SQL NULL). Must match the output type.
# @param[in] --no-checksum Optional flag; for a file/directory output, disable the
#        content checksum and its companion column.
# @param[in] --result Optional flag; mark the output as a result (what the
#        experiment was for). Valid on an output of any type.
# ------------------------------------------------------------------------------
knit_with_output() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_with_output should be used after a call to \"knit_register\"."
    fi
    knit_reject_if_wrapper "knit_with_output"
    knit_check_arguments "unset" "no-checksum result" "${@:3}" \
        || knit_fatal "knit_with_output takes an output, a description, and an optional --unset <value>, --no-checksum and --result."
    local param_spec="$1"
    if [[ "${param_spec}" != *:* ]]; then
        knit_fatal "Output \"${param_spec}\" is missing a type annotation (expected \"name:type\")."
    fi
    local param_name="${param_spec%%:*}"
    local param_type="${param_spec#*:}"
    if ! _knit_name_is_valid "${param_name}"; then
        knit_fatal "Output \"${param_name}\" does not have a valid name."
    fi
    if ! knit_type_exists "${param_type}"; then
        knit_fatal "Output \"${param_name}\" has unknown type \"${param_type}\"."
    fi
    if [ -z "$2" ]; then
        knit_warning "Not describing output \"${param_name}\" undermines its understandability."
    fi
    # The --unset fallback is opt-in: without it, an unset output records NULL.
    # When present, its value is type-checked here (like knit_output does for a
    # recorded value) so a declaration-time mismatch is caught at registration.
    local has_unset="false" unset_value=""
    if _knit_decl_flag_present "unset" "${@:3}"; then
        has_unset="true"
        _knit_get_parameter_ref unset_value "unset" "$@" || unset_value=""
        if ! knit_type_check "${param_type}" "${unset_value}"; then
            knit_fatal "Output \"${param_name}\" --unset expects type \"${param_type}\" but got \"${unset_value}\"."
        fi
    fi
    local cmd="${_KNIT_CURRENT_COMMAND}"
    local demangled_cmd="${_KNIT_CURRENT_COMMAND_DEMANGLED}"
    local output
    _knit_name_normalize output "${param_name}"
    # Reserve the name against the command's whole name space: a duplicate output,
    # or a clash with a parameter, an artifact, or a synthesized checksum column,
    # is rejected uniformly.
    _knit_reserve_name "_KNIT_CMD_${cmd}" "${demangled_cmd}" "Output" "${param_name}" "${output}"
    knit_trace "Adding output \"${param_name}\" (type: ${param_type}) to command \"${demangled_cmd}\"."
    printf -v "_KNIT_CMD_${cmd}_3_${output}_description" '%s' "$2"
    printf -v "_KNIT_CMD_${cmd}_3_${output}_has_unset"   '%s' "${has_unset}"
    printf -v "_KNIT_CMD_${cmd}_3_${output}_unset"       '%s' "${unset_value}"
    printf -v "_KNIT_CMD_${cmd}_3_${output}_type"        '%s' "${param_type}"
    _knit_set_add "_KNIT_CMD_${cmd}_outputs" "${output}"
    local no_checksum="false"
    _knit_decl_flag_present "no-checksum" "${@:3}" && no_checksum="true"
    _knit_register_checksum "output" "${param_type}" "${param_name}" "${no_checksum}"
    if _knit_decl_flag_present "result" "${@:3}"; then
        _knit_register_result "${param_name}"
    fi
}

# ------------------------------------------------------------------------------
# @fn knit_with_extra()
#
# Adds a description for extra parameters coming after "--".
#
# @param[in] description Description of the extra parameters.
# ------------------------------------------------------------------------------
knit_with_extra() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_with_extra should be used after a call to \"knit_register\"."
    fi
    local cmd="${_KNIT_CURRENT_COMMAND}"
    printf -v "_KNIT_CMD_${cmd}_extra" '%s' "$1"
}

# ------------------------------------------------------------------------------
# @fn knit_with_dispatch()
#
# Mark the command currently being registered as a dispatcher: a command that
# takes a target after "--" and forwards the remaining arguments to it (e.g.
# "submit" dispatches to a job, "setup" to a setup. This changes how "--help"
# renders the usage line, both for the dispatcher itself
# (`cmd [OPTIONS] -- <placeholder> [OPTIONS]`) and for its subcommands, which
# are invoked through it rather than directly.
#
# The description is stored as the extra-arguments description (as with
# knit_with_extra), so the "Extra" help section and the "extra allowed after
# --" argument check keep working. If no description is given, the placeholder
# is used.
#
# @param[in] placeholder  Name shown after "--" in the usage line (e.g. "job").
# @param[in] description  Optional description of the extra arguments.
# ------------------------------------------------------------------------------
knit_with_dispatch() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_with_dispatch should be used after a call to \"knit_register\"."
    fi
    knit_reject_if_wrapper "knit_with_dispatch"
    local cmd="${_KNIT_CURRENT_COMMAND}"
    printf -v "_KNIT_CMD_${cmd}_dispatch" '%s' "$1"
    printf -v "_KNIT_CMD_${cmd}_extra"    '%s' "${2:-$1}"
}

# ------------------------------------------------------------------------------
# @fn knit_with_table()
#
# Declare a database table for recording invocations of the command currently
# being registered. Must be called between knit_register and knit_done.
#
# If no table name is given, the demangled command name is used (e.g.
# "foo:bar" for a subcommand "foo bar"). An error is raised if the same table
# name is claimed by more than one command.
#
# At knit_done time a callback checks whether the table already exists with the
# correct schema. If absent it is created; if the schema has changed it is
# migrated. The table always has an "id" (uuid) column first, followed by all
# required parameters, optional parameters, flags, and outputs, each group
# sorted alphabetically.
#
# Example:
# ```
# knit_register "run" my_func "Run an experiment."
# knit_with_required "count:integer" "Number of iterations."
# knit_with_table           # uses table name "run"
# knit_with_table "my_runs" # uses table name "my_runs"
# my_func() { ... }
# knit_done
# ```
#
# @param[in] table_name Optional name of the database table. Defaults to the
#                   colon-separated command name.
# ------------------------------------------------------------------------------
knit_with_table() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_with_table must be called between knit_register and knit_done."
    fi

    local table_name
    if [[ $# -ge 1 && -n "$1" ]]; then
        table_name="$1"
    else
        table_name="${_KNIT_CURRENT_COMMAND_DEMANGLED}"
    fi

    if [[ -v _KNIT_DB_REGISTERED_TABLES["${table_name}"] ]]; then
        knit_fatal "Table \"${table_name}\" is already used by command \"${_KNIT_DB_REGISTERED_TABLES[${table_name}]}\"."
    fi

    _KNIT_DB_REGISTERED_TABLES["${table_name}"]="${_KNIT_CURRENT_COMMAND_DEMANGLED}"

    local cmd="${_KNIT_CURRENT_COMMAND}"
    printf -v "_KNIT_CMD_${cmd}_table" '%s' "${table_name}"

    knit_push_done_cb _knit_db_setup_table "${cmd}" "${table_name}"
}

# ------------------------------------------------------------------------------
# @fn knit_run_before()
#
# In the context of a knit_register, install a callback to run before the
# command currently being registered.
#
# Example:
# ```
# knit_register ...
# knit_run_before echo "Running before command"
# ```
# ------------------------------------------------------------------------------
knit_run_before() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_run_before should be used after a call to \"knit_register\"."
    fi
    knit_trace "Adding callback to run before ${_KNIT_CURRENT_COMMAND_DEMANGLED}."
    local cmd="${_KNIT_CURRENT_COMMAND}"
    local cb_list_name="_KNIT_CMD_${cmd}_before_cb"
    # shellcheck disable=SC2178
    local -n cb_list_ref="${cb_list_name}"
    local cb
    printf -v cb "%q " "$@"
    cb_list_ref+=("${cb}")
}

# ------------------------------------------------------------------------------
# @fn _knit_execute_before_commands()
#
# Evaluate the callbacks installed before a command. The callbacks are called
# with the calling command name (demangled) as context, as well as the list of
# parameters passed to the command.
#
# A before-callback expresses a precondition for running the command (asserting an
# invocation context, activating a setup, building a Spack environment). If one
# fails (returns non-zero), the remaining callbacks are skipped and that status is
# returned so the caller (_knit_invoke_command) can abort the command rather than
# run its body against an unmet precondition.
#
# @param[in] cmd Command (mangled name) for which to execute the before callbacks.
# @param[in] ... Arguments of the command.
# @return 0 if all callbacks succeeded, the first non-zero status otherwise.
# ------------------------------------------------------------------------------
_knit_execute_before_commands() {
    local cmd="$1"
    shift
    local demangled_cmd
    _knit_command_display demangled_cmd "${cmd}"
    knit_trace "Executing callbacks before ${demangled_cmd}."
    local cb_list_name="_KNIT_CMD_${cmd}_before_cb"
    # shellcheck disable=SC2178
    local -n cb_list_ref="${cb_list_name}"
    local status
    for cb in "${cb_list_ref[@]}"; do
        # shellcheck disable=SC2209 # callback string pre-escaped with printf %q by knit_run_before
        eval "${cb} $*" || {
            status=$?
            knit_trace "Before callback failed for ${demangled_cmd} (status ${status})."
            return "${status}"
        }
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn knit_run_after()
#
# In the context of a knit_register, install a callback to run after the
# command currently being registered.
#
# Example:
# ```
# knit_register ...
# knit_run_after echo "Running after command"
# ```
# ------------------------------------------------------------------------------
knit_run_after() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_run_after should be used after a call to \"knit_register\"."
    fi
    knit_trace "Adding callback to run after ${_KNIT_CURRENT_COMMAND_DEMANGLED}."
    local cmd="${_KNIT_CURRENT_COMMAND}"
    local cb_list_name="_KNIT_CMD_${cmd}_after_cb"
    # shellcheck disable=SC2178
    local -n cb_list_ref="${cb_list_name}"
    local cb
    printf -v cb "%q " "$@"
    cb_list_ref+=("${cb}")
}

# ------------------------------------------------------------------------------
# @fn _knit_execute_after_commands()
#
# Evaluate the callbacks installed after a command. The callbacks are called
# with the calling command name (demangled) as context, as well as the list of
# parameters passed to the command.
#
# @param[in] cmd Command (mangled name) for which to execute the after callbacks.
# @param[in] ... Arguments of the command.
# ------------------------------------------------------------------------------
_knit_execute_after_commands() {
    local cmd="$1"
    shift
    local demangled_cmd
    _knit_command_display demangled_cmd "${cmd}"
    knit_trace "Executing callbacks after ${demangled_cmd}."
    local cb_list_name="_KNIT_CMD_${cmd}_after_cb"
    # shellcheck disable=SC2178
    local -n cb_list_ref="${cb_list_name}"
    for cb in "${cb_list_ref[@]}"; do
        # shellcheck disable=SC2209 # callback string pre-escaped with printf %q by knit_run_after
        eval "${cb} $*"
    done
}

# ------------------------------------------------------------------------------
# @fn knit_command_run_before()
#
# Install a before-callback on an already-registered command, by name. This is
# the by-name twin of knit_run_before (which targets the command currently being
# registered); it is what a plugin uses to hook a command it did not register,
# e.g.
#
#     knit_command_run_before bootstrap my_plugin_prepare
#
# It is sugar over "knit_extend <cmd>; knit_run_before <fn...>; knit_done": the
# callback is appended to the command's before-callback list, so an existing
# callback is kept and the new one runs after it.
#
# @param[in] name Command name (hyphens/underscores/colons as the user types it).
# @param[in] ...  Callback function and its arguments.
# ------------------------------------------------------------------------------
knit_command_run_before() {
    local name="$1"
    shift
    local cmd
    _knit_command_mangle cmd "${name}"
    if ! _knit_set_find _KNIT_COMMANDS "${cmd}"; then
        knit_fatal "Cannot add a before-callback to \"${name}\": no command with that name is registered."
    fi
    knit_trace "Adding by-name callback to run before ${name}."
    local cb_list_name="_KNIT_CMD_${cmd}_before_cb"
    # shellcheck disable=SC2178
    local -n cb_list_ref="${cb_list_name}"
    local cb
    printf -v cb "%q " "$@"
    cb_list_ref+=("${cb}")
}

# ------------------------------------------------------------------------------
# @fn knit_command_run_after()
#
# Install an after-callback on an already-registered command, by name. This is
# the by-name twin of knit_run_after (which targets the command currently being
# registered); it is what a plugin uses to hook a command it did not register,
# e.g.
#
#     knit_command_run_after run my_plugin_collect
#
# It is sugar over "knit_extend <cmd>; knit_run_after <fn...>; knit_done": the
# callback is appended to the command's after-callback list, so an existing
# callback is kept and the new one runs after it.
#
# @param[in] name Command name (hyphens/underscores/colons as the user types it).
# @param[in] ...  Callback function and its arguments.
# ------------------------------------------------------------------------------
knit_command_run_after() {
    local name="$1"
    shift
    local cmd
    _knit_command_mangle cmd "${name}"
    if ! _knit_set_find _KNIT_COMMANDS "${cmd}"; then
        knit_fatal "Cannot add an after-callback to \"${name}\": no command with that name is registered."
    fi
    knit_trace "Adding by-name callback to run after ${name}."
    local cb_list_name="_KNIT_CMD_${cmd}_after_cb"
    # shellcheck disable=SC2178
    local -n cb_list_ref="${cb_list_name}"
    local cb
    printf -v cb "%q " "$@"
    cb_list_ref+=("${cb}")
}

# ------------------------------------------------------------------------------
# @fn knit_push_done_cb()
#
# In the context of a knit_register, push a callback to be called at the next
# call to knit_done. Multiple callbacks may be pushed; they are all called in
# reverse order of installation. The callback list is cleared after knit_done.
#
# @param[in] ... Callback function and its arguments.
# ------------------------------------------------------------------------------
knit_push_done_cb() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_push_done_cb should be used after a call to \"knit_register\"."
    fi
    knit_trace "Pushing done callback in ${_KNIT_CURRENT_COMMAND_DEMANGLED}."
    local cb
    printf -v cb "%q " "$@"
    _KNIT_DONE_CBS+=("${cb}")
}

# ==============================================================================
# Public decorator-authoring surface
#
# The registration-state accessors below let a plugin author its own decorators
# (functions that manipulate the command currently being registered) using the
# same machinery the built-in knit_with_* decorators use, without reaching into
# the _KNIT_CMD_<cmd>_* globals directly. They complement the registration
# primitives that are themselves part of the public API: knit_run_before,
# knit_run_after, knit_push_done_cb, and knit_reject_if_wrapper.
# ==============================================================================

# ------------------------------------------------------------------------------
# @fn knit_current_command()
#
# Print the name of the command currently being registered, in its
# colon-separated form (hyphens normalized to underscores). A decorator uses it
# to key per-command state or to build a message. Fatal when no command is being
# registered.
# ------------------------------------------------------------------------------
knit_current_command() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_current_command must be used after a call to \"knit_register\"."
    fi
    printf '%s\n' "${_KNIT_CURRENT_COMMAND_DEMANGLED}"
}

# ------------------------------------------------------------------------------
# @fn knit_add_command_note()
#
# Append a line to the "Requirements" block shown in the command's "--help"
# output. A decorator uses it to document a precondition it installs (e.g. "Needs
# a conda environment."). Fatal when no command is being registered.
#
# @param[in] text The note line to append.
# ------------------------------------------------------------------------------
knit_add_command_note() {
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "knit_add_command_note must be used after a call to \"knit_register\"."
    fi
    local cmd="${_KNIT_CURRENT_COMMAND}"
    # shellcheck disable=SC2178 # nameref to the command's notes array
    local -n _knit_notes_ref="_KNIT_CMD_${cmd}_notes"
    _knit_notes_ref+=("$1")
}

# ------------------------------------------------------------------------------
# @fn _knit_command_marker_var()
#
# Resolve the global variable name backing a per-command marker, storing it in
# the caller-named variable. Markers live in their own _KNIT_CMD_<cmd>_marker_*
# namespace so a plugin cannot collide with core per-command state. The marker
# name is normalized (hyphens to underscores) and validated; a name that is not a
# valid identifier is fatal.
#
# @param[out] __knit_ret Name of the variable to hold the resolved global name.
# @param[in] name The marker name.
# ------------------------------------------------------------------------------
_knit_command_marker_var() {
    # shellcheck disable=SC2178 # scalar nameref; the array use of __knit_ret is an unrelated earlier function
    local -n __knit_ret=$1
    if [[ ! -v _KNIT_CURRENT_COMMAND ]]; then
        knit_fatal "a command marker must be used after a call to \"knit_register\"."
    fi
    local normalized
    _knit_str_hyphens_to_underscores normalized "$2"
    if [[ ! "${normalized}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        knit_fatal "Invalid command marker name \"$2\"."
    fi
    # shellcheck disable=SC2178 # scalar nameref (see above)
    __knit_ret="_KNIT_CMD_${_KNIT_CURRENT_COMMAND}_marker_${normalized}"
}

# ------------------------------------------------------------------------------
# @fn knit_command_set_marker()
#
# Set a named marker on the command currently being registered. Together with
# knit_command_has_marker this lets a decorator enforce "at most one" of itself:
# test the marker, fatal if already set, then set it. Fatal when no command is
# being registered.
#
# @param[in] name The marker name.
# ------------------------------------------------------------------------------
knit_command_set_marker() {
    local marker_var
    _knit_command_marker_var marker_var "$1"
    printf -v "${marker_var}" '%s' '1'
}

# ------------------------------------------------------------------------------
# @fn knit_command_has_marker()
#
# Return success when the named marker is set on the command currently being
# registered, failure otherwise. Fatal when no command is being registered.
#
# @param[in] name The marker name.
# ------------------------------------------------------------------------------
knit_command_has_marker() {
    local marker_var
    _knit_command_marker_var marker_var "$1"
    [[ -n "${!marker_var:-}" ]]
}

# ------------------------------------------------------------------------------
# @fn knit_copy_function()
#
# Define a function <new> with the same body as an existing function <old>,
# leaving <old> in place. This is the canonical way for a plugin to preserve a
# function before overriding it — e.g. to save a built-in decorator under a new
# name, then redefine the original to wrap it:
#
#     knit_copy_function knit_with_optional knit_orig_with_optional
#     knit_with_optional() { ...; knit_orig_with_optional "$@"; ...; }
#
# Fatal when <old> is not a defined function. An existing <new> is overwritten.
#
# @param[in] old Name of the function to copy from (must be defined).
# @param[in] new Name of the function to define.
# ------------------------------------------------------------------------------
knit_copy_function() {
    local old="$1"
    local new="$2"
    if ! declare -F "${old}" > /dev/null; then
        knit_fatal "knit_copy_function: \"%s\" is not a defined function." "${old}"
    fi
    # "declare -f" prints the definition as "<old> ()\n{ ... }"; dropping the
    # first line leaves just the body, which is re-attached to <new>. eval is
    # required to define a function whose name is only known at run time; the
    # body comes from the shell's own declaration, so it is already well-formed.
    # shellcheck disable=SC2086 # the body is a single eval'd compound command
    eval "${new}() $(declare -f "${old}" | tail -n +2)"
}

# ------------------------------------------------------------------------------
# @fn knit_rename_function()
#
# Copy an existing function <old> to <new>, then remove <old>. Like
# knit_copy_function but moves the function out of the way entirely rather than
# leaving a second copy behind. Fatal when <old> is not a defined function.
#
# @param[in] old Name of the function to rename (must be defined).
# @param[in] new New name for the function.
# ------------------------------------------------------------------------------
knit_rename_function() {
    knit_copy_function "$1" "$2"
    unset -f "$1"
}

# ------------------------------------------------------------------------------
# @fn knit_get_invocation_args()
#
# Copy the current command's pending (expanded) argument list into the caller's
# array. Meant for a before-callback: it returns exactly the invocation args,
# with no offset to track (unlike the callback's own "$@", which is prefixed by
# the arguments the callback was registered with), and it reflects edits a
# previous before-callback made. Returns an empty list outside a before-callback.
#
# @param[out] args_out Name of the array to fill with the invocation args.
# ------------------------------------------------------------------------------
knit_get_invocation_args() {
    # shellcheck disable=SC2178 # nameref to the caller's array
    local -n __knit_ret=$1
    __knit_ret=("${_KNIT_INVOCATION_ARGS[@]}")
}

# ------------------------------------------------------------------------------
# @fn knit_set_invocation_args()
#
# Replace the pending (expanded) argument list of the command whose
# before-callbacks are running; the body and the recorded row then see the new
# list. The power-user escape hatch behind knit_set_parameter — the caller owns
# the whole list and it is NOT re-validated (edits land after the argument and
# --when checks). Fatal when there is no invocation in progress (i.e. not called
# from a non-wrapper command's before-callback).
#
# @param[in] ... The new argument tokens.
# ------------------------------------------------------------------------------
knit_set_invocation_args() {
    if [[ -z "${_KNIT_INVOCATION_CMD}" ]]; then
        knit_fatal "knit_set_invocation_args must be called from a command's before-callback."
    fi
    _KNIT_INVOCATION_ARGS=("$@")
}

# ------------------------------------------------------------------------------
# @fn knit_set_parameter()
#
# Set (or override) one declared parameter of the command whose before-callbacks
# are running, editing the pending argument list in place: the body and the
# recorded row then see the new value. This is the ergonomic way to inject a
# value — e.g. a plugin filling a parameter from its own source. The name must be
# a declared required/optional parameter or flag of the command (fatal otherwise)
# and the value must match its type (checked with the standard type validator).
# An existing occurrence is replaced; an absent one is appended. Fatal outside a
# command's before-callback.
#
# Note: like knit_set_invocation_args, the injection happens AFTER the required-
# argument and --when checks, so an injected value is not re-checked against those
# (only its type is).
#
# @param[in] name  Parameter name (hyphens and underscores interchangeable).
# @param[in] value Value to set.
# ------------------------------------------------------------------------------
knit_set_parameter() {
    if [[ -z "${_KNIT_INVOCATION_CMD}" ]]; then
        knit_fatal "knit_set_parameter must be called from a command's before-callback."
    fi
    local cmd="${_KNIT_INVOCATION_CMD}"
    local name
    _knit_name_normalize name "$1"
    local value="$2"

    local demangled
    _knit_command_display demangled "${cmd}"
    if ! _knit_set_find "_KNIT_CMD_${cmd}_required" "${name}" \
        && ! _knit_set_find "_KNIT_CMD_${cmd}_optional" "${name}" \
        && ! _knit_set_find "_KNIT_CMD_${cmd}_flags" "${name}"; then
        knit_fatal "knit_set_parameter: \"%s\" is not a parameter of \"%s\"." \
            "${name}" "${demangled}"
    fi
    # Reject a type mismatch with the standard message (a flag or an untyped
    # parameter has no recorded type and is left unchecked).
    _knit_check_argument_type "${cmd}" "${demangled}" "${name}" "${value}"

    # Replace the value after an existing "--<name>" (matched on the normalized
    # name, so a hyphen/underscore or "--name=value" spelling still matches);
    # otherwise append a fresh "--<name> <value>" pair.
    local i found=0
    for (( i = 0; i < ${#_KNIT_INVOCATION_ARGS[@]}; i++ )); do
        local tok="${_KNIT_INVOCATION_ARGS[i]}"
        [[ "${tok}" == --* ]] || continue
        local aname; _knit_arg_name aname "${tok}"
        [[ "${aname}" == "${name}" ]] || continue
        if [[ "${tok}" == --*=* ]]; then
            _KNIT_INVOCATION_ARGS[i]="--${name}=${value}"
        else
            _KNIT_INVOCATION_ARGS[i+1]="${value}"
        fi
        found=1
        break
    done
    if (( ! found )); then
        _KNIT_INVOCATION_ARGS+=("--${name}" "${value}")
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_check_argument_type()
#
# Validate that the value provided for a parameter conforms to the parameter's
# declared type. On mismatch the script stops with a fatal error; for enum types
# the message lists the accepted values. Parameters with no recorded type (e.g.
# framework-internal ones) are left unchecked.
#
# @param[in] cmd Command the parameter belongs to (mangled).
# @param[in] demangled_cmd Human-readable command name (used in messages).
# @param[in] name Parameter name (normalized).
# @param[in] value Value provided for the parameter.
# ------------------------------------------------------------------------------
_knit_check_argument_type() {
    local cmd="$1"
    local demangled_cmd="$2"
    local name="$3"
    local value="$4"
    local param_type
    _knit_param_type param_type "${cmd}" "${name}"
    if [[ -z "${param_type}" ]] || knit_type_check "${param_type}" "${value}"; then
        return 0
    fi
    local alt_format
    _knit_str_underscores_to_hyphens alt_format "${name}"
    local resolved
    _knit_type_resolve_alias resolved "${param_type}" || resolved=""
    if [[ -n "${resolved}" ]] && [[ -v _KNIT_ENUMS["${resolved}"] ]]; then
        local values
        values=$(knit_enum_values "${resolved}" ", ")
        knit_fatal "Parameter --${alt_format} of \"${demangled_cmd}\" expects one of: ${values} (got \"${value}\")."
    fi
    knit_fatal "Parameter --${alt_format} of \"${demangled_cmd}\" expects a value of type \"${param_type}\" (got \"${value}\")."
}

# ------------------------------------------------------------------------------
# @fn _knit_check_command_arguments()
#
# Check that the arguments expected by the command are provided. This function
# will fail with a fatal error (i.e. the script will stop) if a required
# argument is not provided, if an argument provided does not match any expected,
# or if a value does not conform to its parameter's declared type.
#
# @param[in] cmd Name of the command (mangled).
# @param[in] ... Arguments to pass to the command.
# ------------------------------------------------------------------------------
_knit_check_command_arguments() {
    local cmd="$1"
    local demangled_cmd
    _knit_command_display demangled_cmd "${cmd}"
    shift
    local args=("$@")
    # Check that all the required arguments have been provided
    local required_args_varname="_KNIT_CMD_${cmd}_required"
    local option
    while read -r option; do
        if [[ -v "_KNIT_CMD_${cmd}_2_${option}_when" ]]; then continue; fi
        if knit_get_parameter "${option}" "${args[@]}" > /dev/null; then
            continue
        fi
        local option_display
        _knit_format_option_alternatives option_display "${option}"
        knit_fatal "Command \"${demangled_cmd}\" requires a ${option_display} option."
    done < <(_knit_set_iter "${required_args_varname}")
    # Check that all the arguments provided are expected options or flags
    local optional_args_varname="_KNIT_CMD_${cmd}_optional"
    local flags_args_varname="_KNIT_CMD_${cmd}_flags"
    local extra_varname="_KNIT_CMD_${cmd}_extra"
    for ((i=0; i<${#args[@]}; i++)); do
        local arg="${args[i]}"
        if [[ "${arg}" == "--" ]]; then
            if [ -z "${!extra_varname}" ]; then
                knit_fatal "Unexpected extra arguments passed to \"${demangled_cmd}\" command."
            fi
            break
        fi
        if [[ "${arg}" != --* ]]; then
            knit_fatal "Unexpected argument \"${arg}\" passed to \"${demangled_cmd}\" command."
        fi
        local name
        _knit_arg_name name "${arg}"
        # Required/optional parameters consume the following token as their
        # value, unless the value was supplied inline as "--name=value". Flags
        # never consume a token. The consumed value is checked against the
        # parameter's declared type.
        if _knit_set_find "${required_args_varname}" "${name}" \
        || _knit_set_find "${optional_args_varname}" "${name}"; then
            local value
            if [[ "${arg}" == --*=* ]]; then
                value="${arg#*=}"
            else
                i=$((i+1))
                value="${args[i]}"
            fi
            _knit_check_argument_type "${cmd}" "${demangled_cmd}" "${name}" "${value}"
            continue
        fi
        if _knit_set_find "${flags_args_varname}" "${name}"; then
            continue
        fi
        knit_fatal "Unexpected argument \"${arg}\" passed to \"${demangled_cmd}\" command."
    done
}

# ------------------------------------------------------------------------------
# @fn _knit_find_flag()
#
# This function takes a flag and checks if it appears in the remaining list of
# arguments, returning 0 if it does, 1 otherwise.
#
# Example:
# ```
# _knit_find_option "--help" aaa bbb ccc --help ddd
# ```
# will return 0 because "--help" was found.
#
# @param[in] flag Flag to find.
# @param[in] ... List of arguments to search from.
# @return 0 if the flag was found, 1 otherwise.
# ------------------------------------------------------------------------------
_knit_find_flag() {
    local flag
    _knit_arg_name flag "$1"
    shift
    local list=("$@")

    local item
    for item in "${list[@]}"; do
        if [[ "${item}" == "--" ]]; then
            break
        fi
        if [[ "${item}" != --* ]]; then
            continue
        fi
        local aname; _knit_arg_name aname "${item}"
        if [[ "${aname}" == "${flag}" ]]; then
            return 0
        fi
    done

    return 1
}

# ------------------------------------------------------------------------------
# @fn _knit_expand_command_arguments()
#
# Adds optional arguments that are not provided in the arguments, and converts
# flags into --flag true or --flag false.
#
# @param[in] name Name of the command.
# @param[in] ... Arguments to pass to the command.
# ------------------------------------------------------------------------------
_knit_expand_command_arguments() {
    local cmd="$1"
    shift
    # Separate arguments and extra (after -- )
    local args=()
    local extra_args=()
    local done_with_args="false"
    for arg in "$@"; do
        if [[ "${arg}" == "--" ]]; then
            done_with_args="true"
            extra_args+=("${arg}")
        elif [[ "${done_with_args}" == "false" ]]; then
            # The "--name=value" form is handled by knit_get_parameter and the
            # argument validators, so tokens are passed through verbatim here.
            args+=("${arg}")
        else
            extra_args+=("${arg}")
        fi
    done
    # Add optional arguments that have not been provided
    local optional_args_varname="_KNIT_CMD_${cmd}_optional"
    while read -r option; do
        if knit_get_parameter "${option}" "${args[@]}" > /dev/null; then
            continue
        fi
        local default_value
        _knit_param_default default_value "${cmd}" "${option}"
        # Resolve an "ENV[NAME]" default against the current environment (see
        # _knit_resolve_default); ordinary defaults are returned unchanged.
        default_value=$(_knit_resolve_default "${default_value}")
        args+=("--${option}" "${default_value}")
    done < <(_knit_set_iter "${optional_args_varname}")
    # Handle flags (add them as option with value "true" or "false")
    local flags_args_varname="_KNIT_CMD_${cmd}_flags"
    local flag
    while read -r flag; do
        if _knit_find_flag "--${flag}" "${args[@]}"; then
            local i
            for i in "${!args[@]}"; do
                # Match by normalized name so a flag registered as "no_setup"
                # is found whether the user wrote --no-setup or --no_setup.
                [[ "${args[$i]}" == --* ]] || continue
                local aname; _knit_arg_name aname "${args[$i]}"
                if [[ "${aname}" == "${flag}" ]]; then
                    # Insert "true" after the flag
                    args=("${args[@]:0:i+1}" "true" "${args[@]:i+1}")
                    break
                fi
            done
        else
            args+=("--${flag}" "false")
        fi
    done < <(_knit_set_iter "${flags_args_varname}")
    # Print the resulting arguments NUL-separated so the caller can use readarray -d ''
    for arg in "${args[@]}" "${extra_args[@]}"; do
        printf '%s\0' "${arg}"
    done
}

# ------------------------------------------------------------------------------
# @fn _knit_help_render_entry()
#
# Render a single "--help" entry (an option row or a subcommand row) with an
# optional word-wrapped, hanging-indented description:
#
#   <head><first words of the description>
#   <indent spaces><more words>
#   ...
#
# where <head> is the fully-formatted leading column (indentation, the padded
# option/subcommand name, and — for options — the "[annotation] " prefix) and
# continuation lines are indented to <indent> columns so the wrapped text forms
# a clean hanging indent under the description column.
#
# Wrapping is applied only when a usable terminal width is known and the
# continuation column is wide enough; otherwise the entry falls back to a single
# line ("<head><description>"), byte-for-byte identical to the pre-wrapping
# output, so piped or redirected help stays unchanged.
#
# @param[in] width       Terminal width in columns, or 0 for "no wrapping".
# @param[in] head        Literal leading text printed before the description on the
#                    first line (may contain ANSI escape sequences).
# @param[in] head_len    Display width of <head> (escape bytes excluded), i.e. the
#                    column at which the first-line description begins.
# @param[in] indent      Number of spaces used to indent continuation lines.
# @param[in] description Description text, wrapped at word boundaries.
# ------------------------------------------------------------------------------
_knit_help_render_entry() {
    local width="$1"
    local head="$2"
    local head_len="$3"
    local indent="$4"
    local description="$5"

    # Minimum description column width below which wrapping carries too few words
    # per line to be worthwhile; fall back to a single line instead.
    local min_desc_col=24

    # Fallback: no usable width, or the continuation column would be too narrow.
    # Reproduces the historical single-line layout exactly.
    if (( width <= 0 )) || (( width - indent < min_desc_col )); then
        printf "%s%s\n" "${head}" "${description}"
        return 0
    fi

    # Split the description into words, collapsing runs of whitespace.
    local words
    read -r -a words <<< "${description}"
    if (( ${#words[@]} == 0 )); then
        printf "%s\n" "${head}"
        return 0
    fi

    local indent_pad
    printf -v indent_pad "%*s" "${indent}" ""

    # First line: the head, then as many words as fit within the terminal width.
    # Continuation lines start at the indent column. At least one word is placed
    # per line even if it overflows, so a single long word cannot stall.
    local line="${head}"
    local col="${head_len}"
    local first_on_line="true"
    local word
    for word in "${words[@]}"; do
        if [[ "${first_on_line}" == "true" ]]; then
            line+="${word}"
            col=$((col + ${#word}))
            first_on_line="false"
        elif (( col + 1 + ${#word} <= width )); then
            line+=" ${word}"
            col=$((col + 1 + ${#word}))
        else
            printf "%s\n" "${line}"
            line="${indent_pad}${word}"
            col=$((indent + ${#word}))
        fi
    done
    printf "%s\n" "${line}"
}

# ------------------------------------------------------------------------------
# @fn _knit_print_options_block()
#
# Print the "Options"-style listing for a single command: a titled section with
# an hrule, then (optionally) the "--help" entry, then the command's required
# parameters, optional parameters, and flags, each column-aligned. Extracted so
# it can be printed both for a command's own options and, for a subcommand
# invoked through a dispatcher, for the dispatcher's options as well.
#
# @param[in] cmd       Mangled command name whose options to print.
# @param[in] title     Section title (e.g. "Options" or "submit options").
# @param[in] with_help "true" to include the "--help" entry, "false" otherwise.
# ------------------------------------------------------------------------------
_knit_print_options_block() {
    local cmd="$1"
    local title="$2"
    local with_help="$3"

    local required_args_varname="_KNIT_CMD_${cmd}_required"
    local optional_args_varname="_KNIT_CMD_${cmd}_optional"
    local flags_args_varname="_KNIT_CMD_${cmd}_flags"

    local hrule
    printf -v hrule "%*s" "${#title}" ""
    hrule="${hrule// /-}"
    printf "%s\n%s\n" "${title}" "${hrule}"

    local max_opt_length=4 # size of "help"
    local opt
    local opt2
    while read -r opt; do
        opt2="--${opt} <value>"
        local opt_length=${#opt2}
        if (( opt_length > max_opt_length )); then
            max_opt_length=${opt_length}
        fi
    done < <(_knit_set_iter "${required_args_varname}")
    while read -r opt; do
        opt2="--${opt} <value>"
        local opt_length=${#opt2}
        if (( opt_length > max_opt_length )); then
            max_opt_length=${opt_length}
        fi
    done < <(_knit_set_iter "${optional_args_varname}")
    while read -r opt; do
        opt2="--${opt}"
        local opt_length=${#opt2}
        if (( opt_length > max_opt_length )); then
            max_opt_length=${opt_length}
        fi
    done < <(_knit_set_iter "${flags_args_varname}")

    local description
    local default

    # Word-wrap descriptions under the annotation column when a usable terminal
    # width is known; the helper falls back to today's single-line layout for
    # pipes/redirects and narrow terminals.
    local width
    _knit_terminal_width width
    local indent=$((2 + max_opt_length + 2))
    local head

    if [[ "${with_help}" == "true" ]]; then
        printf -v head "  %-${max_opt_length}s  " "--help"
        _knit_help_render_entry "${width}" "${head}" "${#head}" "${indent}" \
            "Print this help message and exit."
    fi
    while read -r opt; do
        _knit_param_description description "${cmd}" "${opt}"
        _knit_str_underscores_to_hyphens opt2 "${opt}"
        opt2="--${opt2}"
        local when_raw_var="_KNIT_CMD_${cmd}_2_${opt}_when_raw"
        local annotation="required"
        local rtype
        _knit_resource_param_type rtype "${cmd}" "${opt}"
        [[ -n "${rtype}" ]] && annotation+=", resource: ${rtype}"
        local akind
        _knit_input_artifact_param_kind akind "${cmd}" "${opt}"
        [[ -n "${akind}" ]] && annotation+=", artifact: ${akind}"
        local aquant aphrase
        _knit_input_artifact_quantifier aquant "${cmd}" "${opt}"
        _knit_artifact_cardinality_phrase aphrase "${aquant}"
        [[ -n "${aphrase}" ]] && annotation+=", ${aphrase}"
        if [[ -v "${when_raw_var}" ]]; then
            annotation+=", when: ${!when_raw_var}"
        fi
        printf -v head "  %-${max_opt_length}s  [%s] " "${opt2} <value>" "${annotation}"
        _knit_help_render_entry "${width}" "${head}" "${#head}" "${indent}" "${description}"
    done < <(_knit_set_iter "${required_args_varname}")
    while read -r opt; do
        _knit_param_description description "${cmd}" "${opt}"
        _knit_param_default default "${cmd}" "${opt}"
        _knit_str_underscores_to_hyphens opt2 "${opt}"
        opt2="--${opt2}"
        local when_raw_var="_KNIT_CMD_${cmd}_2_${opt}_when_raw"
        local annotation="default: '${default}'"
        local rtype
        _knit_resource_param_type rtype "${cmd}" "${opt}"
        [[ -n "${rtype}" ]] && annotation+=", resource: ${rtype}"
        local akind
        _knit_input_artifact_param_kind akind "${cmd}" "${opt}"
        [[ -n "${akind}" ]] && annotation+=", artifact: ${akind}"
        local aquant aphrase
        _knit_input_artifact_quantifier aquant "${cmd}" "${opt}"
        _knit_artifact_cardinality_phrase aphrase "${aquant}"
        [[ -n "${aphrase}" ]] && annotation+=", ${aphrase}"
        if [[ -v "${when_raw_var}" ]]; then
            annotation+=", when: ${!when_raw_var}"
        fi
        printf -v head "  %-${max_opt_length}s  [%s] " "${opt2} <value>" "${annotation}"
        _knit_help_render_entry "${width}" "${head}" "${#head}" "${indent}" "${description}"
    done < <(_knit_set_iter "${optional_args_varname}")
    while read -r opt; do
        _knit_param_description description "${cmd}" "${opt}"
        _knit_str_underscores_to_hyphens opt2 "${opt}"
        opt2="--${opt2}"
        local when_raw_var="_KNIT_CMD_${cmd}_2_${opt}_when_raw"
        local annotation="flag"
        if [[ -v "${when_raw_var}" ]]; then
            annotation="flag, when: ${!when_raw_var}"
        fi
        printf -v head "  %-${max_opt_length}s  [%s] " "${opt2}" "${annotation}"
        _knit_help_render_entry "${width}" "${head}" "${#head}" "${indent}" "${description}"
    done < <(_knit_set_iter "${flags_args_varname}")
}

# ------------------------------------------------------------------------------
# @fn _knit_print_command_usage()
#
# Print the help message for a command/subcommand.
#
# @param[in] ...cmds Command and subcommand names
# ------------------------------------------------------------------------------
_knit_print_command_usage() {
    local cmd
    _knit_command_mangle cmd "$*"
    # Ensure any lazy subcommands are registered before this command's subcommand
    # list is read below. A no-op for a command without a discovery function, so
    # the root ("__main__", always eager) is unaffected.
    _knit_ensure_discovered "${cmd}"
    local display
    # Registered spelling (with any hyphens), space-separated like the invocation
    # form; the display path joins segments with ":", never a space.
    _knit_command_display display "${cmd}"
    display="${display//:/ }"
    local extra_var="_KNIT_CMD_${cmd}_extra"
    local dispatch_var="_KNIT_CMD_${cmd}_dispatch"

    # A subcommand invoked through a dispatcher (e.g. a job under "submit") is
    # not run as "<parent> <name>" but as "<parent> [OPTIONS] -- <name>
    # [OPTIONS]". Detect that case from the parent's dispatch marker so the usage
    # line reflects the real grammar. A dispatcher may also have ordinary nested
    # subcommands (submit prepared / submit next), which run as "<parent> <name>";
    # those keep their type "command" (only knit_register_job/_app set a dispatched
    # kind), so a dispatched child is one whose own type is not "command".
    local parent
    _knit_command_get_parents parent "${cmd}"
    local is_dispatched_child="false"
    if [[ -n "${parent}" ]]; then
        local parent_dispatch_var="_KNIT_CMD_${parent}_dispatch"
        local child_type_var="_KNIT_CMD_${cmd}_type"
        if [[ -v "${parent_dispatch_var}" && -n "${!parent_dispatch_var}" \
              && "${!child_type_var:-command}" != "command" ]]; then
            is_dispatched_child="true"
        fi
    fi

    if [[ "${cmd}" == "__main__" ]]; then
        printf "Usage: %s [OPTIONS]\n\n" "$0"
    elif [[ -n "${!dispatch_var}" ]]; then
        printf "Usage: %s %s [OPTIONS] -- <%s> [OPTIONS]\n\n" \
            "$0" "${display}" "${!dispatch_var}"
    elif [[ "${is_dispatched_child}" == "true" ]]; then
        local parent_display leaf leaf_var
        _knit_command_display parent_display "${parent}"
        parent_display="${parent_display//:/ }"
        leaf_var="_KNIT_CMD_${cmd}_display"
        leaf="${!leaf_var}"
        printf "Usage: %s %s [OPTIONS] -- %s [OPTIONS]\n\n" \
            "$0" "${parent_display}" "${leaf}"
    elif [ -z "${!extra_var}" ]; then
        printf "Usage: %s %s [OPTIONS]\n\n" "$0" "${display}"
    else
        printf "Usage: %s %s [OPTIONS] -- [EXTRA]\n\n" "$0" "${display}"
    fi

    local description_var="_KNIT_CMD_${cmd}_description"
    printf "  %s\n\n" "${!description_var}"

    _knit_print_options_block "${cmd}" "Options" "true"

    # For a subcommand invoked through a dispatcher, also list the dispatcher's
    # own options (e.g. "submit"'s --setup, "setup"'s --path), which are passed
    # before the "--".
    if [[ "${is_dispatched_child}" == "true" ]]; then
        local parent_display
        _knit_command_display parent_display "${parent}"
        parent_display="${parent_display//:/ }"
        printf "\n"
        _knit_print_options_block "${parent}" "${parent_display} options" "false"
    fi

    # Free-form requirement notes (e.g. a job's knit_with_setup requirement).
    local -n notes_ref="_KNIT_CMD_${cmd}_notes"
    if [[ "${#notes_ref[@]}" -gt 0 ]]; then
        printf "\nRequirements\n------------\n"
        local note
        for note in "${notes_ref[@]}"; do
            printf "  %s\n" "${note}"
        done
    fi

    local subcommands=()
    local subcommands_full=()
    local subcommands_highlight=()
    local max_subcommand_len=0
    local c
    # Highlighting is cosmetic and applied only when stdout is a terminal and the
    # NO_COLOR environment variable is unset (the de-facto standard). When output
    # is piped or redirected, names are printed plain so scripts and tests are
    # unaffected.
    local use_color="false"
    if [[ -z "${NO_COLOR+x}" ]] && _knit_stdout_is_terminal; then
        use_color="true"
    fi
    # The direct children come straight from the tree adjacency, in registration
    # order: the root commands for "__main__", else the command's own list.
    local children_var
    if [[ "${cmd}" == "__main__" ]]; then
        children_var="_KNIT_ROOT_COMMANDS"
    else
        children_var="_KNIT_CMD_${cmd}_subcommands"
    fi
    local -n children_ref="${children_var}"
    # Before bootstrap, omit any child that is not usable before bootstrap: it
    # cannot run yet (the runtime guard would refuse it), so listing it would be
    # misleading. After bootstrap every non-hidden child is listed.
    #
    # This filter only applies where the distinction is meaningful: at the root
    # and under a command that is itself usable before bootstrap, the surviving
    # children are exactly what the user can run right now. Under a command that
    # is NOT usable before bootstrap (one the user explicitly drilled into, e.g.
    # "remove --help" before bootstrap) every child is likewise not usable --- the
    # usable set is a connected subtree (validation rule 3), so a not-usable
    # parent can have no usable child --- and filtering would leave a misleading
    # empty list. There we list all children so the command's structure stays
    # discoverable to a user who already knows the command exists. Truly hidden
    # ("_"-prefixed) children are still omitted in every case.
    local pre_bootstrap="false"
    if ! _knit_is_bootstrapped \
        && { [[ "${cmd}" == "__main__" ]] \
             || _knit_command_is_usable_before_bootstrap "${cmd}"; }; then
        pre_bootstrap="true"
    fi
    for c in "${children_ref[@]}"; do
        if _knit_command_hidden "${c}"; then
            continue
        fi
        if [[ "${pre_bootstrap}" == "true" ]] \
            && ! _knit_command_is_usable_before_bootstrap "${c}"; then
            continue
        fi
        local name name_var
        name_var="_KNIT_CMD_${c}_display"
        name="${!name_var}"
        subcommands+=("${name}")
        subcommands_full+=("${c}")
        local highlight="false"
        if [[ "${use_color}" == "true" ]] && _knit_command_highlighted "${c}"; then
            highlight="true"
        fi
        subcommands_highlight+=("${highlight}")
        if ((max_subcommand_len < ${#name})); then
            max_subcommand_len=${#name}
        fi
    done
    if [ "${#subcommands[@]}" -gt "0" ]; then
        local sub_name="_KNIT_CMD_${cmd}_subcommand_title"
        sub_name=${!sub_name}
        local hrule
        printf -v hrule "%*s" "${#sub_name}" ""
        hrule="${hrule// /-}"
        printf "\n%s\n%s\n" "${sub_name}" "${hrule}"
        # Descriptions wrap under the description column when a usable terminal
        # width is known; the head (indent + right-justified name + gap) is a
        # fixed display width, so continuation lines hang at that same column.
        local width
        _knit_terminal_width width
        local sub_indent=$((2 + max_subcommand_len + 3))
        local i
        for ((i=0; i<${#subcommands[@]}; i++)); do
            local description_var="_KNIT_CMD_${subcommands_full[i]}_description"
            local description="${!description_var}"
            local head
            if [[ "${subcommands_highlight[i]}" == "true" ]]; then
                # Right-justify on the PLAIN name length (a %*s field width would
                # count the ANSI escape bytes and misalign the column), then emit
                # the bold name manually. The head's display width is unchanged.
                local pad
                printf -v pad "%*s" "$((max_subcommand_len - ${#subcommands[i]}))" ""
                head="  ${pad}${_KNIT_COLORS[bold]}${subcommands[i]}${_KNIT_COLORS[reset]}   "
            else
                printf -v head "  %${max_subcommand_len}s   " "${subcommands[i]}"
            fi
            _knit_help_render_entry "${width}" "${head}" "${sub_indent}" \
                "${sub_indent}" "${description}"
        done
    fi

    if [ -n "${!extra_var}" ]; then
        printf "\nExtra"
        printf "\n-----\n"
        printf "  %s\n" "${!extra_var}"
    fi

    # Note (on stderr) any plugin deferred this invocation, so a user reading
    # --help sees that some commands/decorators are missing until it is fetched.
    _knit_plugin_print_deferred_footer
}

# ------------------------------------------------------------------------------
# @fn _knit_build_constraint_json()
#
# Build a jq JSON object from an expanded argument list, using type metadata to
# emit integers/reals/booleans as JSON native types and all other values as
# strings. Each parameter may be given as "--name value" or "--name=value"
# (flags already converted to "true"/"false" by _knit_expand_command_arguments).
#
# @param[in] cmd Mangled command name (used for type lookups).
# @param[in] ... Expanded argument list.
# ------------------------------------------------------------------------------
_knit_build_constraint_json() {
    local cmd="$1"
    shift
    local jq_args=("-n")
    local i=1
    while (( i <= $# )); do
        local token="${!i}"
        [[ "${token}" == "--" ]] && break
        local key val
        _knit_arg_name key "${token}"
        if [[ "${token}" == --*=* ]]; then
            # Inline "--name=value": value is part of the token.
            val="${token#*=}"
            i=$(( i + 1 ))
        else
            # Separate "--name value": value is the following token.
            i=$(( i + 1 ))
            val="${!i}"
            i=$(( i + 1 ))
        fi
        local type_var="_KNIT_CMD_${cmd}_2_${key}_type"
        local param_type="${!type_var:-string}"
        case "${param_type}" in
            integer|real|boolean)
                # An omitted optional numeric/boolean expands to the empty
                # string; emit JSON null so a constraint can still test it
                # (e.g. ".x > 0" is false when --x was not given) instead of
                # feeding jq an invalid --argjson value.
                [[ -z "${val}" ]] && val="null"
                jq_args+=("--argjson" "${key}" "${val}") ;;
            *)                    jq_args+=("--arg"      "${key}" "${val}") ;;
        esac
    done
    knit_jq "${jq_args[@]}" "\$ARGS.named"
}

# ------------------------------------------------------------------------------
# @fn _knit_check_constraints()
#
# Evaluate all --when constraints declared for a command against the provided
# arguments. For each constrained parameter:
#   - If the condition evaluates to true and the parameter is required but absent
#     from the original (user-provided) arguments, a fatal error is raised.
#   - If the condition evaluates to false and the parameter is present in the
#     original arguments, a fatal error is raised.
# Returns 0 immediately when the experiment is not bootstrapped (jq unavailable).
#
# @param[in] cmd Mangled command name.
# @param[in] orig_ref Name of bash array holding the original (pre-expansion) args.
# @param[in] exp_ref  Name of bash array holding the expanded args.
# ------------------------------------------------------------------------------
_knit_check_constraints() {
    if ! _knit_is_bootstrapped; then return 0; fi
    local cmd="$1"
    local -n _orig_ref="$2"
    local -n _exp_ref="$3"

    # Early exit if no constrained params exist (avoids needless jq invocation).
    local _has_constraints=false
    local _set_name _param
    for _set_name in required optional flags; do
        while IFS= read -r _param; do
            [[ -v "_KNIT_CMD_${cmd}_2_${_param}_when" ]] && { _has_constraints=true; break 2; }
        done < <(_knit_set_iter "_KNIT_CMD_${cmd}_${_set_name}")
    done
    [[ "${_has_constraints}" == "false" ]] && return 0

    local demangled_cmd
    _knit_command_display demangled_cmd "${cmd}"

    local json
    json=$(_knit_build_constraint_json "${cmd}" "${_exp_ref[@]}")

    local set_name param when_var when_expr cond_result user_provided
    for set_name in required optional flags; do
        while IFS= read -r param; do
            when_var="_KNIT_CMD_${cmd}_2_${param}_when"
            [[ ! -v "${when_var}" ]] && continue
            when_expr="${!when_var}"
            cond_result=$(knit_jq -n --argjson _obj "${json}" "\$_obj | ${when_expr}")
            if [[ "${cond_result}" != "true" && "${cond_result}" != "false" ]]; then
                knit_fatal "Constraint expression for --${param} in \"${demangled_cmd}\" did not evaluate to a boolean."
            fi
            user_provided=false
            if [[ "${set_name}" == "flags" ]]; then
                _knit_find_flag "--${param}" "${_orig_ref[@]}" && user_provided=true
            else
                knit_get_parameter "${param}" "${_orig_ref[@]}" > /dev/null && user_provided=true
            fi
            if [[ "${cond_result}" == "true" ]]; then
                if [[ "${set_name}" == "required" && "${user_provided}" == "false" ]]; then
                    local param_display
                    _knit_format_option_alternatives param_display "${param}"
                    knit_fatal "Command \"${demangled_cmd}\" requires ${param_display} when the constraint is satisfied."
                fi
            else
                if [[ "${user_provided}" == "true" ]]; then
                    knit_fatal "Parameter --${param} must not be provided for command \"${demangled_cmd}\" when the constraint is not satisfied."
                fi
            fi
        done < <(_knit_set_iter "_KNIT_CMD_${cmd}_${set_name}")
    done
}

# ------------------------------------------------------------------------------
# @fn _knit_checksum_require_exists()
#
# Verify that a checksummed file/directory value refers to an existing target,
# fataling with a direction-specific message if it does not. A "file" must be a
# regular file (-f), a "directory" must be a directory (-d). An input that does
# not exist is a broken precondition; an output missing on a successful
# completion is a broken postcondition — both are fatal, so a run never records a
# checksum for an artifact that was not there.
#
# @param[in] demangled_cmd Human-readable command name (for the message).
# @param[in] direction     "input" or "output" (shapes the error message).
# @param[in] name          Normalized parameter/output name (for the message).
# @param[in] kind          "file" or "directory".
# @param[in] value         The path to check.
# ------------------------------------------------------------------------------
_knit_checksum_require_exists() {
    local demangled_cmd="$1"
    local direction="$2"
    local name="$3"
    local kind="$4"
    local value="$5"
    _knit_checksum_target_exists "${kind}" "${value}" && return 0
    if [[ "${direction}" == "input" ]]; then
        knit_fatal "Input ${kind} \"${name}\" of \"${demangled_cmd}\" does not exist: \"${value}\"."
    else
        knit_fatal "Output ${kind} \"${name}\" of \"${demangled_cmd}\" was not produced: \"${value}\"."
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_checksum_target_exists()
#
# Test whether a checksummed file/directory value refers to an existing target: a
# "file" must be a regular file (-f), a "directory" must be a directory (-d).
# Returns success/failure without fataling, so a tolerant caller (an output hook
# after a FAILED body, which may legitimately have produced only some outputs)
# can skip a missing target rather than abort. _knit_checksum_require_exists is
# the fatal wrapper for the strict callers (inputs, and outputs of a success).
#
# @param[in] kind  "file" or "directory".
# @param[in] value The path to test.
# @return 0 if the target exists and matches the kind, 1 otherwise.
# ------------------------------------------------------------------------------
_knit_checksum_target_exists() {
    local kind="$1"
    local value="$2"
    case "${kind}" in
        file)      [[ -f "${value}" ]] ;;
        directory) [[ -d "${value}" ]] ;;
        *)         return 1 ;;
    esac
}

# ------------------------------------------------------------------------------
# @fn _knit_checksum_stash()
#
# Record a computed digest for the currently-recording command by setting the
# companion "<param>_checksum" output value in the command's in-memory output
# store, so the normal row-recording machinery writes it. The digest is stored
# algorithm-prefixed ("sha256:<hex>"). This is the source-agnostic seam every
# path feeds: the non-app input hook, the non-app output hook, and (later) the
# app dispatcher all land a digest here for the same column writer.
#
# @param[in] cmd   Mangled command name.
# @param[in] param Normalized parameter/output name whose companion column to set.
# @param[in] hex   The bare 64-hex digest (no algorithm prefix).
# ------------------------------------------------------------------------------
_knit_checksum_stash() {
    local cmd="$1"
    local param="$2"
    local hex="$3"
    # shellcheck disable=SC2178 # nameref to the command's output-value array
    local -n _knit_cs_out="_KNIT_CMD_${cmd}_output_value"
    # shellcheck disable=SC2034 # written through the nameref
    _knit_cs_out["${param}_checksum"]="sha256:${hex}"
}

# ------------------------------------------------------------------------------
# @fn _knit_checksum_is_app_worker()
#
# Report whether the command about to run is an app executing as a launched
# worker rank, rather than an ordinary single-process command. An app's inputs
# are verified and hashed once by the `run` dispatcher on the login side, before
# any rank is spawned; the ranks must not touch the filesystem for checksums. The
# context is an app (the "app" command type) re-entered under a live run
# (KNIT_RUN_ID, exported by the dispatcher into the launcher environment).
#
# @param[in] cmd Mangled command name.
# ------------------------------------------------------------------------------
_knit_checksum_is_app_worker() {
    local cmd="$1"
    local type_var="_KNIT_CMD_${cmd}_type"
    [[ "${!type_var:-}" == "app" && -v KNIT_RUN_ID ]]
}

# ------------------------------------------------------------------------------
# @fn _knit_checksum_stash_from_env()
#
# Recover forwarded input digests for a launched app worker. The `run` dispatcher
# hashes each checksummed input once and forwards the bare digest to every rank
# through the launcher environment (KNIT_CHECKSUM_<param>). Rank 0 stashes those
# digests into its output store so its row records the same value the dispatcher
# computed, without any rank hashing. Other ranks suppress recording, so the
# stash is harmless there. An input with no forwarded digest (an absent optional,
# or one that opted out with --no-checksum) is skipped.
#
# @param[in] cmd Mangled command name.
# ------------------------------------------------------------------------------
_knit_checksum_stash_from_env() {
    local cmd="$1"
    local param
    while IFS= read -r param; do
        [[ -z "${param}" ]] && continue
        local marker_var="_KNIT_CMD_${cmd}_fileparam_${param}"
        local marker="${!marker_var:-}"
        [[ "${marker}" == input:* ]] || continue
        [[ "${marker##*:}" == "yes" ]] || continue
        local env_var="KNIT_CHECKSUM_${param}"
        [[ -v "${env_var}" ]] || continue
        _knit_checksum_stash "${cmd}" "${param}" "${!env_var}"
    done < <(_knit_set_iter "_KNIT_CMD_${cmd}_fileparams")
}

# ------------------------------------------------------------------------------
# @fn _knit_checksum_inputs()
#
# For a command about to run, verify existence of every file/directory "input"
# parameter and, unless it opted out with --no-checksum, stash its digest before
# the timed body starts. The value comes from the expanded invocation arguments.
# A required input, or an optional input given a non-empty value, that does not
# exist is fatal; an optional input with no value is skipped (no existence check,
# no checksum). Existence is enforced for every file/directory input; hashing is
# skipped for a --no-checksum one. Hashing happens here, before the body, so a
# body that overwrites its own input cannot corrupt the recorded input digest and
# the hash time is excluded from the run.
#
# In a launched app worker the inputs were already verified and hashed once by
# the `run` dispatcher before launch; no rank hashes. Rank 0 then recovers the
# forwarded digests from the environment (other ranks suppress recording), so
# this returns after that instead of touching the filesystem.
#
# @param[in] cmd Mangled command name.
# @param[in] ... The expanded invocation arguments.
# ------------------------------------------------------------------------------
_knit_checksum_inputs() {
    local cmd="$1"
    shift
    local -a args=("$@")
    if _knit_checksum_is_app_worker "${cmd}"; then
        _knit_checksum_stash_from_env "${cmd}"
        return 0
    fi
    local demangled_cmd
    _knit_command_display demangled_cmd "${cmd}"
    local param
    while IFS= read -r param; do
        [[ -z "${param}" ]] && continue
        local marker_var="_KNIT_CMD_${cmd}_fileparam_${param}"
        local marker="${!marker_var:-}"
        [[ "${marker}" == input:* ]] || continue
        local rest="${marker#input:}"
        local kind="${rest%%:*}"
        local checksum="${rest##*:}"
        local value
        value="$(knit_get_parameter "${param}" "${args[@]}")" || value=""
        # An absent optional input records no checksum and is not checked.
        [[ -z "${value}" ]] && continue
        _knit_checksum_require_exists "${demangled_cmd}" input "${param}" "${kind}" "${value}"
        [[ "${checksum}" == "yes" ]] || continue
        local hex
        _knit_sha256 hex "${value}"
        _knit_checksum_stash "${cmd}" "${param}" "${hex}"
    done < <(_knit_set_iter "_KNIT_CMD_${cmd}_fileparams")
}

# ------------------------------------------------------------------------------
# @fn _knit_checksum_outputs()
#
# Verify existence of every file/directory "output" and, unless it opted out with
# --no-checksum, stash its digest for the row write. The output value (the path)
# is read from the in-memory output store set by knit_output, else the output's
# declared default; an output left with no value is skipped (no existence check,
# no checksum). Hashing is skipped for a --no-checksum one. Called after the run
# duration has been captured, so hashing is excluded from the measured run time.
#
# When tolerant is "false" (a successful body) existence is enforced: a declared
# output whose path does not exist is fatal (a broken postcondition). When
# tolerant is "true" (a FAILED body) a missing output is skipped instead — a
# failed body may legitimately have produced only some of its outputs — while an
# output that IS present is still hashed and recorded, so a failure's partial
# results are captured.
#
# In a launched app worker no rank hashes outputs: rank 0 records the output
# paths with empty checksum columns, and the `run` dispatcher verifies existence
# and hashes them once after the launcher returns, off every measured duration.
# So this returns early there, leaving the checksum columns for the dispatcher.
#
# @param[in] cmd      Mangled command name.
# @param[in] tolerant "true" to skip (not fatal on) a missing output; default
#                     "false" enforces existence.
# ------------------------------------------------------------------------------
_knit_checksum_outputs() {
    local cmd="$1"
    local tolerant="${2:-false}"
    if _knit_checksum_is_app_worker "${cmd}"; then
        return 0
    fi
    local demangled_cmd
    _knit_command_display demangled_cmd "${cmd}"
    # shellcheck disable=SC2178 # nameref to the command's output-value array
    local -n _knit_co_out="_KNIT_CMD_${cmd}_output_value"
    local param
    while IFS= read -r param; do
        [[ -z "${param}" ]] && continue
        local marker_var="_KNIT_CMD_${cmd}_fileparam_${param}"
        local marker="${!marker_var:-}"
        [[ "${marker}" == output:* ]] || continue
        # An artifact is existence-checked and hashed by knit_artifact at bind
        # time (its recorded value is artifacts-relative, not a path to hash
        # here), so leave it to that path.
        if _knit_set_find "_KNIT_CMD_${cmd}_artifacts" "${param}"; then
            continue
        fi
        local rest="${marker#output:}"
        local kind="${rest%%:*}"
        local checksum="${rest##*:}"
        local value
        if [[ -v _knit_co_out["${param}"] ]]; then
            value="${_knit_co_out["${param}"]}"
        else
            # Unset by the body: use its "--unset" fallback path, if any (the empty
            # string when none — an output recording NULL has no path to hash).
            _knit_output_unset_value value "${cmd}" "${param}"
        fi
        # An output left with no value has no path to check or hash.
        [[ -z "${value}" ]] && continue
        # A failed body may not have produced this output; skip a missing one
        # rather than abort, but still hash one that is present.
        if [[ "${tolerant}" == "true" ]] \
           && ! _knit_checksum_target_exists "${kind}" "${value}"; then
            continue
        fi
        _knit_checksum_require_exists "${demangled_cmd}" output "${param}" "${kind}" "${value}"
        [[ "${checksum}" == "yes" ]] || continue
        local hex
        _knit_sha256 hex "${value}"
        _knit_checksum_stash "${cmd}" "${param}" "${hex}"
    done < <(_knit_set_iter "_KNIT_CMD_${cmd}_fileparams")
}

# ------------------------------------------------------------------------------
# @fn _knit_resolve_command_tokens()
#
# Walk the leading command-name tokens of an argument list and resolve them to a
# mangled command name, running lazy subcommand discovery along the way (an
# idempotent side effect). It is greedy: it consumes non-"--" tokens one level at
# a time, registering each level's subcommands as it descends, and stops at the
# first "--"/"--option" token or once the accumulated name is a wrapper (a
# wrapper forwards everything after its name verbatim, so it resolves to itself).
# A single pre-mangled/colon token that the per-token walk did not split (e.g. an
# internal "job__1__cancel") is handled by an ancestor-discovery fallback.
#
# This is the shared resolver behind both the command invoker
# (_knit_invoke_command) and the public dispatcher API (knit_resolve_subcommand
# and its companions), so all of them resolve and discover identically.
#
# @param[out] __knit_ret_cmd      Nameref receiving the mangled command name (set
#             even when the command is unknown, so a caller can message it).
# @param[out] __knit_ret_consumed Nameref receiving the count of leading tokens
#             consumed as the command name.
# @param[in]  ...                 The argument list (command tokens then options).
# @return 0 when the resolved command exists, 1 when it does not.
# ------------------------------------------------------------------------------
_knit_resolve_command_tokens() {
    local -n __knit_ret_cmd=$1
    local -n __knit_ret_consumed=$2
    shift 2

    # The accumulator is named __knit_count, not __knit_consumed, on purpose: a
    # caller passes its consumed-count output variable (often named
    # __knit_consumed) by nameref as $2, and an internal local of that same name
    # would shadow the nameref (nameref-shadow-collision), so the count would
    # never reach the caller.
    local __knit_demangled="" __knit_count=0
    local __knit_parent_probe __knit_wrapper_probe
    while [[ $# -gt 0 ]]; do
        if [[ $1 == --* ]]; then
            break
        fi
        # Parent = the command accumulated so far (empty for the first token,
        # which is a root command and is never lazy — see O3). Capture it before
        # appending the next token so lazy subcommand discovery can run.
        _knit_command_mangle __knit_parent_probe "${__knit_demangled}"
        if [[ -n "${__knit_demangled}" ]]; then
            __knit_demangled+=" "
        fi
        __knit_demangled+="$1"
        shift
        (( __knit_count += 1 ))
        _knit_command_mangle __knit_wrapper_probe "${__knit_demangled}"
        # If the accumulated command is not yet known but its parent is and
        # carries an undiscovered discovery function, run it to register the
        # parent's subcommands, then re-test below. This walks the tree one level
        # per token, so "aaa bbb ccc" discovers "aaa"'s children to reveal
        # "aaa:bbb", then "aaa:bbb:ccc".
        if [[ -n "${__knit_parent_probe}" ]] \
            && ! _knit_set_find _KNIT_COMMANDS "${__knit_wrapper_probe}" \
            && _knit_set_find _KNIT_COMMANDS "${__knit_parent_probe}"; then
            _knit_ensure_discovered "${__knit_parent_probe}"
        fi
        # Stop consuming tokens once the accumulated command is a wrapper: a
        # wrapper forwards everything after its name verbatim, so its arguments
        # (which need not start with "--") must not be mistaken for further
        # subcommand names.
        if _knit_command_is_wrapper "${__knit_wrapper_probe}"; then
            break
        fi
    done

    local __knit_resolved
    _knit_command_mangle __knit_resolved "${__knit_demangled}"
    __knit_ret_consumed="${__knit_count}"
    if ! _knit_set_find _KNIT_COMMANDS "${__knit_resolved}"; then
        # The command may have arrived as a single pre-mangled/colon token that
        # the per-token discovery walk did not split (e.g. an internal
        # _knit_invoke_command "job__1__cancel"). Discover its ancestors, then
        # re-test below.
        _knit_discover_ancestors "${__knit_resolved}"
    fi
    __knit_ret_cmd="${__knit_resolved}"
    _knit_set_find _KNIT_COMMANDS "${__knit_resolved}"
}

# ------------------------------------------------------------------------------
# @fn knit_resolve_subcommand()
#
# Resolve a sequence of command-name tokens to the mangled command name and the
# count of tokens consumed, running lazy subcommand discovery as a side effect.
# Shares the invoker's resolution semantics exactly (greedy non-"--" tokens,
# stop at the first option or wrapper). Fatal when the tokens name no command;
# use knit_check_subcommand_exists first for a non-fatal test.
#
# A plugin dispatcher uses this to learn the real target of a "parent -- <leaf>
# ..." style invocation before it acts on it.
#
# @param[out] cmd_out      Nameref receiving the resolved mangled command name.
# @param[out] consumed_out Nameref receiving the consumed token count.
# @param[in]  ...          The command-name tokens (optionally followed by args).
# ------------------------------------------------------------------------------
knit_resolve_subcommand() {
    local -n __knit_ret1=$1
    local -n __knit_ret2=$2
    shift 2
    local __knit_cmd __knit_consumed
    if ! _knit_resolve_command_tokens __knit_cmd __knit_consumed "$@"; then
        knit_fatal "Unknown command \"${*:1:${__knit_consumed}}\"."
    fi
    __knit_ret1="${__knit_cmd}"
    __knit_ret2="${__knit_consumed}"
}

# ------------------------------------------------------------------------------
# @fn knit_check_subcommand_exists()
#
# Return 0 when the given command-name tokens resolve to a registered command,
# 1 otherwise. Lazy subcommand discovery runs as an idempotent side effect (as a
# real invocation would), but no callbacks, body, or recording run. Non-fatal, so
# a dispatcher can branch on the result.
#
# @param[in] ... The command-name tokens.
# @return 0 if the command exists, 1 otherwise.
# ------------------------------------------------------------------------------
knit_check_subcommand_exists() {
    local __knit_cmd __knit_consumed
    _knit_resolve_command_tokens __knit_cmd __knit_consumed "$@"
}

# ------------------------------------------------------------------------------
# @fn knit_ensure_subcommand_exists()
#
# Fatal twin of knit_check_subcommand_exists: resolve the given command-name
# tokens (running lazy discovery) and stop with a fatal error when they name no
# command. Returns 0 when the command exists.
#
# @param[in] ... The command-name tokens.
# ------------------------------------------------------------------------------
knit_ensure_subcommand_exists() {
    local __knit_cmd __knit_consumed
    if ! _knit_resolve_command_tokens __knit_cmd __knit_consumed "$@"; then
        knit_fatal "Unknown command \"${*:1:${__knit_consumed}}\"."
    fi
}

# ------------------------------------------------------------------------------
# @fn knit_check_subcommand_args()
#
# Resolve the given command-name tokens to a command (fatal when unknown), then
# validate the remaining tokens as that command's arguments: the required/typed
# argument checks (_knit_check_command_arguments) and the "--when" constraint
# checks (_knit_check_constraints), with the same fatal, standard messages the
# invoker produces. A dispatcher uses it to reject a bad dispatched invocation
# early, before it acts.
#
# A wrapper target forwards its arguments verbatim and declares none, so there is
# nothing to validate; likewise a "--help" request is introspection, not an
# invocation. Both short-circuit to success.
#
# @param[in] ... The command-name tokens followed by the arguments to validate.
# ------------------------------------------------------------------------------
knit_check_subcommand_args() {
    local -a argv=("$@")
    local __knit_cmd __knit_consumed
    if ! _knit_resolve_command_tokens __knit_cmd __knit_consumed "$@"; then
        knit_fatal "Unknown command \"${*:1:${__knit_consumed}}\"."
    fi

    # The arguments are everything after the consumed command-name tokens.
    local -a subargs=("${argv[@]:${__knit_consumed}}")

    # A wrapper has no declared arguments, and "--help" is introspection: nothing
    # to validate in either case.
    _knit_command_is_wrapper "${__knit_cmd}" && return 0
    [[ "${subargs[0]:-}" == "--help" ]] && return 0

    _knit_check_command_arguments "${__knit_cmd}" "${subargs[@]}"
    local -a original_args=("${subargs[@]}")
    local -a args
    readarray -d '' -t args \
        < <(_knit_expand_command_arguments "${__knit_cmd}" "${subargs[@]}")
    _knit_check_constraints "${__knit_cmd}" original_args args
}

# ------------------------------------------------------------------------------
# @fn _knit_invoke_command()
#
# Invoke a command.
#
# Example:
# ```
# _knit_invoke_command "say" "hello" "--name" "Matthieu"
# ```
# Will invoke the command "say:hello" with arguments "--name" and "Matthieu".
#
# @param[in] ...commands Commands and subcommands.
# @param[in] ...args Arguments for the command.
# ------------------------------------------------------------------------------
_knit_invoke_command() {
    # Capture the call-site alias (set by knit_as) for this invocation before any
    # before-callback can invoke a nested command and consume it. One-shot: cleared
    # here so only this invocation's frame carries it, and pushed onto the frame's
    # alias slot at each push site below.
    local _knit_call_alias="${_KNIT_CALL_ALIAS}"
    _KNIT_CALL_ALIAS=""
    # Resolve the leading command-name tokens (running lazy discovery) through the
    # shared resolver, then shift them off so the remainder is exactly the option
    # tokens. The demangled name is rebuilt from the original tokens so it keeps
    # the user's exact spelling (including hyphens) for any message.
    local -a _knit_argv=("$@")
    local cmd _knit_consumed
    _knit_resolve_command_tokens cmd _knit_consumed "$@"
    local demangled_cmd="${_knit_argv[*]:0:${_knit_consumed}}"
    if ! _knit_set_find _KNIT_COMMANDS "${cmd}"; then
        knit_fatal "Unknown command \"${demangled_cmd}\"."
    fi
    shift "${_knit_consumed}"
    # Central runtime guard: before bootstrap, refuse any command not declared
    # usable before bootstrap, with one uniform message, rather than letting it
    # fail deep inside for want of a provisioned binary. Introspection stays
    # available: a "--help" invocation (the only help form, for both wrappers and
    # ordinary commands, is "$1 == --help") is never gated. Commands invoked as
    # part of the bootstrap command itself run before ".knit/" exists yet must be
    # allowed through, so the guard also stands down while bootstrapping.
    if [[ "${1:-}" != "--help" ]] \
        && [[ "${_KNIT_IS_BOOTSTRAPPING}" != "true" ]] \
        && ! _knit_command_is_usable_before_bootstrap "${cmd}" \
        && ! _knit_is_bootstrapped; then
        knit_fatal "Command \"${demangled_cmd}\" requires bootstrap. Run \"$0 bootstrap\" first."
    fi
    # Usability guard: a command may declare knit_usable_if predicates that must
    # all hold for it to run. Enforced here, after the bootstrap guard and before
    # the wrapper/normal split, so it covers every invocation path uniformly.
    # A "--help" invocation is exempt so usage stays introspectable even when the
    # command cannot currently run.
    if [[ "${1:-}" != "--help" ]]; then
        local _knit_usable_reason=""
        if ! _knit_command_check_usable _knit_usable_reason "${cmd}"; then
            knit_fatal "Command \"${demangled_cmd}\" cannot run: ${_knit_usable_reason}"
        fi
    fi
    # get the name of the corresponding function
    local func_name_var="_KNIT_CMD_${cmd}_function"
    local func="${!func_name_var}"
    # Publish the raw, pre-expansion arguments (the command-name tokens have
    # already been shifted off, so these are exactly the option tokens the user
    # typed) so a command body can tell a typed option from a defaulted one. Set
    # for every path (wrapper, --help, normal) and overwritten by each nested
    # invocation, so a body that runs nested commands must copy it immediately.
    _KNIT_INVOCATION_RAW_ARGS=("$@")
    # A wrapper forwards its arguments verbatim to the underlying function: no
    # --help interception, no argument validation, expansion, or --when checks.
    # Callbacks still run around it, and the invocation is recorded (as a single
    # "args" column) when the wrapper declared a table.
    if _knit_command_is_wrapper "${cmd}"; then
        local table_var="_KNIT_CMD_${cmd}_table"
        # See the non-wrapper path below: skip the ensure on a run's non-recording
        # ranks so only rank 0 touches the shared SQLite schema (concurrent DDL from
        # thousands of ranks corrupts the database), and on any database-silent
        # (non-primary) rank, which must make no database access at all.
        if [[ -n "${!table_var:-}" ]] && _knit_is_bootstrapped \
                && [[ -z "${_KNIT_RECORDING_SUPPRESSED}" ]] \
                && ! _knit_process_is_db_silent; then
            _knit_db_setup_table "${cmd}" "${!table_var}"
        fi
        # A failing before-callback is an unmet precondition: skip the body and the
        # recording entirely and propagate the failure (see the normal path below).
        # A wrapper forwards its arguments verbatim and declares no parameters, so
        # there is nothing to edit: clear the invocation-args publication (saving
        # any enclosing one) so a wrapper before-callback cannot edit an enclosing
        # command's args, and restore it afterwards.
        local -a _knit_saved_inv_args=("${_KNIT_INVOCATION_ARGS[@]}")
        local _knit_saved_inv_cmd="${_KNIT_INVOCATION_CMD}"
        _KNIT_INVOCATION_ARGS=()
        _KNIT_INVOCATION_CMD=""
        local _knit_before_status=0
        _knit_execute_before_commands "${cmd}" "$@" || _knit_before_status=$?
        _KNIT_INVOCATION_ARGS=("${_knit_saved_inv_args[@]}")
        _KNIT_INVOCATION_CMD="${_knit_saved_inv_cmd}"
        if (( _knit_before_status != 0 )); then
            return 1
        fi
        declare -gA "_KNIT_CMD_${cmd}_output_value=()"
        unset "_KNIT_CMD_${cmd}_row_id"
        unset "_KNIT_CMD_${cmd}_recorded"
        # A wrapper forwards to an external tool that may source third-party
        # shell scripts which assign to common variable names without declaring
        # them local (e.g. Spack's setup-env.sh runs `for cmd in ...`). Under
        # bash dynamic scoping such a write would clobber our local "cmd" for the
        # post-body steps below, corrupting the recorded command. Snapshot the
        # command under a namespaced name the external body will not touch.
        local _knit_wrapper_cmd="${cmd}"
        _KNIT_EXECUTING_COMMAND+=("${cmd}")
        _KNIT_EXECUTING_ROW_ID+=("$(_knit_resolve_row_id "${cmd}")")
        _KNIT_EXECUTING_START_TIME+=("$(_knit_prov_now)")
        _KNIT_EXECUTING_ALIAS+=("${_knit_call_alias}")
        _knit_history_push_frame "$@"
        $func "$@"
        local wrapper_status=$?
        # Keep the command on the stack through the after-callbacks (see the
        # non-wrapper path below) so they too may call knit_output.
        _knit_execute_after_commands "${_knit_wrapper_cmd}" "$@"
        # Record while this frame is still on the executing stacks, so recording
        # reads the frame's resolved row id from _KNIT_EXECUTING_ROW_ID (and, in a
        # later milestone, resolves its parent from the frame below). Then pop.
        # The wrapper's row records the forwarded command's exit status.
        _KNIT_INVOCATION_EXIT_STATUS="${wrapper_status}"
        # A wrapper forwards verbatim, so its invoked and resolved forms are the
        # same tokens. Recorded separately from _knit_record_invocation so the
        # data-row dedup cannot short-circuit the history write.
        _knit_history_record "${_knit_wrapper_cmd}" "$@"
        _knit_record_invocation "${_knit_wrapper_cmd}" "$@"
        unset '_KNIT_EXECUTING_COMMAND[-1]'
        unset '_KNIT_EXECUTING_ROW_ID[-1]'
        unset '_KNIT_EXECUTING_START_TIME[-1]'
        unset '_KNIT_EXECUTING_ALIAS[-1]'
        _knit_history_pop_frame
        return "${wrapper_status}"
    fi
    # check if the first argument is --help
    if [ "$1" = "--help" ]; then
        _knit_print_command_usage "${cmd}"
        return 0
    fi
    # check the arguments
    _knit_check_command_arguments "${cmd}" "$@"
    # expand missing optional arguments and flags
    # shellcheck disable=SC2034 # passed by name to _knit_check_constraints
    local -a original_args=("$@")
    local -a args
    readarray -d '' -t args < <(_knit_expand_command_arguments "${cmd}" "$@")
    # validate --when constraints
    _knit_check_constraints "${cmd}" original_args args
    # Ensure the command's table exists before it runs. Table creation is
    # deferred at registration when the experiment is not yet bootstrapped, so
    # create/migrate it now, on first use, once we are bootstrapped. Skip it on a
    # run's non-recording ranks (_KNIT_RECORDING_SUPPRESSED): they record nothing,
    # so they do not need the table, and having every rank issue the same
    # CREATE/migrate concurrently corrupts the shared SQLite database at high rank
    # counts (a multi-thousand-rank `knit run` otherwise has thousands of writers
    # racing on one file). Only the recording rank (rank 0) touches the schema;
    # a database-silent (non-primary) rank makes no database access at all.
    local table_var="_KNIT_CMD_${cmd}_table"
    if [[ -n "${!table_var:-}" ]] && _knit_is_bootstrapped \
            && [[ -z "${_KNIT_RECORDING_SUPPRESSED}" ]] \
            && ! _knit_process_is_db_silent; then
        _knit_db_setup_table "${cmd}" "${!table_var}"
    fi
    # call the "before" callbacks. A before-callback expresses a precondition
    # (e.g. a setup's Spack environment must build first); if one fails, do not
    # run the body or record a row, and propagate the failure so a caller such as
    # the setup dispatcher can remove the half-built instance.
    #
    # Publish the expanded args (and the command) so a before-callback may edit
    # what the body sees (knit_set_invocation_args / knit_set_parameter), reading
    # the edits back afterwards. Any enclosing invocation's publication is saved
    # and restored around this phase so a nested command cannot corrupt the edit.
    local -a _knit_saved_inv_args=("${_KNIT_INVOCATION_ARGS[@]}")
    local _knit_saved_inv_cmd="${_KNIT_INVOCATION_CMD}"
    _KNIT_INVOCATION_ARGS=("${args[@]}")
    _KNIT_INVOCATION_CMD="${cmd}"
    local _knit_before_status=0
    _knit_execute_before_commands "${cmd}" "${args[@]}" || _knit_before_status=$?
    args=("${_KNIT_INVOCATION_ARGS[@]}")
    _KNIT_INVOCATION_ARGS=("${_knit_saved_inv_args[@]}")
    _KNIT_INVOCATION_CMD="${_knit_saved_inv_cmd}"
    if (( _knit_before_status != 0 )); then
        return "${_knit_before_status}"
    fi
    # Start each invocation with a clean recording slate (outputs + row id) so a
    # previous invocation in the same process cannot leak stale values. The
    # artifact binding stash is reset too, so write-once and the produced-artifact
    # rows are scoped per invocation.
    declare -gA "_KNIT_CMD_${cmd}_output_value=()"
    declare -gA "_KNIT_CMD_${cmd}_artifact_name=()"
    declare -gA "_KNIT_CMD_${cmd}_artifact_checksum=()"
    unset "_KNIT_CMD_${cmd}_row_id"
    unset "_KNIT_CMD_${cmd}_recorded"
    # Verify existence of, and hash, every checksummed file/directory input
    # before the timed body starts: a missing required input aborts here, and an
    # input digest reflects the artifact as consumed, not as the body may leave
    # it. The digests are stashed as companion output values for the row write.
    _knit_checksum_inputs "${cmd}" "${args[@]}"
    # call the function
    _KNIT_EXECUTING_COMMAND+=("${cmd}")
    _KNIT_EXECUTING_ROW_ID+=("$(_knit_resolve_row_id "${cmd}")")
    _KNIT_EXECUTING_START_TIME+=("$(_knit_prov_now)")
    _KNIT_EXECUTING_ALIAS+=("${_knit_call_alias}")
    # Stash the raw, as-invoked tokens for this frame (the resolved form is the
    # expanded "args" the body receives); read back by _knit_history_record.
    _knit_history_push_frame "$@"
    $func "${args[@]}"
    local func_status=$?
    # Expose the body's exit status to the after-callbacks so a callback can react
    # to a failed body (e.g. the job after-callback recording a "failed" state).
    # It is set again below, after the callbacks, to restore the correct value in
    # case a callback ran a nested command that overwrote it before recording.
    _KNIT_INVOCATION_EXIT_STATUS="${func_status}"
    # call the "after" callbacks. The command stays on _KNIT_EXECUTING_COMMAND
    # for their duration (popped only afterwards) so an after-callback may call
    # knit_output, just like the command body can. The output map has already
    # been reset (before the body), so after-callback outputs are recorded.
    _knit_execute_after_commands "${cmd}" "${args[@]}"
    # Capture the completion time now, before any output checksum is computed, so
    # hashing a (possibly large) output is excluded from the recorded duration;
    # _knit_record_invocation reads it as the call edge's end_time.
    _KNIT_INVOCATION_END_TIME="$(_knit_prov_now)"
    # The body's exit status is recorded into the row's reserved "__exit_status__"
    # column (see _knit_record_invocation / _knit_db_record_invocation).
    _KNIT_INVOCATION_EXIT_STATUS="${func_status}"
    # Record a history row for a top-level user invocation (a root). Done here,
    # separately from _knit_record_invocation, so the data-row dedup (the eager
    # "knit submit" record path) cannot short-circuit it; and unconditionally with
    # respect to body success, since the user did invoke the command either way
    # (the "--status" filter distinguishes success from failure at show time).
    _knit_history_record "${cmd}" "${args[@]}"
    # Verify existence of and hash every checksummed file/directory output,
    # setting their companion checksum outputs before the row is written. On a
    # successful completion existence is enforced (a missing output is fatal); on
    # a failed one it is tolerant — a failed body may legitimately have produced
    # only some outputs, so a missing one is skipped while a present one is still
    # hashed and recorded, capturing the failure's partial results.
    local checksum_tolerant="false"
    [[ "${func_status}" -ne 0 ]] && checksum_tolerant="true"
    _knit_checksum_outputs "${cmd}" "${checksum_tolerant}"
    # Record this invocation as a database row (if the command declared a table)
    # while it is still on the executing stacks, so recording reads this frame's
    # resolved row id from _KNIT_EXECUTING_ROW_ID (see the wrapper path). Then pop.
    # A command may opt out of recording a row when its body fails (the marker
    # _KNIT_CMD_<cmd>_no_record_on_failure): a resource fetch does so, because the
    # dispatcher removes the partial instance on failure and a row would dangle.
    local no_fail_record_var="_KNIT_CMD_${cmd}_no_record_on_failure"
    if [[ "${func_status}" -eq 0 || "${!no_fail_record_var:-}" != "true" ]]; then
        _knit_record_invocation "${cmd}" "${args[@]}"
    fi
    unset '_KNIT_EXECUTING_COMMAND[-1]'
    unset '_KNIT_EXECUTING_ROW_ID[-1]'
    unset '_KNIT_EXECUTING_START_TIME[-1]'
    unset '_KNIT_EXECUTING_ALIAS[-1]'
    _knit_history_pop_frame
    return "${func_status}"
}

# ------------------------------------------------------------------------------
# @fn _knit_get_parameter_ref()
#
# Nameref (fork-free) variant of knit_get_parameter: find the value of the named
# option among the argument tokens and write it to the output variable. Returns 0
# when the option is found, 1 otherwise (the output variable is left untouched on
# a miss, so a caller keeps whatever default it pre-assigned). Used on hot paths
# — the registration decorators at load — where capturing knit_get_parameter's
# stdout with "$(...)" forks a subshell per call.
#
# @param[out] __knit_ret Variable receiving the option value.
# @param[in]  name       Option to search for (without the -- prefix).
# @param[in]  ...        Arguments in which to search for the option.
# ------------------------------------------------------------------------------
_knit_get_parameter_ref() {
    # __knit_ret is a scalar output nameref; the SC2178 suppressions here and
    # below are a false positive from the "__knit_ret" name also being used for an
    # array in _knit_set_array earlier in the concatenated knit.sh.
    # shellcheck disable=SC2178
    local -n __knit_ret=$1
    local param
    _knit_str_hyphens_to_underscores param "$2"
    shift 2
    local list=("$@")
    local i
    for ((i=0; i < ${#list[@]}; i++)); do
        local item="${list[i]}"
        if [[ "${item}" == "--" ]]; then
            break
        fi
        # Only "--"-prefixed tokens can be parameter names; skipping bare values
        # avoids mistaking a value such as "frame-color" for a parameter name.
        if [[ "${item}" != --* ]]; then
            continue
        fi
        local aname; _knit_arg_name aname "${item}"
        if [[ "${aname}" != "${param}" ]]; then
            continue
        fi
        # Inline "--name=value": the value is part of the token.
        if [[ "${item}" == --*=* ]]; then
            # shellcheck disable=SC2178
            __knit_ret="${item#*=}"
            return 0
        fi
        # Separate "--name value": the value is the following token.
        if ((i + 1 < ${#list[@]})); then
            # shellcheck disable=SC2178
            __knit_ret="${list[i+1]}"
            return 0
        fi
        return 1
    done
    return 1
}

# ------------------------------------------------------------------------------
# @fn knit_get_parameter()
#
# Search the list of arguments for a specific parameter. If found, the function
# will print the value associated with the parameter (flags will lead to this
# function printing "true" or "false"). If not found, this function will print
# nothing and return 1.
#
# The parameter value may be supplied either as two tokens ("--name value") or
# inline with an equals sign ("--name=value"); both forms are recognized.
#
# Thin stdout wrapper over _knit_get_parameter_ref so the two cannot drift; a
# caller on a hot path can use the nameref form directly to avoid the subshell
# that capturing this function's stdout requires.
#
# @param[in] param Parameter to search for (without the -- prefix).
# @param[in] ... Arguments in which to search for the parameter.
# ------------------------------------------------------------------------------
knit_get_parameter() {
    local __knit_gp_val
    _knit_get_parameter_ref __knit_gp_val "$@" || return 1
    printf "%s" "${__knit_gp_val}"
}

# ------------------------------------------------------------------------------
# @fn knit_get_parameter_with_default()
#
# Like knit_get_parameter, but print a fallback value when the parameter is
# absent from the arguments instead of printing nothing. This spares a caller the
# "empty string on a miss" trap: knit_get_parameter prints an empty string both
# when the parameter is set to an empty value and when it is absent, so a caller
# that wants a non-empty default would otherwise have to test the return status.
# Always returns 0.
#
# @param[in] param   Parameter to search for (without the -- prefix).
# @param[in] default Value to print when the parameter is absent.
# @param[in] ...     Arguments in which to search for the parameter.
# ------------------------------------------------------------------------------
knit_get_parameter_with_default() {
    local param="$1"
    local default="$2"
    shift 2
    local value
    if _knit_get_parameter_ref value "${param}" "$@"; then
        printf "%s" "${value}"
    else
        printf "%s" "${default}"
    fi
}

# ------------------------------------------------------------------------------
# @fn knit_forward_parameter_as()
#
# Forward a parameter to another command under a (possibly different) option
# name. When the named parameter is present in the arguments, print the option
# token followed by the parameter's value (e.g. "--x value"); when it is absent,
# print nothing. This lets a command body forward an optional parameter without
# emitting a dangling option: the common idiom
# "--x $(knit_get_parameter y "$@")" produces a bare "--x" with no value when y
# is absent, whereas "$(knit_forward_parameter_as --x y "$@")" produces nothing.
# The output is meant to be used unquoted so the shell splits it into the two (or
# zero) tokens; a value containing whitespace is therefore not supported, the
# same limitation as any unquoted command-substitution forwarding.
#
# @param[in] option The option token to print before the value (e.g. "--x").
# @param[in] param  Parameter to search for (without the -- prefix).
# @param[in] ...    Arguments in which to search for the parameter.
# ------------------------------------------------------------------------------
knit_forward_parameter_as() {
    local option="$1"
    local param="$2"
    shift 2
    local value
    if _knit_get_parameter_ref value "${param}" "$@"; then
        printf "%s %s" "${option}" "${value}"
    fi
}

# ------------------------------------------------------------------------------
# @fn knit_forward_flag_as()
#
# Forward a flag to another command, choosing the printed text from the flag's
# value. When the flag is "true", print value-if-true; when it is "false", print
# value-if-false; when the flag is absent from the arguments, print nothing. A
# flag declared with knit_with_flag is always expanded to "--flag true" or
# "--flag false" before a command body runs, so the absent case only arises when
# parsing an arbitrary argument list.
#
# Providing both the true and the false text lets a caller forward a flag under a
# different polarity. For example, to turn an "enable-feature" flag into a
# "--disable-feature" option that appears only when the feature is turned off:
#
#     knit_forward_flag_as "" "--disable-feature" "enable-feature" "$@"
#
# The output is meant to be used unquoted so the shell splits it into tokens;
# text containing whitespace is therefore not supported.
#
# @param[in] if_true  Text to print when the flag is "true".
# @param[in] if_false Text to print when the flag is "false".
# @param[in] flag     Flag to search for (without the -- prefix).
# @param[in] ...      Arguments in which to search for the flag.
# ------------------------------------------------------------------------------
knit_forward_flag_as() {
    local if_true="$1"
    local if_false="$2"
    local flag="$3"
    shift 3
    local value
    if _knit_get_parameter_ref value "${flag}" "$@"; then
        if [[ "${value}" == "true" ]]; then
            printf "%s" "${if_true}"
        else
            printf "%s" "${if_false}"
        fi
    fi
}

# ------------------------------------------------------------------------------
# @fn knit_output()
#
# Record a named output value from within a registered command function.
# Fails if called outside of an executing command, if the name was not declared
# with knit_with_output, or if the value does not match the declared type.
#
# @param[in] name  Output name (hyphens and underscores are interchangeable).
# @param[in] value Value to record.
# ------------------------------------------------------------------------------
knit_output() {
    local name="$1"
    local value="$2"
    # Suppressed on non-root ranks of a run: discard the output but warn, so users
    # learn to guard knit_output with a rank-0 check (only rank 0 records a run).
    if [[ -n "${_KNIT_RECORDING_SUPPRESSED}" ]]; then
        knit_warning "Recording is suppressed on this rank; output \"${name}\" is discarded. Guard knit_output with a rank-0 check (e.g. [[ \"\${KNIT_MPI_RANK}\" == 0 ]])."
        return 0
    fi
    if [[ ${#_KNIT_EXECUTING_COMMAND[@]} -eq 0 ]]; then
        knit_fatal "knit_output should be called from within a registered command function."
    fi
    local cmd="${_KNIT_EXECUTING_COMMAND[-1]}"
    local demangled_cmd
    _knit_command_display demangled_cmd "${cmd}"
    local normalized
    _knit_name_normalize normalized "${name}"
    if ! _knit_set_find "_KNIT_CMD_${cmd}_outputs" "${normalized}"; then
        knit_fatal "\"${name}\" is not a declared output of command \"${demangled_cmd}\"."
    fi
    local type
    _knit_output_type type "${cmd}" "${normalized}"
    if ! knit_type_check "${type}" "${value}"; then
        knit_fatal "Output \"${name}\" expects type \"${type}\" but got \"${value}\"."
    fi
    knit_trace "Setting output \"${name}\" = \"${value}\" for command \"${demangled_cmd}\"."
    local -n output_ref="_KNIT_CMD_${cmd}_output_value"
    # shellcheck disable=SC2034 # output_ref is a nameref
    output_ref["${normalized}"]="${value}"
}

# ------------------------------------------------------------------------------
# @fn knit_set_row_id()
#
# Set the "id" value of the row that will be recorded for the currently
# executing command, instead of letting recording mint a fresh uuid. Use this
# when a command already owns a canonical identifier — e.g. `knit submit` records
# the job UUID it generated, and a plugin that re-attaches to an existing row
# (its campaign/parent row created by an earlier invocation) sets that row's id
# so its provenance "call" edges to children and its later updates land on that
# row rather than on an ephemeral one. Also updates the executing-row-id stack so
# a nested child resolves this id as its parent. Must be called from within an
# executing command function.
#
# @param[in] id The id to record as the row's id.
# ------------------------------------------------------------------------------
knit_set_row_id() {
    local id="$1"
    if [[ ${#_KNIT_EXECUTING_COMMAND[@]} -eq 0 ]]; then
        knit_fatal "knit_set_row_id should be called from within a registered command function."
    fi
    local cmd="${_KNIT_EXECUTING_COMMAND[-1]}"
    printf -v "_KNIT_CMD_${cmd}_row_id" '%s' "${id}"
    # Keep the executing-row-id stack in sync so the id a nested child resolves as
    # its parent, and the id ultimately recorded, both reflect this override
    # rather than the fresh id resolved when the frame was pushed.
    _KNIT_EXECUTING_ROW_ID[-1]="${id}"
}

# ------------------------------------------------------------------------------
# @fn _knit_resolve_row_id()
#
# Resolve the row id for an invocation of a command, used when its frame is
# pushed onto _KNIT_EXECUTING_ROW_ID. The precedence is: a single-use id injected
# for this command (_KNIT_INJECTED_ROW_ID, consumed here), otherwise a fresh
# uuidv7. (_KNIT_CMD_<cmd>_row_id, set via knit_set_row_id, is unset per
# invocation before this runs, so it carries an id only when set from within the
# frame's own body, not across the push.)
#
# Every invocation gets its own distinct id: the historical couplings that made a
# job body reuse its submission's UUID (KNIT_JOB_PREFIX) and an app's rank-0 row
# reuse its run's UUID (KNIT_RUN_ID) are gone — the provenance edge, not a shared
# id, links a child back to its parent. An injected id (used by the `knit run`
# worker so the per-app row adopts the dispatcher's pre-minted id) is still
# distinct from the caller's id; it is injection, not sharing.
#
# @param[in] cmd Mangled command name.
# ------------------------------------------------------------------------------
_knit_resolve_row_id() {
    local cmd="$1"
    if [[ -v _KNIT_INJECTED_ROW_ID["${cmd}"] ]]; then
        local injected="${_KNIT_INJECTED_ROW_ID["${cmd}"]}"
        unset "_KNIT_INJECTED_ROW_ID[${cmd}]"
        printf '%s' "${injected}"
        return 0
    fi
    local rowid_var="_KNIT_CMD_${cmd}_row_id"
    if [[ -n "${!rowid_var:-}" ]]; then
        printf '%s' "${!rowid_var}"
    else
        _knit_uuidv7
    fi
}

# ------------------------------------------------------------------------------
# @fn _knit_record_row_now()
#
# Record the current invocation's database row immediately, instead of waiting
# for the automatic post-invocation recording. Use this when a command must
# persist its row before doing blocking work whose side effects update that same
# row — e.g. knit submit records the submission before a --wait dispatch, so the
# job's own state transitions (running/completed) land on an existing row.
# Recording is idempotent: the automatic recording afterwards sees this one and
# does not insert a duplicate. Must be called from within an executing command.
#
# @param[in] ... The invocation arguments (params/flags to record).
# ------------------------------------------------------------------------------
_knit_record_row_now() {
    if [[ ${#_KNIT_EXECUTING_COMMAND[@]} -eq 0 ]]; then
        knit_fatal "_knit_record_row_now should be called from within a registered command function."
    fi
    _knit_record_invocation "${_KNIT_EXECUTING_COMMAND[-1]}" "$@"
}

# ------------------------------------------------------------------------------
# @fn knit_as()
#
# Name a call so distinct invocations of the same command can be told apart in a
# query. Used at a call site as `knit_as <alias> <cmd> …`: it records <alias> on
# the provenance "call" edge of the delegated invocation, then runs
# `knit <cmd> …`. A later query addresses each call independently by its alias
# (an edge property). Without knit_as a call edge has a NULL alias.
#
# ```
# knit_as fast run --procs 8 -- mcrank
# knit_as slow run --procs 1 -- mcrank
# ```
#
# The alias is one-shot: it lands only on the directly named call's edge, never
# on the nested edges that call's body records. It is validated at the call site:
# it must be non-empty, must not be a registered table name (which would collide
# with a node label in a query), and must not already have been used within the
# current invocation (two edges sharing an alias would be indistinguishable).
#
# @param[in] alias The name to record on the call edge.
# @param[in] cmd   The command to invoke (followed by its arguments).
# @param[in] ...   Arguments for the command.
# ------------------------------------------------------------------------------
knit_as() {
    local alias="$1"
    if [[ -z "${alias}" ]]; then
        knit_fatal "knit_as requires a non-empty alias."
    fi
    shift
    if [[ $# -eq 0 ]]; then
        knit_fatal "knit_as requires a command to invoke (usage: knit_as <alias> <cmd> …)."
    fi
    if [[ -v _KNIT_DB_REGISTERED_TABLES["${alias}"] ]]; then
        knit_fatal "knit_as alias \"${alias}\" collides with a registered table name."
    fi
    # Reuse is scoped to the calling invocation (its row id, empty at root), so the
    # same alias may be used under different parents but not twice under one.
    local parent_id=""
    if [[ ${#_KNIT_EXECUTING_ROW_ID[@]} -gt 0 ]]; then
        parent_id="${_KNIT_EXECUTING_ROW_ID[-1]}"
    fi
    local used_key="${parent_id}:${alias}"
    if [[ -v _KNIT_USED_ALIASES["${used_key}"] ]]; then
        knit_fatal "knit_as alias \"${alias}\" is already used in this invocation."
    fi
    _KNIT_USED_ALIASES["${used_key}"]="1"
    # Hand the alias to the next invocation, which captures and clears it.
    _KNIT_CALL_ALIAS="${alias}"
    knit "$@"
}

# ------------------------------------------------------------------------------
# @fn _knit_provenance_enabled()
#
# Decide whether an invocation of a command participates in the provenance graph:
# a participating command records a "call" edge and acts as an in-process source
# frame for the commands it invokes; a non-participating one is transparent (no
# edge, and skipped when a callee resolves its edge source — see
# _knit_resolve_source_context).
#
# The effective setting is resolved in this order (innermost/most-specific wins):
#
#   1. the command's own explicit mark (knit_with_provenance -> "with",
#      knit_without_provenance -> "without"), if any;
#   2. otherwise the nearest marked lexical ancestor's mark, walking the
#      colon-nested command name up via _knit_command_get_parents (e.g.
#      "a:b:c" -> "a:b" -> "a"), so one mark on a parent governs a whole subtree;
#   3. otherwise the default by visibility: hidden commands (marked via
#      knit_hidden, e.g. the "_run" worker) are transparent so internal plumbing
#      never shows up in the graph; every other (visible) command participates.
#
# Inheritance is over the lexical command hierarchy (the names), not the runtime
# call stack. Data-row recording (knit_with_table) is orthogonal to this.
#
# Returns 0 (success) when the command participates, 1 otherwise.
#
# @param[in] cmd Mangled command name.
# ------------------------------------------------------------------------------
_knit_provenance_enabled() {
    local cmd="$1"
    # 1./2. Own explicit mark, then the nearest marked lexical ancestor.
    local c="${cmd}"
    while [[ -n "${c}" ]]; do
        local mark_var="_KNIT_CMD_${c}_provenance"
        case "${!mark_var:-}" in
            with)    return 0 ;;
            without) return 1 ;;
        esac
        _knit_command_get_parents c "${c}"
    done
    # 3. Default by visibility.
    local hidden_var="_KNIT_CMD_${cmd}_is_hidden"
    [[ "${!hidden_var:-false}" != "true" ]]
}

# ------------------------------------------------------------------------------
# @fn _knit_history_enabled()
#
# Decide whether a root (top-level) invocation of a command is recorded in the
# replayable command history ("__history__"). This is an independent recording
# axis from provenance (_knit_provenance_enabled) and data-row recording
# (knit_with_table).
#
# The effective setting is resolved in this order (innermost/most-specific wins):
#
#   1. the command's own explicit mark (knit_with_history -> "with",
#      knit_without_history -> "without"), if any;
#   2. otherwise the nearest marked lexical ancestor's mark, walking the
#      colon-nested command name up via _knit_command_get_parents (e.g.
#      "a:b:c" -> "a:b" -> "a"), so one mark on a parent governs a whole subtree;
#   3. otherwise the default: ON (every command is history-eligible). Unlike
#      provenance, visibility does not change the default — a hidden or nested
#      command is kept out of the history by the root gate in
#      _knit_history_record, not by this predicate.
#
# Inheritance is over the lexical command hierarchy (the names), not the runtime
# call stack. Data-row recording (knit_with_table) is orthogonal to this.
#
# Returns 0 (success) when the command is history-eligible, 1 otherwise.
#
# @param[in] cmd Mangled command name.
# ------------------------------------------------------------------------------
_knit_history_enabled() {
    local cmd="$1"
    # 1./2. Own explicit mark, then the nearest marked lexical ancestor.
    local c="${cmd}"
    while [[ -n "${c}" ]]; do
        local mark_var="_KNIT_CMD_${c}_history"
        case "${!mark_var:-}" in
            with)    return 0 ;;
            without) return 1 ;;
        esac
        _knit_command_get_parents c "${c}"
    done
    # 3. Default on, independent of visibility.
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_resolve_source_context()
#
# Resolve the source of the currently-recording invocation's "call" edge (the
# caller), writing the source's row id and demangled command name into the two
# named output variables. The recording invocation is the edge's target. The
# precedence (innermost wins) is:
#
#   1. In-process caller frame — the nearest participating frame below the top of
#      _KNIT_EXECUTING_COMMAND (transparent frames, per _knit_provenance_enabled,
#      are skipped). Covers in-process nesting and setup dispatch (boundaries
#      B1/B4). Its id comes from the parallel _KNIT_EXECUTING_ROW_ID stack.
#   2. Exported env — KNIT_SOURCE_ID / KNIT_SOURCE_COMMAND, set by a caller across
#      a process boundary (a job's batch script, a run's launcher subshell;
#      boundaries B2/B3, wired in later milestones) and read by the first command
#      in the re-entered process, which has no in-process caller.
#   3. Root — neither available: both outputs are empty.
#
# The current frame is the top of the stacks (it is recorded before being
# popped), so the in-process search starts one below the top.
#
# @param[out] out_id   Name of the variable to receive the source row id.
# @param[out] out_name Name of the variable to receive the source command name.
# ------------------------------------------------------------------------------
_knit_resolve_source_context() {
    local -n _knit_rsc_out_id="$1"
    local -n _knit_rsc_out_name="$2"
    _knit_rsc_out_id=""
    _knit_rsc_out_name=""

    # 1. Nearest participating in-process caller frame (below the current top).
    local i
    for (( i = ${#_KNIT_EXECUTING_COMMAND[@]} - 2; i >= 0; i-- )); do
        local pcmd="${_KNIT_EXECUTING_COMMAND[i]}"
        if _knit_provenance_enabled "${pcmd}"; then
            _knit_rsc_out_id="${_KNIT_EXECUTING_ROW_ID[i]}"
            _knit_rsc_out_name="$(_knit_command_demangle "${pcmd}")"
            return 0
        fi
    done

    # 2. Context exported across a process boundary.
    if [[ -n "${KNIT_SOURCE_ID:-}" || -n "${KNIT_SOURCE_COMMAND:-}" ]]; then
        _knit_rsc_out_id="${KNIT_SOURCE_ID:-}"
        _knit_rsc_out_name="${KNIT_SOURCE_COMMAND:-}"
        return 0
    fi

    # 3. Root invocation: source stays empty.
    return 0
}

# ------------------------------------------------------------------------------
# @fn _knit_record_invocation()
#
# Record the just-completed invocation of a command: its data row (when the
# command declared a table with knit_with_table) and, when the command
# participates in the provenance graph (see _knit_provenance_enabled), a "call"
# edge from its source (the caller). Both are written only when the experiment is
# bootstrapped.
#
# The row id is the id resolved when this frame was pushed (see
# _knit_resolve_row_id) and read back from the top of _KNIT_EXECUTING_ROW_ID, so
# it matches the id a nested callee already saw as its source. Recording
# therefore runs while the frame is still on the stacks (before it is popped).
#
# The four cases:
#   - transparent (hidden) command with no table: nothing to record;
#   - transparent command with a table: the data row only (excluded from the
#     graph — provenance participation and data-row recording are orthogonal);
#   - participating command with a table: the data row and the "call" edge in one
#     transaction (_knit_db_record_invocation);
#   - participating command with no table: the "call" edge on its own
#     (_knit_prov_record_edge), whose target id joins to no data row (dangling).
#
# The edge's start_time was captured when the frame was pushed (top of
# _KNIT_EXECUTING_START_TIME); its end_time is captured here, after the body and
# after-callbacks.
#
# @param[in] cmd Mangled command name.
# @param[in] ... The expanded invocation arguments.
# ------------------------------------------------------------------------------
_knit_record_invocation() {
    # Consume the pre-captured completion timestamp, if the normal invocation path
    # set one before hashing outputs, and clear it so the eager and wrapper record
    # paths (which never set it) fall back to reading the clock here. Read first,
    # before any early return, so it can never leak into a later invocation.
    local end_time_override="${_KNIT_INVOCATION_END_TIME}"
    _KNIT_INVOCATION_END_TIME=""
    # The body's exit status, set on the normal and wrapper record paths and
    # written into the row's reserved "__exit_status__" column. Read and cleared
    # first (like end_time) so the eager record path, which never sets it, leaves
    # the column NULL and no value leaks into a later invocation.
    local exit_status_override="${_KNIT_INVOCATION_EXIT_STATUS}"
    _KNIT_INVOCATION_EXIT_STATUS=""
    # Global kill switch: KNIT_DISABLE_RECORDING=true disables all recording (data
    # rows and provenance edges), so a command or chain can be exercised without
    # leaving rows to clean up afterwards. Placed here so it also covers the eager
    # _knit_record_row_now path (knit submit's early recording).
    [[ "${KNIT_DISABLE_RECORDING:-}" == "true" ]] && return 0
    # Suppressed on non-root ranks of a run: record no row and no edge, so a run's
    # per-app row is written exactly once (by rank 0) even though every rank
    # re-enters the app.
    [[ -n "${_KNIT_RECORDING_SUPPRESSED}" ]] && return 0
    local cmd="$1"
    shift
    _knit_is_bootstrapped || return 0

    local table_var="_KNIT_CMD_${cmd}_table"
    local table="${!table_var:-}"

    # A hidden command is transparent to the provenance graph (no edge); it may
    # still record a data row if it declared a table (orthogonal). A hidden,
    # table-less command has nothing to record at all.
    local prov_enabled="false"
    _knit_provenance_enabled "${cmd}" && prov_enabled="true"
    if [[ -z "${table}" && "${prov_enabled}" != "true" ]]; then
        return 0
    fi

    # Record each invocation once. A command may record its row early via
    # _knit_record_row_now (knit submit records the submission before a blocking
    # --wait dispatch, so the job can transition the row's state as it runs); the
    # automatic post-invocation call then finds the flag set and does not insert
    # a duplicate.
    local recorded_var="_KNIT_CMD_${cmd}_recorded"
    [[ -n "${!recorded_var:-}" ]] && return 0

    # The id was resolved at push time and lives on the top of the row-id stack;
    # read it back so the recorded id matches the one a nested child already saw.
    local id
    if [[ ${#_KNIT_EXECUTING_ROW_ID[@]} -gt 0 ]]; then
        id="${_KNIT_EXECUTING_ROW_ID[-1]}"
    else
        # Defensive: recording outside the normal push/pop should not happen, but
        # never write a row without an id.
        id="$(_knit_uuidv7)"
    fi

    # Expose the resolved id so a dispatcher can read it after this body returns
    # (see _KNIT_LAST_ROW_ID; knit setup writes it to .setup.id).
    _KNIT_LAST_ROW_ID="${id}"

    # Expose the row as a public handle for the caller's shell, but only when a
    # real data row is written (a declared table): a table-less, provenance-only
    # command records an edge, not a row a caller could query, so it must not
    # update these.
    if [[ -n "${table}" ]]; then
        # shellcheck disable=SC2034 # public API read by user job bodies, not knit.sh
        KNIT_LAST_COMMAND_UUID="${id}"
        # shellcheck disable=SC2034 # public API read by user job bodies, not knit.sh
        KNIT_LAST_COMMAND_TABLE="${table}"
    fi

    printf -v "${recorded_var}" '%s' "1"

    # Transparent command: record only the data row (no edge), exactly as before
    # provenance existed.
    if [[ "${prov_enabled}" != "true" ]]; then
        _knit_db_record_invocation "${cmd}" "${table}" "${id}" "" "" "" "" "" "" \
            "${exit_status_override}" "$@"
        return 0
    fi

    # Participating command: resolve the edge source (the caller), the call edge's
    # timestamps, and the call-site alias (from this frame's slot, set by knit_as),
    # then write the edge (with the data row, if any).
    _knit_prov_ensure_table
    local source_id source_name
    _knit_resolve_source_context source_id source_name
    local start_time=""
    if [[ ${#_KNIT_EXECUTING_START_TIME[@]} -gt 0 ]]; then
        start_time="${_KNIT_EXECUTING_START_TIME[-1]}"
    fi
    local end_time="${end_time_override}"
    if [[ -z "${end_time}" ]]; then
        end_time="$(_knit_prov_now)"
    fi
    local alias=""
    if [[ ${#_KNIT_EXECUTING_ALIAS[@]} -gt 0 ]]; then
        alias="${_KNIT_EXECUTING_ALIAS[-1]}"
    fi

    if [[ -n "${table}" ]]; then
        _knit_db_record_invocation "${cmd}" "${table}" "${id}" \
            "${source_id}" "${source_name}" "call" "${start_time}" "${end_time}" \
            "${alias}" "${exit_status_override}" "$@"
    else
        # No data row: record the edge on its own; its target id joins to nothing.
        local target_name
        target_name="$(_knit_command_demangle "${cmd}")"
        _knit_prov_record_edge "${source_id}" "${source_name}" "${id}" \
            "${target_name}" "call" "${start_time}" "${end_time}" "${alias}"
    fi
}

# ------------------------------------------------------------------------------
# @fn knit_extra_index()
#
# Print the index at which extra arguments start (i.e. arguments passed after
# "--" in the list of arguments). This index will be the size of the list if no
# extra arguments are found. The way this function can be used is as follows.
#
# ```
# local args=("$@")
# local extra_index=$(knit_extra_index "${args[@]}")
# local extra=("${args[@]:extra_index}")
# ```
#
# @param[in] ... List of arguments.
# ------------------------------------------------------------------------------
knit_extra_index() {
    local list=("$@")
    local index="${#list[@]}"
    local i
    for ((i=0; i<${#list[@]}; i++)) do
        if [[ "${list[i]}" == "--" ]]; then
            index=$((i+1))
            break
        fi
    done
    echo "${index}"
}

# ------------------------------------------------------------------------------
# @fn knit_check_arguments()
#
# Validate that a plain (non-registered) function received only expected
# arguments. This is the counterpart, for ordinary helper functions, of the
# validation that the command registration system performs automatically. It is
# intended for functions that parse their own "$@" with knit_get_parameter
# but don't go through knit_register.
#
# The expected parameters are described by two space-separated lists: options
# (which take a value, as "--name value" or "--name=value") and flags (which do
# not). Everything from a literal "--" onwards is treated as extra arguments and
# is not validated. Hyphens and underscores in names are interchangeable, as
# elsewhere in the framework.
#
# On the first unexpected argument the function logs an error attributed to the
# calling function and returns 1. It returns 0 if every argument is recognized.
#
# Example:
# ```
# _knit_submit_local() {
#     local -a args=("$@")
#     knit_check_arguments "stdout stderr stdin walltime" "" "${args[@]}" \
#         || return 1
#     ...
# }
# ```
#
# @param[in] options Space-separated names of options that take a value.
# @param[in] flags   Space-separated names of flags that take no value.
# @param[in] ...     The arguments to validate (typically "$@").
# ------------------------------------------------------------------------------
knit_check_arguments() {
    local caller="${FUNCNAME[1]:-knit_check_arguments}"
    local options flags __opts __flags
    _knit_str_hyphens_to_underscores __opts "$1"
    _knit_str_hyphens_to_underscores __flags "$2"
    options=" ${__opts} "
    flags=" ${__flags} "
    shift 2
    local args=("$@")
    local i
    for ((i=0; i<${#args[@]}; i++)); do
        local arg="${args[i]}"
        # Anything from "--" onwards is extra and is not validated.
        if [[ "${arg}" == "--" ]]; then
            break
        fi
        if [[ "${arg}" != --* ]]; then
            knit_error "${caller}: unexpected argument \"${arg}\"."
            return 1
        fi
        local name
        _knit_arg_name name "${arg}"
        # An option in "--name value" form consumes the following token as its
        # value, so skip it without validating it (a value may legitimately
        # start with "--"). In "--name=value" form the value is inline.
        if [[ "${options}" == *" ${name} "* ]]; then
            [[ "${arg}" == --*=* ]] || i=$((i+1))
            continue
        fi
        if [[ "${flags}" == *" ${name} "* ]]; then
            continue
        fi
        knit_error "${caller}: unexpected argument \"${arg}\"."
        return 1
    done
    return 0
}

# ------------------------------------------------------------------------------
# @fn knit_set_program_description()
#
# Set the description of the program.
# ------------------------------------------------------------------------------
knit_set_program_description() {
    printf -v "_KNIT_CMD___main___description" '%s' "$1"
}
