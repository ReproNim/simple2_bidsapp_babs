# BABS scripts for the NIDM BIDS Apps

This repository runs three NIDM-emitting BIDS Apps — [FreeSurfer](https://github.com/ReproNim/freesurfer-nidm_bidsapp), [ANTs](https://github.com/ReproNim/ants-nidm_bidsapp), and [MRIQC](https://github.com/ReproNim/mriqc-nidm_bidsapp) — over a DataLad study dataset on a SLURM cluster, using [BABS](https://github.com/PennLINC/babs) to manage one job per subject.

Each app has a thin wrapper script; everything they share lives in `babs_common.sh`. A wrapper takes a site through the whole launch sequence in one command: it finds the container image, builds a DataLad container dataset, fills in the app's YAML config, runs `babs init`, and submits one SLURM job per subject. You then wait for the jobs, resubmit any preemption casualties, and harvest the results with the study's own post-processing script.

```bash
./freesurfer-nidm_babs_script.sh Caltech study-ABIDE
```

This exact pipeline produced the 38-subject Caltech FreeSurfer derivative in `study-ABIDE/site-Caltech/derivatives/babs-freesurfer-nidm` (a run made before projects were named by version), so every step below is validated end to end.

## The SIMPLE2 repositories

The SIMPLE2 NIDM work spans these repositories. Input records go in at one end, the apps add their results to them, and this repository runs the apps at scale:

| Repository | Role |
|---|---|
| [simple2_bids2nidm](https://github.com/sensein/simple2_bids2nidm) | Converts the BIDS datasets (and, for ABIDE, the phenotypic tables) into the NIDM records the apps start from. Its output is copied into the study dataset, which keeps each site's records in one folder per PyNIDM release, `derivatives/nidm_<version>` (`nidm_5.0.0` for the current images). |
| [freesurfer-nidm_bidsapp](https://github.com/ReproNim/freesurfer-nidm_bidsapp) | FreeSurfer `recon-all` with NIDM output; its converter is [segstats_jsonld](https://github.com/yibeichan/segstats_jsonld). |
| [ants-nidm_bidsapp](https://github.com/ReproNim/ants-nidm_bidsapp) | ANTs joint label fusion with NIDM output; its converter is [ants_seg_to_nidm](https://github.com/yibeichan/ants_seg_to_nidm). |
| [mriqc-nidm_bidsapp](https://github.com/ReproNim/mriqc-nidm_bidsapp) | MRIQC image quality metrics with NIDM output; the converter ships inside the app (`src/nidm_converter`). |
| simple2_bidsapp_babs (this repository) | The BABS wrappers that run the three apps per site and write `derivatives/<app>-<version>`. |

Each app reads a subject's existing NIDM record, adds its own measurements, and writes the merged record next to its other outputs. The input records and the PyNIDM inside each container image must come from the same PyNIDM major version. Each wrapper checks this before it submits anything (`babs_require_nidm_match` in `babs_common.sh`): it reads the PyNIDM major version from a `BABS_NIDM_DERIV` folder named `nidm_<X.Y.Z>`, compares it with the PyNIDM major version the requested app version is known to ship, and stops on a mismatch. A folder with any other name is not checked. See [NIDM versions](#nidm-versions).

## How the pieces fit together

The scripts expect a study dataset laid out the way the SIMPLE2 DataLad tree is:

```
<DATALAD_SET_DIR>/<study>/site-<SITE>/
├── sourcedata/raw          # the BIDS input dataset
├── derivatives/nidm_5.0.0  # existing per-subject NIDM records the apps augment
├── derivatives/<app>-<version>  # <- a run creates this (the BABS project)
└── code/post_babs.sh       # the study's harvest script (see Post-processing)
```

Three kinds of storage are involved, and they are deliberately separate:

- **The study tree** (`DATALAD_SET_DIR`) holds the inputs and receives the finished BABS project. This is the durable, shared location.
- **Scratch** (`SCRATCH_DIR_*`) holds each run's working copy of the config, the container DataLad dataset, and the run log. Disposable after harvest.
- **Compute space** (`SCRATCH_DIR_COMPUTE`) is where the individual SLURM jobs clone, run, and zip their results. BABS cleans up after successful jobs.

## Prerequisites (one-time setup)

### 1. BABS — must be installed from git main, not PyPI

The configs here use the configurable BIDS-study layout from [PennLINC/babs PR #369](https://github.com/PennLINC/babs/pull/369) (`analysis_path: "."`, inputs under `sourcedata/`, RIA stores under `.babs/`). That PR is merged upstream, but the latest release (0.5.4) predates it — and the failure mode on any released babs is nasty: the three layout keys are **silently ignored**, `babs init` succeeds, and you get a legacy-layout project with no error, which the harvest script then can't process.

```bash
micromamba create -n babs -f environment_hpc.yml -y
micromamba activate babs
pip install "babs @ git+https://github.com/PennLINC/babs.git@ea5d6f0"
babs --version    # expect: babs v0.5.5.dev32+gea5d6f023
```

There is no 0.5.5 release, tag or branch to look for. babs derives its version from git tags, so an install from `main` reports the next release as a dev version, `0.5.5.devN+g<sha>`. `ea5d6f0` is the commit these scripts were last run against; later `main` should also work but is untested here.

(`environment_hpc.yml` ships in this repo; it is BABS's own HPC environment file.) The wrappers activate the `babs` env by name — set `BABS_ENV` in `.env` if you called yours something else — and refuse to run if the active babs predates 0.5.5, so a stale env fails loudly rather than building a broken project. Do not bypass that check. If it reports 0.5.4 after the install above, the install went into a different env from the one the wrappers activate: activate `$BABS_ENV` and reinstall with `--force-reinstall`. Once a release containing the layout exists, plain `pip install babs` will do.

### 2. Cluster software

Apptainer (or Singularity) for running the containers, and `git-annex` — the wrappers load the `apptainer` module themselves; git-annex comes with the micromamba env. DataLad is installed by `environment_hpc.yml`.

### 3. The container image

Images are named by version: `<app>_bidsapp-X.Y.Z.sif`, e.g. `freesurfer-nidm_bidsapp-0.1.0.sif`. Each wrapper looks for its image by exact filename in `BASE_DIR`, then in `SIF_SEARCH_DIRS` (see `.env` below); a missing image stops the run. Before copying it, the wrapper checks that apptainer can read the image and run a command in it, that the file ends where its SIF objects end, and that its `org.opencontainers.image.source` and `org.opencontainers.image.version` labels, when present, name the same app and version as the filename. After registering it, the wrapper compares the registered copy byte for byte with the source, also on reruns; a rerun whose source image is gone checks the registered copy on its own. Any failed check stops the run with a message saying what to do. Build the image from the matching app repository (each has a `Singularity` recipe and a `setup.py` helper) and drop it next to the scripts.

One variable per app picks the version, and with it the image file, the container name and the zip suffix, so outputs are always labelled with the version that produced them:

| wrapper | variable | default |
|---|---|---|
| `ants-nidm_babs_script.sh` | `ANTS_VERSION` | `0.2.4` |
| `freesurfer-nidm_babs_script.sh` | `FS_VERSION` | `0.1.4` |
| `mriqc-nidm_babs_script.sh` | `MRIQC_VERSION` | `0.1.5` |

`mriqc-nidm_babs_script.sh` also reads `MRIQC_MAX_VOXEL_SIZE` (mriqc-nidm 0.1.3 or later). When set, it passes `--max-voxel-size` to the app, which then leaves T1w/T2w images with a voxel dimension above that many mm out of MRIQC, so that one image MRIQC cannot rate does not fail the session. ABIDE II UCLA_Long needs `MRIQC_MAX_VOXEL_SIZE=2` (its `acq-hires` T1w). When unset, every T1w, T2w and bold image is rated.

When an app's outputs change, bump its version in the app repository, build the image under the new name, and change the default here; never rebuild an image under an existing version's name. An image built from the app's own build commands also records its source commit (the `org.opencontainers.image.revision` label), which the wrapper writes to the run log as `Image revision: ...`; older images log `unknown`.

### 4. A `.env` file

The wrappers source `.env` from the **current working directory**, so always run them from this repo's root. It is plain bash (no spaces around `=`), so `$HOME` and friends work. A template — replace `<scratch>` with your cluster's scratch/work filesystem and `<data>` with wherever the study's DataLad tree lives. Container images are looked up by exact filename in `BASE_DIR`, then in `SIF_SEARCH_DIRS`; a missing or damaged image stops the run:

```bash
BASE_DIR="$HOME/simple2_bidsapp_babs"                    # where you cloned this repo
SCRATCH_DIR_FS="<scratch>/simple2/fs_bidsapp_babs"       # per-app run dirs + logs
SCRATCH_DIR_ANTS="<scratch>/simple2/ants_bidsapp_babs"
SCRATCH_DIR_MRIQC="<scratch>/simple2/mriqc_bidsapp_babs"
SCRATCH_DIR_COMPUTE="<scratch>"                          # where SLURM jobs execute
DATALAD_SET_DIR="<data>/simple2_datalad"                 # root of the study tree
FS_LICENSE="$HOME/license.txt"                           # FreeSurfer runs only
SIF_SEARCH_DIRS=""                                       # optional: more dirs holding .sif images, space-separated
```

### 5. FreeSurfer license (FreeSurfer runs only)

Get a free license from [the FreeSurfer site](https://surfer.nmr.mgh.harvard.edu/registration.html) and point `FS_LICENSE` at it. The wrapper fails fast at launch — not two hours later inside every job — if the variable is unset or the file is missing.

The license cannot be baked into the container image: FreeSurfer licenses are personal (issued per registrant), and the images are shared, so embedding one would redistribute it to every user of the image, which the FreeSurfer license terms don't allow. Binding your own license at runtime is the intended mechanism.

### 6. Git access to datasets you don't own

Shared study trees are routinely operated on by people other than their owner, and git refuses that by default ("dubious ownership"). Allow the paths you'll work with:

```bash
git config --global --add safe.directory '<DATALAD_SET_DIR>/<study>/site-<SITE>'
git config --global --add safe.directory '<DATALAD_SET_DIR>/<study>/site-<SITE>/sourcedata/raw'
```

The harvest script checks this up front and prints the exact command when it's missing.

## Running

```bash
# subject-level (the default)
./freesurfer-nidm_babs_script.sh Caltech study-ABIDE
./ants-nidm_babs_script.sh Caltech study-ABIDE
./mriqc-nidm_babs_script.sh Caltech study-ABIDE

# session-level, for multi-session datasets
./freesurfer-nidm_babs_script.sh Brown study-ADHD200 session
```

The container call that BABS generates always passes `participant` as the analysis level, for session-level projects too; the session is selected by `--session-label`. The three apps here accept `participant` together with `--session-label` and run that one session (ants-nidm redirects to its session pipeline). What differs is a run on multi-session data without a session label: freesurfer-nidm exits with an error, and mriqc-nidm logs a warning and merges all sessions into one subject-level `nidm.ttl`. Under BABS a session-level project always passes the label, so this matters only for a run outside BABS or for a subject-level project over multi-session data.

Where things land:

- **BABS project** (the deliverable): `<DATALAD_SET_DIR>/<study>/site-<SITE>/derivatives/<app>-<version>`, for example `derivatives/ants-nidm-0.2.4`. The version is the app version that selects the image (`ANTS_VERSION`, `FS_VERSION`, `MRIQC_VERSION`), with dots, so the folder says what ran and a new version gets a new folder beside the old one. The name has no date: the project's own git history records when everything happened, and BABS projects can't be renamed after `babs init` (absolute paths are baked in). Runs made before this naming used `babs-<app>` or `babs-<app>-x-y-z` (for example `babs-ants-nidm`, `babs-ants-nidm-0-2-0`); to submit more of their jobs, `cd` into them and run `babs submit`. Before a run without `BABS_OUTPUT_DIR`, the wrapper looks at this app's other projects at the site (older `babs-<app>` names and other versions' `<app>-<version>` folders). One whose registered container is this run's container (e.g. `ants-nidm-bidsapp-0-2-4`) already runs this version, and the wrapper stops, naming it. So does one whose container cannot be read (as in a copy such as `babs-freesurfer-nidm_pub`): if it is not this version, set `BABS_OUTPUT_DIR` to the path the message gives. Projects of other versions are listed and kept; the new version gets its own folder beside them. Projects made before 2026-10-12 registered `<app>-bidsapp-0-1-0` whatever image they ran, so the container listed for them may not be the version they ran. If a project already exists there, the wrapper stops before copying anything and prints the ways on: `cd <project> && babs submit` to submit more of that project's jobs, or `BABS_OUTPUT_DIR` set to a new path for a new project. Anything else at that path stops the wrapper too: an empty directory, as a `babs init` that did not finish can leave, is named with the `rmdir` to remove it, and any other directory is not touched. Redoing a site is an explicit decision rather than an accident.
- **Scratch run dir**: `<SCRATCH_DIR_app>/<study>_site-<SITE>_<RUN_DATE>/` — config copy, container dataset. The name has no app version, so two versions of one app for the same site must not run at the same time on the same `RUN_DATE`: set a different `RUN_DATE` for one of them. Every run renders the config again from the template, so a rerun of the same site on the same `RUN_DATE` (once its project is removed, or with `BABS_OUTPUT_DIR`) uses this run's settings (`BABS_NIDM_DERIV`, app version, paths from `.env`); edits made by hand to the config there are replaced. Each site's run dir also holds its own container dataset, with a full copy of the image (5 to 15 GB per app). `babs init` clones the run dir's container dataset into the project without the image itself; the first `babs submit` that has jobs to submit fetches the image into the project, a second full copy, and jobs use that copy, so the run dir can be deleted once jobs have been submitted; scratch use otherwise grows with the number of sites run. A wrapper that stops before submitting, such as after a failed `babs check-setup`, leaves a project that still needs the run dir: keep it until `babs submit` has run in the project. After the run dir is deleted, the project's `containers` subdataset still names it as its source, so a fresh clone of the project can install `containers` only if the clone's own source also holds it; the project's own copy and its jobs are not affected.
- **Log**: `<SCRATCH_DIR_app>/babs_script_<study>_site-<SITE>_<RUN_DATE>_<timestamp>.log` — everything the run printed, survives your terminal

`RUN_DATE` (auto-generated as `YYMMDD`, e.g. `260827`; set by hand it may hold letters, digits, `.`, `_` and `-`, as in `261028a`) stamps only these per-attempt items — the scratch run dir, compute space, log file, and SLURM job — never the deliverable.

### Knobs

All optional, all environment variables:

| Variable | What it does |
|---|---|
| `RUN_DATE=260827` | Pin the per-attempt date stamp instead of auto-generating it. |
| `BABS_OUTPUT_DIR=/path` | Put the project somewhere other than the default `derivatives/<app>-<version>` — e.g. for a deliberate second run of a site whose project already exists. Must be an absolute path. Must be decided before `babs init`; the project cannot be renamed afterwards. |
| `BABS_SKIP_CHECK_SETUP=1` | **Currently required for every run.** `babs check-setup` crashes on the PR #369 study layout (it hardcodes a `inputs/data` path that no longer exists). The wrapper prints a reminder when it skips. Without it the project is built and nothing is submitted; submit it with `cd <project> && babs submit`, before the scratch run dir is deleted (see [Where things land](#running)). |
| `BABS_SUBMIT_COUNT=N` | Submit only the first N jobs — a controlled ramp for when an app's memory/time needs are unverified. Measure the first completions, adjust the config, then `babs submit` the rest into the same project. |
| `BABS_LIST_SUB_FILE=/path.csv` | Restrict the project to the subjects in a CSV — `sub_id` column, plus `ses_id` for session-level projects. For pilots and re-runs, and **effectively required for any site where some subjects/sessions lack the required modality**: babs does *not* apply the config's `required_files` when it builds the inclusion list ([babs#314](https://github.com/PennLINC/babs/issues/314)), so without a pre-computed list every `sub-*/ses-*` directory becomes a job, including ones with no T1w that can only fail. Build the list by globbing the raw dataset (e.g. keep pairs matching `anat/*_T1w.nii*`). |
| `MRIQC_MAX_VOXEL_SIZE=2` | mriqc-nidm only, 0.1.3 or later: pass `--max-voxel-size`, leaving T1w/T2w images with a voxel dimension above that many mm out of MRIQC. Must be a positive number. Unset: every T1w, T2w and bold image is rated. See [The container image](#3-the-container-image) for why UCLA_Long needs it. |
| `BABS_ENV=name` | Micromamba env holding babs (default `babs`). |
| `BABS_NIDM_DERIV=name` | Which NIDM derivative under `derivatives/` to augment (default `nidm_5.0.0`, which the default images need; `nidm_4.5.0` with the earlier images to reproduce an earlier run). This names an existing input folder, `site-<SITE>/derivatives/<name>`; it does not follow the PyNIDM installed on the host, which the BABS jobs never use. See [NIDM versions](#nidm-versions). |

## While the jobs run

Check on things from the project directory:

```bash
micromamba activate babs
cd <DATALAD_SET_DIR>/<study>/site-<SITE>/derivatives/<app>-<version>
babs status
```

Two SLURM realities to know about:

**Preemption is expected.** The configs use `mit_preemptable` (591 nodes, 2-day ceiling) rather than `mit_normal` (50 nodes, 12 h) — more throughput, occasional casualties. Every config also sets `#SBATCH --no-requeue`, and must: the partition requeues preempted jobs under the *same* SLURM id, the job then recomputes the same branch name, and its `mkdir` fails. `--no-requeue` turns preemption into a clean failure that can simply be resubmitted. (Of the 38 Caltech FreeSurfer jobs, 4 were preempted; all completed on resubmission.)

**Never `babs submit` while any earlier task is still PENDING.** Each array task discovers *which subject/session it is* only when it starts, by reading its row of the shared `code/job_submit.csv` — and every `babs submit` call rewrites that file with just its own rows ([babs#408](https://github.com/PennLINC/babs/issues/408)). A pending task from an earlier array will then silently run the wrong pair (observed: a duplicate of another job, while its own pair was never processed). Newer babs offers `--select` and `--skip-running-jobs`, which make mid-run submission *possible* — but they do not protect pending tasks' identity, so the safe rule stays: submit in rounds, only when nothing of this project is pending. Tasks already RUNNING are safe (they have read their row). If a duplicate slips through, `scancel` it before it finishes (branches push at job end) and resubmit the orphaned pair later.

So when a preemption notice arrives mid-run, there is nothing to do yet. Wait for the whole array to finish, then run one batch round:

```bash
babs status     # refreshes the job table, marks the failures
babs submit     # resubmits exactly the subjects without results
```

Repeat if the resubmitted round itself loses jobs to preemption.

## After the jobs finish: post-processing

**The harvest script lives in the dataset, not in this repo** — `<DATALAD_SET_DIR>/<study>/site-<SITE>/code/post_babs.sh` — and that's deliberate: it's per-site, it's owned by the data manager, and two divergent copies of it is how a study ends up half-harvested.

```bash
micromamba activate babs
<site>/code/post_babs.sh <site>/derivatives/<app>-<version>
```

It merges the per-job result branches, syncs the local checkout with the output RIA, fetches and unzips the result zips (one `sub-<id>/` per subject), drops the now-redundant zip content, and commits the site dataset's updated submodule pointer. It is safe to re-run: an interrupted harvest resumes, and an already-harvested project is detected rather than re-fetched.

Failure modes it already handles — the reason not to reimplement it:

- **`git-annex` must be on PATH.** These datasets set `filter.annex.process`, so any checkout or rebase shells out to git-annex; without it, git quietly empties tracked files mid-operation.
- **`babs merge` is not idempotent.** It deletes the `job-*` branches from the output RIA once merged, so a second invocation claims no job ever finished. The script counts the RIA's remaining job branches instead of believing that message.
- **Local and RIA histories diverge routinely** (saving `code/` after submission). The script fast-forwards when possible and auto-replays local commits only when they're confined to `code/`, leaving a timestamped backup ref either way.
- **Incremental harvests work.** Already-extracted subjects are detected by directory, so a re-run after a second batch of jobs extracts only the new subjects instead of re-fetching tens of GB.

There is deliberately **no merged-TTL step**: the deliverable is the per-subject `sub-<id>/nidm.ttl` files, which downstream tools query as a group. Nothing consumes a concatenated `nidm_merge.ttl`, so none is produced.

### Describing the harvested project: `dataset_description.json`

A harvested project is a derivative dataset, but the apps' outputs sit in per-subject bundles (`sub-<id>/nidm.ttl`, the app's `*_cde.ttl`, `stats/`, FreeSurfer's `freesurfer/` tree, MRIQC's nested `mriqc/` dataset) next to BABS's own `code/`, `containers/`, `logs/` and the result zips. None of that is BIDS layout, and the per-subject zip step only archives the subject folder, so nothing at the project root comes from the apps. Run this once per project, **after the last harvest** by `post_babs.sh` (every job finished and harvested), to give the root a BIDS `dataset_description.json` and a `.bidsignore`:

```bash
micromamba activate babs
./babs_dataset_description.sh <site>/derivatives/<app>-<version>
```

It needs `babs`, `datalad`, `git-annex`, `jq` and `apptainer` on `PATH`. `environment_hpc.yml` covers all but `jq`; add it with `micromamba install -n babs jq` if the environment lacks it. It does not move any output. It writes both files with `datalad run`, so the command is recorded in the commit, and then updates the site dataset's pointer to the project the way `post_babs.sh` does. The files are written after the harvest, not at `babs init`, because a commit outside `code/` before the harvest makes `post_babs.sh` refuse to sync. For the same reason, harvesting more jobs after the description is written needs every description commit since the last harvest undone first, e.g. `git revert --no-edit <first>^..HEAD` in the project (the net change outside `code/` is then empty, so `post_babs.sh` can replay them), then `post_babs.sh`, then this script again.

What goes into `dataset_description.json` (the script stops when one piece is missing):

- `Name`, `BIDSVersion` (set in the script), `DatasetType: "derivative"`.
- `GeneratedBy`, first the app: its name, the version from the registered container's name (with several containers registered, the one `code/babs_proj_config.yaml` names), its source repository as `CodeURL`, and `Container` with type `apptainer` and the image file name (`<repo>-<X.Y.Z>.sif`, the name the wrappers register). The image's `org.opencontainers.image.*` labels are read and must agree with the container's name; its source revision goes into the entry's `Description`. Then BABS: the version is that of the `babs` installed when the script runs, since the project does not record the one that made it, and the entry's `Description` says so.
- `SourceDatasets`: one entry per subdataset under `sourcedata/`, with the URL from `.gitmodules` and the commit the project records for it. BIDS defines this URL as a URI, and the file is published, so only network URLs without credentials are written (`https://`, `http://`, `ria+https://`, `ria+http://`, `ria+ssh://`, `ssh://`, `git://`, `s3://`, `osf://`; a `doi:` goes into the entry's `DOI` instead). The wrappers record local paths, so by default an entry gets the commit only, with a warning; the same goes for `file://`, `ria+file://`, `host:path` (including `git@github.com:o/r.git`), `datalad-annex::` URLs and any URL with a password or token in it. An `ssh://` or `ria+ssh://` location from `.gitmodules` is published with a warning, since it names a host and path. Entries without a URL are placeholders that do not say which input they are: pass `--source-url sourcedata/<name>=<URL>` (repeatable, one per input, a network URL) before publishing, with `--force` if a description is already committed.

BIDS requires the first `GeneratedBy` name to be part of the derivative directory name, so the script refuses a project whose folder name does not contain the app name (`ants-nidm`, `freesurfer-nidm` or `mriqc-nidm`), and a folder named `<app>-X.Y.Z` whose container is another version. It also refuses a project with no `sub-*/` directory (not harvested), uncommitted changes, or a missing `git-annex`.

The `.bidsignore` lists what BIDS does not define: all `sub-*` bundles, `code/`, `containers/`, `logs/`, `sourcedata/`, the zips and the empty `CHANGELOG.md`, so the validator passes. The price is that the validator looks at the root description only loosely (it accepted a description with no `GeneratedBy`, and one with `DatasetType` set to `raw`) and does not look inside the subjects; the script's own tests are the check on the content.

**Supported projects.** The script reads the app's identity from the image's `org.opencontainers.image.*` labels, which the current releases set (ants-nidm 0.2.4, freesurfer-nidm 0.1.4, mriqc-nidm 0.1.5). Projects built from older images carry no source label and are refused, with that reason. The project must also keep text files in git (`text2git`, which the wrappers set by default through `BABS_TEXT2GIT`): without it both files would be annexed, so the script refuses before writing and says how to add the rule. `--force` also replaces untracked copies of the two files. A project whose rule is only in `git config annex.largefiles` (no `.gitattributes`) is refused too, the safe side.

A rerun with identical content changes nothing. "Identical" means committed: files that exist but are untracked (for example after an interrupted `datalad run`) are refused with a message, and the site dataset's pointer is updated even when there was nothing to write. If either file already exists with different content, the script prints the difference and stops; `--force` replaces it.

## Per-app configuration

Each app's YAML config sets its SLURM resources, verified against real runs:

| Config | Resources | Notes |
|---|---|---|
| `config_freesurfer-nidm.yaml` | 8 CPUs, 32 GB, 6 h | needs `FS_LICENSE`; measured 2.5–3.5 h; peak ~29 GB (Caltech, 1 T1w) up to ~31.3 GB (ONRC_2, 5 T1w runs) — sites with many T1w runs per session sit close to the 32 GB ceiling |
| `config_ants-nidm.yaml` | 16 CPUs, 48 GB, 4 h, 1 GPU | registration is FireANTs on CUDA, so a GPU is required (`--gres=gpu:1` plus `--nv`); the app fails at start without one. The wrapper runs `ants-nidm_bidsapp-0.2.4.sif` (outputs zipped as `0-2-4`) and stops if that image is missing; `ANTS_VERSION=X.Y.Z` selects `ants-nidm_bidsapp-X.Y.Z.sif` and sets the container name and zip version to match, so reproducing the 0.1.0 Caltech run means providing that image as `ants-nidm_bidsapp-0.1.0.sif` and setting `ANTS_VERSION=0.1.0` |
| `config_mriqc-nidm.yaml` | 12 CPUs, 20 GB, 30 min | measured ~4–5 min and ~10.4 GB peak (Caltech); the allocation must stay above MRIQC's own `--mem 16G`. Rates T1w, T2w and bold only (`--modalities`): up to mriqc-nidm 0.1.4 a dwi IQM file cannot be converted to NIDM, and a subject with one would lose all its IQMs; 0.1.5 refuses dwi in `--modalities` unless `--skip-nidm-conversion` is passed; without `--modalities` MRIQC rates dwi, the app leaves those IQMs out of the NIDM, and a failure in MRIQC's dwi workflow still fails the subject. Needs mriqc-nidm 0.1.3 or later, which the wrapper checks. A project built before this setting keeps its own job script, so its dwi subjects need a new project |

The wrappers substitute the environment-specific values (paths, license, session flag) into a copy of the config at launch; the copy lands in the scratch run directory, where it records what the latest run of that site on that `RUN_DATE` used (a rerun replaces it).

### NIDM versions

Two separate things carry a NIDM version, and they must agree:

- **The input records.** Each site's `derivatives/nidm_<version>` folder holds the per-subject `nidm.ttl` files the apps augment, written by the PyNIDM release named in the folder. `BABS_NIDM_DERIV` selects the folder; it changes only when someone regenerates the inputs.
- **The PyNIDM inside each container.** The default images pin `pynidm==5.0.0`: ants-nidm 0.2.3 or later, freesurfer-nidm 0.1.4 and mriqc-nidm 0.1.4 or later. Earlier images (ants-nidm 0.2.2, freesurfer-nidm 0.1.3, mriqc-nidm 0.1.3 and before) pin `pynidm==4.5.0`. This is the PyNIDM that reads and writes NIDM during a job. A PyNIDM installed in your host env has no effect on BABS runs.

Running the PyNIDM 5.0.0 images therefore needs each site's inputs regenerated with PyNIDM 5.0.0 into `derivatives/nidm_5.0.0`, which `BABS_NIDM_DERIV` selects by default. Don't feed records from one PyNIDM version to containers built with another: when `BABS_NIDM_DERIV` is named `nidm_<X.Y.Z>`, each wrapper stops if that major version differs from the PyNIDM in the image it runs. To reproduce a PyNIDM 4.5.0 run, set the version variables to the earlier images and `BABS_NIDM_DERIV=nidm_4.5.0`. The next PyNIDM release follows the same steps: regenerate the inputs into `derivatives/nidm_<version>`, update the three app repositories and rebuild their images, add each app's first version on that release to `babs_require_nidm_match`, then change `BABS_NIDM_DERIV` (and its default in `babs_common.sh`).

## Adding a new BIDS App

1. Create `config_<app>-nidm.yaml` (start from an existing one). Its `zip_foldernames` must hold exactly one `${subid}` line, `${subid}: "${ZIP_VERSION}"`; the wrapper stops otherwise.
2. Create `<app>-nidm_babs_script.sh` from an existing wrapper — the app-specific part is just the block of variables at the top: `APP_NAME`, `SCRATCH_DIR`, `CONTAINER_DS_NAME`, `CONTAINER_NAME`, `SIF_FILENAME`, `SIF_ALT_PATHS`.
3. Add the matching `SCRATCH_DIR_<APP>` to `.env`.
4. Add the wrapper and its version variable to the list in `tests/test_wrapper_versions.sh`, and its `SCRATCH_DIR_<APP>` to the `.env` that test writes.

Everything else — argument parsing, container dataset setup, config substitution, init, submit — comes from `babs_common.sh`.

## Tests

Five shell scripts. None needs babs, a cluster or a `.env`:

```bash
bash tests/test_babs_pr369.sh         # config templating and the checks in babs_common.sh
bash tests/test_wrapper_versions.sh   # each wrapper uses one version for its image, container name and zips, and passes on its processing level
bash tests/test_image_copy.sh          # a damaged or mislabelled image, or a failed, short or changed copy, stops setup
bash tests/test_args.sh               # the wrappers' positional arguments: count, names, processing level, defaults
bash tests/test_dataset_description.sh # the harvested-project description: content, folder-name rule, refusals, rerun, --force
```

`test_dataset_description.sh` builds fake projects with git; when `datalad` and `git-annex` are installed, one case also runs the real `datalad run` and `datalad save`. `test_wrapper_versions.sh` runs the three wrappers with stand-ins for `babs`, `datalad` and `apptainer` on `PATH`, in a temporary directory, so nothing is submitted and no image or dataset is read. Run all five after changing a wrapper, `babs_common.sh` or a config template, and after merging `main` into a long-lived branch.
