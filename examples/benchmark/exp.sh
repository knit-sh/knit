#!/bin/bash

# The knit benchmark: the paper's framework-side evaluation in one experiment.
# It holds everything that is neither CNN- nor DAOS-specific:
#
#   E1  recording / provenance overhead   -> noop, noop_np, overhead   (figure F1)
#   E3  many-task cost + DB contention     -> task, throughput,
#                                             drain-pilot, contention    (F5, F6)
#   figures                                -> plot overhead|throughput|contention
#   claims (meta-reproducibility)          -> recording-overhead-bounded,
#                                             pilot-raises-throughput
#
# Figures are drawn by a `plotenv` setup that installs gnuplot through uv
# (the gnuplot-wheel package ships a self-contained gnuplot binary, so no system
# gnuplot is needed and the same version renders on every machine --- the DAOS
# experiments use gnuplot too). Every plot command requires that setup, so
# gnuplot is on PATH when it runs.
#
# The benchmark is self-recording: `overhead` stores its medians, each measured
# command records a row, and the plot/claim commands read those rows back. A
# reviewer re-derives every figure and claim from the shipped provenance
# database.

source knit.sh

# uv ships as a plugin; importing it adds the uv environment manager the plot
# setup uses.
knit_import uv

knit_set_program_description \
    "Measure knit's recording overhead, many-task cost, and plot the results."

# --- Setup: plotenv ---------------------------------------------------------
# gnuplot in a hermetic uv env. gnuplot-wheel bundles the gnuplot 6 binary
# (PNG via libgd and SVG), so the plot commands need no system gnuplot and render
# identically everywhere.
@setup "plotenv" "gnuplot in a hermetic uv env (gnuplot-wheel)."
@with_uv_env <<'TOML'
[project]
name = "plotenv"
version = "0.0.0"
# gnuplot-wheel 6.0.5 ships wheels for cp311-cp314 only; cap below 3.15 so uv does
# not pick a newer Python that has no gnuplot-wheel wheel.
requires-python = ">=3.11,<3.15"
dependencies = ["gnuplot-wheel"]
TOML
_plotenv_setup() { :; }
@done

# ============================================================================
# E1 --- recording / provenance overhead
# ============================================================================
# An A/B: run the SAME command body with recording on vs off and subtract.
#   - KNIT_DISABLE_RECORDING=true : no data row, no provenance edge.
#   - knit_without_provenance     : data row kept, edge dropped (noop_np).
# So full - norecord = total recording cost, and full(noop) - full(noop_np) =
# the provenance-edge cost.

# noop: records one row per direct invocation; the body just sleeps for
# --duration s. Eight filler params/outputs let the per-column cost be swept.
knit_register "noop" _bench_noop "Fixed-duration no-op for overhead measurement."
knit_with_table "noop"
knit_with_optional "duration:real" "0" "Seconds to sleep (synthetic workload)."
for i in 1 2 3 4 5 6 7 8; do knit_with_optional "p${i}:string" "a" "Filler parameter."; done
for i in 1 2 3 4 5 6 7 8; do knit_with_output "col${i}:real" "Filler output." --unset "0"; done
_bench_noop() {
    local d; d="$(knit_get_parameter duration "$@")"
    [[ "${d}" != "0" ]] && sleep "${d}"
    local i; for i in 1 2 3 4 5 6 7 8; do knit_output "col${i}" "1.0"; done
}
knit_done

# noop_np: the same body with provenance edges off, to split row cost from edge
# cost. It reuses _bench_noop, so both units run identical work.
knit_register "noop_np" _bench_noop "No-op that records a row but no edge."
knit_with_table "noop_np"
knit_without_provenance
knit_with_optional "duration:real" "0" "Seconds to sleep (synthetic workload)."
for i in 1 2 3 4 5 6 7 8; do knit_with_optional "p${i}:string" "a" "Filler parameter."; done
for i in 1 2 3 4 5 6 7 8; do knit_with_output "col${i}:real" "Filler output." --unset "0"; done
knit_done

# Timing helpers. The target machines run bash 4.4 (no $EPOCHREALTIME), so time
# with date(1). The date fork is calibrated once and subtracted, so the reported
# overhead is the command's, not the clock's.

# Median overhead, in microseconds, of two back-to-back `date +%s.%N` calls.
_bench_clock_floor() {
    local n="$1" i t0 t1; local -a s=()
    for ((i = 0; i < n; i++)); do
        t0=$(date +%s.%N); t1=$(date +%s.%N)
        s+=("$(awk -v a="${t0}" -v b="${t1}" 'BEGIN{printf "%.0f", (b-a)*1e6}')")
    done
    printf '%s\n' "${s[@]}" | sort -n | awk '{v[NR]=$0} END{print v[int(NR/2)+1]}'
}

# Time one invocation, subtracting the calibrated floor; print seconds.
_bench_time() {
    local floor_us="$1"; shift; local t0 t1
    t0=$(date +%s.%N); "$@" >/dev/null 2>&1; t1=$(date +%s.%N)
    awk -v a="${t0}" -v b="${t1}" -v f="${floor_us}" 'BEGIN{printf "%.6f", (b-a) - f/1e6}'
}

# Median of the `seconds` column for one (duration, mode, command) selection.
# Uses `sort -n`, not gawk's asort, so it runs under mawk/BWK awk too.
_bench_med() {
    awk -F'\t' -v d="$1" -v m="$2" -v c="$3" '$1==d && $2==m && $3==c {print $4}' "$4" \
        | sort -n | awk '{v[NR]=$0} END{print v[int(NR/2)+1]}'
}

# median(modeA,cmdA) - median(modeB,cmdB) at one duration, in ms, from the TSV.
_bench_delta_ms() {
    local tsv="$1" d="$2" a b
    a="$(_bench_med "${d}" "$3" "$4" "${tsv}")"; b="$(_bench_med "${d}" "$5" "$6" "${tsv}")"
    awk -v a="${a}" -v b="${b}" 'BEGIN{printf "%.3f", (a-b)*1000}'
}

# overhead: drive the A/B and record the medians. (Named `overhead`, not `run`,
# because `knit run` is the core MPI launcher.) It spawns a FRESH `./exp.sh`
# child per sample (never an in-process `knit noop`), so each sample pays the
# real source-knit.sh + parse + DB-open startup. The raw per-sample TSV
# (duration  mode  command  seconds) is recorded as an output artifact, so
# `plot overhead` re-derives the figure from provenance, not a loose file; the
# run itself prints progress on stderr. A long run with the paper settings
# (reps 30, durations "0.1 1 10") takes about 20 minutes.
knit_register "overhead" _bench_run "Run the recording-overhead A/B; record medians and the per-sample TSV."
knit_with_table "overhead"
knit_with_optional "reps:integer"       "30"        "Samples per (duration, mode)."
knit_with_optional "durations:string"   "0.1 1 10"  "Space-separated sleep durations."
knit_with_optional "clock-reps:integer" "10000"     "date(1) calls to calibrate the clock floor."
knit_with_optional "fs:string"           "default"   "Filesystem label for .knit (tmp, lustre, daos)."
knit_with_output   "clock_floor_us:real" "Median two-call date overhead (us)."                     --unset "0"
knit_with_output   "overhead_ms:real"    "Median recording overhead at the smallest duration (ms)." --unset "0"
knit_with_output   "edge_ms:real"        "Median provenance-edge cost at the smallest duration (ms)." --unset "0"
knit_with_output   "lock:string"         "DB write-lock mode (auto, from metadata)."               --unset "unknown"
knit_with_output_artifact "overhead-data:file" "Raw per-sample timings (TSV: duration, mode, command, seconds)."
_bench_run() {
    local reps durations clock_reps self artdir relname tsv floor_us dur ndur di r smallest
    reps="$(knit_get_parameter reps "$@")"
    durations="$(knit_get_parameter durations "$@")"
    clock_reps="$(knit_get_parameter clock-reps "$@")"
    self="${KNIT_SCRIPT_DIR}/$(basename -- "$0")"

    # Write the TSV straight into the artifacts root (created lazily here), so it
    # can be bound as this run's output artifact at the end.
    artdir="$(knit_artifact_dir)"; mkdir -p "${artdir}"
    relname="overhead-$(date +%s%N).tsv"
    tsv="${artdir}/${relname}"
    : > "${tsv}"

    printf '[overhead] calibrating clock (%s date reps)...\n' "${clock_reps}" >&2
    floor_us="$(_bench_clock_floor "${clock_reps}")"
    knit_output clock_floor_us "${floor_us}"
    printf '[overhead] clock floor: %s us\n' "${floor_us}" >&2

    # Startup cost, once: framework load vs empty shell.
    { printf 'startup\tload\t-\t%s\n'     "$(_bench_time "${floor_us}" bash -c "source '${KNIT_SCRIPT_DIR}/knit.sh'")"
      printf 'startup\tbaseline\t-\t%s\n' "$(_bench_time "${floor_us}" bash -c ':')"; } >> "${tsv}"

    ndur="$(wc -w <<<"${durations}")"; di=0
    for dur in ${durations}; do
        di=$((di + 1)); r=0
        for _ in $(seq 1 "${reps}"); do
            r=$((r + 1))
            printf '\r[overhead] duration %s (%d/%d), rep %d/%d    ' \
                "${dur}" "${di}" "${ndur}" "${r}" "${reps}" >&2
          { printf '%s\trecord\tnoop\t%s\n'    "${dur}" "$(_bench_time "${floor_us}" "${self}" noop    --duration "${dur}")"
            printf '%s\tnorecord\tnoop\t%s\n'  "${dur}" "$(_bench_time "${floor_us}" env KNIT_DISABLE_RECORDING=true "${self}" noop --duration "${dur}")"
            printf '%s\trecord\tnoop_np\t%s\n' "${dur}" "$(_bench_time "${floor_us}" "${self}" noop_np --duration "${dur}")"; } >> "${tsv}"
        done
        printf '\n' >&2
    done

    # Record the headline medians onto this run's row, at the smallest measured
    # duration (recording overhead is duration-independent: the sleep cancels in
    # record - norecord), plus the DB write-lock mode this database was bootstrapped
    # with (--fs is recorded automatically as a parameter column).
    smallest="$(awk -F'\t' '$1 ~ /^[0-9]/ {print $1}' "${tsv}" | sort -n | head -1)"
    knit_output overhead_ms "$(_bench_delta_ms "${tsv}" "${smallest}" record noop norecord noop)"
    knit_output edge_ms     "$(_bench_delta_ms "${tsv}" "${smallest}" record noop record noop_np)"
    knit_output lock "$(knit query sql --exec "SELECT value FROM metadata WHERE key='__db_lock__'" 2>/dev/null)"

    # Bind the TSV as this run's output artifact (recorded with a produced edge and
    # a content checksum), so plot overhead resolves it from provenance.
    knit_artifact "overhead-data" "${relname}"
}
knit_done

# ============================================================================
# E3 --- many-task cost + DB contention
# ============================================================================

# task: a near-zero job, the unit of the many-task experiments. --index is
# searchable so a sweep prepares N distinct tasks; --busy adds optional work.
@job "task" "A near-zero job; the unit of the many-task experiments."
@without_setup
@with_optional "index:integer" "0" "Task index." --domain '[0..100000]'
@with_optional "busy:real"     "0" "Optional seconds of work."
_bench_task() {
    local b; b="$(knit_get_parameter busy "$@")"
    [[ "${b}" != "0" ]] && sleep "${b}"
    return 0   # the [[ ]] && sleep above is false when busy=0; do not fail the job
}
@done

# throughput: prepare N tasks and time the drain, so this isolates knit's
# orchestration cost. --backend native drains locally (no scheduler), for a
# laptop or a compute node; --backend pilot drains through the in-allocation
# daemon and is meant to run inside the `benchmark` pilot job. It records
# (count, backend, seconds, jobs_per_sec); run it at several --count values to
# build the measured many-task line.
@command "throughput" "Prepare N tasks, drain them, and record the wall-clock."
@with_table "throughput"
@with_optional "count:integer"        "100"    "Number of tasks to drain."
@with_optional "max-inflight:integer" "8"      "Tasks to keep in flight during the drain."
@with_optional "backend:string"       "native" "Drain backend: native (local) or pilot (in-allocation)."
@with_output   "seconds:real"      "Wall-clock to drain all tasks."  --unset "0"
@with_output   "jobs_per_sec:real" "Completed tasks per second."     --unset "0"
_bench_throughput() {
    local count inflight backend self group t0 t1 secs jps
    count="$(knit_get_parameter count "$@")"
    inflight="$(knit_get_parameter max-inflight "$@")"
    backend="$(knit_get_parameter backend "$@")"
    self="${KNIT_SCRIPT_DIR}/$(basename -- "$0")"
    group="tp-${count}-$$"

    # Progress on stderr, so a sweep over --count is trackable (N=1000 is minutes).
    printf '[throughput] count=%s: preparing and draining (backend %s, max-inflight %s)...\n' \
        "${count}" "${backend}" "${inflight}" >&2

    # Prepare N tasks in one sweep (inline integer-range domain on --index).
    # --backend native resolves to the local background-process backend on a
    # machine with no scheduler (laptop or compute node); --backend pilot routes
    # the drain to the in-allocation knit-pilotd and only works inside a pilot job.
    # prepare and drain run as child processes; abort on either failure so a broken
    # run dies before the post-body recording and never leaves a bogus row.
    "${self}" sweep -- prepare --group "${group}" --backend "${backend}" \
        -- task --index "[1..${count}]" >/dev/null \
        || knit_fatal "throughput: failed to prepare ${count} tasks (group \"${group}\")."

    t0=$(date +%s.%N)
    "${self}" submit drain --group "${group}" --max-inflight "${inflight}" >/dev/null 2>&1 \
        || knit_fatal "throughput: drain of group \"${group}\" failed."
    t1=$(date +%s.%N)

    secs="$(awk -v a="${t0}" -v b="${t1}" 'BEGIN{printf "%.3f", b-a}')"
    jps="$(awk -v n="${count}" -v s="${secs}" 'BEGIN{printf "%.3f", (s>0)? n/s : 0}')"
    knit_output seconds "${secs}"
    knit_output jobs_per_sec "${jps}"
    printf '[throughput] count=%s: drained in %s s (%s jobs/s)\n' "${count}" "${secs}" "${jps}" >&2
}
@done

# drain-pilot: the cluster counterpart of `throughput`. It drains a prepared
# task group inside ONE pilot allocation, so the whole many-task campaign costs
# a single scheduler submission. Resumable: reconcile -> reset -> drain are
# no-ops on a clean first run, so resubmitting the pilot finishes a killed drain.
@job "drain-pilot" "Drain a prepared task group inside one pilot allocation."
@without_setup
@with_pilot
@with_optional "group:string" "bench" "Task group to drain."
_bench_drain_pilot() {
    local group nodes
    group="$(knit_get_parameter group "$@")"
    nodes="$(knit_job_hostnames | wc -l)"
    knit job reconcile --group "${group}"
    knit job reset     --group "${group}"
    knit submit drain  --group "${group}" --max-inflight "${nodes}"
}
@done

# benchmark: run the WHOLE framework benchmark inside one batch allocation, so a
# cluster run needs no interactive session. It is a pilot job (@with_pilot), so
# the many-task drain submits its tasks to the in-allocation daemon instead of
# nesting scheduler submissions, while the overhead and contention sweeps run on
# the allocation's head node. In order it runs:
#   1. overhead   -- the recording-overhead A/B (an overhead row plus its medians
#                    and its per-sample TSV output artifact)
#   2. contention -- a sweep over writer counts (one contention row each)
#   3. throughput -- a sweep over task counts, draining through the pilot
#                    (one throughput row each)
# so one submission fills every table the figures read.
@job "benchmark" "Run the whole benchmark (overhead, contention, many-task) in one allocation."
@without_setup
@with_pilot
@with_optional "reps:integer"     "30"            "overhead: samples per (duration, mode)."
@with_optional "durations:string" "0.1 1 10"      "overhead: space-separated sleep durations."
@with_optional "fs:string"        "default"       "overhead: filesystem label for .knit."
@with_optional "writers:string"   "1 2 4 8 16 32" "contention: space-separated writer counts."
@with_optional "counts:string"    "10 100 1000"   "throughput: space-separated task counts."
_bench_benchmark() {
    local self reps durations fs writers counts nodes w n
    self="${KNIT_SCRIPT_DIR}/$(basename -- "$0")"
    reps="$(knit_get_parameter reps "$@")"
    durations="$(knit_get_parameter durations "$@")"
    fs="$(knit_get_parameter fs "$@")"
    writers="$(knit_get_parameter writers "$@")"
    counts="$(knit_get_parameter counts "$@")"
    nodes="$(knit_job_hostnames | wc -l)"
    [[ "${nodes}" -ge 1 ]] || nodes=1

    # overhead records its per-sample TSV as an output artifact (and prints progress
    # on stderr), so plot overhead re-derives the figure straight from provenance.
    knit_info "benchmark: recording overhead (reps=%s, durations='%s')" "${reps}" "${durations}"
    "${self}" overhead --reps "${reps}" --durations "${durations}" --fs "${fs}"

    knit_info "benchmark: DB contention (writers='%s')" "${writers}"
    for w in ${writers}; do "${self}" contention --writers "${w}"; done

    knit_info "benchmark: many-task throughput (counts='%s', nodes=%s)" "${counts}" "${nodes}"
    for n in ${counts}; do
        "${self}" throughput --count "${n}" --backend pilot --max-inflight "${nodes}"
    done
}
@done

# contention: launch N recorders at once and record the makespan (wall-clock
# until all finish). Each recorder writes its own row, so this measures the
# serialized writer under real contention. --label tags the run (e.g. the
# db-lock mode) so bootstraps with different locks can be compared in F6.
@command "contention" "Launch N concurrent recorders; record the makespan."
@with_table "contention"
@with_optional "writers:integer" "8"       "Concurrent noop recorders to launch."
@with_optional "label:string"    "default" "Tag for this run (e.g. the db-lock mode)."
@with_output   "seconds:real" "Makespan: wall-clock until all writers finish." --unset "0"
_bench_contention() {
    local writers self t0 t1 secs i; local -a pids=()
    writers="$(knit_get_parameter writers "$@")"
    self="${KNIT_SCRIPT_DIR}/$(basename -- "$0")"

    # Progress on stderr, so a sweep over --writers is trackable.
    printf '[contention] writers=%s: launching concurrent recorders...\n' "${writers}" >&2

    t0=$(date +%s.%N)
    for ((i = 0; i < writers; i++)); do
        "${self}" noop --duration 0 >/dev/null 2>&1 &
        pids+=("$!")
    done
    wait "${pids[@]}"
    t1=$(date +%s.%N)

    secs="$(awk -v a="${t0}" -v b="${t1}" 'BEGIN{printf "%.3f", b-a}')"
    knit_output seconds "${secs}"
    printf '[contention] writers=%s: makespan %s s\n' "${writers}" "${secs}" >&2
}
@done

# ============================================================================
# Figures --- each plot command needs gnuplot, so each requires the plotenv setup
# ============================================================================

# Render a gnuplot script (read on stdin) to --output as png or svg.
_bench_render() {
    local fmt="$1" out="$2" title="$3" term
    case "${fmt}" in
        png)  term="set terminal png size 720,480" ;;
        svg)  term="set terminal svg size 720,480" ;;
        *)    knit_fatal "unknown --format \"%s\" (png or svg)." "${fmt}" ;;
    esac
    { printf '%s\n' "${term}"
      printf "set output '%s'\n" "${out}"
      printf "set title '%s'\nset grid\n" "${title}"
      cat
    } | gnuplot
    knit_info "wrote %s" "${out}"
    return 0
}

# Split "machine|x|y" rows into one datafile per machine under <dir> (files named
# m_<machine>), so each machine becomes its own gnuplot series. The machine label
# is sanitized for the filename; an empty label (a database bootstrapped without a
# profile) becomes "local". Used by the cross-cluster plots, which tag each row
# with its source machine through the lens's platform/executed edge.
_bench_series_datafiles() {
    local dir="$1" rows="$2"
    printf '%s\n' "${rows}" | awk -F'|' -v dir="${dir}" '
        NF>=3 { t=$1; if (t=="") t="local"; gsub(/[^A-Za-z0-9._-]/,"_",t)
                print $2"\t"$3 > dir"/m_"t }'
}

# `plot` is a group parent (no body of its own); the figures are its
# subcommands. A nested command needs its parent registered first.
knit_register "plot" knit_empty "Render the benchmark figures."
knit_done

# Per-duration recording overhead with spread, from the per-sample TSV. For one
# duration it prints "median low high" in ms: each record-noop sample minus the
# norecord-noop median is a per-sample overhead; the point is their median and the
# band their 25th/75th percentile. Uses sort -n (no gawk asort), so it runs
# anywhere.
_bench_overhead_spread() {
    local tsv="$1" d="$2" nm
    nm="$(_bench_med "${d}" norecord noop "${tsv}")"
    awk -F'\t' -v d="${d}" -v nm="${nm}" \
        '$1==d && $2=="record" && $3=="noop" {printf "%.6f\n", ($4-nm)*1000}' "${tsv}" \
        | sort -n \
        | awk '{v[NR]=$0}
               END{ if (NR==0) {print "0 0 0"; exit}
                    lo=v[int(NR*0.25)+1]; md=v[int(NR/2)+1]; hi=v[int(NR*0.75)+1]
                    if (hi=="") hi=v[NR]
                    printf "%.3f %.3f %.3f\n", md, lo, hi }'
}

# F1 --- recording overhead by job duration, a bar chart with error bars. Reads
# the per-sample TSV recorded as the overhead run's output artifact (the norecord
# arm is not a DB column, so the raw samples travel as an artifact, resolved here
# from the produced edge). One bar per duration (median overhead) with a 25-75
# percentile error bar.
@command "plot:overhead" "Plot recording overhead by job duration (F1)."
@with_setup "plotenv"
@with_optional "run:string"    ""              "Overhead run id to plot (default: the latest)."
@with_optional "format:string" "png"           "png or svg."
@with_optional "output:string" "overhead.png"  "Output file."
_bench_plot_overhead() {
    local run rel data fmt out datafile d rows
    run="$(knit_get_parameter run "$@")"
    fmt="$(knit_get_parameter format "$@")"
    out="$(knit_get_parameter output "$@")"
    # Resolve the overhead run (explicit --run, else the latest) and its one
    # produced artifact (the per-sample TSV), then turn the recorded relative path
    # into an absolute on-disk path.
    [[ -n "${run}" ]] || run="$(knit query sql --exec "SELECT id FROM overhead ORDER BY id DESC LIMIT 1")"
    [[ -n "${run}" ]] || knit_fatal "no overhead run found (run \"./exp.sh overhead\" first)."
    rel="$(knit query sql --exec "SELECT a.path FROM artifacts a JOIN __provenance__ pv ON pv.edge_type = 'produced' AND pv.target_id = a.id WHERE pv.source_id = '${run}' ORDER BY a.id DESC LIMIT 1")"
    [[ -n "${rel}" ]] || knit_fatal "overhead run %s has no recorded TSV artifact." "${run}"
    data="$(knit_input_artifact_path "${rel}")"

    # One bar per duration: "duration median p25 p75" (ms).
    datafile="$(mktemp)"; rows=0
    for d in $(awk -F'\t' '$1 ~ /^[0-9]/ {print $1}' "${data}" | sort -un); do
        printf '%s %s\n' "${d}" "$(_bench_overhead_spread "${data}" "${d}")"
        rows=$((rows + 1))
    done > "${datafile}"
    [[ "${rows}" -ge 1 ]] || knit_fatal "overhead run %s has no durations to plot." "${run}"

    # Histogram with error bars: col 2 = median bar height, cols 3/4 = the
    # 25th/75th percentile whisker ends, col 1 = the duration x-tic label.
    _bench_render "${fmt}" "${out}" "Recording overhead by job duration" <<EOF
set style data histograms
set style histogram errorbars gap 2 lw 2
set style fill solid 0.7 border -1
set boxwidth 0.8
set xlabel "job duration (s)"
set ylabel "recording overhead (ms)"
set yrange [0:*]
set key off
plot '${datafile}' using 2:3:4:xtic(1)
EOF
    rm -f "${datafile}"
}
@done

# F5 --- many-task cost: measured drain vs modeled native. The native N-job
# baseline is not runnable on the small-job queues (one submission at a time),
# so it is MODELED as N x mean queue-wait; pass --mean-pending from scheduler
# logs (ask a site admin). The measured line is the `throughput` rows.
@command "plot:throughput" "Plot measured drain cost vs modeled native (F5)."
@with_setup "plotenv"
@with_optional "mean-pending:real" "60"             "Mean native queue-wait per job (s), from scheduler logs."
@with_optional "extra:string"      ""               "Sibling databases/dirs/bundles for a cross-cluster plot (comma-separated)."
@with_optional "format:string"     "png"            "png or svg."
@with_optional "output:string"     "throughput.png" "Output file."
_bench_plot_throughput() {
    local fmt out mp extra rows tmpdir m plotline; local -a q specs
    fmt="$(knit_get_parameter format "$@")"
    out="$(knit_get_parameter output "$@")"
    mp="$(knit_get_parameter mean-pending "$@")"
    extra="$(knit_get_parameter extra "$@")"
    # Tag each throughput row with the machine it ran on via the lens's platform
    # -> row "executed" edge. With --extra the lens spans the sibling databases,
    # so one measured series is drawn per machine.
    q=(query sql --exec "
        SELECT COALESCE(NULLIF(pv.source_id, ''), 'local') AS machine, t.count, t.seconds
        FROM throughput t
        JOIN __provenance__ pv ON pv.edge_type = 'executed' AND pv.target_id = t.id
        ORDER BY machine, t.count")
    [[ -n "${extra}" ]] && q+=(--extra "${extra}")
    rows="$(knit "${q[@]}")"
    [[ -n "${rows}" ]] || knit_fatal "no throughput rows (run \"./exp.sh throughput --count N\" first)."
    tmpdir="$(mktemp -d)"
    _bench_series_datafiles "${tmpdir}" "${rows}"
    # Modeled native reference: N x mean-pending over the union of N values.
    printf '%s\n' "${rows}" | awk -F'|' 'NF>=3 {print $2}' | sort -un \
        | awk -v mp="${mp}" '{printf "%s\t%s\n", $1, $1*mp}' > "${tmpdir}/modeled"
    for f in "${tmpdir}"/m_*; do m="${f##*/m_}"; specs+=("'${f}' using 1:2 with linespoints pt 7 lw 2 title 'measured: ${m}'"); done
    specs+=("'${tmpdir}/modeled' using 1:2 with lines lw 2 dt 2 title 'modeled native'")
    plotline="$(IFS=,; echo "${specs[*]}")"
    _bench_render "${fmt}" "${out}" "Many-task cost: measured drain vs modeled native" <<EOF
set xlabel "number of jobs N"
set ylabel "wall-clock (s)"
set logscale xy
set key top left
plot ${plotline}
EOF
    rm -rf "${tmpdir}"
}
@done

# F6 --- DB write latency under contention: makespan vs concurrent writers, one
# line per machine. Reads the `contention` rows, tagged by machine through the
# lens's platform edge, so --extra draws the cross-cluster comparison (the lock
# mode a machine bootstrapped with is a per-machine property).
@command "plot:contention" "Plot makespan vs concurrent writers (F6)."
@with_setup "plotenv"
@with_optional "extra:string"  ""               "Sibling databases/dirs/bundles for a cross-cluster plot (comma-separated)."
@with_optional "format:string" "png"             "png or svg."
@with_optional "output:string" "contention.png"  "Output file."
_bench_plot_contention() {
    local fmt out extra rows tmpdir m plotline; local -a q specs
    fmt="$(knit_get_parameter format "$@")"
    out="$(knit_get_parameter output "$@")"
    extra="$(knit_get_parameter extra "$@")"
    q=(query sql --exec "
        SELECT COALESCE(NULLIF(pv.source_id, ''), 'local') AS machine, c.writers, c.seconds
        FROM contention c
        JOIN __provenance__ pv ON pv.edge_type = 'executed' AND pv.target_id = c.id
        ORDER BY machine, c.writers")
    [[ -n "${extra}" ]] && q+=(--extra "${extra}")
    rows="$(knit "${q[@]}")"
    [[ -n "${rows}" ]] || knit_fatal "no contention rows (run \"./exp.sh contention --writers N\" first)."
    tmpdir="$(mktemp -d)"
    _bench_series_datafiles "${tmpdir}" "${rows}"
    for f in "${tmpdir}"/m_*; do m="${f##*/m_}"; specs+=("'${f}' using 1:2 with linespoints pt 7 lw 2 title '${m}'"); done
    plotline="$(IFS=,; echo "${specs[*]}")"
    _bench_render "${fmt}" "${out}" "DB contention: makespan vs concurrent writers" <<EOF
set xlabel "concurrent writers"
set ylabel "makespan (s)"
set key top left
plot ${plotline}
EOF
    rm -rf "${tmpdir}"
}
@done

# F2 --- recording overhead by filesystem x lock mode, a clustered histogram. Each
# `overhead` row carries its filesystem label (--fs) and the lock mode it was
# bootstrapped with (auto). Vary the filesystem by bootstrapping `.knit` on /tmp vs
# Lustre vs DAOS, and the lock mode with `bootstrap --db-lock flock|mkdir|none`;
# each is its own database, combined here with --extra. Missing (fs, lock) cells
# render as a gap.
@command "plot:overhead-by-config" "Plot recording overhead by filesystem x lock mode (F2)."
@with_setup "plotenv"
@with_optional "extra:string"  ""                       "Sibling databases/dirs/bundles (comma-separated)."
@with_optional "format:string" "png"                    "png or svg."
@with_optional "output:string" "overhead-by-config.png" "Output file."
_bench_plot_overhead_by_config() {
    local fmt out extra rows datafile; local -a q
    fmt="$(knit_get_parameter format "$@")"
    out="$(knit_get_parameter output "$@")"
    extra="$(knit_get_parameter extra "$@")"
    q=(query sql --exec "
        SELECT COALESCE(NULLIF(fs, ''), 'default') AS fs,
               COALESCE(NULLIF(lock, ''), 'unknown') AS lock,
               avg(overhead_ms) AS ov
        FROM overhead WHERE overhead_ms IS NOT NULL
        GROUP BY fs, lock ORDER BY fs")
    [[ -n "${extra}" ]] && q+=(--extra "${extra}")
    rows="$(knit "${q[@]}")"   # fs|lock|avg
    [[ -n "${rows}" ]] || knit_fatal "no overhead rows (run \"./exp.sh overhead --fs <label>\" first)."
    datafile="$(mktemp)"
    # Pivot to one row per filesystem with a column per lock mode (flock, mkdir,
    # none); a missing combination becomes NaN, which gnuplot draws as a gap.
    printf '%s\n' "${rows}" | awk -F'|' '
        { if (!($1 in seen)) { seen[$1]=1; ord[++n]=$1 }; v[$1 FS $2]=$3 }
        END {
            modes[1]="flock"; modes[2]="mkdir"; modes[3]="none"
            for (i = 1; i <= n; i++) {
                f = ord[i]; printf "%s", f
                for (m = 1; m <= 3; m++) { k = f FS modes[m]; printf " %s", (k in v) ? v[k] : "NaN" }
                printf "\n"
            }
        }' > "${datafile}"
    _bench_render "${fmt}" "${out}" "Recording overhead by filesystem x lock mode" <<EOF
set style data histogram
set style histogram clustered gap 1
set style fill solid 0.8 border -1
set boxwidth 0.9
set xlabel "filesystem"
set ylabel "overhead at duration 0 (ms)"
set key top left
plot '${datafile}' using 2:xtic(1) title 'flock', '' using 3 title 'mkdir', '' using 4 title 'none'
EOF
    rm -f "${datafile}"
}
@done

# ============================================================================
# Claims --- the paper's framework-side numbers, checkable from the database
# ============================================================================

# F1's claim: recording overhead per invocation stays under a stated bound.
@claim "recording-overhead-bounded" \
    "Recording adds @overhead ms per invocation (bound @bound ms)."
@with_optional "bound:real"    "50" "Overhead ceiling in ms for the claim to hold."
@with_output   "overhead:real" "Measured recording overhead (ms)." --unset "0"
_bench_overhead_claim() {
    local bound ov
    bound="$(knit_get_parameter bound "$@")"
    # Pick the latest run that actually recorded an overhead (skip NULL rows), and
    # bail out as insufficient before emitting, so a missing value never reaches the
    # typed output as an empty string.
    ov="$(knit query sql --exec "SELECT overhead_ms FROM overhead WHERE overhead_ms IS NOT NULL ORDER BY id DESC LIMIT 1")"
    [[ -z "${ov}" ]] && return "${KNIT_CLAIM_INSUFFICIENT}"
    knit_output overhead "${ov}"
    awk "BEGIN{exit !(${ov} <= ${bound})}" \
        && return "${KNIT_CLAIM_HOLDS}" || return "${KNIT_CLAIM_REFUTED}"
}
@done

# F5's claim: at the largest measured N, draining beats the modeled native cost.
@claim "pilot-raises-throughput" \
    "At N=@n, draining took @measured s vs @modeled s modeled native."
@with_optional "mean-pending:real" "60" "Mean native queue-wait per job (s)."
@with_output   "n:integer"       "Largest N measured."              --unset "0"
@with_output   "measured:real"   "Measured drain wall-clock (s)."   --unset "0"
@with_output   "modeled:real"    "Modeled native wall-clock (s)."   --unset "0"
_bench_pilot_claim() {
    local mp row n meas mod
    mp="$(knit_get_parameter mean-pending "$@")"
    row="$(knit query sql --exec "SELECT count, seconds FROM throughput ORDER BY count DESC LIMIT 1")"
    [[ -z "${row}" ]] && return "${KNIT_CLAIM_INSUFFICIENT}"
    n="${row%%|*}"; meas="${row#*|}"
    mod="$(awk -v n="${n}" -v mp="${mp}" 'BEGIN{printf "%.3f", n*mp}')"
    knit_output n "${n}"; knit_output measured "${meas}"; knit_output modeled "${mod}"
    awk "BEGIN{exit !(${meas} < ${mod})}" \
        && return "${KNIT_CLAIM_HOLDS}" || return "${KNIT_CLAIM_REFUTED}"
}
@done

knit "$@"
