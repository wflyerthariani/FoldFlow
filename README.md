# FoldFlow — Protein Design Pipeline

A Nextflow DSL2 pipeline for de novo protein design: generate backbones, design sequences for
them, then fold those sequences back and score how well they match.

![FoldFlow pipeline](foldflow-pipeline-simple.png)

Each stage holds interchangeable tools that **all run on every item** — they are peers, not a
switch. Each stage's outputs are mixed into one channel that the next stage consumes.

| Stage | Tools (all run) | In | Out |
|-------|-----------------|----|-----|
| 1 · Backbone generation | RFdiffusion, BoltzGen | PDB | PDB + `.fixed_regions` |
| 2 · Sequence design | ProteinMPNN, LigandMPNN | PDB + `.fixed_regions` | FASTA |
| 3 · Validation | AlphaFold 2, AlphaFold 3 | FASTA | PDB + JSON scores |

With the defaults, one input structure produces 6 backbones, 24 designed sequences and
48 predictions — 66 tasks in total. `foldflow-pipeline.png` is a detailed version of the diagram
above, showing the channel passed at each hand-off.

## Quick Start

### Prerequisites

- Nextflow >= 24.04.0
- Singularity/Apptainer (or Docker)
- An NVIDIA GPU. BoltzGen needs compute capability >= 7.0; AlphaFold 3 needs >= 8.0.
- Model weights and sequence databases for the tools you intend to run (see
  [Pointing the pipeline at your system](#pointing-the-pipeline-at-your-system)).

### Run

```bash
nextflow run main.nf \
  --input_pdb 6px6.pdb \
  --output_prefix my_design \
  --outdir results \
  -profile singularity
```

`--input_pdb` is required; the run fails immediately without it.

### Check your setup first

A stub run exercises the whole workflow — every process, channel and publish path — without
GPUs, containers or model weights. Use it to confirm the wiring before committing real compute:

```bash
nextflow run main.nf -profile test -stub-run --input_pdb 6px6.pdb
```

## How configuration works

There are exactly two places to configure this pipeline, and nothing needs editing anywhere else:

1. **Nextflow config** — pipeline-level parameters and anything about *how* jobs run (executor,
   resources, containers, publish paths). Set these on the command line, in a `-params-file`, or
   in your own config passed with `-c`. You never have to edit a tracked file.
2. **`configs/*.yaml`** — one file per module, holding that tool's own settings and the paths on
   *your* system where its weights and databases live.

Inside the YAML files, **keys beginning with `_` are read by the Nextflow module itself** — host
paths, container images, data directories. The module bind-mounts these into the container
automatically. Every other key is passed through to the underlying tool.

To use a different YAML without editing the shipped one, point the module at yours:

```bash
nextflow run main.nf --input_pdb in.pdb \
  --alphafold3_config_path /my/configs \
  --alphafold3_config_name AlphaFold3.yaml
```

Every module takes the same pair: `<module>_config_path` and `<module>_config_name`.

## Pipeline parameters

| Parameter | Default | Description |
|-----------|---------|-------------|
| `input_pdb` | *(none — required)* | Target structure to design against |
| `output_prefix` | `design` | Names the results subfolder and is embedded in output filenames |
| `outdir` | `./results` | Output directory |
| `publish_dir_mode` | `copy` | How results are published (`copy`, `symlink`, `link`, …) |
| `rfdiff_num_designs` | *(from YAML)* | Overrides RFdiffusion's `_num_outputs` for one run |
| `boltzgen_num_designs` | *(from YAML)* | Overrides BoltzGen's `_num_outputs` |
| `mpnn_num_sequences` | *(from YAML)* | Overrides ProteinMPNN's `_num_outputs` |
| `ligandmpnn_num_sequences` | *(from YAML)* | Overrides LigandMPNN's `_num_outputs` |
| `alphafold_num_predictions` | *(from YAML)* | Overrides AlphaFold 2's `_num_outputs` |
| `alphafold3_num_predictions` | *(from YAML)* | Overrides AlphaFold 3's `_num_outputs` |
| `rfdiff_config_path` / `_name` | `configs/` · `RFdiffusion.yaml` | Which YAML configures RFdiffusion |
| `boltzgen_config_path` / `_name` | `configs/` · `Boltzgen.yaml` | …BoltzGen |
| `mpnn_config_path` / `_name` | `configs/` · `MPNN.yaml` | …ProteinMPNN |
| `ligandmpnn_config_path` / `_name` | `configs/` · `LigandMPNN.yaml` | …LigandMPNN |
| `alphafold_config_path` / `_name` | `configs/` · `AlphaFold.yaml` | …AlphaFold 2 |
| `alphafold3_config_path` / `_name` | `configs/` · `AlphaFold3.yaml` | …AlphaFold 3 |

> How much each tool produces is set in its own YAML, not here — see
> [How many outputs each tool produces](#how-many-outputs-each-tool-produces). These
> parameters exist only to override a YAML value for a single run, and default to unset.

## How many outputs each tool produces

Each module's YAML carries a `_num_outputs` key saying how much that tool contributes.
**Setting it to 0 switches the tool off** — it is handed an empty channel, never runs, and
the other tool in its stage carries on.

| File | `_num_outputs` counts | Default |
|------|----------------------|---------|
| `configs/RFdiffusion.yaml` | Backbones, one per design index | 3 |
| `configs/Boltzgen.yaml` | Backbones, one per design index | 3 |
| `configs/MPNN.yaml` | Sequences per backbone | 2 |
| `configs/LigandMPNN.yaml` | Sequences per backbone | 2 |
| `configs/AlphaFold.yaml` | Predictions per sequence (0 or 1) | 1 |
| `configs/AlphaFold3.yaml` | Predictions per sequence (0 or 1) | 1 |

The two backbone tools are independent: RFdiffusion at 5 and BoltzGen at 2 gives 7 backbones.
The pipeline emits as many design indices as the greediest tool needs, and each tool takes
only the first `_num_outputs` of them.

```yaml
# configs/Boltzgen.yaml - run RFdiffusion only
_num_outputs: 0
```

```yaml
# configs/AlphaFold.yaml - validate with AlphaFold 3 alone
_num_outputs: 0
```

Every count also has a parameter for overriding it without editing the YAML, which is how
the `test` profile pins its numbers:

```bash
nextflow run main.nf --input_pdb in.pdb -profile singularity \
  --boltzgen_num_designs 0 --alphafold_num_predictions 0
```

With all counts at their defaults, one input structure gives 6 backbones, 24 sequences and
48 predictions. Setting both backbone tools to 0 produces nothing and logs a warning.

> `_num_outputs` is separate from `_num_designs` in `configs/Boltzgen.yaml`, which is how many
> designs BoltzGen generates inside a single task — leave that at 1.

## Pointing the pipeline at your system

These are the values a new installation has to supply. All of them live in `configs/*.yaml`, and
each is bind-mounted into the container for you. The paths shipped in this repository point at one
particular cluster — replace them with your own.

| File | Key | What it must point at |
|------|-----|----------------------|
| `RFdiffusion.yaml` | `_schedule_dir` | RFdiffusion noise schedules |
| | `_model_dir` | RFdiffusion checkpoints |
| | `_editables_dir` | Base used for the two defaults above; defaults to the project directory |
| `Boltzgen.yaml` | `_model_dir` | BoltzGen weights; mounted at `/models` and used as the Hugging Face cache |
| `MPNN.yaml` | `path_to_model_weights` | Leave empty to use the weights inside the container |
| | `model_name` | Which ProteinMPNN checkpoint, e.g. `v_48_020` |
| `LigandMPNN.yaml` | `checkpoint_ligand_mpnn` | Checkpoint path; the default is inside the container |
| | `_model_weights_path` | Only needed if weights live outside the container |
| `AlphaFold.yaml` | `_data_dir` | AlphaFold 2 genetic databases |
| | `_cuda_lib_dir` | Host CUDA libraries, if the container needs them |
| | `_jax_platform` | `cuda`, or `cpu` to force CPU |
| `AlphaFold3.yaml` | `_container` | The AlphaFold 3 SIF you built (see below) |
| | `_db_dir` | AlphaFold 3 genetic databases |
| | `_model_path` | AlphaFold 3 weights file |

Tool behaviour (template dates, presets, sampling temperature, diffusion samples, contigs, entity
specs) is set by the non-`_` keys in the same files.

### Containers

Five of the six modules name a public image, which Nextflow pulls on first use. To use an image you
have already pulled — or a local SIF on a machine with no outbound network — override it per
process in your own config. Nothing in the modules needs changing:

```groovy
// my-site.config
process {
    withName: 'RFDIFFUSION' { container = '/opt/sif/rfdiffusion.sif' }
    withName: 'PROTEINMPNN' { container = '/opt/sif/proteinmpnn.sif' }
}
singularity {
    enabled   = true
    autoMounts = true
    runOptions = '--nv'          // required for GPU access
    cacheDir  = '/scratch/$USER/singularity'
}
```

```bash
nextflow run main.nf --input_pdb in.pdb -profile singularity -c my-site.config
```

AlphaFold 3 is the exception: it has no public image, so its container comes from `_container` in
`configs/AlphaFold3.yaml`.

### Executor and resources

`conf/base.config` sets resources by label (`process_gpu`, `process_high_memory`, …) and
`conf/modules.config` sets them per process along with publish paths. Override either from your own
`-c` config rather than editing them:

```groovy
process {
    executor = 'slurm'
    queue    = 'gpu'
    withLabel: 'process_gpu'  { cpus = 16; memory = '128.GB'; time = '12.h' }
    withName:  '.*:ALPHAFOLD3' { clusterOptions = '--gres=gpu:a100:1' }
}
```

Built-in profiles: `test`, `singularity`, `docker`, `podman`, `shifter`, `charliecloud`, `conda`,
`mamba`, `arm`, `debug`, `slurm`. `conf/slurm.config` is a generic SLURM starting point. Profiles
named after a specific cluster are examples, not something you need.

> A `withName` selector in an executor config that is spelled **exactly** the same as one in
> `conf/modules.config` *replaces* that block instead of merging with it, silently dropping its
> publish paths and retries. Match on the qualified name — `'.*:ALPHAFOLD3'` — to merge instead.

### AlphaFold 3 container

DeepMind publishes no AlphaFold 3 image, and their Dockerfile needs root, so the image is built
locally. On a host with Singularity and internet access:

```bash
bash modules/local/alphafold3/build_container.sh [OUTPUT_SIF]
```

The script reproduces DeepMind's Dockerfile without root: it pulls a base image that already has
the required apt packages as a writable sandbox, builds HMMER and AlphaFold 3 inside it, then packs
the result into a SIF. Expect roughly 30 minutes and ~15 GB of scratch space. Then set `_container`
in `configs/AlphaFold3.yaml`.

Model parameters must be requested from Google and are subject to their terms of use; they are not
redistributed here. If your weights directory holds both `af3.bin` and `af3.bin.zst`, only the file
named in `_model_path` is staged, since AlphaFold 3 otherwise prefers the compressed one.

## Run summary

Every run writes `results/<output_prefix>/<output_prefix>_summary.csv` — one row per
prediction, carrying its ancestry, its scores, and the path to every product on its chain.
It is built by `SUMMARISE_PREDICTION`, one task per prediction, merged with `collectFile()`.

| Column group | Columns |
|---|---|
| Ancestry | `design_id`, `prediction_id`, `backbone_tool`, `backbone_index`, `sequence_tool`, `sequence_index`, `predictor`, `lineage` |
| Structure scores | `plddt_mean`, `ranking_score`, `top_model`, `ptm`, `iptm`, `fraction_disordered`, `has_clash` |
| Sequence scores | `mpnn_score`, `mpnn_global_score`, `mpnn_seq_recovery`, `mpnn_confidence`, `mpnn_ligand_confidence`, `sequence_length`, `sequence` |
| Products | `backbone_pdb`, `sequence_fasta`, `predicted_structure`, `scores_file` |

`plddt_mean` is the one score directly comparable across predictors: it is read from the
B-factor column, where AlphaFold 2 writes pLDDT natively and AlphaFold 3 writes it via the
mmCIF `B_iso` field. **`ranking_score` is AlphaFold 3 only** — AlphaFold 2 ranks by mean
pLDDT on a 0–100 scale while AlphaFold 3's is a composite on 0–1, so putting both in one
column would make the table unsortable. For AlphaFold 2 rows, `top_model` names the model it
ranked first and `scores_file` points at the full per-model breakdown.

Sequence-level columns differ by tool: ProteinMPNN reports `mpnn_score`, `mpnn_global_score`
and `mpnn_seq_recovery`; LigandMPNN reports `mpnn_confidence`, `mpnn_ligand_confidence` and
`mpnn_seq_recovery`. Blanks mean that tool does not report that metric.

Sort by any score to rank the run:

```bash
column -s, -t < results/design/design_summary.csv | less -S
python3 -c "
import csv
rows = list(csv.DictReader(open('results/design/design_summary.csv')))
best = sorted((r for r in rows if r['ranking_score']),
              key=lambda r: float(r['ranking_score']), reverse=True)
for r in best[:5]:
    print(r['ranking_score'], r['prediction_id'], r['predicted_structure'])
"
```

> Because AlphaFold 2's filenames omit the sequence-design tool (see *Known issues*), the two
> AlphaFold 2 rows that differ only by which MPNN produced the sequence point at the **same**
> `predicted_structure` file — one overwrote the other on publish. Their scores are still
> distinct and correct. AlphaFold 3 rows are unaffected.

## Output

```
results/
├── <output_prefix>/
│   ├── rfdiffusion/      # *_rfdiffusion.pdb, *.fixed_regions
│   ├── proteinmpnn/      # {lineage}_mpnn_{n}_proteinmpnn.fa
│   ├── ligandmpnn/       # {lineage}_mpnn_{n}_ligandmpnn.fa
│   ├── alphafold/        # ranked_*.pdb, timings JSON
│   └── alphafold3/       # model_*.pdb/.cif, confidences JSON, ranking CSV
├── boltzgen/             # see Known issues — should sit under <output_prefix>/
└── pipeline_info/        # execution report, timeline, trace, DAG
```

### Reading a filename

Every tool appends its own tag, so a final structure records the whole path that produced it:

```
model_boltzgen_3_mpnn_1_ligandmpnn_alphafold_1_alphafold3.pdb
      └──┬─────┘ └──┬─┘ └────┬────┘           └────┬─────┘
    backbone tool   │   sequence tool        predictor
    + design index  └── which sampled sequence
```

This lineage travels in the `meta` map through the whole workflow, so any output traces back
without opening a log.

## Repository layout

```
├── main.nf                          # entry point: reads input, fans out design indices
├── nextflow.config                  # pipeline params and profiles
├── workflows/foldflow.nf            # stage wiring and per-tool gating
├── lib/ToolConfig.groovy            # reads _num_outputs from the module YAMLs
├── modules/local/
│   ├── rfdiffusion/                 # each: main.nf, environment.yml, main.nf.test
│   ├── boltzgen/
│   ├── proteinmpnn/
│   ├── ligandmpnn/
│   ├── alphafold/
│   ├── alphafold3/                  # + build_container.sh
│   └── summarise/                   # builds the run summary CSV
├── conf/
│   ├── base.config                  # resources by label
│   ├── modules.config               # per-process publish paths and resources
│   ├── slurm.config                 # generic SLURM executor
│   └── test.config                  # test profile
├── configs/                         # per-module YAML — your paths go here
│   ├── RFdiffusion.yaml
│   ├── Boltzgen.yaml
│   ├── MPNN.yaml
│   ├── LigandMPNN.yaml
│   ├── AlphaFold.yaml
│   └── AlphaFold3.yaml
├── bin/
│   ├── reformat_fixed_residues.py   # RFdiffusion TRB -> .fixed_regions
│   ├── split_mpnn_fastas.py         # one sequence per FASTA
│   ├── fasta_to_af3_json.py         # FASTA -> AlphaFold 3 input JSON
│   ├── summarise_prediction.py      # one summary row per prediction
│   └── yaml_to_args.py              # YAML -> CLI flags
└── tests/
    ├── run_tests.sh                 # entry point for all tiers
    ├── test_helpers.py              # unit tests for bin/
    ├── test_config.py               # containers, weights and databases reachable
    ├── test_stub.py                 # whole-workflow stub output
    ├── pipeline.nf.test             # nf-test end-to-end suite
    └── data/                        # shared fixtures for the nf-test suites
```

## Adding a tool to a stage

The pattern is identical at every stage, and is how AlphaFold 3 joined the validation layer
alongside AlphaFold 2:

1. Add `include { NEWTOOL } from '../modules/local/newtool/main'` in `workflows/foldflow.nf`.
2. Call `NEWTOOL(<the stage's shared input channel>)` beside the existing tools.
3. Mix its outputs into that stage's combined channel so downstream stages see one stream.
4. Add a `withName: 'NEWTOOL'` block in `conf/modules.config` for its publish path and resources.

To drop a tool from a run without deleting it, set `ext.when = false` on its `withName` block.

## Known issues

- **AlphaFold 2 outputs overwrite each other.** Its filenames carry the backbone lineage but not
  the sequence-design tool, so a ProteinMPNN and a LigandMPNN sequence from the same backbone
  publish to the same name. AlphaFold 3's names include the tool, so they stay distinct.
  This also makes two rows of the run summary point at one file — see *Run summary*.
- **BoltzGen publishes to `results/boltzgen/`** instead of `results/<output_prefix>/boltzgen/`,
  because of the `withName` collision described under *Executor and resources*. Matching on
  `'.*:BOLTZGEN'` in the executor config fixes it.
- **The run summary always says failed.** The `onComplete` block in `main.nf` prints
  `Execution status: failed` even on a clean run. Check the exit status instead.
- **RFdiffusion publishes a `*.trb` pattern that no longer matches anything.** The module
  converts the TRB to a `.fixed_regions` sidecar and deletes it, so that `publishDir` block
  is dead. The sidecar itself is never published — it reaches the sequence stage through the
  channel, so runs are unaffected.
- **`max_cpus`, `max_memory` and `max_time` are declared but not enforced.** No `check_max()`
  helper reads them, so passing `--max_memory` has no effect. Set resources per label or per
  process in your own `-c` config instead, as shown under *Executor and resources*.
- **`nextflow_schema.json` is absent**, so `Could not read parameters settings from JSON` is printed
  on every run and parameters are not validated. Harmless; the table above is the reference.

## Troubleshooting

On failure, read `.nextflow.log`, then the failing task's `.command.err`, `.command.log` and
`.command.sh` in its work directory — the path is printed in the error message.

**GPU not detected** — Singularity needs `runOptions = '--nv'`; Docker needs `--gpus all`.

**Container path errors** — the modules bind-mount the host paths named by the `_`-prefixed YAML
keys. Check those exist and are readable from the compute node, not just the submit node.

**AlphaFold 3 fails immediately** — the module checks its container, database directory and weights
before running, and reports which one is missing.

**Out of memory** — raise the `process_gpu` or `process_high_memory` label in your own `-c` config;
AlphaFold is the usual culprit on long sequences.

## Testing

Four tiers. The first three need nothing but Python and Nextflow; only `--tag gpu` needs a
GPU, a container or model weights.

```bash
./tests/run_tests.sh                    # helpers + tool setup      (~2 s)
./tests/run_tests.sh config             # just: are my tools reachable
./tests/run_tests.sh config alphafold3  # one tool
./tests/run_tests.sh stub               # whole-workflow stub run   (~1 min)
./tests/run_tests.sh nftest             # nf-test module suites, stub tags
./tests/run_tests.sh all                # everything above
```

| Tier | Covers | Needs | Time |
|------|--------|-------|------|
| `helpers` | 23 unit tests over the four `bin/` scripts — chain separators, record splitting, TRB reformatting, YAML to flags | python3 | ~2 s |
| `config` | Resolves the same YAML keys each module resolves and checks every container, weights file and database it will mount exists and is readable | python3 | instant |
| `stub` | Runs the whole workflow with placeholder commands, then asserts fan-out, filename lineage and publish paths | nextflow | ~1 min |
| `nftest` | Per-module nf-test suites: output cardinality, lineage handling, filename contracts | nf-test | ~1 min |

`config` is the one to run after moving to a new system or changing a path — it names the tool
that is not wired up and why, without queueing a job. `stub` runs in a scratch directory, so it
never touches a real run's `-resume` cache and is safe to run while one is in progress.

### nf-test module suites

Every module has a suite beside it at `modules/local/<tool>/main.nf.test`, plus a
pipeline-level suite at `tests/pipeline.nf.test` — 28 tests, 22 of which are fast stub tests
needing no GPU, container or weights. `nf-test.config` sets `testsDir` to the repository
root, so plain `nf-test test` finds them all.

```bash
nf-test test --tag stub                 # all 22 fast tests          (~110 s)
nf-test test                            # everything, including gpu  (slow)
nf-test test --tag gpu                  # real tools only
nf-test test modules/local/boltzgen/main.nf.test            # one module, all tests
nf-test test modules/local/boltzgen/main.nf.test --tag stub # one module, fast only (~15 s)
nf-test test --tag stub --update-snapshot                   # after an intended change
```

> Several `--tag` flags are combined with OR, not AND: `--tag boltzgen --tag stub` runs
> everything tagged *either* way, not the intersection. To narrow to one module's fast tests,
> give the file path *and* `--tag stub`, as above.

| Tag | Selects |
|-----|---------|
| `stub` | Fast tests that run no tool |
| `gpu`, `full` | Real runs needing containers, weights and a GPU |
| `modules` | The six module suites |
| `pipeline` | The end-to-end suite |
| `backbone`, `sequence`, `validation` | One stage |
| `rfdiffusion`, `boltzgen`, `proteinmpnn`, `ligandmpnn`, `alphafold`, `alphafold3` | One tool |

Snapshots live beside each suite as `main.nf.test.snap` and are committed; a diff there means
an output name or shape changed. If nf-test is not on your PATH, install it with:

```bash
curl -fsSL https://code.askimed.com/install/nf-test | bash
mkdir -p ~/.local/bin && mv nf-test nf-test.jar ~/.local/bin/
```

It needs Nextflow and Java 17+ on PATH. `./tests/run_tests.sh nftest` also looks for nf-test
inside conda environments, so an `nf-core` env that already provides it is picked up without
being activated.

## Citation

- RFdiffusion — Watson et al., *Nature* 2023
- BoltzGen — https://github.com/HannesStark/boltzgen
- ProteinMPNN — Dauparas et al., *Science* 2022
- LigandMPNN — Dauparas et al.; https://github.com/dauparas/LigandMPNN
- AlphaFold 2 — Jumper et al., *Nature* 2021
- AlphaFold 3 — Abramson et al., *Nature* 2024; see also the AlphaFold 3 terms of use

## License

MIT License
