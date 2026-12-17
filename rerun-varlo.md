
## Re-running varlociraptor on atomized freebayes candidates

`varlo_atomize_rerun.sh` redoes the varlociraptor calling of the sarek 3.11.0 run
(`2026-10/sarek-311`) with one deliberate change: the freebayes candidate VCF is
atomized before varlociraptor sees it. Everything else is reused from that run.

### Why

freebayes reports adjacent in-phase variants as one haplotype block, e.g.
`chr1:5 ACGT>ATGA` (two SNVs in one record). varlociraptor expects atomic
candidates, i.e. one allele per record — freebayes is the only caller for which
sarek does **not** pass `--atomic-candidate-variants` to
`varlociraptor preprocess` (`conf/modules/varlociraptor.config`), because that
flag only disables SNV/MNV realignment; it does not decompose alleles. So the
decomposition has to happen in the VCF.

`bcftools norm --atomize` is applied to the candidate VCF and the script then
**verifies** the result before anything consumes it: a record whose REF and ALT
are equally long and longer than 1 bp is a leftover block, and the run aborts if
any survive. The same check runs when an already atomized file is reused, so a
stale VCF cannot slip through.

### What is recomputed, what is reused

In the subworkflow only the last three steps actually consume the candidate VCF;
everything before them is either BAM-based or a merge that does not normalise:

| Step | Uses the candidate VCF | This script |
|---|---|---|
| `FILL_SCENARIO_FILE` (yte render) | no | reuses `*.scenario.varlociraptor.yaml` |
| `VARLOCIRAPTOR_ESTIMATEALIGNMENTPROPERTIES` | no (BAM only) | reuses `*.alignment-properties.json` |
| `MERGE_GERMLINE_SOMATIC_VCFS` | no (bcftools merge, not norm) | reuses `*.freebayes.merged.vcf.gz` |
| `RBT_VCFSPLIT` | yes, but only chunking | skipped; one chunk is semantically identical |
| **`VARLOCIRAPTOR_PREPROCESS`** | **yes** | **redone**, with `--atomic-candidate-variants` |
| **`VARLOCIRAPTOR_CALLVARIANTS`** | **yes** (observations) | **redone** |
| **`VARLOCIRAPTOR_FILTERFDR`** | **yes** (the calls) | **redone** |
| `SORT_CALLED_CHUNKS` / `SORT_FINAL_VCF` | — | done, same `bcftools sort` |

Alignment properties describe the CRAM (read length, insert size, mapping
quality), not the variants, so they are reused as published. The same holds for
the rendered scenario, which already carries the samplesheet values (`XX` →
female, contamination 0.2 for the tumor). Chunking exists only to parallelise
preprocessing, so dropping `rbt vcf-split` changes nothing but the number of jobs.

### Usage

```bash
cd /mnt/lustre/groups/nahnsen/nahbu450/pm4onco/2026-06/qbic-final-data
./varlo_atomize_rerun.sh images      # locates the sarek singularity images
./varlo_atomize_rerun.sh check       # validates the inputs of all four cases
./varlo_atomize_rerun.sh sbatch-all  # one SLURM job per case
./varlo_atomize_rerun.sh status      # job state + tail of each log
```

`sbatch-all` covers the four cases of the run: the somatic pairs
`tumor-wes_vs_normal-wes` and `tumor-ffpe_vs_normal-ffpe`, and the germline cases
`normal-wes` and `normal-ffpe`. It submits one job per case rather than computing
on the login node, prints the job id of each submission and records them in
`atomization/submitted.txt`.

Defaults are `cpu1`, 8 CPUs, 23 h, and **no `--mem`**.

That last one is deliberate. `cpu2-hm` is not a bigger machine, it is the queue
the m3c profile selects when a task asks for more than 460 GB — so requesting
470 GB is what puts these jobs behind high-priority work. sarek's 470 GB is also
not a measurement: it is the request it makes for a `PREPROCESS_*` task, and
`sarek` sets `varlociraptor_chunk_size = 15`, so that figure was sized for 1/15
of the exome. It says nothing about a whole-exome job.

Omitting `--mem` means Slurm reserves nothing and charges the job for what it
actually uses, which is what you want while the real figure is unknown. Read it
off the first finished job (`sacct -j <id> --format=JobID,MaxRSS,Elapsed`) and
then set a cap:

```bash
SBATCH_MEM=64G ./varlo_atomize_rerun.sh sbatch-all
```

If a job dies `OUT_OF_MEMORY` on `cpu1`, move it rather than guessing:
`SBATCH_PARTITION=cpu2-hm SBATCH_MEM=200G` (that request alone routes it there).

### Troubleshooting

Jobs that vanish from `squeue` immediately have already exited. `status` shows the
state from `sacct` and the last lines of each log; the log's own first lines say
which node it ran on, whether `singularity` was found and what the images look
like, so the cause is usually visible there. The three failures seen so far:

- `Requested time limit is invalid` — `cpu2-hm` rejects more than 24 h; the
  default is now 23 h.
- `cannot resolve CRAM '<case>_vs_<case>'` in a job whose banner says
  `(germline)` — a somatic case was submitted as germline. The kind is now
  attached to each case in one place (`case_specs`), and the submitted job's
  label prints it, so a mismatch is visible at submission time.
- `singularity: NOT on PATH` in the log — Lmod was not sourced in the batch
  shell. The script tries `/etc/profile.d/lmod.sh`, `modules.sh` and
  `/usr/share/lmod/lmod/init/bash`, then `module load singularity`/`apptainer`;
  if all fail, set `VARLO_SIF`/`BCFTOOLS_SIF` to images that exist and run
  `pull` on the login node first.
- `image ... No such file or directory` — the images were never resolved. Run
  `./varlo_atomize_rerun.sh images` on the login node; the symlinks it creates in
  `sif/` are then reused by every job, and `sbatch-all` resolves them before
  submitting rather than letting four jobs fail on their own.

Images are found by the sha256 inside Nextflow's cache filename
(`...-sha256-47-4788613cdc...-data.img`), which identifies them without opening
the file; only if that fails does the script execute candidates and ask for
`--version`. The directory Nextflow used is worth knowing because it is neither
`NXF_SINGULARITY_CACHEDIR` nor the results directory: it is
`<work-dir>/singularity`, i.e. a sibling of the results dir such as
`2026-10/sarek-311/sarek-311-work/singularity`. The script searches that,
`$HOME/.apptainer`, `$HOME/.singularity`, `APPTAINER_CACHEDIR`,
`SINGULARITY_CACHEDIR`, `NXF_SINGULARITY_CACHEDIR` and `sif/`.

`sbatch-all` validates all four cases before submitting, refuses to queue jobs
whose inputs are missing, and refuses to submit at all while a job for one of the
cases is still running (two jobs writing one case directory would race on the
same output files).

### Output naming

File names follow sarek's own `ext.prefix` definitions, so every intermediate can
be traced back to the process that produced it:

```
atomization/
├── tumor-wes_vs_normal-wes/
│   ├── <id>.freebayes.atomized.vcf.gz(.tbi)               bcftools norm --atomize
│   ├── <id>.freebayes.preprocess.tumor.0.bcf              VARLOCIRAPTOR_PREPROCESS
│   ├── <id>.freebayes.preprocess.normal.0.bcf             VARLOCIRAPTOR_PREPROCESS
│   ├── <id>.freebayes.call.0.bcf                          VARLOCIRAPTOR_CALLVARIANTS
│   ├── <id>.freebayes.sort.called.vcf.gz(.tbi)            SORT_CALLED_CHUNKS
│   └── <id>.freebayes.somatic.varlociraptor.vcf.gz(.tbi)  SORT_FINAL_VCF
├── sif/
│   ├── varlociraptor-8.12.0.sif                           symlinks into the Nextflow cache
│   └── bcftools_htslib-1.23.1.sif
└── logs/
    ├── <case>.job.sh                                      the sbatch script
    ├── <case>.<jobid>.log                                 slurm stdout+stderr
    ├── submitted.txt                                      job ids of the last sbatch-all
    └── <case>/commands.log                                every command, with inputs
```

sarek's prefixes also embed `${meta.chunk}`; there is one chunk here, so `.0` is
used and the `<id>.<caller>.<step>.<chunk>` shape stays intact. The germline case
writes the same names with `.germline.` instead of `.somatic.`.

Two deliberate departures, both because one directory cannot hold two files of
one name where sarek used one work dir per task:

- `SORT_CALLED_CHUNKS` is `<id>.freebayes.sort.called`. With `chunk_size = 1`
  sarek would name its output exactly like `SORT_FINAL_VCF`, so sarek's own
  `.sort` token is used to tell them apart.
- `VARLOCIRAPTOR_CALLVARIANTS` is `<id>.freebayes.call.0` (sarek:
  `<id>.freebayes.call.<chunk>`). The `.tumor`/`.normal` part of sarek's
  preprocess prefixes is kept although the chunk comes after it, since
  `tumor.0` / `normal.0` separates the two samples more readably than differing
  in the chunk digit.

Nothing is written outside `PROJECT_DIR`: everything, including the images,
lives under `atomization/`. The output roots are `ATOMI_DIR`, `LOG_DIR` and
`SIF_DIR`, deliberately not called `WORK`: `m3` predefines `WORK` in the
environment (to your group directory), so a variable of that name silently
redirected all output there.

An existing result is skipped, so a second `sbatch-all` only redoes what is
missing; `FORCE=1` recomputes everything.

### Requirements

- `singularity`/`apptainer` and the sarek images. `images` scans the Nextflow
  caches and identifies each image by asking it for its version, never by file
  name; `pull` downloads them (~240 MB) from the seqera registry instead.
- The GRCh38 reference used by the run
  (`igenomes` GATK bundle), needed for `bcftools norm -f` and by varlociraptor.
- The recalibrated CRAMs under `preprocessing/recalibrated/<sample>/`; these are
  published by sarek, no work-dir archaeology needed.

Overridable environment: `PROJECT_DIR ATOMI_DIR LOG_DIR SIF_DIR SAREK_OUT
VARLO_DIR CRAM_DIR CAND_DIR FASTA SOM_EVENTS GERM_EVENTS FDR FORCE VARLO_SIF
BCFTOOLS_SIF SBATCH_PARTITION SBATCH_MEM SBATCH_TIME SBATCH_CPUS`. `NO_CONTAINER=1` runs the
plain binaries from `PATH` instead of the images.
