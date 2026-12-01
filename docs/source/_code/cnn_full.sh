#!/bin/bash

# doc-check: source-only
#
# The complete Part III experiment in one file: three accelerator-matched uv
# setups that install the cifar-cnn classifier (all providing the role
# "cnnenv"), a cifar resource, the train job with its full eight-parameter
# search space and a honored-or-fail --device input, the cifar-cnn-train app it
# launches through `knit run`, the two pilot jobs --- sweep-pilot (drains a
# prepared grid, resumable) and tune-pilot (runs an ax campaign) --- and an
# inspect command that ranks a group's runs by accuracy. This is the final state
# of the experiment built up over Steps 1--9.
#
# Source-only: training needs uv, the dataset, and real compute, pilots need a
# scheduler, and "ax optimize" drives a real Ax environment, none of which run in
# plain CI, so check-docs only syntax-checks this file. Behavior was validated
# end to end during development; the ax loop's convergence is covered live by the
# 40_ax_optimize integration test.

source knit.sh

# uv and ax ship as plugins. Importing uv adds the uv environment manager the
# setups use; importing ax adds the `ax` optimizer commands (ax imports uv too).
knit_import uv
knit_import ax

knit_set_program_description \
    "Tune a CNN image classifier on CIFAR-10 with a sweep and Bayesian optimization."

# --- Setups -----------------------------------------------------------------
# cnnenv is a Python environment with cifar-cnn installed and a PyTorch build
# matched to the machine's accelerator. Only where PyTorch comes from differs
# between machines, so that difference is expressed as THREE declarative uv
# setups that all provide the same ROLE "cnnenv". The train job requires the
# role, not a named setup, so whichever one a site builds satisfies it. Each pins
# TMPDIR to the node-local /tmp so PyTorch DataLoader worker sockets stay within
# the 108-byte AF_UNIX path limit (a long cluster TMPDIR overflows it);
# knit_setup_env_set writes it into the setup's .activate.sh.
#
# cnnenv-cpu / cnnenv-cuda are HERMETIC: @with_uv_env takes an inline pyproject
# that pins torch+torchvision to the matching PyTorch wheel index
# (download.pytorch.org/whl/<cpu|cu121>) via [tool.uv.index], and uv resolves the
# whole stack on a managed Python --- reproducible on any machine. cifar-cnn
# comes from its git repository pinned to the immutable tag @v1.0.0.
# START setup-cpu
@setup "cnnenv-cpu" "cifar-cnn in a hermetic uv env with CPU PyTorch (wheel index)."
@with_uv_env <<'TOML'
[project]
name = "cnnenv"
version = "0.0.0"
requires-python = ">=3.11"
dependencies = [
    "torch",
    "torchvision",
    "pillow",
    "cifar-cnn @ git+https://github.com/knit-sh/image-classifier-example.git@v1.0.0",
]

[tool.uv.sources]
torch = { index = "pytorch" }
torchvision = { index = "pytorch" }

[[tool.uv.index]]
name = "pytorch"
url = "https://download.pytorch.org/whl/cpu"
explicit = true
TOML
@provides_setup_role "cnnenv"
_cnnenv_cpu_setup() { knit_setup_env_set TMPDIR /tmp; }
@done
# END setup-cpu

# cnnenv-cuda is the NVIDIA twin of cnnenv-cpu: the same hermetic pyproject with
# the CUDA wheel index (cu121) in place of cpu.
@setup "cnnenv-cuda" "cifar-cnn in a hermetic uv env with CUDA PyTorch (wheel index)."
@with_uv_env <<'TOML'
[project]
name = "cnnenv"
version = "0.0.0"
requires-python = ">=3.11"
dependencies = [
    "torch",
    "torchvision",
    "pillow",
    "cifar-cnn @ git+https://github.com/knit-sh/image-classifier-example.git@v1.0.0",
]

[tool.uv.sources]
torch = { index = "pytorch" }
torchvision = { index = "pytorch" }

[[tool.uv.index]]
name = "pytorch"
url = "https://download.pytorch.org/whl/cu121"
explicit = true
TOML
@provides_setup_role "cnnenv"
_cnnenv_cuda_setup() { knit_setup_env_set TMPDIR /tmp; }
@done

# cnnenv-xpu (Aurora) is LAYERED: torch+torchvision+XPU come from the site
# `frameworks` module (loaded by the machine profile). @with_uv_layered builds
# the venv --system-site-packages on that module's Python, and @with_uv_no_deps
# installs cifar-cnn without pulling a PyPI torch over the module's XPU build.
# START setup-xpu
@setup "cnnenv-xpu" "cifar-cnn layered on the Aurora frameworks module (Intel XPU)."
@with_uv_specs "cifar-cnn @ git+https://github.com/knit-sh/image-classifier-example.git@v1.0.0"
@with_uv_layered
@with_uv_no_deps
@provides_setup_role "cnnenv"
_cnnenv_xpu_setup() { knit_setup_env_set TMPDIR /tmp; }
@done
# END setup-xpu

# --- Resource ---------------------------------------------------------------
# A CIFAR dataset, downloaded and unpacked by `knit fetch`. The default URL is
# CIFAR-10; override it to fetch CIFAR-100 as a second instance.
@resource "cifar" "A CIFAR dataset, downloaded and unpacked (default: CIFAR-10)."
@with_url "https://github.com/knit-sh/image-classifier-example/releases/download/datasets-v1/cifar-10-python.tar.gz"
@done

# --- Type: device -----------------------------------------------------------
# A validated enum for the compute device, so `--device foo` is refused up front
# and describe / --help list the choices. "auto" (the first value) is the default.
@enum "device" "auto" "cpu" "cuda" "xpu"

# --- Job: train -------------------------------------------------------------
# Trains one architecture and records its validation accuracy. Every searchable
# parameter carries a --domain; dataset and epochs are fixed. It requires the
# ROLE "cnnenv", so any of the three setups above satisfies it. --device is a
# recorded input, forwarded to the program and honored-or-fail (an explicit
# cuda/xpu stops the run if absent, so a run never silently falls back to CPU).
# val_accuracy is declared --unset "0": the body's "${acc:-0}" fallback on a
# failed parse is recorded as SQL NULL, not a misleading zero.
@job "train" "Train the CNN and record its validation accuracy."
@with_setup    "cnnenv"
@with_resource "data:cifar" "Name of the fetched CIFAR instance (match --dataset)."
@with_optional "dataset:string"        "cifar10" "Dataset to train on: cifar10 or cifar100."
@with_optional "num-blocks:integer"    "3"       "Convolution blocks (max 5)."            --domain '[1..5]'
@with_optional "base-channels:integer" "32"      "Channels in the first block."           --domain '{16,32,64}'
@with_optional "kernel-size:integer"   "3"       "Convolution kernel size."               --domain '{3,5}'
@with_optional "dropout:real"          "0.3"     "Dropout before the classifier head."    --domain '[0.0..0.5]'
@with_optional "activation:string"     "relu"    "Activation function."                   --domain '{relu,gelu,leaky-relu}'
@with_optional "residual:string"       "false"   "Residual skip connections."             --domain '{false,true}'
@with_optional "lr:real"               "0.001"   "Initial learning rate."                 --domain '[0.0001..0.1]' --log
@with_optional "batch-size:integer"    "128"     "Mini-batch size."                       --domain '{32,64,128,256}'
@with_optional "epochs:integer"        "3"       "Training epochs (not searched)."
@with_optional "device:device"         "auto"    "Requested compute device ($(knit_enum_values device ", ")); explicit cuda/xpu fails if absent."
@with_output   "val_accuracy:real" "Final-epoch validation accuracy (%)." --unset "0"
_train_job() {
    local datadir model out acc
    datadir="$(knit_resource_path "$(knit_get_parameter data "$@")")"
    model="${KNIT_JOB_PREFIX%/}/model.pt"

    # Launch the training through `knit run` as the cifar-cnn-train app, one rank
    # on the job's allocated node (not a bare `cifar-cnn` call), so the work lands
    # on the assigned node --- essential under a pilot, where the sub-job body
    # runs on the launch node. --residual is passed through verbatim; the app
    # turns it into the bare flag.
    out="$(knit run --procs 1 --procs-per-node 1 -- cifar-cnn-train \
        --model         "${model}" \
        --datadir       "${datadir}" \
        $(knit_forward_parameter_as --dataset       dataset       "$@") \
        $(knit_forward_parameter_as --num-blocks    num-blocks    "$@") \
        $(knit_forward_parameter_as --base-channels base-channels "$@") \
        $(knit_forward_parameter_as --kernel-size   kernel-size   "$@") \
        $(knit_forward_parameter_as --dropout       dropout       "$@") \
        $(knit_forward_parameter_as --activation    activation    "$@") \
        $(knit_forward_parameter_as --residual      residual      "$@") \
        $(knit_forward_parameter_as --lr            lr            "$@") \
        $(knit_forward_parameter_as --batch-size    batch-size    "$@") \
        $(knit_forward_parameter_as --epochs        epochs        "$@") \
        $(knit_forward_parameter_as --device        device        "$@"))"

    # The app recorded val_accuracy on its own row; re-emit it here so the
    # objective also lives on the `train` row, where the sweep ranks it, ax reads
    # it, and `inspect` joins on it.
    acc="$(grep -oE 'RESULT val_accuracy=[0-9.]+' <<<"${out}" | tail -1 | cut -d= -f2)"
    knit_output "val_accuracy" "${acc:-0}"
}
@done

# --- App: cifar-cnn-train ---------------------------------------------------
# The unit `knit run` places on a node: one `cifar-cnn train`. The train job
# launches it (rather than calling cifar-cnn directly) so the work lands on the
# node the scheduler --- or a pilot's daemon --- assigned to the job: a pilot
# sub-job's body runs on the pilot's LAUNCH node, and only work launched through
# `knit run` reaches the node set aside for it. It takes one rank, inherits the
# job's cnnenv setup (so cifar-cnn is on PATH), records val_accuracy on its own
# row, and prints the metric line on stdout for the job to read back.
@app "cifar-cnn-train" "Train the CNN on the assigned node and record its accuracy."
@with_required "model:string"           "Absolute path for the trained model (the job supplies one)."
@with_required "datadir:string"         "Absolute path of the staged dataset directory."
@with_optional "dataset:string"        "cifar10" "Dataset to train on: cifar10 or cifar100."
@with_optional "num-blocks:integer"    "3"       "Convolution blocks (max 5)."
@with_optional "base-channels:integer" "32"      "Channels in the first block."
@with_optional "kernel-size:integer"   "3"       "Convolution kernel size."
@with_optional "dropout:real"          "0.3"     "Dropout before the classifier head."
@with_optional "activation:string"     "relu"    "Activation function."
@with_optional "residual:string"       "false"   "Residual skip connections (true or false)."
@with_optional "lr:real"               "0.001"   "Initial learning rate."
@with_optional "batch-size:integer"    "128"     "Mini-batch size."
@with_optional "epochs:integer"        "3"       "Training epochs."
@with_optional "device:device"         "auto"    "Requested compute device ($(knit_enum_values device ", "))."
@with_output   "val_accuracy:real" "Final-epoch validation accuracy (%)." --unset "0"
_cifar_cnn_train_app() {
    # Report where the launcher placed this rank (on stderr, so it stays out of
    # the metric line the job captures on stdout).
    printf 'cifar-cnn-train running on host: %s\n' "$(hostname)" >&2

    # Train, merging stderr into stdout and teeing to stderr so progress streams
    # live while the full output is captured for parsing. --residual is a bare
    # flag: its true/false becomes the flag's presence or absence.
    local out acc
    out="$(cifar-cnn train \
        $(knit_forward_parameter_as --model         model         "$@") \
        $(knit_forward_parameter_as --dataset       dataset       "$@") \
        $(knit_forward_parameter_as --data          datadir       "$@") \
        $(knit_forward_parameter_as --num-blocks    num-blocks    "$@") \
        $(knit_forward_parameter_as --base-channels base-channels "$@") \
        $(knit_forward_parameter_as --kernel-size   kernel-size   "$@") \
        $(knit_forward_parameter_as --dropout       dropout       "$@") \
        $(knit_forward_parameter_as --activation    activation    "$@") \
        $(knit_forward_flag_as "--residual" "" residual "$@") \
        $(knit_forward_parameter_as --lr            lr            "$@") \
        $(knit_forward_parameter_as --batch-size    batch-size    "$@") \
        $(knit_forward_parameter_as --epochs        epochs        "$@") \
        $(knit_forward_parameter_as --device        device        "$@") \
        2>&1 | tee -a /dev/stderr)"

    acc="$(grep -oE 'RESULT val_accuracy=[0-9.]+' <<<"${out}" | tail -1 | cut -d= -f2)"
    knit_output "val_accuracy" "${acc:-0}"
    printf 'RESULT val_accuracy=%s\n' "${acc:-0}"
}
@done

# --- Job: sweep-pilot -------------------------------------------------------
# Drains a prepared sweep inside one allocation, resuming across walltime
# windows: job reconcile -> job reset -> submit drain. All three are no-ops on a
# clean first run, so the body behaves the same whether it starts or resumes a
# sweep; to finish a sweep a kill cut short, submit the same pilot again. The
# drain's --max-inflight is sized to the pilot's node count (one single-node
# `train` per node) so the whole allocation works at once.
@job "sweep-pilot" "Drain a prepared sweep inside one pilot allocation."
@without_setup
@with_pilot
@with_optional "group:string" "grid" "Sweep group to drain."
_sweep_pilot_job() {
    local group nodes
    group="$(knit_get_parameter group "$@")"
    nodes="$(knit_job_hostnames | wc -l)"
    knit job reconcile --group "${group}"
    knit job reset     --group "${group}"
    knit submit drain  --group "${group}" --max-inflight "${nodes}"
}
@done

# --- Job: tune-pilot --------------------------------------------------------
# Runs an ax campaign inside one allocation; resuming is resubmitting at the
# same campaign.
@job "tune-pilot" "Optimize an ax campaign inside one pilot allocation."
@without_setup
@with_pilot
@with_optional "campaign:string" "tune" "Name of a prepared ax campaign to optimize."
@with_optional "max-inflight:integer" "4" "Trials to keep in flight on the pilot's nodes."
_tune_pilot_job() {
    knit ax optimize \
        $(knit_forward_parameter_as --campaign     campaign     "$@") \
        $(knit_forward_parameter_as --max-inflight max-inflight "$@")
}
@done

# --- Command: inspect -------------------------------------------------------
# Rank a group's training runs by validation accuracy without a hand-written SQL
# JOIN. `knit query graph` follows the provenance PATH instead: the `call` edge
# from each group `jobs` row (submit's row, carrying the --group label) to the
# `train` body row that recorded the parameters and val_accuracy. Binding the
# edge as `c` lets the same query project computed columns too: `round()` tidies
# `lr`, and the call edge's `end_time - start_time` is the run's wall-time in
# seconds. (`group` is a SQL keyword, so it is backtick-quoted in the Cypher.)
# START inspect
@command "inspect" "Rank a group's training runs by validation accuracy."
@with_optional "group:string" "tune" "Sweep group or campaign name to rank (e.g. grid, tune)."
_inspect_cmd() {
    local group
    group="$(knit_get_parameter group "$@")"
    knit query graph --format column --header --exec "
        MATCH (j:jobs)-[c:call]->(t:train)
        WHERE j.\`group\` = '${group}'
        RETURN t.num_blocks   AS nb,
               t.kernel_size   AS ks,
               t.base_channels AS bc,
               t.batch_size    AS bs,
               t.activation    AS act,
               round(t.lr, 4)  AS lr,
               t.val_accuracy  AS acc,
               round(c.end_time - c.start_time, 1) AS secs
        ORDER BY t.val_accuracy DESC"
}
@done
# END inspect

knit "$@"
