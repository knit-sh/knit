# CNN image-classifier example

Companion to **[Part III of the knit tutorial](../../docs/source/tutorial/part3.rst)**,
which explains what each command does and why. This README is just the run sheet:
the commands in order, and what changes per platform. Built around the `cifar-cnn`
classifier ([knit-sh/image-classifier-example](https://github.com/knit-sh/image-classifier-example)).

Tested on Aurora, Polaris, Perlmutter, Improv, and a laptop (CPU, no GPU).

## Per-platform settings

Fill `<profile>`, `<account>`, and `<setup>` from this table:

| Platform | `bootstrap --profile` | `--account` | `setup -- <setup>` |
|---|---|---|---|
| Laptop (no GPU) | *(omit)* | *(omit)* | `cnnenv-cpu` |
| Improv (CPU) | `anl/improv` | (your allocation) | `cnnenv-cpu` |
| Polaris (NVIDIA A100) | `anl/polaris` | (your allocation) | `cnnenv-cuda` |
| Aurora (Intel XPU) | `anl/aurora/xpu` | (your allocation) | `cnnenv-xpu` |
| Perlmutter (NVIDIA A100) | `nersc/perlmutter/gpu` | (your allocation) | `cnnenv-cuda` |

`sbank` can be run on Improv, Polaris, and Aurora to list your available allocations.
`iris` does the same on Perlmutter.

Fill the scheduler flags `<sched>` (use `--nodes 1` for the smoke test, `--nodes 2`
or more for the pilots, up to each platform's limit for their respective queues):

| Platform | smoke + grid sweep | ax campaign (long) |
|---|---|---|
| Improv | `--queue debug --walltime 01:00:00` | `--queue compute --walltime 06:00:00` |
| Polaris | `--queue debug --walltime 01:00:00` | `--queue preemptable --walltime 06:00:00` |
| Aurora | `--queue debug --walltime 01:00:00` | `--queue debug-scaling --nodes 4 --walltime 01:00:00` |
| Perlmutter | `--queue debug --walltime 01:00:00` | `--queue regular --walltime 06:00:00` |

Notes:
- **Perlmutter**: add `--db-lock mkdir` to `bootstrap` (GPFS home; `flock` fails from
  compute nodes), and use a GPU allocation. Will not work on a CPU allocation (
  or use `cnnenv-cpu` as `<setup>`).
- **Polaris / Aurora**: `debug`/`debug-scaling` cap at 1 h, so a long ax campaign
  will be killed — just resubmit the pilot to resume (see below), or raise `--nodes`
  to run more trials per hour.

## Run (cluster)

```bash
# 1. provision
./exp.sh bootstrap --profile <profile> --account <account>

# 2. dataset
./exp.sh fetch --name cifar -- cifar --uncompress

# 3. environment (accelerator-matched; the instance is always named cnnenv)
./exp.sh setup --name cnnenv -- <setup>

# 4. smoke test: one training run (use --nodes 1 in <sched>)
./exp.sh submit <sched> --setup cnnenv -- train --data cifar --epochs 1

# 5. grid sweep in a pilot — resubmit the submit line to resume after a kill
./exp.sh sweep -- prepare --group grid --setup cnnenv --backend pilot --nodes 1 \
    -- train --data cifar --num-blocks '{2,3,4}' --kernel-size '{3,5}'
./exp.sh submit <sched> -- sweep-pilot --group grid
./exp.sh inspect --group grid

# 6. Bayesian optimization in a pilot — resubmit to resume
./exp.sh ax prepare --campaign tune --objective val_accuracy --maximize \
    --max-trials 40 --sobol-trials 8 --seed 1 \
    -- submit --setup cnnenv -- train --data cifar \
       --num-blocks @domain --base-channels @domain --kernel-size @domain \
       --dropout @domain --activation @domain --residual @domain \
       --lr @domain --batch-size @domain
./exp.sh submit <sched> -- tune-pilot --campaign tune
./exp.sh inspect --group tune
./exp.sh ax show --campaign tune
```

`sweep-pilot` sizes its concurrency to the allocation automatically; `tune-pilot`
does not, so pass `--max-inflight <N>` (match `<N>` to `--nodes`) if you use more
than its default of 4. Monitor jobs with `./exp.sh job list` and
`./exp.sh job status --id <uuid>`.

## Run (laptop)

No scheduler and no pilots. Omit `--profile`/`--account`, use `cnnenv-cpu`, drop the
`<sched>` flags, and run the sweep and campaign locally instead of in a pilot:

```bash
./exp.sh bootstrap
./exp.sh fetch --name cifar -- cifar --uncompress
./exp.sh setup --name cnnenv -- cnnenv-cpu
./exp.sh submit --setup cnnenv -- train --data cifar --epochs 1

# grid sweep: prepare without --backend pilot, then drain locally
./exp.sh sweep -- prepare --group grid --setup cnnenv -- train \
    --data cifar --num-blocks '{2,3,4}' --kernel-size '{3,5}'
./exp.sh submit drain --group grid
./exp.sh inspect --group grid

# ax campaign: run the loop directly instead of in a pilot
./exp.sh ax prepare --campaign tune --objective val_accuracy --maximize \
    --max-trials 40 --sobol-trials 8 --seed 1 \
    -- submit --setup cnnenv -- train --data cifar \
       --num-blocks @domain --base-channels @domain --kernel-size @domain \
       --dropout @domain --activation @domain --residual @domain \
       --lr @domain --batch-size @domain
./exp.sh ax optimize --campaign tune
./exp.sh inspect --group tune
```
