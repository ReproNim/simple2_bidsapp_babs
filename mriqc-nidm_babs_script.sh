#!/bin/bash
# MRIQC-NIDM BABS Script
# Usage: ./mriqc-nidm_babs_script.sh <site_name> <dataset_name> [processing_level]
#
# Arguments:
#   site_name         - Site identifier (e.g., Caltech, Brown)
#   dataset_name      - Dataset identifier (e.g., study-ABIDE, study-ADHD200)
#   processing_level  - Optional: "subject" or "session" (default: subject)
#
# Examples:
#   Single-session dataset:  ./mriqc-nidm_babs_script.sh Caltech study-ABIDE
#   Multi-session dataset:   ./mriqc-nidm_babs_script.sh Brown study-ADHD200 session
#
# Optional environment variable:
#   RUN_DATE=YYMMDD - Use specific date instead of auto-generated
#   MRIQC_VERSION=X.Y.Z - Run mriqc-nidm_bidsapp-X.Y.Z.sif (default 0.1.5,
#                         and 0.1.3 or later); also sets the container name
#                         and zip version
#   MRIQC_MAX_VOXEL_SIZE=MM - Pass --max-voxel-size MM (mriqc-nidm 0.1.3+):
#                         leave T1w/T2w images with a voxel dimension above
#                         MM out of MRIQC. Unset (default): every T1w, T2w
#                         and bold image is rated. ABIDE II UCLA_Long needs 2.

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source the common functions library
source "${SCRIPT_DIR}/babs_common.sh"

# ============================================================================
# MRIQC-NIDM-specific configuration
# ============================================================================
APP_NAME="mriqc-nidm"
SCRATCH_DIR="$SCRATCH_DIR_MRIQC"
CONTAINER_DS_NAME="mriqc-nidm_bidsapp-container"
# 0.1.4: PyNIDM 5.0.0 inside the image. An explicit --nidm-input-dir that is
# missing or empty is a usage error, and so is an empty bids_dir, output_dir
# or --mriqc-output-dir.
# 0.1.5: a subject whose input NIDM file was never fetched (a git-annex link
# or pointer file with no content) fails before MRIQC runs. dwi in
# --modalities is a usage error unless --skip-nidm-conversion is passed; when
# MRIQC rates dwi by default (no --modalities), the app leaves those IQMs out
# of the NIDM and lists them in the subject's processing_summary.json. In
# nidm.ttl, run is an integer (run-01 -> 1) and session, task and acq keep
# their filename text ("01" stays "01"); earlier versions could write run
# "1.0" (when the subject also had an image without run-), session "1" for
# ses-01, and acq 1.0. Pass-through values keep
# their text (--task-id 01 is no longer sent as 1). MRIQC's own participant and
# session options are refused: BABS passes the app's --participant-label and
# --session-label. Build it from the mriqc-nidm_bidsapp v0.1.5 tag.
# One variable names the image, the container and the zip version, so a run
# cannot label one version's outputs with another's number.
MRIQC_VERSION="${MRIQC_VERSION:-0.1.5}"
babs_resolve_version MRIQC_VERSION "$MRIQC_VERSION"
# config_mriqc-nidm.yaml passes --modalities with three values. mriqc-nidm
# reads an option's values as a list from 0.1.3 on; older images keep only
# the first word and hand MRIQC "-m T -m 1 -m w", which fails every job.
babs_require_min_version MRIQC_VERSION "$MRIQC_VERSION" 0.1.3 "--modalities in config_mriqc-nidm.yaml"
babs_require_nidm_match MRIQC_VERSION "$MRIQC_VERSION" 0.1.4
CONTAINER_NAME="mriqc-nidm-bidsapp-${ZIP_VERSION}"
SIF_FILENAME="mriqc-nidm_bidsapp-${MRIQC_VERSION}.sif"
SIF_ALT_PATHS=()   # searched after BASE_DIR; add more via SIF_SEARCH_DIRS in .env

# ============================================================================
# Parse arguments
# ============================================================================
babs_parse_args "$@"

# Initialize run date (auto-generate or use env var)
babs_init_run_date

# ============================================================================
# Set up logging
# ============================================================================
babs_setup_logging "$SCRATCH_DIR" "$APP_NAME"
echo "Environment: SCRATCH_DIR=$SCRATCH_DIR, BASE_DIR=$BASE_DIR"
echo "Processing site: $SITE_NAME for dataset: $DATASET_NAME"
echo "Processing level: $PROCESSING_LEVEL"

# ============================================================================
# Set up environment
# ============================================================================
babs_setup_env

# ============================================================================
# Create directories
# ============================================================================
RUN_DIR="${SCRATCH_DIR}/${DATASET_NAME}_site-${SITE_NAME}_${RUN_DATE}"
COMPUTE_DIR="${SCRATCH_DIR_COMPUTE}/mriqc-nidm_compute_${RUN_DATE}"

# Stop before any image is copied if this site already has a project.
OUTPUT_DIR="$(babs_study_output_dir "$DATASET_NAME" "$SITE_NAME" "mriqc-nidm" "$MRIQC_VERSION")" || exit 1
babs_check_no_project "$OUTPUT_DIR"
babs_check_older_projects "$DATASET_NAME" "$SITE_NAME" "mriqc-nidm" "$CONTAINER_NAME" "$OUTPUT_DIR"

mkdir -p "$RUN_DIR" "$COMPUTE_DIR" || exit 1
cd "$RUN_DIR" || exit 1
echo "Current directory: $PWD"

# ============================================================================
# Set up container
# ============================================================================
babs_setup_container \
    "$APP_NAME" \
    "$CONTAINER_DS_NAME" \
    "$CONTAINER_NAME" \
    "$SIF_FILENAME" \
    "${SIF_ALT_PATHS[@]}"

# ============================================================================
# Prepare YAML config
# ============================================================================
# Define paths for YAML substitution
BIDS_ORIGIN="${DATALAD_SET_DIR}/${DATASET_NAME}/site-${SITE_NAME}/sourcedata/raw"
NIDM_ORIGIN="$(babs_nidm_origin "$DATASET_NAME" "$SITE_NAME")"

# Verify BIDS dataset exists
if [ ! -d "$BIDS_ORIGIN" ]; then
    echo "ERROR: BIDS dataset not found at $BIDS_ORIGIN"
    exit 1
fi

CONFIG_PATH="${RUN_DIR}/config_mriqc-nidm.yaml"

babs_prepare_yaml_config \
    "${SCRIPT_DIR}/config_mriqc-nidm.yaml" \
    "$CONFIG_PATH" \
    "BIDS_ORIGIN=${BIDS_ORIGIN}" \
    "NIDM_ORIGIN=${NIDM_ORIGIN}" \
    "COMPUTE_SPACE=${COMPUTE_DIR}" \
    "RUN_DATE=${RUN_DATE}" \
    "ZIP_VERSION=${ZIP_VERSION}"

babs_check_zip_version "$CONFIG_PATH" MRIQC_VERSION

babs_configure_session_selection "$CONFIG_PATH" "$PROCESSING_LEVEL" || exit 1

babs_configure_max_voxel_size "$CONFIG_PATH" "${MRIQC_MAX_VOXEL_SIZE:-}" "$MRIQC_VERSION" || exit 1
if [ -n "${MRIQC_MAX_VOXEL_SIZE:-}" ]; then
    echo "MRIQC max voxel size: ${MRIQC_MAX_VOXEL_SIZE} mm"
else
    echo "MRIQC max voxel size: none (every T1w, T2w and bold image is rated)"
fi

echo "BIDS origin URL: $BIDS_ORIGIN"
echo "NIDM origin URL: $NIDM_ORIGIN"

# ============================================================================
# Check NIDM directory
# ============================================================================
babs_check_nidm "$DATASET_NAME" "$SITE_NAME"

# ============================================================================
# Initialize BABS and submit
# ============================================================================
babs_init_and_submit \
    "${PWD}/${CONTAINER_DS_NAME}" \
    "$CONTAINER_NAME" \
    "$CONFIG_PATH" \
    "$OUTPUT_DIR" \
    "$PROCESSING_LEVEL"

# ============================================================================
# Print completion message
# ============================================================================
babs_print_completion "$OUTPUT_DIR"
