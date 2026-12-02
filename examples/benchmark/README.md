# knit benchmark

A self-contained benchmark of knit's framework overhead and many-task behavior.

It measures:

| What | Commands |
|---|---|
| recording / provenance overhead | `noop`, `noop_np`, `overhead` |
| many-task cost | `task`, `throughput`, `drain-pilot` |
| database contention | `contention` |
| the whole suite in one batch job (cluster) | `benchmark` |

Figures are drawn by the `plotenv` setup, which installs **gnuplot** through uv
(the [`gnuplot-wheel`](https://pypi.org/project/gnuplot-wheel/) package ships a
self-contained gnuplot binary, so no system gnuplot is needed and the same
version renders on every machine — the DAOS experiments use gnuplot too). Each
`plot` command requires that setup.

The benchmark is **self-recording**: `overhead` stores its medians and its raw
per-sample TSV as a recorded artifact, every measured command records a row, and
the `plot` and `claim` commands read those back — so a reviewer re-derives every
figure and claim from the shipped provenance database.

## Figures

Each plot command renders `png` (default) or `svg`. All require `--setup plotenv`.

| Command | Reads | Draws |
|---|---|---|
| `plot overhead` | the latest `overhead` run's TSV artifact (`--run`) | recording overhead by job duration (bar chart, 25-75% error bars) |
| `plot overhead-by-config` | the `overhead` rows' `fs`/`lock` (`--extra`) | overhead by filesystem × lock mode |
| `plot throughput` | the `throughput` rows + `--mean-pending` (`--extra`) | measured drain vs modeled native |
| `plot contention` | the `contention` rows (`--extra`) | makespan vs concurrent writers |

`plot overhead-by-config`, `plot throughput`, and `plot contention` read the
database, so they take `--extra` to span sibling clusters/configs (see below).
`plot overhead` reads one run's recorded TSV artifact (resolved from the produced
edge; `--run <id>`, default the latest run), so a cross-machine comparison points
it at each machine's run rather than using `--extra`.

## Run (laptop / any machine)

No scheduler needed; the many-task side drains locally.

```bash
# 1. provision + the plotting environment
./exp.sh bootstrap
./exp.sh setup --name plotenv -- plotenv

# 2. recording overhead A/B (run on a quiet machine). ~20 min at these settings,
#    dominated by the 10 s duration; the TSV is recorded as the run's artifact, so
#    plot overhead finds it. --reps / --durations trade runtime for resolution;
#    progress prints on stderr.
./exp.sh overhead --reps 30 --durations "0.1 1 10"
./exp.sh plot overhead --setup plotenv --output overhead.png

# 3. many-task cost (local drain), one row per N — a sweep over --count. Each child
#    drains N tasks back-to-back (--max-inflight 1 keeps the children serial);
#    N=1000 is a few minutes (scales with N).
./exp.sh sweep --max-inflight 1 -- throughput --count '{10,100,1000}' --max-inflight 8
./exp.sh plot throughput --setup plotenv --mean-pending 60 --output throughput.png

# 4. database contention, one row per writer count — another sweep (quick: a few
#    seconds each).
./exp.sh sweep --max-inflight 1 -- contention --writers '{1,2,4,8,16,32}'
./exp.sh plot contention --setup plotenv --output contention.png

# 5. claims — re-derive the headline numbers from the database
./exp.sh claim check -- recording-overhead-bounded --bound 50
./exp.sh claim check -- pilot-raises-throughput --mean-pending 60
```

## Run (cluster)

No interactive session is needed: one batch job runs the whole benchmark inside a
single allocation. The `benchmark` job is a pilot, so its many-task drain submits
tasks to the in-allocation daemon instead of nesting scheduler submissions, while
the overhead and contention sweeps run on the allocation's head node.

```bash
./exp.sh bootstrap --profile <profile> --account <account>
./exp.sh setup --name plotenv -- plotenv

# One batch job = the whole benchmark (overhead + contention + many-task).
# ~30-45 min on 4 nodes at the default settings; poll with `./exp.sh job status`.
./exp.sh submit <sched> --nodes 4 -- benchmark
```

When it finishes, every table (and the overhead run's TSV artifact) is recorded;
draw the figures straight from the database:

```bash
./exp.sh plot overhead   --setup plotenv --output overhead.png
./exp.sh plot throughput --setup plotenv --mean-pending <seconds> --output throughput.png
./exp.sh plot contention --setup plotenv --output contention.png
```

To run the many-task drain on its own (for example to resume a killed run), use
the lower-level `drain-pilot` job against a pre-prepared task group:

```bash
./exp.sh sweep -- prepare --group bench --backend pilot -- task --index "[1..1000]"
./exp.sh submit <sched> --nodes 4 -- drain-pilot --group bench   # resubmit to resume after a kill
```

### The native baseline is modeled, not run

The native "submit N jobs" baseline is not runnable at scale on the small-job
queues (`debug`, `debug-scaling` accept one submission at a time) — which is itself
the argument for pilots. So the `plot throughput` native line is **modeled** as `N × mean queue-wait`.
Get the mean per-job pending time (and its spread) for the queue from a site admin
(historical scheduler logs) and pass it:

```bash
./exp.sh plot throughput --setup plotenv --mean-pending <seconds> --output throughput.png
```

## Cross-cluster figures

The point of the benchmark is to compare machines, and the DB-backed plots draw
that comparison directly. Run the benchmark on each machine (each bootstrapped with
its own `--profile`, which stamps the machine's **platform** label into its
database), then bring each machine's database to one host and pass them with
`--extra`:

```bash
# On an aggregation host, with each machine's experiment directory (or a bundle)
# collected under ./clusters/<machine>/ :
./exp.sh plot throughput --setup plotenv \
    --extra clusters/polaris,clusters/aurora,clusters/perlmutter,clusters/improv \
    --mean-pending 60 --output throughput.png

./exp.sh plot contention --setup plotenv \
    --extra clusters/polaris,clusters/aurora,clusters/perlmutter,clusters/improv \
    --output contention.png
```

`--extra` takes a comma-separated list; each entry is a directory (its
`.knit/knit.db` is used), a database file, or a `bundle` archive. The plot's query
spans the current database plus every `--extra` source over one read-only lens,
and tags each row with the machine that produced it through the lens's
`platform`→row `executed` edge — so each machine becomes its own line. With no
`--extra` the same command draws the single local machine. (A machine shows as
`local` only if it was bootstrapped without a `--profile`.)

The overhead figure is drawn per run from that run's recorded TSV artifact, so it
does not use `--extra`: run `plot overhead --run <id>` against each machine's
overhead run, or just `plot overhead` on each machine for its own figure.

## Overhead by filesystem × lock mode

`plot overhead-by-config` shows how the recording overhead moves with the `.knit` filesystem and the DB
write-lock mode — the knob that matters on a parallel `$HOME` (NERSC DVS rejects
`flock`; `mkdir` is the portable fallback). Each configuration is a separate
bootstrap, so each is its own database, combined with `--extra`:

```bash
# One experiment dir per (filesystem, lock mode): put .knit on the target FS and
# bootstrap with the lock mode. Run `overhead` with a --fs label; the lock mode is
# captured automatically from the database's metadata.
#   e.g. under /tmp with flock, Lustre with flock/mkdir, DAOS with mkdir/none ...
./exp.sh bootstrap --db-lock flock           # in a dir whose .knit is on, say, Lustre
./exp.sh overhead --fs lustre                # ~20 min; records the overhead row + TSV artifact

# Then, from one host with the per-config dirs collected:
./exp.sh plot overhead-by-config --setup plotenv \
    --extra cfg/tmp-flock,cfg/lustre-flock,cfg/lustre-mkdir,cfg/daos-none \
    --output overhead-by-config.png
```

The figure is a clustered histogram: one group per filesystem, one bar per lock
mode (`flock`, `mkdir`, `none`); a combination you did not measure is drawn as a
gap.

## Notes

- **Compute node, not login.** The overhead numbers are only meaningful away from a
  shared login node.
- **Perlmutter:** add `--db-lock mkdir` to `bootstrap` (its GPFS `$HOME` rejects
  `flock` from compute nodes).
- **Contention across lock modes.** `contention` takes a `--label` so runs from
  bootstraps with different `--db-lock` modes can be compared; on a parallel `$HOME`
  this is where the lock mode matters.
- **Timing clock.** The driver times with `date +%s.%N` (the target machines run
  bash 4.4, which has no `$EPOCHREALTIME`) and calibrates the `date` fork cost once,
  subtracting it per sample.
- **gnuplot terminals.** The plots render `png` (libgd) or `svg`. `gnuplot-wheel`
  has no `pngcairo`, so `png` is the gd terminal.
