#!/usr/bin/env bats

setup() {
    source "${BATS_TEST_DIRNAME}/setup_teardown.sh"
    knit_test_require_sqlite
    knit_test_require_jq
    knit_test_db_setup
    # The selector --when constraints are evaluated with jq.
    _KNIT_JQ_EXE="jq"
    _seed_remove_db
}

teardown() {
    knit_test_db_teardown
}

# Build a small database plus the registration state (table registry + command
# kind markers) the resolvers read, covering one table of every kind: a setup
# type with two builds sharing an instance name, a resource, two completed job
# submissions in a group with their body rows, a run, an app, a plain command, and
# a wrapper. Four extra bare jobs with no body rows: J3 running, J4 submitted, J5
# prepared (all type "live", in their own "solo" group) exercise the non-terminal-
# job refusal, and J6 (type stored as "sweep_pilot", state killed) a submission
# that died before recording a body row -- all without disturbing the graph the
# other tests read.
#
# The provenance graph reproduces worked examples 1-3 of the design for J1's tree:
#   S1 (setup) --used_by--> J1 (jobs)      D1 (resource) --used_by--> J1
#   J1 --call--> R1 (body) --call--> U1 (run) --call--> A1 (app)
#   R1 --produced--> P1 (artifact)
# so the downward closure of S1 is {S1,J1,R1,U1,A1,P1}, of J1 is that set minus
# S1 and D1, and A1/P1/U1 each refuse when named on their own (kept caller). J2's
# tree is just J2 --call--> R2.
_seed_remove_db() {
    _knit_sqlite3 "
        CREATE TABLE jobs (id TEXT, name TEXT, job TEXT, \"group\" TEXT, state TEXT);
        CREATE TABLE runs (id TEXT, app TEXT);
        CREATE TABLE artifacts (id TEXT, path TEXT, type TEXT);
        CREATE TABLE \"setup:juliaenv\" (id TEXT, name TEXT, directory TEXT);
        CREATE TABLE \"resource:data\" (id TEXT, name TEXT, directory TEXT);
        CREATE TABLE julia (id TEXT);
        CREATE TABLE foo (id TEXT);
        CREATE TABLE mywrap (id TEXT, args TEXT);
        CREATE TABLE render (id TEXT, metrics TEXT, frame TEXT, input_data TEXT);
        CREATE TABLE a_beats_b (id TEXT, __statement__ TEXT, __verdict__ TEXT);
        CREATE TABLE __provenance__ (source_id TEXT, source_name TEXT,
            target_id TEXT, target_name TEXT, edge_type TEXT,
            start_time INTEGER, end_time INTEGER, alias TEXT);
        INSERT INTO jobs VALUES
            ('J1','render','render','batch','completed'),
            ('J2','render','render','batch','completed'),
            ('J3','live','live','solo','running'),
            ('J4','live','live','solo','submitted'),
            ('J5','live','live','solo','prepared'),
            ('J6','pilot','sweep_pilot','solo','killed');
        INSERT INTO runs VALUES ('U1','julia');
        INSERT INTO artifacts VALUES ('P1','frame.png','file');
        INSERT INTO \"setup:juliaenv\" VALUES
            ('S1','env','setups/env'),
            ('S2','env','setups/env');
        INSERT INTO \"resource:data\" VALUES ('D1','mydata','resources/mydata');
        INSERT INTO julia VALUES ('A1');
        INSERT INTO foo VALUES ('F1');
        INSERT INTO mywrap VALUES ('W1','install zlib');
        INSERT INTO render VALUES
            ('R1','/data/metrics.json','frame.png','/in/data'),
            ('R2','','','');
        INSERT INTO a_beats_b VALUES
            ('C1','A beats B','holds'),
            ('C2','A beats B','refuted');
        INSERT INTO __provenance__ VALUES
            ('J1','submit','R1','submit:render','call',1,2,NULL),
            ('J2','submit','R2','submit:render','call',1,2,NULL),
            ('S1','setup:juliaenv','J1','submit:render','used_by',NULL,NULL,NULL),
            ('D1','fetch:data','J1','submit:render','used_by',NULL,NULL,NULL),
            ('R1','submit:render','U1','run','call',3,4,NULL),
            ('U1','run','A1','julia','call',5,6,NULL),
            ('R1','submit:render','P1','artifacts','produced',NULL,NULL,NULL);
    "
    _KNIT_DB_REGISTERED_TABLES[jobs]="submit"
    _KNIT_DB_REGISTERED_TABLES[runs]="run"
    _KNIT_DB_REGISTERED_TABLES[artifacts]="artifacts"
    _KNIT_DB_REGISTERED_TABLES["setup:juliaenv"]="setup:juliaenv"
    _KNIT_DB_REGISTERED_TABLES["resource:data"]="fetch:data"
    _KNIT_DB_REGISTERED_TABLES[julia]="run:julia"
    _KNIT_DB_REGISTERED_TABLES[foo]="foo"
    _KNIT_DB_REGISTERED_TABLES[mywrap]="mywrap"
    _KNIT_DB_REGISTERED_TABLES[render]="submit:render"
    # A claim: its per-claim table is named after the (normalized) claim name, its
    # owner is the "claim:<name>" command, and it is out of the graph (no edges).
    _KNIT_DB_REGISTERED_TABLES[a_beats_b]="claim:a-beats-b"
    printf -v "_KNIT_CMD_claim__1__a_beats_b_type" '%s' claim
    printf -v "_KNIT_CMD_setup__1__juliaenv_type" '%s' setup
    printf -v "_KNIT_CMD_fetch__1__data_type" '%s' resource
    printf -v "_KNIT_CMD_run__1__julia_type" '%s' app
    printf -v "_KNIT_CMD_foo_type" '%s' command
    printf -v "_KNIT_CMD_mywrap_type" '%s' wrapper
    printf -v "_KNIT_CMD_submit__1__render_type" '%s' job
    # File-parameter markers for the render job body (owner of the "render"
    # table): a plain file output "metrics", an artifact output "frame", and an
    # input "input_data". Plain-output detection keeps only "metrics".
    _knit_set_new "_KNIT_CMD_submit__1__render_fileparams"
    _knit_set_add "_KNIT_CMD_submit__1__render_fileparams" metrics frame input_data
    printf -v "_KNIT_CMD_submit__1__render_fileparam_metrics" '%s' "output:file:yes"
    printf -v "_KNIT_CMD_submit__1__render_fileparam_frame" '%s' "output:file:no"
    printf -v "_KNIT_CMD_submit__1__render_fileparam_input_data" '%s' "input:file:yes"
    _knit_set_new "_KNIT_CMD_submit__1__render_artifacts"
    _knit_set_add "_KNIT_CMD_submit__1__render_artifacts" frame
}

# True if the first argument equals any of the remaining arguments.
_in() {
    local needle="$1"; shift
    local x
    for x in "$@"; do [[ "${x}" == "${needle}" ]] && return 0; done
    return 1
}

# Replace the framework-directory root resolvers with fixed roots, so the report
# builder yields predictable, metadata-free paths in the tests.
_stub_roots() {
    _knit_job_root()      { local -n __r=$1; __r=/ROOT/jobs; }
    _knit_setup_root()    { local -n __r=$1; __r=/ROOT/setups; }
    _knit_resource_root() { local -n __r=$1; __r=/ROOT/resources; }
    _knit_artifact_root() { local -n __r=$1; __r=/ROOT/artifacts; }
}

# Seed extra tables that carry the reserved "__exit_status__" column plus a mix of
# failed (non-zero) and succeeded (zero) rows, for the --failed filter tests. New
# tables (a "failenv" setup type and a "bar" command) so the base graph the other
# tests read is untouched.
_seed_failed_fixture() {
    _knit_sqlite3 "
        CREATE TABLE \"setup:failenv\"
            (id TEXT, name TEXT, directory TEXT, __exit_status__ INTEGER);
        INSERT INTO \"setup:failenv\" VALUES
            ('SF1','bad','setups/bad',1),
            ('SF2','ok','setups/ok',0),
            ('SF3','bad2','setups/bad2',2);
        CREATE TABLE bar (id TEXT, __exit_status__ INTEGER);
        INSERT INTO bar VALUES ('C1',0),('C2',5);
    "
    _KNIT_DB_REGISTERED_TABLES["setup:failenv"]="setup:failenv"
    printf -v "_KNIT_CMD_setup__1__failenv_type" '%s' setup
    _KNIT_DB_REGISTERED_TABLES[bar]="bar"
    printf -v "_KNIT_CMD_bar_type" '%s' command
}

# Seed body-table rows carrying "__exit_status__" plus their launcher/submission
# call edges, for the job/run --failed tests. The exit status of a job/run lives in
# a per-body table, so a failed job is a failed body row mapped up to its jobs
# submission, and a failed run is a failed app-body row mapped up to its runs
# launch row. Includes a tolerated case (body exit 0) for each, which must NOT be
# selected. New tables/rows so the base graph is untouched.
_seed_failed_body_fixture() {
    _knit_sqlite3 "
        INSERT INTO jobs VALUES
            ('JF','failjob','failjob','solo','completed'),
            ('JS','failjob','failjob','solo','completed');
        CREATE TABLE failjob (id TEXT, __exit_status__ INTEGER);
        INSERT INTO failjob VALUES ('BF',1),('BS',0);
        INSERT INTO runs VALUES ('UF','failapp'),('US','failapp');
        CREATE TABLE failapp (id TEXT, __exit_status__ INTEGER);
        INSERT INTO failapp VALUES ('AF',3),('AS',0);
        INSERT INTO __provenance__ VALUES
            ('JF','submit','BF','submit:failjob','call',1,2,NULL),
            ('JS','submit','BS','submit:failjob','call',1,2,NULL),
            ('UF','run','AF','failapp','call',3,4,NULL),
            ('US','run','AS','failapp','call',3,4,NULL);
    "
    _KNIT_DB_REGISTERED_TABLES[failjob]="submit:failjob"
    printf -v "_KNIT_CMD_submit__1__failjob_type" '%s' job
    _KNIT_DB_REGISTERED_TABLES[failapp]="run:failapp"
    printf -v "_KNIT_CMD_run__1__failapp_type" '%s' app
}

# Build a real on-disk root tree matching the seeded graph and point the root
# resolvers at it, so the filesystem phase acts on actual directories and entries.
# The setup dir claims S1 through its .setup.id marker; the resource dir claims D1
# through its sibling .mydata.resource.id sidecar; the job dir and the artifact
# entry exist as a directory and a file.
_fs_fixture() {
    local base="${BATS_TEST_TMPDIR}/root"
    mkdir -p "${base}/jobs/J1" "${base}/setups/env" \
             "${base}/resources/mydata" "${base}/artifacts"
    printf 'x\n'        > "${base}/jobs/J1/output.txt"
    printf 'S1\n'       > "${base}/setups/env/.setup.id"
    printf 'juliaenv\n' > "${base}/setups/env/.setup.type"
    printf 'D1\n'       > "${base}/resources/.mydata.resource.id"
    printf 'data\n'     > "${base}/resources/.mydata.resource.type"
    printf 'http://x\n' > "${base}/resources/.mydata.resource.source"
    printf 'PNG\n'      > "${base}/artifacts/frame.png"
    _knit_job_root()      { local -n __r=$1; __r="${BATS_TEST_TMPDIR}/root/jobs"; }
    _knit_setup_root()    { local -n __r=$1; __r="${BATS_TEST_TMPDIR}/root/setups"; }
    _knit_resource_root() { local -n __r=$1; __r="${BATS_TEST_TMPDIR}/root/resources"; }
    _knit_artifact_root() { local -n __r=$1; __r="${BATS_TEST_TMPDIR}/root/artifacts"; }
}

# ---------- command surface: describe ----------

@test "describe lists the remove group and every subcommand" {
    run knit describe --format json --only remove --recursive
    [ "$status" -eq 0 ]
    [[ "${output}" == *'"name": "remove"'* ]]
    local sub
    for sub in setup resource job run command artifact claim; do
        [[ "${output}" == *"\"name\": \"${sub}\""* ]] || {
            echo "missing subcommand: ${sub}"; false
        }
    done
}

# ---------- command surface: --help renders ----------

@test "remove <subcommand> --help renders for every subcommand" {
    local sub
    for sub in setup resource job run command artifact claim; do
        run _knit_invoke_command "remove" "${sub}" "--help"
        [ "$status" -eq 0 ]
        [[ "${output}" == *"Usage:"* ]]
        [[ "${output}" == *"--id"* ]]
        [[ "${output}" == *"--yes"* ]]
        [[ "${output}" == *"--dry-run"* ]]
        [[ "${output}" == *"--keep-artifacts"* ]]
        [[ "${output}" == *"--keep-files"* ]]
        [[ "${output}" == *"--from-root"* ]]
    done
}

@test "remove setup --help shows the id/name/type selectors" {
    run _knit_invoke_command "remove" "setup" "--help"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"--id"* ]]
    [[ "${output}" == *"--name"* ]]
    [[ "${output}" == *"--type"* ]]
}

@test "remove job --help shows the group selector" {
    run _knit_invoke_command "remove" "job" "--help"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"--group"* ]]
}

@test "remove artifact --help shows --path instead of --name" {
    run _knit_invoke_command "remove" "artifact" "--help"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"--path"* ]]
    [[ "${output}" != *"--name"* ]]
}

# ---------- exactly-one-selector: mutual exclusion via --when ----------

@test "two selectors are fatal (--id and --name)" {
    run _knit_invoke_command "remove" "setup" "--id" "A" "--name" "B"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"must not be provided"* ]]
}

@test "two selectors are fatal (--name and --type)" {
    run _knit_invoke_command "remove" "resource" "--name" "A" "--type" "B"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"must not be provided"* ]]
}

@test "two selectors are fatal on remove job (--group and --id)" {
    run _knit_invoke_command "remove" "job" "--group" "g" "--id" "A"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"must not be provided"* ]]
}

@test "two selectors are fatal on remove artifact (--path and --id)" {
    run _knit_invoke_command "remove" "artifact" "--path" "p" "--id" "A"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"must not be provided"* ]]
}

# ---------- exactly-one-selector: presence via the body check ----------

@test "no selector and no --failed is fatal (body check)" {
    run _knit_invoke_command "remove" "setup"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"name a selector"* ]]
    [[ "${output}" == *"--failed"* ]]
}

@test "no selector is fatal on remove artifact (no --failed offered)" {
    run _knit_invoke_command "remove" "artifact"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"exactly one selector is required"* ]]
    [[ "${output}" != *"--failed"* ]]
}

# ---------- the body wires resolution, closure, and refusal ----------

@test "remove setup --id prints the whole downward erase set (example 1)" {
    _stub_roots
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--dry-run"
    [ "$status" -eq 0 ]
    local id
    for id in S1 J1 R1 U1 A1 P1; do
        [[ "${output}" == *"${id}"* ]] || { echo "missing ${id}"; false; }
    done
}

@test "remove job --id keeps the setup and resource it used (example 2)" {
    _stub_roots
    run _knit_invoke_command "remove" "job" "--id" "J1" "--dry-run"
    [ "$status" -eq 0 ]
    local id
    for id in J1 R1 U1 A1 P1; do
        [[ "${output}" == *"${id}"* ]] || { echo "missing ${id}"; false; }
    done
    # The setup S1 and resource D1 it used (used_by targets) are NOT erased: neither
    # appears as an erased data row. Their instance-name labels are absent -- only a
    # used_by edge into J1 mentions them.
    [[ "${output}" != *"juliaenv (env)"* ]]
    [[ "${output}" != *"(mydata)"* ]]
}

@test "remove job --group prints the erase set of every job in the group" {
    _stub_roots
    run _knit_invoke_command "remove" "job" "--group" "batch" "--dry-run"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"J1"* ]]
    [[ "${output}" == *"J2"* ]]
    [[ "${output}" == *"R2"* ]]
}

@test "remove run --id of a run whose enclosing job is kept is refused" {
    run _knit_invoke_command "remove" "run" "--id" "U1"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"is called by"* ]]
    [[ "${output}" == *"--from-root"* ]]
}

@test "remove run --id accepts an app id (a run is one unit) and is refused with the run hint" {
    # A1 is the app row of run U1: "remove run" owns it, so the app id is a valid
    # target (not a wrong-kind error). The run's caller U1 is kept, so the erase is
    # refused with a hint that names remove run (never the dropped remove app).
    run _knit_invoke_command "remove" "run" "--id" "A1"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"is called by"* ]]
    [[ "${output}" == *"remove run --id U1"* ]]
    [[ "${output}" != *"remove app"* ]]
}

@test "remove artifact --path on its own is refused (producer kept)" {
    run _knit_invoke_command "remove" "artifact" "--path" "frame.png"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"was produced by"* ]]
    [[ "${output}" == *"--from-root"* ]]
}

@test "remove setup --id unknown is fatal through the body" {
    run _knit_invoke_command "remove" "setup" "--id" "NOPE"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"no row with id"* ]]
}

# ---------- the body wires the --from-root whole-lineage closure ----------

@test "remove artifact --path --from-root erases the whole lineage (example 4)" {
    _stub_roots
    run _knit_invoke_command "remove" "artifact" "--path" "frame.png" "--from-root" "--dry-run"
    [ "$status" -eq 0 ]
    # The whole call/produced tree the artifact belongs to.
    local id
    for id in P1 R1 U1 A1 J1; do
        [[ "${output}" == *"${id}"* ]] || { echo "missing ${id}"; false; }
    done
    # The setup and resource used_by the tree are left out (used_by not followed):
    # neither appears as an erased data row.
    [[ "${output}" != *"juliaenv (env)"* ]]
    [[ "${output}" != *"(mydata)"* ]]
}

@test "remove run --id of an app id --from-root erases the whole lineage" {
    _stub_roots
    run _knit_invoke_command "remove" "run" "--id" "A1" "--from-root" "--dry-run"
    [ "$status" -eq 0 ]
    # No refusal; the whole call/produced lineage is pulled in instead.
    [[ "${output}" != *"is called by"* ]]
    local id
    for id in A1 U1 R1 J1 P1; do
        [[ "${output}" == *"${id}"* ]] || { echo "missing ${id}"; false; }
    done
    [[ "${output}" != *"juliaenv (env)"* ]]
}

# ---------- resolve --id (existence + kind check) ----------

@test "resolve setup --id returns the id" {
    local -a ids=()
    _knit_remove_resolve_selection ids setup --id S1
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "S1" ]
}

@test "resolve --id of the wrong kind is fatal with a hint" {
    run _knit_remove_resolve_selection ids setup --id J1
    [ "$status" -ne 0 ]
    [[ "${output}" == *"is a job, not a setup"* ]]
    [[ "${output}" == *"remove job --id J1"* ]]
}

@test "resolve command --id of a job is fatal (wrong kind)" {
    run _knit_remove_resolve_selection ids command --id J1
    [ "$status" -ne 0 ]
    [[ "${output}" == *"is a job, not a command"* ]]
}

@test "resolve --id that does not exist is fatal" {
    run _knit_remove_resolve_selection ids setup --id GHOST
    [ "$status" -ne 0 ]
    [[ "${output}" == *"no row with id"* ]]
}

@test "resolve job/run/artifact/command --id each resolves in its framework or own table" {
    local -a ids=()
    _knit_remove_resolve_selection ids job --id J1
    [ "${ids[0]}" = "J1" ]
    _knit_remove_resolve_selection ids run --id U1
    [ "${ids[0]}" = "U1" ]
    _knit_remove_resolve_selection ids artifact --id P1
    [ "${ids[0]}" = "P1" ]
    _knit_remove_resolve_selection ids command --id F1
    [ "${ids[0]}" = "F1" ]
}

@test "resolve run --id accepts an app id (a run is one unit)" {
    local -a ids=()
    _knit_remove_resolve_selection ids run --id A1
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "A1" ]
}

@test "resolve --id of an app id under the wrong kind hints at remove run" {
    run _knit_remove_resolve_selection ids command --id A1
    [ "$status" -ne 0 ]
    [[ "${output}" == *"is a app, not a command"* ]]
    [[ "${output}" == *"remove run --id A1"* ]]
    [[ "${output}" != *"remove app"* ]]
}

# ---------- resolve --name ----------

@test "resolve setup --name scans the kind tables and returns all matches" {
    local -a ids=()
    _knit_remove_resolve_selection ids setup --name env
    [ "${#ids[@]}" -eq 2 ]
    _in S1 "${ids[@]}"
    _in S2 "${ids[@]}"
}

@test "resolve resource --name resolves from the name column" {
    local -a ids=()
    _knit_remove_resolve_selection ids resource --name mydata
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "D1" ]
}

@test "resolve job --name matches the jobs.name alias (may be several)" {
    local -a ids=()
    _knit_remove_resolve_selection ids job --name render
    [ "${#ids[@]}" -eq 2 ]
    _in J1 "${ids[@]}"
    _in J2 "${ids[@]}"
}

@test "resolve --name with no match is fatal" {
    run _knit_remove_resolve_selection ids setup --name nosuch
    [ "$status" -ne 0 ]
    [[ "${output}" == *"no setup named"* ]]
}

# ---------- resolve --type ----------

@test "resolve setup --type returns every build of the type" {
    local -a ids=()
    _knit_remove_resolve_selection ids setup --type juliaenv
    [ "${#ids[@]}" -eq 2 ]
    _in S1 "${ids[@]}"
    _in S2 "${ids[@]}"
}

@test "resolve resource --type returns the type's rows" {
    local -a ids=()
    _knit_remove_resolve_selection ids resource --type data
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "D1" ]
}

@test "resolve job --type returns the submissions of the type from the jobs table" {
    local -a ids=()
    _knit_remove_resolve_selection ids job --type render
    [ "${#ids[@]}" -eq 2 ]
    _in J1 "${ids[@]}"
    _in J2 "${ids[@]}"
}

@test "resolve job --type reaches a bodyless submission and normalizes hyphens" {
    # J6 has no body row and no "call" edge (it died before recording one); its
    # type is stored as the normalized "sweep_pilot". The resolver must still find
    # it from the jobs table, and "--type sweep-pilot" must normalize to match.
    local -a ids=()
    _knit_remove_resolve_selection ids job --type sweep-pilot
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "J6" ]
}

@test "resolve run --type matches the launched app column" {
    local -a ids=()
    _knit_remove_resolve_selection ids run --type julia
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "U1" ]
}

@test "resolve command --type selects a plain command table" {
    local -a ids=()
    _knit_remove_resolve_selection ids command --type foo
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "F1" ]
}

@test "resolve command --type covers a wrapper table" {
    local -a ids=()
    _knit_remove_resolve_selection ids command --type mywrap
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "W1" ]
}

@test "resolve command --type of an unregistered name is fatal" {
    run _knit_remove_resolve_selection ids command --type ghostapp
    [ "$status" -ne 0 ]
    [[ "${output}" == *"no command of type"* ]]
}

@test "resolve --type with no match is fatal" {
    run _knit_remove_resolve_selection ids setup --type nosuch
    [ "$status" -ne 0 ]
    [[ "${output}" == *"no setup of type"* ]]
}

@test "resolve job --type with no submissions is fatal" {
    run _knit_remove_resolve_selection ids job --type ghosttype
    [ "$status" -ne 0 ]
    [[ "${output}" == *"no job of type"* ]]
}

# ---------- resolve --path / --group ----------

@test "resolve artifact --path resolves the unique path" {
    local -a ids=()
    _knit_remove_resolve_selection ids artifact --path frame.png
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "P1" ]
}

@test "resolve artifact --path with no match is fatal" {
    run _knit_remove_resolve_selection ids artifact --path nope.png
    [ "$status" -ne 0 ]
    [[ "${output}" == *"no artifact at path"* ]]
}

@test "resolve job --group returns every job in the group" {
    local -a ids=()
    _knit_remove_resolve_selection ids job --group batch
    [ "${#ids[@]}" -eq 2 ]
    _in J1 "${ids[@]}"
    _in J2 "${ids[@]}"
}

@test "resolve job --group with no match is fatal" {
    run _knit_remove_resolve_selection ids job --group nogroup
    [ "$status" -ne 0 ]
    [[ "${output}" == *"no job in group"* ]]
}

# ---------- the shared helpers in isolation ----------

@test "_knit_remove_require_one_selector accepts exactly one selector" {
    run _knit_remove_require_one_selector id name type -- --id "A"
    [ "$status" -eq 0 ]
}

@test "_knit_remove_require_one_selector refuses zero selectors" {
    run _knit_remove_require_one_selector id name type --
    [ "$status" -ne 0 ]
    [[ "${output}" == *"exactly one selector is required"* ]]
}

@test "_knit_remove_table_kind maps framework and owned tables" {
    local k
    _knit_remove_table_kind k jobs;               [ "${k}" = "job" ]
    _knit_remove_table_kind k runs;               [ "${k}" = "run" ]
    _knit_remove_table_kind k artifacts;          [ "${k}" = "artifact" ]
    _knit_remove_table_kind k "setup:juliaenv";   [ "${k}" = "setup" ]
    _knit_remove_table_kind k "resource:data";    [ "${k}" = "resource" ]
    _knit_remove_table_kind k julia;              [ "${k}" = "app" ]
    _knit_remove_table_kind k foo;                [ "${k}" = "command" ]
    _knit_remove_table_kind k mywrap;              [ "${k}" = "command" ]
    _knit_remove_table_kind k unregistered;       [ -z "${k}" ]
}

@test "_knit_remove_tables_of_kind returns the framework and registered tables" {
    local -a t=()
    _knit_remove_tables_of_kind t job;      [ "${t[0]}" = "jobs" ]
    _knit_remove_tables_of_kind t run;      [ "${t[0]}" = "runs" ]
    _knit_remove_tables_of_kind t artifact; [ "${t[0]}" = "artifacts" ]
    _knit_remove_tables_of_kind t setup
    [ "${#t[@]}" -eq 1 ]
    [ "${t[0]}" = "setup:juliaenv" ]
}

@test "_knit_remove_id_table locates an id and reports empty when absent" {
    local tbl
    _knit_remove_id_table tbl S1;    [ "${tbl}" = "setup:juliaenv" ]
    _knit_remove_id_table tbl J1;    [ "${tbl}" = "jobs" ]
    _knit_remove_id_table tbl GHOST; [ -z "${tbl}" ]
}

# ---------- downward closure ----------

@test "_knit_remove_closure_downward from a setup pulls in its whole tree" {
    local -a set=()
    _knit_remove_closure_downward set S1
    [ "${#set[@]}" -eq 6 ]
    local id
    for id in S1 J1 R1 U1 A1 P1; do
        _in "${id}" "${set[@]}" || { echo "missing ${id}"; false; }
    done
}

@test "_knit_remove_closure_downward from a job stops at the used_by boundary" {
    local -a set=()
    _knit_remove_closure_downward set J1
    # The job's downstream tree, but not the setup/resource that used it.
    local id
    for id in J1 R1 U1 A1 P1; do
        _in "${id}" "${set[@]}" || { echo "missing ${id}"; false; }
    done
    if _in S1 "${set[@]}"; then echo "S1 leaked upward"; false; fi
    if _in D1 "${set[@]}"; then echo "D1 leaked upward"; false; fi
}

@test "_knit_remove_closure_downward of a leaf is just the leaf" {
    local -a set=()
    _knit_remove_closure_downward set A1
    [ "${#set[@]}" -eq 1 ]
    [ "${set[0]}" = "A1" ]
}

@test "_knit_remove_closure_downward visits each id once" {
    # Two seeds in the same tree must not duplicate the shared descendants.
    local -a set=()
    _knit_remove_closure_downward set R1 U1
    local -A seen=()
    local id
    for id in "${set[@]}"; do
        [[ -v seen["${id}"] ]] && { echo "duplicate ${id}"; false; }
        seen["${id}"]=1
    done
    for id in R1 U1 A1 P1; do
        _in "${id}" "${set[@]}" || { echo "missing ${id}"; false; }
    done
}

# ---------- whole-lineage closure (--from-root) ----------

@test "_knit_remove_closure_from_root from an artifact climbs to the whole tree" {
    local -a set=()
    _knit_remove_closure_from_root set P1
    # The connected component over call/produced: producer, its caller, and every
    # sibling the caller reached, but not the used_by providers.
    local id
    for id in P1 R1 U1 A1 J1; do
        _in "${id}" "${set[@]}" || { echo "missing ${id}"; false; }
    done
    if _in S1 "${set[@]}"; then echo "S1 leaked via used_by"; false; fi
    if _in D1 "${set[@]}"; then echo "D1 leaked via used_by"; false; fi
}

@test "_knit_remove_closure_from_root from a callee names the same tree" {
    # Naming any row in the tree selects the whole tree, not just downstream.
    local -a set=()
    _knit_remove_closure_from_root set A1
    local id
    for id in A1 U1 R1 J1 P1; do
        _in "${id}" "${set[@]}" || { echo "missing ${id}"; false; }
    done
}

@test "_knit_remove_closure_from_root leaves a used_by provider out" {
    # Seeding on the job itself: its lineage tree, never the setup/resource above.
    local -a set=()
    _knit_remove_closure_from_root set J1
    if _in S1 "${set[@]}"; then echo "S1 leaked via used_by"; false; fi
    if _in D1 "${set[@]}"; then echo "D1 leaked via used_by"; false; fi
    # J2's separate tree is not reached either.
    if _in J2 "${set[@]}"; then echo "J2 is a different tree"; false; fi
    if _in R2 "${set[@]}"; then echo "R2 is a different tree"; false; fi
}

@test "_knit_remove_closure_from_root visits each id once" {
    local -a set=()
    _knit_remove_closure_from_root set R1 U1
    local -A seen=()
    local id
    for id in "${set[@]}"; do
        [[ -v seen["${id}"] ]] && { echo "duplicate ${id}"; false; }
        seen["${id}"]=1
    done
    for id in P1 R1 U1 A1 J1; do
        _in "${id}" "${set[@]}" || { echo "missing ${id}"; false; }
    done
}

# ---------- refusal check ----------

@test "_knit_remove_check_refusal refuses a callee whose caller is kept" {
    local -a selected=(A1) erase=(A1)
    run _knit_remove_check_refusal selected erase
    [ "$status" -ne 0 ]
    [[ "${output}" == *"is called by"* ]]
    [[ "${output}" == *"U1"* ]]
}

@test "_knit_remove_check_refusal allows a callee whose caller is in the set" {
    local -a selected=(A1) erase=(A1 U1)
    _knit_remove_check_refusal selected erase
}

@test "_knit_remove_check_refusal ignores incoming used_by edges" {
    # J1 is the target only of used_by edges (from S1 and D1), never call/produced,
    # so selecting it never refuses even though S1/D1 are not in the erase set.
    local -a selected=(J1) erase=(J1)
    _knit_remove_check_refusal selected erase
}

@test "_knit_remove_check_refusal refuses a bare artifact via the produced edge" {
    local -a selected=(P1) erase=(P1)
    run _knit_remove_check_refusal selected erase
    [ "$status" -ne 0 ]
    [[ "${output}" == *"was produced by"* ]]
    [[ "${output}" == *"--from-root"* ]]
}

@test "_knit_remove_check_refusal walks through a dispatcher frame to the root (no refusal)" {
    # The real shape the seed omits: a table-less "setup" dispatcher records a call
    # edge into the setup body, and above it sits the root. Erasing the setup must
    # not refuse -- the dispatcher is not a kept persistent caller.
    _knit_sqlite3 "INSERT INTO __provenance__ VALUES
        ('SD','setup','S1','setup:juliaenv','call',1,2,NULL),
        ('','','SD','setup','call',1,2,NULL);"
    local -a selected=(S1) erase=(S1)
    _knit_remove_check_refusal selected erase
}

@test "_knit_remove_check_refusal walks through a table-less helper too (no refusal)" {
    # A user's non-table helper that builds a setup is walked through like a
    # dispatcher, so the setup it created can be erased independently.
    _knit_sqlite3 "INSERT INTO __provenance__ VALUES
        ('SD','setup','S1','setup:juliaenv','call',1,2,NULL),
        ('HS','helper','SD','setup','call',1,2,NULL),
        ('','','HS','helper','call',1,2,NULL);"
    local -a selected=(S1) erase=(S1)
    _knit_remove_check_refusal selected erase
}

@test "_knit_remove_check_refusal climbs past a dispatcher to a kept table-backed caller (refuse)" {
    # A table-backed command that built the setup by calling "knit setup" opted into
    # provenance, so erasing just the setup would leave it dangling: refuse and name
    # the command, not the dispatcher between them.
    _knit_sqlite3 "
        CREATE TABLE make_env (id TEXT);
        INSERT INTO make_env VALUES ('CS');
        INSERT INTO __provenance__ VALUES
            ('SD','setup','S1','setup:juliaenv','call',1,2,NULL),
            ('CS','make_env','SD','setup','call',1,2,NULL);"
    _KNIT_DB_REGISTERED_TABLES[make_env]="make_env"
    local -a selected=(S1) erase=(S1)
    run _knit_remove_check_refusal selected erase
    [ "$status" -ne 0 ]
    [[ "${output}" == *"is called by"* ]]
    [[ "${output}" == *"make_env"* ]]
    [[ "${output}" == *"remove command --id CS"* ]]
}

# ---------- id -> (table, kind) mapping and artifact metadata ----------

@test "_knit_remove_map_ids resolves the table and kind of every kind" {
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type \
        S1 D1 J1 U1 A1 F1 W1 P1
    [ "${id_table[S1]}" = "setup:juliaenv" ]; [ "${id_kind[S1]}" = "setup" ]
    [ "${id_table[D1]}" = "resource:data" ];  [ "${id_kind[D1]}" = "resource" ]
    [ "${id_table[J1]}" = "jobs" ];           [ "${id_kind[J1]}" = "job" ]
    [ "${id_table[U1]}" = "runs" ];           [ "${id_kind[U1]}" = "run" ]
    [ "${id_table[A1]}" = "julia" ];          [ "${id_kind[A1]}" = "app" ]
    [ "${id_table[F1]}" = "foo" ];            [ "${id_kind[F1]}" = "command" ]
    [ "${id_table[W1]}" = "mywrap" ];          [ "${id_kind[W1]}" = "command" ]
    [ "${id_table[P1]}" = "artifacts" ];      [ "${id_kind[P1]}" = "artifact" ]
}

@test "_knit_remove_map_ids reads path and type for artifact ids only" {
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type P1 A1
    [ "${art_path[P1]}" = "frame.png" ]
    [ "${art_type[P1]}" = "file" ]
    # A non-artifact id records no path/type entry.
    [ ! -v "art_path[A1]" ]
    [ ! -v "art_type[A1]" ]
}

@test "_knit_remove_map_ids skips an id with no known table" {
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type A1 GHOST
    [ "${id_table[A1]}" = "julia" ]
    [ ! -v "id_table[GHOST]" ]
    [ ! -v "id_kind[GHOST]" ]
}

# ---------- plain (non-artifact) file/directory outputs ----------

@test "_knit_remove_plain_outputs lists a plain output but excludes artifacts and inputs" {
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type R1
    local -A outs=()
    _knit_remove_plain_outputs outs id_table R1
    # The plain file output "metrics" is listed, attributed to its owning command.
    [ "${outs[/data/metrics.json]}" = "submit:render" ]
    # The artifact output ("frame.png") and the input ("/in/data") are not.
    [ ! -v "outs[frame.png]" ]
    [ ! -v "outs[/in/data]" ]
}

@test "_knit_remove_plain_outputs skips framework-table and unclassifiable rows" {
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type J1 U1 P1 F1
    local -A outs=()
    _knit_remove_plain_outputs outs id_table J1 U1 P1 F1
    # jobs/runs/artifacts framework rows and a command with no file params
    # (foo) contribute nothing.
    [ "${#outs[@]}" -eq 0 ]
}

@test "_knit_remove_plain_outputs skips a row whose table is unknown" {
    local -A id_table=([R1]=render)
    local -A outs=()
    # GHOST has no id_table entry, so it is skipped without error.
    _knit_remove_plain_outputs outs id_table R1 GHOST
    [ "${outs[/data/metrics.json]}" = "submit:render" ]
    [ "${#outs[@]}" -eq 1 ]
}

# ---------- non-terminal job refusal ----------

@test "_knit_remove_check_terminal_jobs accepts completed and killed jobs" {
    local -A id_table=([J1]=jobs)
    run _knit_remove_check_terminal_jobs id_table J1
    [ "$status" -eq 0 ]
    # A killed job is terminal too.
    _knit_sqlite3 "UPDATE jobs SET state='killed' WHERE id='J1';"
    run _knit_remove_check_terminal_jobs id_table J1
    [ "$status" -eq 0 ]
}

@test "_knit_remove_check_terminal_jobs refuses a running/submitted/prepared job" {
    local -A id_table=([J3]=jobs [J4]=jobs [J5]=jobs)
    local j
    for j in J3 J4 J5; do
        run _knit_remove_check_terminal_jobs id_table "${j}"
        [ "$status" -ne 0 ] || { echo "state of ${j} should refuse"; false; }
        [[ "${output}" == *"cannot erase job ${j}"* ]]
        [[ "${output}" == *"job cancel --id ${j}"* ]]
    done
}

@test "_knit_remove_check_terminal_jobs ignores non-job ids in the set" {
    # A map that carries only non-job rows never queries a state; nothing refuses.
    local -A id_table=([S1]="setup:juliaenv" [A1]=julia [P1]=artifacts)
    run _knit_remove_check_terminal_jobs id_table S1 A1 P1
    [ "$status" -eq 0 ]
}

@test "_knit_remove_check_terminal_jobs refuses when a cascade pulls in a live job" {
    # As if a setup's downward closure reached a running job it was used by: the
    # erase set mixes the setup with the non-terminal job, and the whole
    # operation is refused on the job's account.
    local -A id_table=([S1]="setup:juliaenv" [J3]=jobs)
    run _knit_remove_check_terminal_jobs id_table S1 J3
    [ "$status" -ne 0 ]
    [[ "${output}" == *"cannot erase job J3"* ]]
    [[ "${output}" == *"job cancel --id J3"* ]]
}

@test "remove job --id of a non-terminal job is refused through the body" {
    run _knit_invoke_command "remove" "job" "--id" "J3"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"cannot erase job J3"* ]]
    [[ "${output}" == *"job cancel --id J3"* ]]
}

@test "remove job --id of a completed job with no tty and no --yes declines" {
    # Under bats stdin is not a terminal, so the neither-flag path refuses rather
    # than block on a prompt; nothing is deleted.
    run _knit_invoke_command "remove" "job" "--id" "J2"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"non-interactive stdin"* ]]
    [[ "${output}" == *"--yes"* ]]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM jobs WHERE id='J2';")" = "1" ]
}

# ---------- report building ----------

@test "_knit_remove_build_report renders rows, edges, removed dirs, and left-on-disk" {
    _stub_roots
    local -a erase=()
    _knit_remove_closure_downward erase S1
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type "${erase[@]}"
    local -A plain_out=()
    _knit_remove_plain_outputs plain_out id_table "${erase[@]}"
    local -a rows=() edges=() removed=() left=()
    _knit_remove_build_report rows edges removed left \
        id_table id_kind art_path plain_out none "${erase[@]}"

    # Data rows: setup shows "type (name)", the job shows its state, the body row
    # is marked as such, and the artifact shows its path.
    local rowtext; rowtext="$(printf '%s\n' "${rows[@]}")"
    [[ "${rowtext}" == *"setup"* ]]
    [[ "${rowtext}" == *"juliaenv (env)"* ]]
    [[ "${rowtext}" == *"state: completed"* ]]
    [[ "${rowtext}" == *"body row"* ]]
    [[ "${rowtext}" == *"artifact"* && "${rowtext}" == *"frame.png"* && "${rowtext}" == *"P1"* ]]

    # Every edge type touching the set appears.
    local edgetext; edgetext="$(printf '%s\n' "${edges[@]}")"
    [[ "${edgetext}" == *"used_by"* ]]
    [[ "${edgetext}" == *"call"* ]]
    [[ "${edgetext}" == *"produced"* ]]

    # Exactly the job dir, the setup dir, and the artifact entry are removed.
    [ "${#removed[@]}" -eq 3 ]
    _in "/ROOT/jobs/J1" "${removed[@]}"
    _in "/ROOT/setups/env" "${removed[@]}"
    _in "/ROOT/artifacts/frame.png" "${removed[@]}"

    # The plain output is left on disk, attributed to its owning command.
    local lefttext; lefttext="$(printf '%s\n' "${left[@]}")"
    [[ "${lefttext}" == *"/data/metrics.json"* ]]
    [[ "${lefttext}" == *"output of submit:render"* ]]
}

@test "_knit_remove_build_report labels a root-invocation edge as <root>" {
    _stub_roots
    # A root invocation has no source node (both source_name and source_id are
    # empty); seed such a call edge into the erase set (target J1).
    _knit_sqlite3 "INSERT INTO __provenance__ VALUES
        ('','','J1','submit:render','call',1,2,NULL);"
    local -a erase=()
    _knit_remove_closure_downward erase S1
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type "${erase[@]}"
    local -A plain_out=()
    _knit_remove_plain_outputs plain_out id_table "${erase[@]}"
    local -a rows=() edges=() removed=() left=()
    _knit_remove_build_report rows edges removed left \
        id_table id_kind art_path plain_out none "${erase[@]}"

    # The root edge reads "<root> --call--> submit:render J1", and no edge line
    # starts with the arrow (i.e. a blank left side).
    local edgetext; edgetext="$(printf '%s\n' "${edges[@]}")"
    [[ "${edgetext}" == *"<root> --call--> submit:render J1"* ]]
    local e
    for e in "${edges[@]}"; do
        [[ "${e}" != --* ]]
    done
}

@test "_knit_remove_build_report --keep-artifacts moves the artifact into left-on-disk" {
    _stub_roots
    local -a erase=()
    _knit_remove_closure_downward erase S1
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type "${erase[@]}"
    local -A plain_out=()
    _knit_remove_plain_outputs plain_out id_table "${erase[@]}"
    local -a rows=() edges=() removed=() left=()
    _knit_remove_build_report rows edges removed left \
        id_table id_kind art_path plain_out artifacts "${erase[@]}"

    # The artifact entry is no longer in the removed list...
    if _in "/ROOT/artifacts/frame.png" "${removed[@]}"; then
        echo "artifact must be kept under --keep-artifacts"; false
    fi
    # ...but the job and setup dirs still are.
    _in "/ROOT/jobs/J1" "${removed[@]}"
    _in "/ROOT/setups/env" "${removed[@]}"

    # It is listed as left on disk, alongside the plain output.
    local lefttext; lefttext="$(printf '%s\n' "${left[@]}")"
    [[ "${lefttext}" == *"/ROOT/artifacts/frame.png"* ]]
    [[ "${lefttext}" == *"artifact, --keep-artifacts"* ]]
    [[ "${lefttext}" == *"/data/metrics.json"* ]]
}

@test "_knit_remove_build_report --keep-files removes nothing and lists the whole tree" {
    _stub_roots
    local -a erase=()
    _knit_remove_closure_downward erase S1
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type "${erase[@]}"
    local -A plain_out=()
    _knit_remove_plain_outputs plain_out id_table "${erase[@]}"
    local -a rows=() edges=() removed=() left=()
    _knit_remove_build_report rows edges removed left \
        id_table id_kind art_path plain_out files "${erase[@]}"

    # Nothing is removed: the "removed" list is empty under --keep-files.
    [ "${#removed[@]}" -eq 0 ]

    # Every directory, the artifact, and the plain output are listed as left on
    # disk, each tagged by kind.
    local lefttext; lefttext="$(printf '%s\n' "${left[@]}")"
    [[ "${lefttext}" == *"/ROOT/jobs/J1"* && "${lefttext}" == *"job directory, --keep-files"* ]]
    [[ "${lefttext}" == *"/ROOT/setups/env"* && "${lefttext}" == *"setup directory, --keep-files"* ]]
    [[ "${lefttext}" == *"/ROOT/artifacts/frame.png"* && "${lefttext}" == *"artifact, --keep-files"* ]]
    [[ "${lefttext}" == *"/data/metrics.json"* && "${lefttext}" == *"output of submit:render"* ]]
}

@test "_knit_remove_build_report drops a plain output inside a removed directory" {
    _stub_roots
    local -a erase=()
    _knit_remove_closure_downward erase S1
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type "${erase[@]}"
    # A plain output written under the job directory this removal deletes, plus one
    # outside every removed directory (the render/fractal.png case).
    local -A plain_out=(
        [/ROOT/jobs/J1/fractal.png]="submit:render"
        [/data/metrics.json]="submit:render"
    )
    local -a rows=() edges=() removed=() left=()
    _knit_remove_build_report rows edges removed left \
        id_table id_kind art_path plain_out none "${erase[@]}"

    # The job dir is in the removed set...
    _in "/ROOT/jobs/J1" "${removed[@]}"
    local lefttext; lefttext="$(printf '%s\n' "${left[@]}")"
    # ...so the output inside it is not also listed under "Left on disk"...
    [[ "${lefttext}" != *"/ROOT/jobs/J1/fractal.png"* ]]
    # ...while the output outside every removed directory still is.
    [[ "${lefttext}" == *"/data/metrics.json"* ]]
}

@test "_knit_remove_build_report keeps a sibling sharing a removed dir name prefix" {
    _stub_roots
    local -a erase=()
    _knit_remove_closure_downward erase S1
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type "${erase[@]}"
    # "/ROOT/jobs/J1-extra" is a sibling of the removed "/ROOT/jobs/J1", not inside
    # it; the trailing-slash containment test must not suppress it.
    local -A plain_out=([/ROOT/jobs/J1-extra/out.txt]="submit:render")
    local -a rows=() edges=() removed=() left=()
    _knit_remove_build_report rows edges removed left \
        id_table id_kind art_path plain_out none "${erase[@]}"

    _in "/ROOT/jobs/J1" "${removed[@]}"
    local lefttext; lefttext="$(printf '%s\n' "${left[@]}")"
    [[ "${lefttext}" == *"/ROOT/jobs/J1-extra/out.txt"* ]]
}

@test "_knit_remove_print_report lays out the sections with the header tense" {
    local -a rows=("setup    juliaenv (env)  S1") \
             edges=("setup:juliaenv S1 --used_by--> submit:render J1") \
             removed=("/x/jobs/J1") \
             left=("/data/metrics.json   (output of render)")
    run _knit_remove_print_report "The following will be permanently erased:" \
        rows edges removed left
    [ "$status" -eq 0 ]
    [[ "${output}" == *"The following will be permanently erased:"* ]]
    [[ "${output}" == *"Data rows (1):"* ]]
    [[ "${output}" == *"Provenance edges (1):"* ]]
    [[ "${output}" == *"Directories and artifacts removed (1):"* ]]
    [[ "${output}" == *"Left on disk (1):"* ]]
    [[ "${output}" == *"/x/jobs/J1"* ]]
}

@test "_knit_remove_print_report omits empty sections but always shows data rows" {
    local -a rows=("command  foo  F1") edges=() removed=() left=()
    run _knit_remove_print_report "Erased:" rows edges removed left
    [ "$status" -eq 0 ]
    [[ "${output}" == *"Erased:"* ]]
    [[ "${output}" == *"Data rows (1):"* ]]
    [[ "${output}" != *"Provenance edges"* ]]
    [[ "${output}" != *"Directories and artifacts removed"* ]]
    [[ "${output}" != *"Left on disk"* ]]
}

# ---------- --dry-run through the body ----------

@test "remove setup --id --dry-run prints the report and stops (example 1)" {
    _stub_roots
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--dry-run"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"The following will be permanently erased:"* ]]
    [[ "${output}" == *"Data rows"* ]]
    local id
    for id in S1 J1 R1 U1 A1 P1; do
        [[ "${output}" == *"${id}"* ]] || { echo "missing ${id}"; false; }
    done
    [[ "${output}" == *"/ROOT/jobs/J1"* ]]
    [[ "${output}" == *"/ROOT/setups/env"* ]]
    [[ "${output}" == *"/ROOT/artifacts/frame.png"* ]]
    [[ "${output}" == *"/data/metrics.json"* ]]
    [[ "${output}" == *"output of submit:render"* ]]
}

@test "remove --dry-run changes neither the database rows nor the edges" {
    _stub_roots
    local jobs_before prov_before
    jobs_before="$(_knit_sqlite3 "SELECT count(*) FROM jobs;")"
    prov_before="$(_knit_sqlite3 "SELECT count(*) FROM __provenance__;")"
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--dry-run"
    [ "$status" -eq 0 ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM jobs;")" = "${jobs_before}" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM __provenance__;")" = "${prov_before}" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S1';")" = "1" ]
}

@test "remove setup --id --dry-run --keep-artifacts lists the artifact under Left on disk" {
    _stub_roots
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--dry-run" "--keep-artifacts"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"Left on disk"* ]]
    [[ "${output}" == *"artifact, --keep-artifacts"* ]]
    [[ "${output}" == *"/ROOT/artifacts/frame.png"* ]]
    # The directories are still removed under --keep-artifacts.
    [[ "${output}" == *"Directories and artifacts removed"* ]]
    [[ "${output}" == *"/ROOT/jobs/J1"* ]]
}

@test "remove setup --id --dry-run --keep-files lists the whole tree and removes nothing" {
    _stub_roots
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--dry-run" "--keep-files"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"Left on disk"* ]]
    # The job/setup directories AND the artifact are all left on disk...
    [[ "${output}" == *"/ROOT/jobs/J1"* && "${output}" == *"job directory, --keep-files"* ]]
    [[ "${output}" == *"/ROOT/setups/env"* && "${output}" == *"setup directory, --keep-files"* ]]
    [[ "${output}" == *"/ROOT/artifacts/frame.png"* && "${output}" == *"artifact, --keep-files"* ]]
    # ...and nothing is reported as removed.
    [[ "${output}" != *"Directories and artifacts removed"* ]]
}

@test "remove --dry-run still refuses a non-terminal job pulled in by cascade" {
    _stub_roots
    # Wire a running job under the setup so its downward closure reaches it.
    _knit_sqlite3 "INSERT INTO __provenance__ VALUES
        ('S1','setup:juliaenv','J3','live','used_by',NULL,NULL,NULL);"
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--dry-run"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"cannot erase job J3"* ]]
    [[ "${output}" == *"job cancel --id J3"* ]]
}

# ---------- deletion transaction ----------

@test "_knit_remove_delete_rows deletes the erase set's rows and edges" {
    local -a erase=()
    _knit_remove_closure_downward erase S1
    local -A id_table=() id_kind=() art_path=() art_type=()
    _knit_remove_map_ids id_table id_kind art_path art_type "${erase[@]}"
    _knit_remove_delete_rows id_table "${erase[@]}"

    # Every data row of the set (S1,J1,R1,U1,A1,P1) is gone.
    [ "$(_knit_sqlite3 "SELECT count(*) FROM jobs WHERE id='J1';")" = "0" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S1';")" = "0" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM runs WHERE id='U1';")" = "0" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM julia WHERE id='A1';")" = "0" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM artifacts WHERE id='P1';")" = "0" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM render WHERE id='R1';")" = "0" ]

    # Rows outside the set survive: the sibling setup build, the unrelated job
    # and its body row, and the kept resource provider.
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S2';")" = "1" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM render WHERE id='R2';")" = "1" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"resource:data\" WHERE id='D1';")" = "1" ]

    # Every edge touching the set is gone, including the kept resource's used_by
    # edge into the erased job; only the unrelated J2->R2 call survives.
    [ "$(_knit_sqlite3 "SELECT count(*) FROM __provenance__ WHERE source_id='D1';")" = "0" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM __provenance__;")" = "1" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM __provenance__ WHERE source_id='J2' AND target_id='R2';")" = "1" ]
}

@test "_knit_remove_delete_rows rolls the whole transaction back when a statement fails" {
    local jobs_before prov_before
    jobs_before="$(_knit_sqlite3 "SELECT count(*) FROM jobs;")"
    prov_before="$(_knit_sqlite3 "SELECT count(*) FROM __provenance__;")"
    # Map J1 to a table that does not exist, so its DELETE fails; ".bail on" then
    # rolls back the whole transaction, including the edge delete issued first.
    local -A id_table=([J1]=nonexistent_table)
    run _knit_remove_delete_rows id_table J1
    [ "$status" -ne 0 ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM jobs;")" = "${jobs_before}" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM __provenance__;")" = "${prov_before}" ]
}

# ---------- --yes through the body ----------

@test "remove setup --id --yes prints the report and deletes the erase set" {
    _stub_roots
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--yes"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"Erased:"* ]]
    [[ "${output}" == *"S1"* ]]

    # The erase set is gone from the database.
    [ "$(_knit_sqlite3 "SELECT count(*) FROM jobs WHERE id='J1';")" = "0" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S1';")" = "0" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM artifacts WHERE id='P1';")" = "0" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM __provenance__;")" = "1" ]

    # The kept sibling build and the resource provider survive.
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S2';")" = "1" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"resource:data\" WHERE id='D1';")" = "1" ]
}

@test "remove --dry-run --yes reports without deleting (dry-run wins)" {
    _stub_roots
    local jobs_before
    jobs_before="$(_knit_sqlite3 "SELECT count(*) FROM jobs;")"
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--dry-run" "--yes"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"The following will be permanently erased:"* ]]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM jobs;")" = "${jobs_before}" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S1';")" = "1" ]
}

# ---------- filesystem side effects ----------

@test "_knit_remove_instance_names captures setup and resource names only" {
    local -A id_kind=([S1]=setup [D1]=resource [J1]=job [P1]=artifact)
    local -A id_table=([S1]="setup:juliaenv" [D1]="resource:data" [J1]=jobs [P1]=artifacts)
    local -A names=()
    _knit_remove_instance_names names id_kind id_table S1 D1 J1 P1
    [ "${names[S1]}" = "env" ]
    [ "${names[D1]}" = "mydata" ]
    [ -z "${names[J1]:-}" ]
    [ -z "${names[P1]:-}" ]
    [ "${#names[@]}" -eq 2 ]
}

@test "_knit_remove_filesystem removes the job, setup, resource dirs and artifact entry" {
    _fs_fixture
    local -A id_kind=([J1]=job [S1]=setup [D1]=resource [P1]=artifact)
    local -A art_path=([P1]=frame.png)
    local -A inst=([S1]=env [D1]=mydata)
    local -a failures=()
    _knit_remove_filesystem failures id_kind art_path inst none J1 S1 D1 P1
    [ "${#failures[@]}" -eq 0 ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/jobs/J1" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/setups/env" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/resources/mydata" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/resources/.mydata.resource.id" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/resources/.mydata.resource.type" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/artifacts/frame.png" ]
}

@test "_knit_remove_filesystem --keep-artifacts removes dirs but spares the artifact" {
    _fs_fixture
    local -A id_kind=([J1]=job [S1]=setup [D1]=resource [P1]=artifact)
    local -A art_path=([P1]=frame.png)
    local -A inst=([S1]=env [D1]=mydata)
    local -a failures=()
    _knit_remove_filesystem failures id_kind art_path inst artifacts J1 S1 D1 P1
    [ "${#failures[@]}" -eq 0 ]
    # The job/setup/resource directories are removed...
    [ ! -e "${BATS_TEST_TMPDIR}/root/jobs/J1" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/setups/env" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/resources/mydata" ]
    # ...but the artifact entry is spared.
    [ -e "${BATS_TEST_TMPDIR}/root/artifacts/frame.png" ]
}

@test "_knit_remove_filesystem --keep-files touches nothing on disk" {
    _fs_fixture
    local -A id_kind=([J1]=job [S1]=setup [D1]=resource [P1]=artifact)
    local -A art_path=([P1]=frame.png)
    local -A inst=([S1]=env [D1]=mydata)
    local -a failures=()
    _knit_remove_filesystem failures id_kind art_path inst files J1 S1 D1 P1
    [ "${#failures[@]}" -eq 0 ]
    # Every directory and the artifact survive untouched.
    [ -e "${BATS_TEST_TMPDIR}/root/jobs/J1" ]
    [ -e "${BATS_TEST_TMPDIR}/root/setups/env" ]
    [ -e "${BATS_TEST_TMPDIR}/root/resources/mydata" ]
    [ -e "${BATS_TEST_TMPDIR}/root/artifacts/frame.png" ]
}

@test "_knit_remove_filesystem honors the owns-the-dir guard for setups and resources" {
    _fs_fixture
    # Rewrite both markers to name a different (kept) build; the live dirs belong
    # to that build, so pointing remove at S1/D1 must leave them in place.
    printf 'OTHER\n' > "${BATS_TEST_TMPDIR}/root/setups/env/.setup.id"
    printf 'OTHER\n' > "${BATS_TEST_TMPDIR}/root/resources/.mydata.resource.id"
    local -A id_kind=([S1]=setup [D1]=resource)
    local -A art_path=()
    local -A inst=([S1]=env [D1]=mydata)
    local -a failures=()
    _knit_remove_filesystem failures id_kind art_path inst none S1 D1
    [ "${#failures[@]}" -eq 0 ]
    [ -d "${BATS_TEST_TMPDIR}/root/setups/env" ]
    [ -d "${BATS_TEST_TMPDIR}/root/resources/mydata" ]
    [ -e "${BATS_TEST_TMPDIR}/root/resources/.mydata.resource.id" ]
}

@test "_knit_remove_filesystem skips rows with no captured name or path" {
    _fs_fixture
    # Names/paths unknown, an id with no kind, and an empty id: nothing removed.
    local -A id_kind=([S1]=setup [D1]=resource [P1]=artifact [Z1]="")
    local -A art_path=()
    local -A inst=()
    local -a failures=()
    _knit_remove_filesystem failures id_kind art_path inst none S1 D1 P1 Z1 ""
    [ "${#failures[@]}" -eq 0 ]
    [ -d "${BATS_TEST_TMPDIR}/root/setups/env" ]
    [ -d "${BATS_TEST_TMPDIR}/root/resources/mydata" ]
    [ -e "${BATS_TEST_TMPDIR}/root/artifacts/frame.png" ]
}

@test "_knit_remove_filesystem removes a symlink artifact but never its target" {
    _fs_fixture
    local outside="${BATS_TEST_TMPDIR}/outside.dat"
    printf 'keep me\n' > "${outside}"
    ln -s "${outside}" "${BATS_TEST_TMPDIR}/root/artifacts/link.png"
    local -A id_kind=([P1]=artifact)
    local -A art_path=([P1]=link.png)
    local -A inst=()
    local -a failures=()
    _knit_remove_filesystem failures id_kind art_path inst none P1
    [ "${#failures[@]}" -eq 0 ]
    [ ! -L "${BATS_TEST_TMPDIR}/root/artifacts/link.png" ]
    [ -f "${outside}" ]
    [ "$(cat "${outside}")" = "keep me" ]
}

@test "_knit_remove_filesystem reports a directory it could not remove" {
    [ "$(id -u)" -eq 0 ] && skip "cannot exercise a permission failure as root"
    _fs_fixture
    local jobs="${BATS_TEST_TMPDIR}/root/jobs"
    chmod u-w "${jobs}"
    local -A id_kind=([J1]=job)
    local -A art_path=()
    local -A inst=()
    local -a failures=()
    _knit_remove_filesystem failures id_kind art_path inst none J1
    chmod u+w "${jobs}"   # restore so teardown can clean up
    [ "${#failures[@]}" -eq 1 ]
    [[ "${failures[0]}" == *"/jobs/J1"* ]]
    [ -d "${jobs}/J1" ]
}

@test "_knit_remove_rm_artifact refuses an entry outside the artifact root" {
    _fs_fixture
    local outside="${BATS_TEST_TMPDIR}/escape.dat"
    printf 'safe\n' > "${outside}"
    _knit_remove_rm_artifact "${BATS_TEST_TMPDIR}/root/artifacts" "../../escape.dat"
    [ -f "${outside}" ]
}

@test "_knit_remove_rm_artifact prunes now-empty parent directories" {
    _fs_fixture
    mkdir -p "${BATS_TEST_TMPDIR}/root/artifacts/sub/deep"
    printf 'x\n' > "${BATS_TEST_TMPDIR}/root/artifacts/sub/deep/f.png"
    _knit_remove_rm_artifact "${BATS_TEST_TMPDIR}/root/artifacts" "sub/deep/f.png"
    [ ! -e "${BATS_TEST_TMPDIR}/root/artifacts/sub/deep/f.png" ]
    [ ! -d "${BATS_TEST_TMPDIR}/root/artifacts/sub/deep" ]
    [ ! -d "${BATS_TEST_TMPDIR}/root/artifacts/sub" ]
    [ -d "${BATS_TEST_TMPDIR}/root/artifacts" ]
}

@test "_knit_remove_report_left --keep-artifacts lists surviving plain outputs and kept artifacts" {
    _fs_fixture
    local metrics="${BATS_TEST_TMPDIR}/metrics.json"
    printf '{}\n' > "${metrics}"
    local gone="${BATS_TEST_TMPDIR}/gone.json"   # deliberately never created
    local -A id_kind=([P1]=artifact)
    local -A art_path=([P1]=frame.png)
    local -A plain=(["${metrics}"]=submit:render ["${gone}"]=submit:render)
    local -A inst=()
    run _knit_remove_report_left id_kind art_path plain inst artifacts P1
    [ "$status" -eq 0 ]
    [[ "${output}" == *"The following files/directories were NOT removed:"* ]]
    [[ "${output}" == *"${metrics}"* ]]
    [[ "${output}" == *"output of submit:render"* ]]
    [[ "${output}" != *"gone.json"* ]]
    [[ "${output}" == *"frame.png"* ]]
    [[ "${output}" == *"artifact, --keep-artifacts"* ]]
}

@test "_knit_remove_report_left --keep-files lists surviving directories and the artifact" {
    _fs_fixture
    local -A id_kind=([J1]=job [S1]=setup [D1]=resource [P1]=artifact)
    local -A art_path=([P1]=frame.png)
    local -A plain=()
    local -A inst=([S1]=env [D1]=mydata)
    run _knit_remove_report_left id_kind art_path plain inst files J1 S1 D1 P1
    [ "$status" -eq 0 ]
    [[ "${output}" == *"The following files/directories were NOT removed:"* ]]
    [[ "${output}" == *"jobs/J1"* && "${output}" == *"job directory, --keep-files"* ]]
    [[ "${output}" == *"setups/env"* && "${output}" == *"setup directory, --keep-files"* ]]
    [[ "${output}" == *"resources/mydata"* && "${output}" == *"resource directory, --keep-files"* ]]
    [[ "${output}" == *"frame.png"* && "${output}" == *"artifact, --keep-files"* ]]
}

@test "_knit_remove_report_left prints nothing when nothing survived" {
    local -A id_kind=()
    local -A art_path=()
    local -A plain=(["/nonexistent/x"]=foo)
    local -A inst=()
    run _knit_remove_report_left id_kind art_path plain inst none
    [ "$status" -eq 0 ]
    [ -z "${output}" ]
}

@test "remove setup --id --yes removes the framework directories and artifact" {
    _fs_fixture
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--yes"
    [ "$status" -eq 0 ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/jobs/J1" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/setups/env" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/artifacts/frame.png" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S1';")" = "0" ]
}

@test "remove setup --id --yes --keep-artifacts keeps the artifact file and lists it" {
    _fs_fixture
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--yes" "--keep-artifacts"
    [ "$status" -eq 0 ]
    # The artifact file survives on disk and is reported as NOT removed...
    [ -e "${BATS_TEST_TMPDIR}/root/artifacts/frame.png" ]
    [[ "${output}" == *"The following files/directories were NOT removed:"* ]]
    [[ "${output}" == *"frame.png"* ]]
    [[ "${output}" == *"artifact, --keep-artifacts"* ]]
    # ...but the job and setup directories are still removed, and the DB rows go.
    [ ! -e "${BATS_TEST_TMPDIR}/root/jobs/J1" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/setups/env" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM artifacts WHERE id='P1';")" = "0" ]
}

@test "remove setup --id --yes --keep-files leaves the whole tree and erases the rows" {
    _fs_fixture
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--yes" "--keep-files"
    [ "$status" -eq 0 ]
    # Nothing on disk is touched: the job/setup directories and the artifact all
    # survive and are reported as NOT removed...
    [ -e "${BATS_TEST_TMPDIR}/root/jobs/J1" ]
    [ -e "${BATS_TEST_TMPDIR}/root/setups/env" ]
    [ -e "${BATS_TEST_TMPDIR}/root/artifacts/frame.png" ]
    [[ "${output}" == *"The following files/directories were NOT removed:"* ]]
    [[ "${output}" == *"job directory, --keep-files"* ]]
    [[ "${output}" == *"setup directory, --keep-files"* ]]
    [[ "${output}" == *"artifact, --keep-files"* ]]
    # ...but the database rows are still erased.
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S1';")" = "0" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM artifacts WHERE id='P1';")" = "0" ]
}

@test "remove setup --id --yes lists a surviving plain output" {
    _fs_fixture
    local metrics="${BATS_TEST_TMPDIR}/metrics.json"
    printf '{}\n' > "${metrics}"
    _knit_sqlite3 "UPDATE render SET metrics='${metrics}' WHERE id='R1';"
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--yes"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"The following files/directories were NOT removed:"* ]]
    [[ "${output}" == *"${metrics}"* ]]
    [[ "${output}" == *"output of submit:render"* ]]
    [ -f "${metrics}" ]
}

@test "remove setup --id --yes exits non-zero when a directory cannot be removed" {
    [ "$(id -u)" -eq 0 ] && skip "cannot exercise a permission failure as root"
    _fs_fixture
    local jobs="${BATS_TEST_TMPDIR}/root/jobs"
    chmod u-w "${jobs}"
    run _knit_invoke_command "remove" "setup" "--id" "S1" "--yes"
    chmod u+w "${jobs}"   # restore so teardown can clean up
    [ "$status" -ne 0 ]
    [[ "${output}" == *"could not be removed and must be deleted by hand"* ]]
    [[ "${output}" == *"/jobs/J1"* ]]
    # The DB transaction still committed; the DB is the source of truth.
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S1';")" = "0" ]
}

# ---------- confirmation prompt ----------

@test "_knit_remove_confirm with --yes prints the past-tense report and proceeds" {
    local -a rows=("setup juliaenv (env) S1") edges=() removed=() left=()
    run _knit_remove_confirm true rows edges removed left
    [ "$status" -eq 0 ]
    [[ "${output}" == *"Erased:"* ]]
    [[ "${output}" != *"Erase these?"* ]]
    [[ "${output}" != *"permanently erased"* ]]
}

@test "_knit_remove_confirm accepts an interactive y and proceeds" {
    _knit_stdin_is_terminal() { return 0; }
    local -a rows=("setup juliaenv (env) S1") edges=() removed=() left=()
    run _knit_remove_confirm false rows edges removed left <<< "y"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"The following will be permanently erased:"* ]]
    [[ "${output}" == *"Erase these?"* ]]
    [[ "${output}" != *"Aborted."* ]]
}

@test "_knit_remove_confirm accepts a spelled-out yes" {
    _knit_stdin_is_terminal() { return 0; }
    local -a rows=("command foo F1") edges=() removed=() left=()
    run _knit_remove_confirm false rows edges removed left <<< "yes"
    [ "$status" -eq 0 ]
    [[ "${output}" != *"Aborted."* ]]
}

@test "_knit_remove_confirm declines a bare Enter with Aborted (default No)" {
    _knit_stdin_is_terminal() { return 0; }
    local -a rows=("command foo F1") edges=() removed=() left=()
    run _knit_remove_confirm false rows edges removed left <<< ""
    [ "$status" -eq 1 ]
    [[ "${output}" == *"Erase these?"* ]]
    [[ "${output}" == *"Aborted."* ]]
}

@test "_knit_remove_confirm on a non-terminal stdin without --yes is fatal" {
    _knit_stdin_is_terminal() { return 1; }
    local -a rows=("command foo F1") edges=() removed=() left=()
    run _knit_remove_confirm false rows edges removed left
    [ "$status" -ne 0 ]
    [[ "${output}" == *"non-interactive stdin"* ]]
    [[ "${output}" == *"--yes"* ]]
    [[ "${output}" != *"Erase these?"* ]]
}

# ---------- interactive path through the body ----------

@test "remove setup --id with an interactive y proceeds and deletes" {
    _fs_fixture
    _knit_stdin_is_terminal() { return 0; }
    run _knit_invoke_command "remove" "setup" "--id" "S1" <<< "y"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"The following will be permanently erased:"* ]]
    [[ "${output}" == *"Erase these?"* ]]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S1';")" = "0" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/jobs/J1" ]
    [ ! -e "${BATS_TEST_TMPDIR}/root/setups/env" ]
}

@test "remove setup --id with an interactive decline changes nothing" {
    _fs_fixture
    _knit_stdin_is_terminal() { return 0; }
    local jobs_before prov_before
    jobs_before="$(_knit_sqlite3 "SELECT count(*) FROM jobs;")"
    prov_before="$(_knit_sqlite3 "SELECT count(*) FROM __provenance__;")"
    run _knit_invoke_command "remove" "setup" "--id" "S1" <<< "n"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"Aborted."* ]]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM jobs;")" = "${jobs_before}" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM __provenance__;")" = "${prov_before}" ]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S1';")" = "1" ]
    [ -e "${BATS_TEST_TMPDIR}/root/setups/env" ]
    [ -e "${BATS_TEST_TMPDIR}/root/jobs/J1" ]
}

@test "remove setup --id on a non-tty without --yes changes nothing" {
    _fs_fixture
    _knit_stdin_is_terminal() { return 1; }
    run _knit_invoke_command "remove" "setup" "--id" "S1"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"non-interactive stdin"* ]]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM \"setup:juliaenv\" WHERE id='S1';")" = "1" ]
    [ -e "${BATS_TEST_TMPDIR}/root/setups/env" ]
    [ -e "${BATS_TEST_TMPDIR}/root/jobs/J1" ]
}

# ---------- --failed as a composable filter (M4: direct kinds) ----------

@test "_knit_remove_intersect keeps only ids in both sets, first-set order" {
    local -a a=(X Y Z) b=(Y W Z) out=()
    _knit_remove_intersect out a b
    [ "${#out[@]}" -eq 2 ]
    [ "${out[0]}" = "Y" ]
    [ "${out[1]}" = "Z" ]
}

@test "failed_ids_of_kind selects only the non-zero rows of the kind" {
    _seed_failed_fixture
    local -a ids=()
    _knit_remove_failed_ids_of_kind ids setup
    [ "${#ids[@]}" -eq 2 ]
    _in SF1 "${ids[@]}"
    _in SF3 "${ids[@]}"
    ! _in SF2 "${ids[@]}"
}

@test "remove setup --failed selects every failed setup (dry-run)" {
    _seed_failed_fixture
    _stub_roots
    run _knit_invoke_command "remove" "setup" "--failed" "--dry-run"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"SF1"* ]]
    [[ "${output}" == *"SF3"* ]]
    [[ "${output}" != *"SF2"* ]]
}

@test "remove command --failed selects failed command invocations (dry-run)" {
    _seed_failed_fixture
    _stub_roots
    run _knit_invoke_command "remove" "command" "--failed" "--dry-run"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"C2"* ]]
    [[ "${output}" != *"C1"* ]]
}

@test "remove setup --failed --type narrows to failed setups of the type" {
    _seed_failed_fixture
    _stub_roots
    run _knit_invoke_command "remove" "setup" "--type" "failenv" "--failed" "--dry-run"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"SF1"* ]]
    [[ "${output}" == *"SF3"* ]]
    [[ "${output}" != *"SF2"* ]]
}

@test "remove setup --id of a failed row with --failed erases it (dry-run)" {
    _seed_failed_fixture
    _stub_roots
    run _knit_invoke_command "remove" "setup" "--id" "SF1" "--failed" "--dry-run"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"SF1"* ]]
}

@test "remove setup --id of a non-failed row with --failed erases nothing" {
    _seed_failed_fixture
    run _knit_invoke_command "remove" "setup" "--id" "SF2" "--failed"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"no failed setup among the selected"* ]]
}

@test "remove setup --failed --name of a non-failed instance erases nothing" {
    _seed_failed_fixture
    run _knit_invoke_command "remove" "setup" "--name" "ok" "--failed"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"no failed setup among the selected"* ]]
}

@test "remove resource --failed with no failures reports info" {
    run _knit_invoke_command "remove" "resource" "--failed"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"no failed resource recorded"* ]]
}

# ---------- --failed for the body-table kinds (M5: job, run) ----------

@test "failed_ids_of_kind job maps failed bodies up to submissions (tolerated excluded)" {
    _seed_failed_body_fixture
    local -a ids=()
    _knit_remove_failed_ids_of_kind ids job
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "JF" ]
}

@test "failed_ids_of_kind run maps failed app bodies up to launch rows (tolerated excluded)" {
    _seed_failed_body_fixture
    local -a ids=()
    _knit_remove_failed_ids_of_kind ids run
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "UF" ]
}

@test "remove job --failed erases the failed job (submission + body), not the tolerated one" {
    _seed_failed_body_fixture
    _stub_roots
    run _knit_invoke_command "remove" "job" "--failed" "--dry-run"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"JF"* ]]
    [[ "${output}" == *"BF"* ]]
    [[ "${output}" != *"JS"* ]]
    [[ "${output}" != *"BS"* ]]
}

@test "remove run --failed erases the failed run (launch + app body), not the tolerated one" {
    _seed_failed_body_fixture
    _stub_roots
    run _knit_invoke_command "remove" "run" "--failed" "--dry-run"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"UF"* ]]
    [[ "${output}" == *"AF"* ]]
    [[ "${output}" != *"US"* ]]
    [[ "${output}" != *"AS"* ]]
}

@test "remove job --failed --group narrows to failed jobs in the group" {
    _seed_failed_body_fixture
    _stub_roots
    run _knit_invoke_command "remove" "job" "--failed" "--group" "solo" "--dry-run"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"JF"* ]]
    [[ "${output}" != *"JS"* ]]
}

@test "remove run --failed --type narrows to failed runs of the app" {
    _seed_failed_body_fixture
    _stub_roots
    run _knit_invoke_command "remove" "run" "--failed" "--type" "failapp" "--dry-run"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"UF"* ]]
    [[ "${output}" == *"AF"* ]]
    [[ "${output}" != *"US"* ]]
}

@test "remove job --failed with no failed jobs reports info" {
    run _knit_invoke_command "remove" "job" "--failed"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"no failed job recorded"* ]]
}

# ---------- --failed: empty-result paths and help (M6) ----------

@test "remove --failed with a selector matching nothing is fatal (selector resolved first)" {
    # The selector is resolved before the failed filter, so an unknown --type is a
    # user error (fatal) whether or not --failed is given -- not a quiet "nothing
    # failed" info.
    run _knit_invoke_command "remove" "setup" "--type" "nosuch" "--failed"
    [ "$status" -ne 0 ]
    [[ "${output}" == *"no setup of type"* ]]
}

@test "remove <kind> --help shows --failed for the failed-capable kinds" {
    local sub
    for sub in setup resource job run command; do
        run _knit_invoke_command "remove" "${sub}" "--help"
        [ "$status" -eq 0 ]
        [[ "${output}" == *"--failed"* ]] || { echo "missing --failed for ${sub}"; false; }
    done
}

@test "remove <kind> --help describes the --failed filter" {
    run _knit_invoke_command "remove" "job" "--help"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"failed invocations"* ]]
    [[ "${output}" == *"exit status"* ]]
}

@test "remove artifact --help does not offer --failed" {
    run _knit_invoke_command "remove" "artifact" "--help"
    [ "$status" -eq 0 ]
    [[ "${output}" != *"--failed"* ]]
}

@test "top-level remove --help still offers --failed" {
    run _knit_invoke_command "remove" "--help"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"--failed"* ]]
}

# ---------- remove claim: recorded claim evaluations ----------

@test "remove claim --help shows --id and --type but not --name or --failed" {
    run _knit_invoke_command "remove" "claim" "--help"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"--id"* ]]
    [[ "${output}" == *"--type"* ]]
    [[ "${output}" != *"--name"* ]]
    # A claim carries no exit status, so no --failed filter (like artifact).
    [[ "${output}" != *"--failed"* ]]
}

@test "resolve claim --id returns the id" {
    local -a ids=()
    _knit_remove_resolve_selection ids claim --id C1
    [ "${#ids[@]}" -eq 1 ]
    [ "${ids[0]}" = "C1" ]
}

@test "resolve claim --type returns every recorded evaluation of the claim" {
    local -a ids=()
    _knit_remove_resolve_selection ids claim --type a-beats-b
    [ "${#ids[@]}" -eq 2 ]
    _in C1 "${ids[@]}"
    _in C2 "${ids[@]}"
}

@test "resolve claim --type with no match is fatal" {
    run _knit_remove_resolve_selection ids claim --type no-such-claim
    [ "$status" -ne 0 ]
    [[ "${output}" == *"no claim of type"* ]]
}

@test "resolve command --id of a claim row hints at remove claim" {
    run _knit_remove_resolve_selection ids command --id C1
    [ "$status" -ne 0 ]
    [[ "${output}" == *"is a claim, not a command"* ]]
    [[ "${output}" == *"remove claim --id C1"* ]]
}

@test "resolve claim --id of a job is fatal (wrong kind)" {
    run _knit_remove_resolve_selection ids claim --id J1
    [ "$status" -ne 0 ]
    [[ "${output}" == *"is a job, not a claim"* ]]
}

@test "remove claim --id is a plain row delete (no closure, no edges)" {
    run _knit_invoke_command "remove" "claim" "--id" "C1" "--dry-run"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"C1"* ]]
    # The report annotates the row with its recorded verdict.
    [[ "${output}" == *"verdict: holds"* ]]
    # No closure: the sibling evaluation C2 is untouched.
    [[ "${output}" != *"C2"* ]]
    # A claim is out of the graph, so no provenance-edge section appears.
    [[ "${output}" != *"Provenance edges"* ]]
}

@test "remove claim --id --yes deletes only that evaluation" {
    run _knit_invoke_command "remove" "claim" "--id" "C1" "--yes"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"Erased:"* ]]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM a_beats_b WHERE id='C1';")" = "0" ]
    # The sibling evaluation survives.
    [ "$(_knit_sqlite3 "SELECT count(*) FROM a_beats_b WHERE id='C2';")" = "1" ]
}

@test "remove claim --type --yes clears the whole claim's ledger" {
    run _knit_invoke_command "remove" "claim" "--type" "a-beats-b" "--yes"
    [ "$status" -eq 0 ]
    [[ "${output}" == *"Erased:"* ]]
    [ "$(_knit_sqlite3 "SELECT count(*) FROM a_beats_b;")" = "0" ]
}
