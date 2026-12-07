# Changelog

All notable changes to Knit are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.0] - 2026-12-07

A large feature release built around a new **plugin system** (which lets Spack,
uv, and the Ax Bayesian-optimization engine live outside core), a shared
**parameter-search engine** (sweeps and optimization), richer **job lifecycle**
management (pilot jobs, retry, reconcile, lifecycle timestamps), new
**provenance** surfaces (history, claims), **setup roles**, and a **self-contained
bootstrap** that provisions its own tools. It also contains one deliberate
public-API break; see below.

### ⚠ Breaking changes

- **`knit_with_output` drops its positional default.** The signature is now
  `knit_with_output "name:type" "description" [--unset <value>]`. An output the
  body never emits with `knit_output` records SQL `NULL` (the honest "not
  produced") instead of a fabricated default; declare `--unset <value>` only when
  a fixed fallback is genuinely meaningful. Every in-repo call site and plugin was
  migrated. (#26)

### Added

- **Plugin system** — `knit_import <plugin>[@<ref>]` imports external plugins
  pinned by tag, branch, or commit, with a lockfile for reproducible resolution.
  (#9)
- **Environment-manager API** — a pluggable interface for setup environment
  backends, so environment managers (e.g. uv) can ship as plugins. (#10)
- **Pilot jobs** — `knit submit` from inside a pilot allocation is routed to an
  in-allocation `knit-pilotd` daemon, so many jobs share one allocation. (#12)
- **Search core** — a shared parameter-search engine (`--domain` descriptors and
  parameter-space declaration) underpinning both sweeps and optimization. (#13)
- **`knit sweep`** — an exhaustive cartesian-product proposer over the search
  core; adds the `--no-record` parameter modifier and `--fill` policies. (#16)
- **`knit history show`** — a replayable record of root invocations (invoked and
  resolved argv, with formats, filters, and annotation). (#24)
- **Claims** — `@claim` / `knit claim check`: verifiable, recorded assertions
  about an experiment, rendered as English statements and stored for audit. (#25)
- **Parameterized setups** — setups can declare and receive parameters. (#22)
- **Setup roles** — a setup can declare a role with `knit_provides_setup_role`
  (or the `@provides_setup_role` shorthand), and a `--setup` dependency is
  satisfied by type *or* by provided role. (#34)
- **Job lifecycle timestamps** — each `jobs` row records `prepared_at`,
  `submitted_at`, `started_at`, and `ended_at`; `job status` shows them in local
  time. (#40)
- **`knit remove claim`** — erase recorded claim evaluations. (#47)
- **`job cancel` bulk selection** — select by `--id` / `--group` / `--type` and
  cancel every matching non-terminal job in one call. (#49)
- **`prepare --backend`** — choose the scheduler backend when preparing a job.
  (#29)
- **PALS launcher support** — `knit run` derives the rank count from
  `PALS_NRANKS` (and otherwise from the dispatcher's known proc count).
- **`--walltime none`** — opt out of a wall-clock limit on the local/none/pilot
  backends. (#19)
- **Live progress bar** for `knit submit drain` (and `ax optimize`). (#20)
- **CLI primitives** enabling the above: invocation-args editing for
  before-callbacks (`knit_get_invocation_args` / `knit_set_invocation_args` /
  `knit_set_parameter`), `knit_copy_function` / `knit_rename_function` for
  wrapping registered functions, parameter/flag forwarding helpers (#37),
  `KNIT_LAST_COMMAND_UUID` / `KNIT_LAST_COMMAND_TABLE` (and `KNIT_LAST_RUN_*`)
  handles for the last recorded row (#36), and `knit_github_download_asset` for
  fetching release assets.
- **History eligibility controls** — `knit_with_history` / `knit_without_history`
  mark which commands are replayable, decoupled from provenance; builtins were
  audited for correct history and provenance membership. (#32)
- **Tutorial Part 3** and **ax-model documentation**. (#18, #23)

### Changed

- **Self-contained bootstrap** — bootstrap now builds SQLite from source and
  downloads jq by default, so an experiment carries its own tools to compute
  nodes; opt into a symlink to the system binary with `--use-system-sqlite` /
  `--use-system-jq`. A shared **tool cache** reuses already-provisioned tool
  sources and builds across experiments. (#38)
- **Selectable DB write-lock** — `bootstrap --db-lock flock|mkdir|none` picks the
  database write-lock mechanism for lock-hostile filesystems; a re-run bootstrap
  can switch it. (#31)
- **Spack is now a plugin** rather than part of core; import it with
  `knit_import spack@<ref>`. (#11)
- **knit-ax enablement** — core changes so the external knit-ax
  Bayesian-optimization plugin works against the search core. (#17)
- **Qualified axis names** — search axes now carry command-qualified identity
  (e.g. `submit.nodes` vs `myjob.nodes`), fixing collisions when a bare
  `--option` name appears on both sides of a dispatcher. (#21)
- **Database migrations are additive-only** — a migration never drops or retypes
  a column; it back-fills new columns with `NULL`. This removes data loss when a
  parameter is removed and later re-added.
- **`knit query`** renders SQL `NULL` deliberately per output mode (empty for
  `csv`/`tabs`/`ascii`, native `null` for `json`, literal `NULL` for display
  modes), overridable with `--nullvalue <text>`. (#26)
- **Non-primary MPI ranks make no database access** — only the primary rank
  reads or writes the database, so a many-rank run issues no concurrent DDL or
  row writes. (#50)
- **Slurm queue emission** — a profile chooses whether a queue becomes
  `--partition` or `--qos` via `scheduler.queue_as`. (#28)
- **Performance** — fewer forks when sourcing `knit.sh` (#33) and a faster
  `prepare` (#30).

### Fixed

- **Job reset / retry** — `knit job reset` and `submit drain --retry` re-queue
  killed or failed jobs back to the prepared state. (#14)
- **Job reconcile** — `knit job reconcile` (and `submit drain --reconcile`)
  corrects stuck running/submitting rows by querying the scheduler (#15); it also
  recovers jobs stranded at `submitted` when the queue is flushed (#54), and PBS
  treats an exiting (`E`) job as terminal in the verdict (#52).
- **Scale/concurrency** — `knit run` fatals when a multi-rank launch cannot
  derive this rank's identity (#46), and a command's table is ensured only on the
  recording rank to avoid concurrent DDL at scale.
- **Pilot control socket** — bound on a node-local filesystem and kept within the
  AF_UNIX `sun_path` length limit. (#27)
- Framed-run output is written straight to the durable trace file, so it survives
  a crash. (#53)
- Bootstrap aborts cleanly when the default setup fails, instead of printing a
  second, redundant fatal on top of the setup's own message.
- `remove` resolves a job `--type` / `--failed` from the `jobs` table and
  normalizes the type. (#41)
- `rocrate` feeds row/edge/file data to jq off the command line to avoid
  `ARG_MAX`. (#44)
- `set`: guard `_knit_set_find` against a never-created set. (#48)
- `submit` surfaces the scheduler's error message on a rejected submission.
- `fetch` cleans up a partial instance when a download is interrupted by a signal.
- Portability: probe curl for `--retry-all-errors`, and tolerate a profile's
  incidental non-zero exit when sourcing a platform.
- Logging prints dash-leading messages literally (`printf --`).
- PBS: enable job history so fast-completing jobs don't burn the 30-second grace
  period.

## [0.1.1] - 2026-09-23

- Performance: multiple changes to speed up Knit. (#8)
- `prepare`: proper axis support for job arguments. (#7)
- `submit drain`: new command to drain prepared jobs. (#6)
- `remove`: fix `--name`/`--type` and add `--failed`. (#5)
- `query`: `--queue auto` selection based on profile constraints. (#3)
- Various bug fixes (dangling run row on app failure, unclean fatal when the
  default setup fails to build, subcommands hidden before bootstrap).

## [0.1.0] - 2026-09-14

- Initial tagged release: the Knit CLI framework (nested commands, typed
  parameters, logging), SQLite-backed run recording, setups, Spack integration,
  and scheduler/launcher detection.

[0.2.0]: https://github.com/knit-sh/knit/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/knit-sh/knit/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/knit-sh/knit/releases/tag/v0.1.0
