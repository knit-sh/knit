#!/usr/bin/env bats

setup() {
    source "${BATS_TEST_DIRNAME}/setup_teardown.sh"
    knit_test_require_sqlite
    knit_test_db_setup
}

teardown() {
    knit_test_db_teardown
}

# ---------- _knit_sql_escape ----------

@test "sql escape returns plain string unchanged" {
    local result
    _knit_sql_escape result "hello"
    [ "$result" = "hello" ]
}

@test "sql escape doubles single quotes" {
    local result
    _knit_sql_escape result "it's"
    [ "$result" = "it''s" ]
}

@test "sql escape handles multiple single quotes" {
    local result
    _knit_sql_escape result "it's a 'test'"
    [ "$result" = "it''s a ''test''" ]
}

@test "sql escape handles string with no special characters" {
    local result
    _knit_sql_escape result "hello world 123"
    [ "$result" = "hello world 123" ]
}

@test "sql escape handles empty string" {
    local result
    _knit_sql_escape result ""
    [ -z "$result" ]
}

# ---------- _knit_run_isolated ----------

@test "run isolated scrubs LD_LIBRARY_PATH, LD_PRELOAD, and LD_AUDIT" {
    export LD_LIBRARY_PATH="/evil/lib"
    export LD_PRELOAD="/evil/preload.so"
    export LD_AUDIT="/evil/audit.so"
    # The child records its view of the three vars to a file. stderr is discarded
    # because the bogus LD_PRELOAD/LD_AUDIT make ld.so warn when it starts `env`
    # itself (before env scrubs them for the child) -- a test-only artifact of the
    # bogus probe paths, not of the scrubbing.
    local out; out="$(mktemp)"
    _knit_run_isolated bash -c \
        'printf "%s|%s|%s" "${LD_LIBRARY_PATH-unset}" "${LD_PRELOAD-unset}" "${LD_AUDIT-unset}" > "$1"' \
        _ "${out}" 2>/dev/null
    local got; got="$(cat "${out}")"
    rm -f "${out}"
    [ "${got}" = "unset|unset|unset" ]
}

@test "run isolated passes through the command's arguments and exit status" {
    run _knit_run_isolated bash -c 'printf "%s-%s" "$1" "$2"; exit 3' _ aa bb
    [ "$status" -eq 3 ]
    [ "$output" = "aa-bb" ]
}

# ---------- _knit_sql_quote_identifier ----------

@test "sql quote identifier wraps a plain name in double quotes" {
    local result
    _knit_sql_quote_identifier result "runs"
    [ "$result" = '"runs"' ]
}

@test "sql quote identifier quotes a name containing a colon" {
    local result
    _knit_sql_quote_identifier result "aaa:bbb"
    [ "$result" = '"aaa:bbb"' ]
}

@test "sql quote identifier doubles embedded double quotes" {
    local result
    _knit_sql_quote_identifier result 'a"b'
    [ "$result" = '"a""b"' ]
}

# ---------- _knit_sqlite3 ----------

@test "_knit_sqlite3 executes a query and returns output" {
    local result
    result=$(_knit_sqlite3 "SELECT 42;")
    [ "$result" = "42" ]
}

@test "_knit_sqlite3 returns empty output for empty result set" {
    _knit_sqlite3 "CREATE TABLE t (x TEXT);"
    local result
    result=$(_knit_sqlite3 "SELECT * FROM t;")
    [ -z "$result" ]
}

@test "_knit_sqlite3 returns multiple rows" {
    _knit_sqlite3 "CREATE TABLE t (x TEXT); INSERT INTO t VALUES ('a'), ('b');"
    local count
    count=$(_knit_sqlite3 "SELECT COUNT(*) FROM t;")
    [ "$count" -eq 2 ]
}

@test "_knit_sqlite3 fails on invalid SQL" {
    run _knit_sqlite3 "NOT VALID SQL;"
    [ "$status" -ne 0 ]
}

# ---------- rank-db-silence choke point ----------

@test "_knit_sqlite3 is a no-op on a database-silent rank" {
    # A non-primary rank must perform no database access: a read returns empty
    # with success, and a write touches nothing on the file system.
    _KNIT_DB_SILENT=""
    OMPI_COMM_WORLD_RANK=1

    run _knit_sqlite3 "CREATE TABLE t (x TEXT);"
    [ "$status" -eq 0 ]
    [ -z "$output" ]

    # Verify from a primary process that the table was never created.
    _KNIT_DB_SILENT="no"
    unset OMPI_COMM_WORLD_RANK
    local tables
    tables=$(_knit_sqlite3 \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='t';")
    [ "$tables" -eq 0 ]
}

@test "_knit_sqlite3_write is a no-op on a database-silent rank" {
    # The write choke point returns before resolving the lock mode or taking the
    # lock, so no table is created and no lock artifact is left behind.
    _KNIT_DB_SILENT=""
    SLURM_PROCID=2

    run _knit_sqlite3_write "CREATE TABLE w (x TEXT);"
    [ "$status" -eq 0 ]

    _KNIT_DB_SILENT="no"
    unset SLURM_PROCID
    local tables
    tables=$(_knit_sqlite3 \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='w';")
    [ "$tables" -eq 0 ]
    [ ! -e "${_KNIT_DATABASE}.lock.d" ]
}

@test "_knit_sqlite3 keeps full access on the primary rank (rank 0)" {
    _KNIT_DB_SILENT=""
    OMPI_COMM_WORLD_RANK=0
    _knit_sqlite3 "CREATE TABLE p (x TEXT); INSERT INTO p VALUES ('a');"
    local count
    count=$(_knit_sqlite3 "SELECT COUNT(*) FROM p;")
    [ "$count" -eq 1 ]
}

@test "_KNIT_SQLITE_ACCESS_LOG records the rank of a primary access" {
    local log="${BATS_TEST_TMPDIR}/access.log"
    _KNIT_SQLITE_ACCESS_LOG="${log}"
    _KNIT_DB_SILENT=""
    OMPI_COMM_WORLD_RANK=0
    _knit_sqlite3 "SELECT 1;" >/dev/null
    [ "$(cat "${log}")" = "0" ]
}

@test "_KNIT_SQLITE_ACCESS_LOG records a leaked access on a non-primary rank" {
    # The seam logs before the silence guard, so even a no-op'd call on a
    # non-primary rank leaves a line naming its rank — this is what lets the
    # integration test catch any ungated database access.
    local log="${BATS_TEST_TMPDIR}/access.log"
    _KNIT_SQLITE_ACCESS_LOG="${log}"
    _KNIT_DB_SILENT=""
    OMPI_COMM_WORLD_RANK=3
    _knit_sqlite3 "SELECT 1;" >/dev/null
    [ "$(cat "${log}")" = "3" ]
}
