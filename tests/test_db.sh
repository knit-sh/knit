#!/usr/bin/env bats

setup() {
    source "${BATS_TEST_DIRNAME}/setup_teardown.sh"
    knit_test_require_sqlite
    knit_test_db_setup
}

teardown() {
    knit_test_db_teardown
}

# ---------- _knit_db_create_table ----------

@test "create table creates the table in the database" {
    _knit_db_create_table "runs" "id:uuid" "duration:real"
    local result
    result=$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='runs';")
    [ "$result" -eq 1 ]
}

@test "create table stores correct column names and types" {
    _knit_db_create_table "runs" "id:uuid" "count:integer" "label:string"
    local names types
    names=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('runs');" | cut -d'|' -f2)
    types=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('runs');" | cut -d'|' -f3)
    [ "$(echo "$names" | sed -n '1p')" = "id" ]
    [ "$(echo "$types" | sed -n '1p')" = "TEXT" ]
    [ "$(echo "$names" | sed -n '2p')" = "count" ]
    [ "$(echo "$types" | sed -n '2p')" = "INTEGER" ]
    [ "$(echo "$names" | sed -n '3p')" = "label" ]
    [ "$(echo "$types" | sed -n '3p')" = "TEXT" ]
}

@test "create table fails if table already exists" {
    _knit_db_create_table "runs" "id:uuid"
    run _knit_db_create_table "runs" "id:uuid"
    [ "$status" -ne 0 ]
}

@test "create table fails with zero columns" {
    run _knit_db_create_table "runs"
    [ "$status" -ne 0 ]
}

@test "create table fails with malformed column spec" {
    run _knit_db_create_table "runs" "id"
    [ "$status" -ne 0 ]
}

@test "create table fails with unknown column type" {
    run _knit_db_create_table "runs" "id:unknowntype"
    [ "$status" -ne 0 ]
}

@test "create table normalizes hyphen in column name" {
    _knit_db_create_table "runs" "my-col:integer"
    local name
    name=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('runs');" | cut -d'|' -f2)
    [ "$name" = "my_col" ]
}

# ---------- _knit_db_check_table ----------

@test "check table returns 1 for absent table" {
    run _knit_db_check_table "absent" "id:uuid"
    [ "$status" -eq 1 ]
}

@test "check table returns 0 for exact match" {
    _knit_db_create_table "runs" "id:uuid" "count:integer"
    run _knit_db_check_table "runs" "id:uuid" "count:integer"
    [ "$status" -eq 0 ]
}

@test "check table returns 0 when the table is a superset of the desired schema" {
    _knit_db_create_table "runs" "id:uuid" "count:integer"
    run _knit_db_check_table "runs" "id:uuid"
    [ "$status" -eq 0 ]
}

@test "check table returns 2 when a desired column is missing" {
    _knit_db_create_table "runs" "id:uuid"
    run _knit_db_check_table "runs" "id:uuid" "count:integer"
    [ "$status" -eq 2 ]
}

@test "check table returns 2 on column name mismatch" {
    _knit_db_create_table "runs" "id:uuid" "count:integer"
    run _knit_db_check_table "runs" "id:uuid" "amount:integer"
    [ "$status" -eq 2 ]
}

@test "check table ignores column type differences" {
    _knit_db_create_table "runs" "id:uuid" "count:integer"
    run _knit_db_check_table "runs" "id:uuid" "count:real"
    [ "$status" -eq 0 ]
}

@test "check table ignores column order" {
    _knit_db_create_table "runs" "id:uuid" "count:integer"
    run _knit_db_check_table "runs" "count:integer" "id:uuid"
    [ "$status" -eq 0 ]
}

# ---------- _knit_db_migrate_table ----------

@test "migrate table fails when table does not exist" {
    run _knit_db_migrate_table "absent" "id:uuid"
    [ "$status" -ne 0 ]
}

@test "migrate table fails with zero columns" {
    _knit_db_create_table "runs" "id:uuid"
    run _knit_db_migrate_table "runs"
    [ "$status" -ne 0 ]
}

@test "migrate table is a no-op when schema is unchanged" {
    _knit_db_create_table "runs" "id:uuid" "count:integer"
    sqlite3 "${_KNIT_DATABASE}" "INSERT INTO runs (id, count) VALUES ('550e8400-e29b-41d4-a716-446655440000', 1);"
    _knit_db_migrate_table "runs" "id:uuid" "count:integer"
    local rows
    rows=$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM runs;")
    [ "$rows" -eq 1 ]
}

@test "migrate table adds a new column" {
    _knit_db_create_table "runs" "id:uuid"
    _knit_db_migrate_table "runs" "id:uuid" "label:string"
    local col
    col=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('runs');" | cut -d'|' -f2 | sed -n '2p')
    [ "$col" = "label" ]
}

@test "migrate table back-fills a new column with NULL for existing rows" {
    _knit_db_create_table "runs" "id:uuid"
    sqlite3 "${_KNIT_DATABASE}" "INSERT INTO runs (id) VALUES ('550e8400-e29b-41d4-a716-446655440000');"
    _knit_db_migrate_table "runs" "id:uuid" "label:string"
    local nulls
    nulls=$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM runs WHERE label IS NULL;")
    [ "$nulls" -eq 1 ]
}

@test "migrate table keeps a column absent from the specification" {
    _knit_db_create_table "runs" "id:uuid" "count:integer"
    sqlite3 "${_KNIT_DATABASE}" "INSERT INTO runs (id, count) VALUES ('550e8400-e29b-41d4-a716-446655440000', 5);"
    _knit_db_migrate_table "runs" "id:uuid"
    local names val
    names=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('runs');" | cut -d'|' -f2 | tr '\n' ',')
    val=$(sqlite3 "${_KNIT_DATABASE}" "SELECT count FROM runs;")
    [ "$names" = "id,count," ]
    [ "$val" -eq 5 ]
}

@test "migrate table preserves existing row values" {
    _knit_db_create_table "runs" "id:uuid" "count:integer"
    sqlite3 "${_KNIT_DATABASE}" "INSERT INTO runs (id, count) VALUES ('550e8400-e29b-41d4-a716-446655440000', 42);"
    _knit_db_migrate_table "runs" "id:uuid" "count:integer" "label:string"
    local val
    val=$(sqlite3 "${_KNIT_DATABASE}" "SELECT count FROM runs;")
    [ "$val" -eq 42 ]
}

@test "migrate table does not change the type of an existing column" {
    _knit_db_create_table "runs" "id:uuid" "score:integer"
    _knit_db_migrate_table "runs" "id:uuid" "score:real"
    local col_type
    col_type=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('runs');" | cut -d'|' -f3 | sed -n '2p')
    [ "$col_type" = "INTEGER" ]
}

@test "migrate table handles multiple simultaneous changes" {
    _knit_db_create_table "runs" "id:uuid" "old_col:integer"
    sqlite3 "${_KNIT_DATABASE}" "INSERT INTO runs (id, old_col) VALUES ('550e8400-e29b-41d4-a716-446655440000', 7);"
    _knit_db_migrate_table "runs" "id:uuid" "new_col:string" "another:integer"
    local names old_val new_null
    names=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('runs');" | cut -d'|' -f2 | tr '\n' ',')
    old_val=$(sqlite3 "${_KNIT_DATABASE}" "SELECT old_col FROM runs;")
    new_null=$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM runs WHERE new_col IS NULL;")
    [ "$names" = "id,old_col,new_col,another," ]
    [ "$old_val" -eq 7 ]
    [ "$new_null" -eq 1 ]
}

@test "migrate table normalizes hyphen in column name" {
    _knit_db_create_table "runs" "id:uuid"
    _knit_db_migrate_table "runs" "id:uuid" "my-col:string"
    local col
    col=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('runs');" | cut -d'|' -f2 | sed -n '2p')
    [ "$col" = "my_col" ]
}

# ---------- _knit_db_setup_table ----------

# Helper: register a minimal command with knit_with_table and call knit_done
__test_register_cmd() {
    local func="$1" cmd="$2" desc="$3"
    shift 3
    knit_register "${cmd}" "${func}" "${desc}"
    "$@"  # extra knit_with_* calls
    knit_with_table
    knit_done
}

@test "setup table creates table after command registration" {
    knit_register "mycmd" knit_empty "A test command."
    knit_with_table
    knit_done
    local result
    result=$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='mycmd';")
    [ "$result" -eq 1 ]
}

@test "setup table creates id as the first column" {
    knit_register "mycmd" knit_empty "A test command."
    knit_with_table
    knit_done
    local first_col
    first_col=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('mycmd');" | cut -d'|' -f2 | head -1)
    [ "$first_col" = "id" ]
}

@test "setup table includes required parameter as column" {
    knit_register "mycmd" knit_empty "A test command."
    knit_with_required "count:integer" "A count."
    knit_with_table
    knit_done
    local names
    names=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('mycmd');" | cut -d'|' -f2 | tr '\n' ',')
    [ "$names" = "id,__exit_status__,count," ]
}

@test "setup table includes optional parameter as column" {
    knit_register "mycmd" knit_empty "A test command."
    knit_with_optional "label:string" "default" "A label."
    knit_with_table
    knit_done
    local names
    names=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('mycmd');" | cut -d'|' -f2 | tr '\n' ',')
    [ "$names" = "id,__exit_status__,label," ]
}

@test "setup table includes flag as boolean column" {
    knit_register "mycmd" knit_empty "A test command."
    knit_with_flag "verbose" "Enable verbose output."
    knit_with_table
    knit_done
    local names types
    names=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('mycmd');" | cut -d'|' -f2 | tr '\n' ',')
    types=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('mycmd');" | cut -d'|' -f3 | tr '\n' ',')
    [ "$names" = "id,__exit_status__,verbose," ]
    [ "$types" = "TEXT,INTEGER,TEXT," ]
}

@test "setup table includes output as column" {
    knit_register "mycmd" knit_empty "A test command."
    knit_with_output "result:real" "The result." --unset "0.0"
    knit_with_table
    knit_done
    local names
    names=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('mycmd');" | cut -d'|' -f2 | tr '\n' ',')
    [ "$names" = "id,__exit_status__,result," ]
}

@test "setup table is a no-op on a database-silent (non-primary) rank" {
    # A non-primary MPI rank must not touch the database, so the registration-time
    # ensure must create no table even though the experiment is bootstrapped.
    local before
    before=$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='mycmd';")
    [ "$before" -eq 0 ]

    _KNIT_DB_SILENT=""
    OMPI_COMM_WORLD_RANK=1
    knit_register "mycmd" knit_empty "A test command."
    knit_with_table
    knit_done

    local after
    after=$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='mycmd';")
    [ "$after" -eq 0 ]
}

@test "setup table is a no-op when called again with same schema" {
    knit_register "mycmd" knit_empty "A test command."
    knit_with_required "count:integer" "A count."
    knit_with_table
    knit_done
    sqlite3 "${_KNIT_DATABASE}" "INSERT INTO mycmd (id, count) VALUES ('550e8400-e29b-41d4-a716-446655440000', 1);"
    # Call _knit_db_setup_table directly a second time — table must survive intact
    _knit_db_setup_table "mycmd" "mycmd"
    local rows
    rows=$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM mycmd;")
    [ "$rows" -eq 1 ]
}

@test "setup table migrates when a new output is added" {
    # First registration: one required parameter
    knit_register "mycmd" knit_empty "A test command."
    knit_with_required "count:integer" "A count."
    knit_with_table
    knit_done
    sqlite3 "${_KNIT_DATABASE}" "INSERT INTO mycmd (id, count) VALUES ('550e8400-e29b-41d4-a716-446655440000', 7);"

    # Simulate a new output being added by calling _knit_db_setup_table with
    # a modified command state (add result to outputs set directly)
    _knit_set_add "_KNIT_CMD_mycmd_outputs" "result"
    eval "_KNIT_CMD_mycmd_3_result_type=real"
    eval "_KNIT_CMD_mycmd_3_result_default=0.0"
    _knit_db_setup_table "mycmd" "mycmd"

    local names
    names=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('mycmd');" | cut -d'|' -f2 | tr '\n' ',')
    [ "$names" = "id,__exit_status__,count,result," ]
    local preserved
    preserved=$(sqlite3 "${_KNIT_DATABASE}" "SELECT count FROM mycmd;")
    [ "$preserved" -eq 7 ]
}

@test "setup table keeps a column for a removed parameter" {
    # First registration: one required parameter, with a recorded row.
    knit_register "mycmd" knit_empty "A test command."
    knit_with_required "count:integer" "A count."
    knit_with_table
    knit_done
    sqlite3 "${_KNIT_DATABASE}" "INSERT INTO mycmd (id, count) VALUES ('550e8400-e29b-41d4-a716-446655440000', 9);"

    # Simulate the parameter being removed from the command declaration and
    # re-run the schema setup: the column and its recorded value must survive.
    _knit_set_remove "_KNIT_CMD_mycmd_required" "count"
    _knit_db_setup_table "mycmd" "mycmd"

    local names preserved
    names=$(sqlite3 "${_KNIT_DATABASE}" "PRAGMA table_info('mycmd');" | cut -d'|' -f2 | tr '\n' ',')
    preserved=$(sqlite3 "${_KNIT_DATABASE}" "SELECT count FROM mycmd;")
    [ "$names" = "id,__exit_status__,count," ]
    [ "$preserved" -eq 9 ]
}

@test "setup table orders columns alphabetically within each group" {
    # Declare parameters out of alphabetical order across every group; the schema
    # must still order them alphabetically within required/optional/flags/outputs.
    knit_register "mycmd" knit_empty "A test command."
    knit_with_required "zulu:integer" "z"
    knit_with_required "alpha:integer" "a"
    knit_with_optional "yankee:string" "dy" "y"
    knit_with_optional "bravo:string" "db" "b"
    knit_with_flag "xray" "x"
    knit_with_flag "charlie" "c"
    knit_with_output "oscar:string" "o" --unset "u"
    knit_with_output "delta:string" "d" --unset "u"
    knit_with_table
    knit_done
    local names
    names=$(sqlite3 "${_KNIT_DATABASE}" \
        "PRAGMA table_info('mycmd');" | cut -d'|' -f2 | tr '\n' ',')
    [ "$names" = "id,__exit_status__,alpha,zulu,bravo,yankee,charlie,xray,delta,oscar," ]
}

# ---------- ensure-once guard ----------

@test "setup table skips the schema check on an identical repeat in the same process" {
    knit_register "mycmd" knit_empty "A test command."
    knit_with_required "count:integer" "A count."
    knit_with_table
    knit_done   # ensures the table once and memoizes its signature

    # Drop the table behind knit's back. A second setup with the SAME declaration
    # is skipped by the per-process guard, so the table stays gone — proof the
    # database round-trip (and re-create) did not run.
    sqlite3 "${_KNIT_DATABASE}" "DROP TABLE mycmd;"
    _knit_db_setup_table "mycmd" "mycmd"
    local exists
    exists=$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='mycmd';")
    [ "$exists" -eq 0 ]
}

@test "setup table re-ensures a missing table when the database path changes" {
    knit_register "mycmd" knit_empty "A test command."
    knit_with_required "count:integer" "A count."
    knit_with_table
    knit_done   # ensures in the original database, memoizes (dbpath, table, specs)

    # Point at a fresh database: the signature differs on the database path, so the
    # guard must NOT skip — the genuinely missing table has to be created here.
    local other="${_KNIT_DATABASE}.other"
    rm -f "${other}"
    local saved="${_KNIT_DATABASE}"
    _KNIT_DATABASE="${other}"
    _knit_db_setup_table "mycmd" "mycmd"
    local exists
    exists=$(sqlite3 "${other}" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='mycmd';")
    _KNIT_DATABASE="${saved}"
    rm -f "${other}"
    [ "$exists" -eq 1 ]
}

# ---------- bootstrap guard ----------

@test "setup table is a no-op when bootstrapping and experiment is not yet bootstrapped" {
    _KNIT_IS_BOOTSTRAPPED=""
    _KNIT_PREFIX="/nonexistent/path"
    _KNIT_IS_BOOTSTRAPPING="true"
    # knit_done fires _knit_db_setup_table — must return 0 without creating any table
    knit_register "guarded" knit_empty "cmd"
    knit_with_table
    run knit_done
    [ "$status" -eq 0 ]
    local result
    result=$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='guarded';")
    [ "$result" -eq 0 ]
}

@test "setup table defers (no-op) when not bootstrapped and not bootstrapping" {
    _KNIT_IS_BOOTSTRAPPED=""
    _KNIT_PREFIX="/nonexistent/path"
    _KNIT_IS_BOOTSTRAPPING="false"
    # Table creation is deferred until bootstrap (ensured lazily on first use),
    # so knit_done must succeed without creating a table rather than fataling.
    knit_register "guarded2" knit_empty "cmd"
    knit_with_table
    run knit_done
    [ "$status" -eq 0 ]
    local result
    result=$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='guarded2';")
    [ "$result" -eq 0 ]
}

# ---------- _knit_db_record_invocation ----------

@test "invoking a table command records a row with params, flags and outputs" {
    knit_register "reccmd" _t_rec_fn "Rec."
    knit_with_optional "label:string" "def" "A label."
    knit_with_flag "verbose" "Verbose."
    knit_with_output "result:string" "The result."
    knit_with_table "recs"
    _t_rec_fn() { knit_output "result" "computed"; }
    knit_done

    _knit_invoke_command "reccmd" "--label" "hello" "--verbose"

    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM recs;")" -eq 1 ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT label FROM recs;")" = "hello" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT verbose FROM recs;")" = "true" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT result FROM recs;")" = "computed" ]
    local id
    id=$(sqlite3 "${_KNIT_DATABASE}" "SELECT id FROM recs;")
    knit_type_check "uuid" "${id}"
}

@test "recording uses declared defaults for omitted optionals and unset outputs" {
    knit_register "defcmd" _t_def_fn "Def."
    knit_with_optional "label:string" "thedefault" "A label."
    knit_with_output "result:string" "The result." --unset "noresult"
    knit_with_table "defs"
    _t_def_fn() { :; }
    knit_done

    _knit_invoke_command "defcmd"

    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT label FROM defs;")" = "thedefault" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT result FROM defs;")" = "noresult" ]
}

@test "recording stores SQL NULL for an unset output with no --unset fallback" {
    knit_register "nullcmd" _t_null_fn "Null."
    knit_with_output "result:string" "The result."
    knit_with_table "nulls"
    _t_null_fn() { :; }
    knit_done

    _knit_invoke_command "nullcmd"

    # The cell is a genuine SQL NULL, not the empty string.
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT result IS NULL FROM nulls;")" = "1" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT count(*) FROM nulls WHERE result = '';")" = "0" ]
}

@test "recording stores a set output's value even when no --unset is declared" {
    knit_register "setcmd" _t_set_fn "Set."
    knit_with_output "result:string" "The result."
    knit_with_table "setvals"
    _t_set_fn() { knit_output "result" "produced"; }
    knit_done

    _knit_invoke_command "setcmd"

    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT result FROM setvals;")" = "produced" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT result IS NULL FROM setvals;")" = "0" ]
}

@test "invoking a visible command without a table records an edge but no data row" {
    _knit_prov_create_table
    knit_register "ntcmd" _t_nt_fn "No table."
    _t_nt_fn() { :; }
    knit_done

    run _knit_invoke_command "ntcmd"
    [ "$status" -eq 0 ]
    # No data table is created for a table-less command...
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='ntcmd';")" -eq 0 ]
    # ...but a visible command still appears in the provenance graph: it records a
    # (root) call edge whose child id joins to no data row (dangling).
    [ "$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT target_name,edge_type FROM __provenance__;")" = "ntcmd|call" ]
}

@test "recording is skipped when _KNIT_RECORDING_SUPPRESSED is set" {
    knit_register "supcmd" _t_sup_fn "Sup."
    knit_with_optional "label:string" "def" "A label."
    knit_with_table "sups"
    _t_sup_fn() { :; }
    knit_done

    # Non-root ranks of a run set this flag so only rank 0 records the per-app
    # row; here it must prevent any row from being written.
    _KNIT_RECORDING_SUPPRESSED="1"
    _knit_invoke_command "supcmd" "--label" "hello"

    # The table is still ensured lazily on invocation, but it stays empty.
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM sups;")" -eq 0 ]
}

@test "recording proceeds when _KNIT_RECORDING_SUPPRESSED is empty (regression)" {
    knit_register "unscmd" _t_uns_fn "Uns."
    knit_with_optional "label:string" "def" "A label."
    knit_with_table "unss"
    _t_uns_fn() { :; }
    knit_done

    _KNIT_RECORDING_SUPPRESSED=""
    _knit_invoke_command "unscmd" "--label" "hello"

    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM unss;")" -eq 1 ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT label FROM unss;")" = "hello" ]
}

@test "recording escapes single quotes in values" {
    knit_register "esccmd" _t_esc_fn "Esc."
    knit_with_optional "label:string" "" "A label."
    knit_with_table "escs"
    _t_esc_fn() { :; }
    knit_done

    _knit_invoke_command "esccmd" "--label" "it's here"
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT label FROM escs;")" = "it's here" ]
}

@test "recording honours an explicit row id set with knit_set_row_id" {
    knit_register "idcmd" _t_id_fn "Id."
    knit_with_table "ids"
    _t_id_fn() { knit_set_row_id "11111111-1111-7111-8111-111111111111"; }
    knit_done

    _knit_invoke_command "idcmd"
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT id FROM ids;")" \
        = "11111111-1111-7111-8111-111111111111" ]
}

@test "recording mints a fresh id, ignoring KNIT_JOB_PREFIX" {
    knit_register "jpcmd" _t_jp_fn "Jp."
    knit_with_table "jps"
    _t_jp_fn() { :; }
    knit_done

    # The job body no longer reuses its submission's UUID: every invocation mints
    # its own distinct id (the provenance edge links it back to the submission).
    KNIT_JOB_PREFIX="/some/where/jobs/22222222-2222-7222-8222-222222222222" \
        _knit_invoke_command "jpcmd"
    local id
    id=$(sqlite3 "${_KNIT_DATABASE}" "SELECT id FROM jps;")
    knit_type_check "uuid" "${id}"
    [ "${id}" != "22222222-2222-7222-8222-222222222222" ]
}

@test "recording mints a fresh id, ignoring KNIT_RUN_ID" {
    knit_register "ricmd" _t_ri_fn "Ri."
    knit_with_table "ris"
    _t_ri_fn() { :; }
    knit_done

    # Neither the run UUID nor the job UUID is used as the row id any more; both
    # id-sharing tiers were removed in favour of distinct ids plus edges.
    KNIT_JOB_PREFIX="/some/where/jobs/22222222-2222-7222-8222-222222222222" \
        KNIT_RUN_ID="33333333-3333-7333-8333-333333333333" \
        _knit_invoke_command "ricmd"
    local id
    id=$(sqlite3 "${_KNIT_DATABASE}" "SELECT id FROM ris;")
    knit_type_check "uuid" "${id}"
    [ "${id}" != "33333333-3333-7333-8333-333333333333" ]
    [ "${id}" != "22222222-2222-7222-8222-222222222222" ]
}

# ---------- _knit_db_record_invocation provenance edge ----------

@test "record row with empty edge type writes only the data row" {
    knit_register "noedgecmd" _t_noedge_fn "NoEdge."
    knit_with_table "noedge_t"
    _t_noedge_fn() { :; }
    knit_done
    _knit_prov_create_table
    declare -gA _KNIT_CMD_noedgecmd_output_value=()

    _knit_db_record_invocation "noedgecmd" "noedge_t" "cid" "" "" "" "" "" "" "0"

    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM noedge_t;")" -eq 1 ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT __exit_status__ FROM noedge_t;")" = "0" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM __provenance__;")" -eq 0 ]
}

@test "record row writes the data row and a call edge in one transaction" {
    knit_register "edgecmd" _t_edge_fn "Edge."
    knit_with_optional "label:string" "def" "A label."
    knit_with_table "edges_t"
    _t_edge_fn() { :; }
    knit_done
    _knit_prov_create_table
    declare -gA _KNIT_CMD_edgecmd_output_value=()

    _knit_db_record_invocation "edgecmd" "edges_t" "child-1" \
        "parent-1" "top" "call" "100.5" "101.5" "" "0" "--label" "hi"

    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM edges_t;")" -eq 1 ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT id FROM edges_t;")" = "child-1" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT __exit_status__ FROM edges_t;")" = "0" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT label FROM edges_t;")" = "hi" ]

    local edge
    edge=$(sqlite3 "${_KNIT_DATABASE}" \
        "SELECT source_id,source_name,target_id,target_name,edge_type,start_time,end_time FROM __provenance__;")
    [ "$edge" = "parent-1|top|child-1|edgecmd|call|100.5|101.5" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT alias FROM __provenance__;")" = "" ]
}

@test "record row writes a call-site alias onto the edge" {
    knit_register "aliascmd" _t_alias_fn "Alias."
    knit_with_table "alias_t"
    _t_alias_fn() { :; }
    knit_done
    _knit_prov_create_table
    declare -gA _KNIT_CMD_aliascmd_output_value=()

    _knit_db_record_invocation "aliascmd" "alias_t" "child-2" \
        "parent-2" "top" "call" "1" "2" "fast" "7"

    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT alias FROM __provenance__;")" = "fast" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT __exit_status__ FROM alias_t;")" = "7" ]
}

@test "record row rolls back the data row when the edge insert fails" {
    knit_register "atomcmd" _t_atom_fn "Atom."
    knit_with_table "atoms_t"
    _t_atom_fn() { :; }
    knit_done
    declare -gA _KNIT_CMD_atomcmd_output_value=()
    # __provenance__ is intentionally NOT created, so the edge insert fails and
    # the whole transaction (row + edge) must roll back.

    run _knit_db_record_invocation "atomcmd" "atoms_t" "child-x" "p" "top" "call" "1" "2" "" "0"
    [ "$status" -ne 0 ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM atoms_t;")" -eq 0 ]
}

# ---------- knit_db_update_row ----------

@test "knit_db_update_row updates a column by id" {
    _knit_db_create_table "upd" "id:uuid" "state:string"
    sqlite3 "${_KNIT_DATABASE}" \
        "INSERT INTO upd (id, state) VALUES ('abc', 'submitted');"

    knit_db_update_row "upd" "abc" "state=completed"
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT state FROM upd WHERE id='abc';")" \
        = "completed" ]
}

@test "knit_db_update_row normalizes hyphenated column names" {
    _knit_db_create_table "upd2" "id:uuid" "job-name:string"
    sqlite3 "${_KNIT_DATABASE}" \
        "INSERT INTO upd2 (id, job_name) VALUES ('abc', 'old');"

    knit_db_update_row "upd2" "abc" "job-name=new"
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT job_name FROM upd2 WHERE id='abc';")" \
        = "new" ]
}

@test "knit_db_update_row updates several columns at once" {
    _knit_db_create_table "upd3" "id:uuid" "status:string" "best:string"
    sqlite3 "${_KNIT_DATABASE}" \
        "INSERT INTO upd3 (id, status, best) VALUES ('c1', 'running', '');"

    knit_db_update_row "upd3" "c1" "status=completed" "best=0.07"
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT status FROM upd3 WHERE id='c1';")" \
        = "completed" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT best FROM upd3 WHERE id='c1';")" \
        = "0.07" ]
}

# ---------- concurrency ----------

@test "_knit_sqlite3_write writes and creates a lock file next to the database" {
    _knit_db_create_table "runs" "id:uuid"
    _knit_sqlite3_write "INSERT INTO runs (id) VALUES ('x');"

    [ -f "${_KNIT_DATABASE}.lock" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM runs;")" = "1" ]
}

@test "concurrent writers all land without a 'database is locked' failure" {
    _knit_db_create_table "runs" "id:uuid" "n:integer"

    local n=10 i
    for (( i = 0; i < n; i++ )); do
        _knit_sqlite3_write \
            "INSERT INTO runs (id, n) VALUES ('id-${i}', ${i});" &
    done
    wait

    # Every insert landed exactly once with its value intact.
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM runs;")" = "${n}" ]
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(DISTINCT n) FROM runs;")" = "${n}" ]
}

@test "concurrent updates to one row serialize to a consistent final value" {
    _knit_db_create_table "runs" "id:uuid" "state:string"
    _knit_sqlite3_write "INSERT INTO runs (id, state) VALUES ('j', 'submitted');"

    local n=10 i
    for (( i = 0; i < n; i++ )); do
        knit_db_update_row "runs" "j" "state=s-${i}" &
    done
    wait

    # The row is intact (no torn write) and holds one of the written values.
    [ "$(sqlite3 "${_KNIT_DATABASE}" "SELECT COUNT(*) FROM runs;")" = "1" ]
    local final
    final=$(sqlite3 "${_KNIT_DATABASE}" "SELECT state FROM runs WHERE id='j';")
    [[ "${final}" =~ ^s-[0-9]+$ ]]
}
