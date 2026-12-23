#!/bin/bash
# BABS Common Functions Library
# Sourced by ants_babs_script.sh, fs_babs_script.sh, mriqc_babs_script.sh

# Source .env if it exists
if [ -f ".env" ]; then
    source .env
fi

# [[ string =~ regex ]] in the C locale, so a range such as 0-9 or A-Z matches
# ASCII only. Under a UTF-8 locale bash's =~ also matches fullwidth and other
# digits in [0-9]. Sets BASH_REMATCH; the caller's locale is unchanged.
# Usage: babs_ascii_match <string> <regex>
babs_ascii_match() {
    local LC_ALL=C
    [[ "$1" =~ $2 ]]
}

# Initialize run date - auto-generate YYMMDD or use RUN_DATE env var if set
# Resolve an app image version: one X.Y.Z names the image file, the container
# and the zip suffix, so a run cannot label one version's outputs with
# another's number. Sets ZIP_VERSION (dots as dashes).
# Usage: babs_resolve_version <VAR_NAME> <version>
babs_resolve_version() {
    local var_name="$1" version="$2"
    if ! babs_ascii_match "$version" '^[0-9]+\.[0-9]+\.[0-9]+$'; then
        echo "ERROR: ${var_name} must be X.Y.Z, got '${version}'" >&2
        exit 1
    fi
    ZIP_VERSION="${version//./-}"
}

# Check that the config just rendered from the template zips under this run's
# version, on exactly one zip line.
# Usage: babs_check_zip_version <config_path> <VAR_NAME>
babs_check_zip_version() {
    local config_path="$1" var_name="$2"
    # An empty version would make this a search for "", which the config
    # rendered with it always contains: its zip line is then ${subid}: "".
    if ! babs_ascii_match "${ZIP_VERSION:-}" '^[0-9]+-[0-9]+-[0-9]+$'; then
        echo "ERROR: ZIP_VERSION must be X-Y-Z, got '${ZIP_VERSION:-}'. The wrapper sets it with babs_resolve_version ${var_name} before it prepares the config." >&2
        exit 1
    fi
    if [ ! -f "$config_path" ] || [ ! -r "$config_path" ]; then
        echo "ERROR: cannot read the config ${config_path}." >&2
        exit 1
    fi
    # Compare the zip line itself, not any quoted value in the config. There
    # must be exactly one line with a ${subid} key, in single, double or no
    # quotes and with or without a space before the colon: YAML keeps the
    # last of two equal keys, so a second one would leave open which version
    # babs zips under. This is a line check, not a YAML parse: it is exact for
    # the templates in this repo, and a template written in another YAML style
    # (flow mapping, an explicit "? " key, a key under another section) can
    # still get past it or be refused.
    local zip_lines zip_count
    zip_lines=$(grep -E "^[[:space:]]*[\"']?\\\$\{subid\}[\"']?[[:space:]]*:" "$config_path" || true)
    zip_count=$(printf '%s' "$zip_lines" | grep -c . || true)
    if [ "$zip_count" -ne 1 ]; then
        echo "ERROR: ${config_path} has ${zip_count} lines with a \${subid} key; expected one. The config template's zip_foldernames must hold one line: \${subid}: \"\${ZIP_VERSION}\"." >&2
        exit 1
    fi
    if ! printf '%s\n' "$zip_lines" | grep -qE "^[[:space:]]*\\\$\{subid\}:[[:space:]]*\"${ZIP_VERSION}\"([[:space:]]+#.*)?[[:space:]]*\$"; then
        echo "ERROR: the \${subid} line of ${config_path} is not \"${ZIP_VERSION}\" (from ${var_name}). The config template's zip line must be \${subid}: \"\${ZIP_VERSION}\"." >&2
        exit 1
    fi
}

# Log the commit an image was built from (its org.opencontainers.image.revision
# label), so the run log records which source ran. Images built before the
# label existed report "unknown"; that is logged, not treated as an error.
# Usage: babs_log_image_revision <image_path>
babs_log_image_revision() {
    local image="$1" rev
    rev=$(apptainer inspect --labels "$image" 2>/dev/null \
        | awk '$1 == "org.opencontainers.image.revision:" {print $2}')
    echo "Image revision: ${rev:-unknown} ($(basename "$image"))"
}

# Print one label of an image (empty when the image has no such label); fails
# when apptainer is missing or cannot read the image.
# Usage: babs_image_label <image_path> <label_key>
babs_image_label() {
    local image="$1" key="$2" appt labels
    appt=$(type -P apptainer) || return 1
    labels=$("$appt" inspect --labels "$image" 2>/dev/null) || return 1
    awk -v k="${key}:" '$1 == k {sub(/^[^ ]+ +/, ""); print; exit}' <<< "$labels"
}

babs_init_run_date() {
    # Bash's =~ follows the locale's collation, so under a UTF-8 locale the
    # ranges below match letters and digits outside ASCII. Local to this
    # function: the caller's locale is unchanged.
    local LC_ALL=C
    if [ -z "${RUN_DATE:-}" ]; then
        RUN_DATE=$(date +%y%m%d)
    fi
    # RUN_DATE goes into the run dir, compute space and log paths and the
    # SLURM job name, like the site and study names babs_validate_args checks.
    if [[ ! "$RUN_DATE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        echo "ERROR: RUN_DATE must start with a letter or digit and hold only letters, digits, '.', '_' and '-' (got '$RUN_DATE')" >&2
        exit 1
    fi
    export RUN_DATE
    echo "Using RUN_DATE: $RUN_DATE"
}

# Set up logging - redirect all further output to a log file while still showing in console
# Usage: babs_setup_logging <scratch_dir> <app_name>
# Call after babs_parse_args: the log is named by study and site, so two sites
# started in the same second do not write (and truncate) one file.
babs_setup_logging() {
    local scratch_dir="$1"
    local app_name="$2"

    # An unset SCRATCH_DIR_<APP> would put the run dir at the file-system
    # root, where mkdir fails, and leave the run in the current directory.
    if [ -z "$scratch_dir" ]; then
        local scratch_var
        case "$app_name" in
            ants-nidm) scratch_var=SCRATCH_DIR_ANTS ;;
            freesurfer-nidm) scratch_var=SCRATCH_DIR_FS ;;
            mriqc-nidm) scratch_var=SCRATCH_DIR_MRIQC ;;
            *) scratch_var="the SCRATCH_DIR_* variable for ${app_name}" ;;
        esac
        echo "ERROR: no scratch dir for ${app_name}: ${scratch_var} is not set. Set it in .env in the directory the wrapper is started from (the repo root)." >&2
        exit 1
    fi

    # First-ever run of an app has no scratch dir yet, and this runs before
    # RUN_DIR is created -- without this, tee fails and the run has no log.
    if ! mkdir -p "$scratch_dir"; then
        echo "ERROR: cannot create the scratch dir ${scratch_dir}" >&2
        exit 1
    fi

    LOG_FILE="${scratch_dir}/babs_script_${DATASET_NAME}_site-${SITE_NAME}_${RUN_DATE}_$(date +%Y%m%d_%H%M%S).log"
    echo "=== Script started at $(date) ===" | tee "$LOG_FILE"
    exec > >(tee -a "$LOG_FILE") 2>&1
}

# Environment used on the LOGIN side (i.e. for `babs init`/`babs submit`).
# Must hold a BABS revision containing PennLINC/babs#369 (merged 2026-07, but in
# no PyPI release as of 0.5.4 -- install from git main): the configs here use
# the BIDS-study layout (analysis_path ".", inputs under sourcedata/), and any
# released babs silently produces the OLD project structure instead of erroring.
# Override with BABS_ENV if you install it elsewhere.
BABS_ENV="${BABS_ENV:-babs}"

# NIDM derivative to use as the augmentation source. `derivatives/nidm` does not
# exist in the satra study tree; the real shared resource is versioned.
# Override with BABS_NIDM_DERIV to point at a different NIDM release.
BABS_NIDM_DERIV="${BABS_NIDM_DERIV:-nidm_5.0.0}"

# Fail fast if the active babs cannot honour the BIDS-study layout keys the
# configs set. This is worth a hard check rather than a README line, because the
# failure is silent: babs 0.5.2's base.py hardcodes
#     self.analysis_path  = op.join(self.project_root, 'analysis')
#     self.input_ria_path = op.join(self.project_root, 'input_ria')
# and never reads them from the config, and nothing rejects the now-unknown keys.
# `babs init` then succeeds and quietly builds a LEGACY-layout project. Worse,
# the mistake stays hidden downstream, because a legacy project does have a
# top-level output_ria for a harvest script to find.
#
# Limitation: this compares the release triple only, so a hypothetical
# 0.5.5.devN predating PennLINC/babs#369 would pass. It catches the case that
# actually occurs -- an env still on 0.5.2.
babs_require_pr369() {
    local raw ver min="0.5.5"
    raw="$(babs --version 2>&1 | tail -1)"
    ver="$(printf '%s' "$raw" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"

    if [ -z "$ver" ]; then
        echo "WARNING: could not parse a version from 'babs --version' (${raw})." >&2
        echo "  Skipping the PR#369 check -- verify the layout by hand." >&2
        return 0
    fi

    if [ "$(printf '%s\n%s\n' "$min" "$ver" | sort -V | head -1)" != "$min" ]; then
        echo "ERROR: babs ${ver} (env: ${BABS_ENV}) predates PennLINC/babs#369." >&2
        echo "  The configs here set analysis_path / input_ria_path /" >&2
        echo "  output_ria_path. This babs ignores them SILENTLY and would build a" >&2
        echo "  legacy-layout project instead -- no error, wrong result." >&2
        echo "  Install a babs >= ${min} and point BABS_ENV at it." >&2
        exit 1
    fi
}

# Set up environment - source bashrc, activate babs, load apptainer
babs_setup_env() {
    echo "Setting up environment..."
    source ~/.bashrc
    micromamba activate "$BABS_ENV"
    module load apptainer 2>/dev/null || true
    echo "Using BABS: $(babs --version 2>&1 | tail -1) (env: ${BABS_ENV})"
    babs_require_pr369
}

# Copy an app image into the run directory and stop if the copy is not
# complete. A copy cut short by a full disk or a quota would otherwise leave
# a partial .sif that datalad containers-add registers for every job.
# Usage: babs_copy_image <source> <destination>
babs_copy_image() {
    local src dest="$2"
    # Resolve the source first, so a run-dir symlink that the search found is
    # copied from its target rather than removed as the destination below.
    src=$(readlink -f "$1")
    local tmp="${dest}.partial"
    local src_size tmp_size
    # A relative BASE_DIR or SIF_SEARCH_DIRS entry resolves inside the run
    # directory, so the source can be the destination itself; removing the
    # destination below would delete the only image found. A symlink at the
    # destination is only replaced, so remove it first.
    # Compare resolved paths, not inodes: a hard link to the source in the run
    # directory is a separate name that can be replaced safely.
    [ ! -L "$dest" ] || rm -f "$dest"
    if [ "$src" = "$(readlink -f "$dest")" ]; then
        echo "ERROR: the image was found in the run directory itself (${src}); set BASE_DIR and SIF_SEARCH_DIRS to absolute paths." >&2
        exit 1
    fi
    # Copy under a temporary name and rename only a complete copy, so a copy
    # that is killed (time limit, node loss) never leaves a file at the final
    # name for a rerun in the same run directory to accept.
    # Remove the stale partial (it may be a symlink, which cp would write
    # through) and any earlier copy at the final name, which is about to be
    # replaced: keeping it while the new copy is written would need another
    # image's worth of space.
    rm -f "$tmp" "$dest"
    if ! cp "$src" "$tmp"; then
        rm -f "$tmp"
        echo "ERROR: copying ${src} to ${dest} failed; removed the partial file." >&2
        exit 1
    fi
    src_size=$(wc -c < "$src")
    tmp_size=$(wc -c 2>/dev/null < "$tmp" || echo missing)
    if [ "$src_size" != "$tmp_size" ]; then
        rm -f "$tmp"
        echo "ERROR: copy of ${src} is ${tmp_size} bytes, expected ${src_size}; removed the partial file." >&2
        exit 1
    fi
    if ! mv -f "$tmp" "$dest"; then
        rm -f "$tmp"
        echo "ERROR: could not rename ${tmp} to ${dest}." >&2
        exit 1
    fi
}

# Stop before copying a source image that apptainer cannot read (a stray file
# under the image's name), that is shorter than its own SIF descriptors say
# (a build or copy cut short: the labels sit near the start of the file, so
# inspect alone still reads them), that cannot run a command (a file of the
# right size whose later blocks are missing, such as a sparse or zero-filled
# copy: the root file system's tables sit at its end), whose source label
# names another app than its filename, or whose version label names another
# version than its filename. Copying it would pass the size check, and babs
# init would put it into the project for every job. Only an X.Y.Z version
# label is compared: images built before the app set its own version label
# inherit the base image's, such as 22.04, even when they carry the app's
# source and revision labels. Such an image copied under another version's
# name is therefore not caught; every image from ants-nidm 0.2.2,
# freesurfer-nidm 0.1.2 and mriqc-nidm 0.1.2 on carries its own label.
# Usage: babs_check_image <source> <sif_filename>
babs_check_image() {
    local src="$1" sif_filename="$2" labels sif_list sif_end src_size label_version label_source run_out want=""
    # type -P: the check runs the apptainer program through env below, which
    # cannot run a shell function or alias of that name.
    local appt
    appt=$(type -P apptainer)
    if [ -z "$appt" ]; then
        echo "ERROR: apptainer is not on PATH, so ${src} cannot be checked. Load it (module load apptainer) and rerun." >&2
        exit 1
    fi
    if ! labels=$("$appt" inspect --labels "$src" 2>&1); then
        echo "ERROR: apptainer cannot read ${src} as a container image:" >&2
        echo "$labels" >&2
        exit 1
    fi
    if ! sif_list=$("$appt" sif list "$src" 2>&1); then
        echo "ERROR: apptainer cannot list the SIF objects of ${src}:" >&2
        echo "$sif_list" >&2
        exit 1
    fi
    # The last object's end offset is the file size of a complete image.
    sif_end=$(awk -F'|' 'NF >= 5 { split($4, p, "-"); e = p[2] + 0; if (e > m) m = e } END { printf "%.0f\n", m }' <<< "$sif_list")
    src_size=$(wc -c < "$src")
    if [ -z "$sif_end" ] || [ "$sif_end" = 0 ]; then
        echo "ERROR: could not read the SIF object list of ${src}; apptainer sif list printed:" >&2
        echo "$sif_list" >&2
        exit 1
    fi
    if [ "$src_size" -lt "$sif_end" ]; then
        echo "ERROR: ${src} is ${src_size} bytes, but its SIF objects end at byte ${sif_end}; the image is incomplete. Rebuild or recopy it." >&2
        exit 1
    fi
    if [ "$src_size" -gt "$sif_end" ]; then
        echo "ERROR: ${src} is ${src_size} bytes, longer than its SIF objects (they end at byte ${sif_end}); it is not a plain SIF image." >&2
        exit 1
    fi
    # Without the APPTAINER_* and SINGULARITY_* settings meant for jobs and
    # without home: a bind path, overlay or working directory missing on this
    # host would fail the run and look like a damaged image.
    local unset_args=() var
    for var in $(compgen -v); do
        case "$var" in APPTAINER_*|SINGULARITY_*) unset_args+=(-u "$var") ;; esac
    done
    if ! run_out=$(env "${unset_args[@]}" "$appt" exec --no-home "$src" true 2>&1); then
        echo "ERROR: apptainer could not run a command in ${src}. Its output below names the cause: a file system that cannot be read (\"executable file not found\", squashfs errors) means the image is damaged or incomplete, so rebuild or recopy it; a mount, namespace or FUSE error means this host cannot run the image." >&2
        echo "$run_out" >&2
        exit 1
    fi
    # The source label is the app repository's URL, whose last part is the
    # image name without its version (.../mriqc-nidm_bidsapp for
    # mriqc-nidm_bidsapp-0.1.5.sif).
    label_source=$(awk '$1 == "org.opencontainers.image.source:" {print $2}' <<< "$labels")
    label_source="${label_source%/}"
    label_source="${label_source%.git}"
    if [ -n "$label_source" ] && [[ "$sif_filename" =~ ^(.+)-[0-9]+\.[0-9]+\.[0-9]+\.sif$ ]] \
       && [ "${label_source##*/}" != "${BASH_REMATCH[1]}" ]; then
        echo "ERROR: ${src} was built from ${label_source}, but its name asks for ${BASH_REMATCH[1]}." >&2
        exit 1
    fi
    label_version=$(awk '$1 == "org.opencontainers.image.version:" {print $2}' <<< "$labels")
    [[ "$label_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
    if [[ "$sif_filename" =~ _bidsapp-([0-9]+\.[0-9]+\.[0-9]+)\.sif$ ]]; then
        want="${BASH_REMATCH[1]}"
    fi
    if [ -n "$label_version" ] && [ -n "$want" ] && [ "$label_version" != "$want" ]; then
        echo "ERROR: ${src} is labelled version ${label_version}, but its name asks for ${want}." >&2
        exit 1
    fi
}

# Compare a registered container image byte for byte with the source image
# (checked by babs_check_image first), so a short or damaged registration, or
# a source rebuilt since the container was registered, stops the run.
# Usage: babs_check_registered <registered image> <source image> <container dataset dir> [file to remove on failure]
babs_check_registered() {
    local registered="$1" src="$2" ds_dir="$3" leftover="${4:-}" got q
    if [ -e "$registered" ] && cmp -s "$src" "$registered"; then
        return 0
    fi
    if [ -n "$leftover" ] && ! rm -f "$leftover"; then
        echo "WARNING: could not remove ${leftover}." >&2
    fi
    if [ -e "$registered" ]; then
        got="($(wc -c < "$registered") bytes) differs from"
    else
        got="is missing; expected a copy of"
    fi
    q=$(printf %q "$ds_dir")
    echo "ERROR: the registered image ${registered} ${got} ${src} ($(wc -c < "$src") bytes). If ${src} was rebuilt since it was registered, the registered copy is the old build. Remove the container dataset and rerun: chmod -R u+w ${q} && rm -rf ${q}" >&2
    echo "A BABS project made from this run directory clones that dataset when it submits jobs; do not remove it while such a project still has jobs to submit." >&2
    exit 1
}

# Generic container setup
# Usage: babs_setup_container <app_name> <container_ds_name> <container_name> <sif_filename> [sif_alt_paths...]
babs_setup_container() {
    local app_name="$1"           # e.g., "ants", "fs", "mriqc"
    local container_ds_name="$2"  # e.g., "ants_bidsapp-container"
    local container_name="$3"     # e.g., "ants-nidm-bidsapp-0-1-0"
    local sif_filename="$4"       # e.g., "ants-nidm_bidsapp.sif"
    shift 4
    local sif_alt_paths=("$@")    # Alternative paths to search for SIF file
    # Exact filename only: an earlier fallback copied any <app>*.sif it found,
    # which could silently run a superseded image under the requested name.
    # Extra directories to search come from SIF_SEARCH_DIRS in .env
    # (space-separated), so no machine paths live in the scripts.
    local extra_dirs=()
    read -ra extra_dirs <<< "${SIF_SEARCH_DIRS:-}"
    sif_alt_paths+=("${extra_dirs[@]}")

    # Find the image: BASE_DIR first, then the alternative paths.
    local src="" dir
    for dir in "${BASE_DIR}" "${sif_alt_paths[@]}"; do
        if [ -f "${dir}/${sif_filename}" ]; then
            # Absolute and resolved: setup changes directory, and a run-dir
            # symlink found here is replaced by a copy of its target.
            src=$(readlink -f "${dir}/${sif_filename}")
            break
        fi
    done
    # Check if container setup is already done. An earlier run may have
    # registered a short copy and stopped, so check it again here, after
    # checking the source it is compared with.
    local ds_dir="${PWD}/${container_ds_name}"
    local registered="${ds_dir}/.datalad/environments/${container_name}/image"
    if [ -d "$ds_dir" ] && \
       [ -f "${ds_dir}/.datalad/config" ] && \
       grep -q "${container_name}" "${ds_dir}/.datalad/config" 2>/dev/null; then
        if [ -z "$src" ]; then
            # Nothing to compare with: check the registered image on its own,
            # so a short registration left by an earlier run still stops.
            echo "WARNING: ${sif_filename} not found in BASE_DIR or SIF_SEARCH_DIRS, so the registered image is checked on its own, not compared with its source." >&2
            if ! ( babs_check_image "$registered" "$sif_filename" ); then
                local q
                q=$(printf %q "$ds_dir")
                echo "ERROR: the registered image ${registered} failed the check above. If its output says the image is incomplete or damaged (not a mount, namespace or FUSE error on this host), remove the container dataset, provide ${sif_filename} and rerun: chmod -R u+w ${q} && rm -rf ${q}" >&2
                exit 1
            fi
        else
            babs_check_image "$src" "$sif_filename"
            babs_check_registered "$registered" "$src" "$ds_dir"
        fi
        echo "Container already set up, skipping container setup steps."
        babs_log_image_revision "${ds_dir}/.datalad/environments/${container_name}/image"
        return 0
    fi

    if [ -z "$src" ]; then
        echo "ERROR: ${sif_filename} not found in BASE_DIR or SIF_SEARCH_DIRS. Build it, or choose another existing version (ANTS_VERSION, FS_VERSION, MRIQC_VERSION)." >&2
        exit 1
    fi

    echo "Setting up container..."

    # Copy the image even when a file of that name is already in the run
    # directory: a copy cut short before babs_copy_image existed, or a source
    # rebuilt since, would otherwise be used unchecked.
    babs_check_image "$src" "$sif_filename"
    echo "Copying ${sif_filename} from ${dir}"
    babs_copy_image "$src" "${PWD}/${sif_filename}"

    babs_log_image_revision "${PWD}/${sif_filename}"

    # Create the container dataset if it doesn't exist
    if [ ! -d "${PWD}/${container_ds_name}" ]; then
        datalad create -D "${app_name} BIDS App" "${container_ds_name}"
    fi

    cd "${container_ds_name}" || exit 1

    # Add the container if it's not already added
    # containers-add makes a second full copy of the image, so it can run out
    # of space or quota where the first copy did not. Stop on its failure, and
    # check the registered copy against the run directory copy before that
    # one is removed.
    if ! datalad containers-list 2>/dev/null | grep -q "${container_name}"; then
        if ! datalad containers-add \
            --url "${PWD}/../${sif_filename}" \
            "${container_name}"; then
            if ! rm -f "../${sif_filename}"; then
                echo "WARNING: could not remove the run directory copy ${PWD%/*}/${sif_filename}." >&2
            fi
            echo "ERROR: datalad containers-add failed for ${container_name}." >&2
            # containers-add copies the image before it writes the config; a
            # copy it has already annexed (a symlink into the annex) is
            # read-only and blocks a rerun. A plain partial file does not.
            if [ -L ".datalad/environments/${container_name}/image" ]; then
                local q
                q=$(printf %q "$PWD")
                echo "It left a partial registration. Remove the container dataset and rerun: chmod -R u+w ${q} && rm -rf ${q}" >&2
            fi
            exit 1
        fi
    fi
    babs_check_registered "${PWD}/.datalad/environments/${container_name}/image" \
        "$src" "$PWD" "../${sif_filename}"

    cd ../ || exit 1

    # Remove the SIF file if it exists
    if [ -f "${PWD}/${sif_filename}" ]; then
        rm -rf "${sif_filename}"
    fi
}

# Prepare YAML config - copy from template and substitute variables
# Usage: babs_prepare_yaml_config <template_path> <output_path> <subst_var1>=<value1> ...
babs_prepare_yaml_config() {
    local template_path="$1"
    local output_path="$2"
    shift 2

    # Render on every run, replacing a config an earlier attempt left in
    # RUN_DIR. A reused config kept that attempt's inputs (BABS_NIDM_DERIV,
    # DATALAD_SET_DIR, FS_LICENSE, ...) while the log printed this run's.
    echo "Creating config YAML file from template..."

    # Copy template to output first. Remove the old file rather than write
    # over it: a read-only config would make cp fail and leave the old one in
    # place, and a symlink would have cp overwrite the file it points to.
    rm -f "$output_path"
    if ! cp "$template_path" "$output_path"; then
        echo "ERROR: cannot write the config ${output_path}." >&2
        exit 1
    fi

    # Perform substitutions using sed for more reliable pattern matching
    while [ $# -gt 0 ]; do
        local subst="$1"
        local var="${subst%%=*}"
        local value="${subst#*=}"

        # Escape only the characters that are special in a sed *replacement*:
        # backslash, ampersand, and the '/' delimiter. Regex metacharacters such
        # as '.' must NOT be escaped here (this is replacement text, not a
        # pattern) or they leak literal backslashes into the config, e.g.
        # "license.txt" -> "license\.txt". Escape backslash first.
        local escaped_value
        escaped_value=$(printf '%s' "$value" | sed -e 's/\\/\\\\/g' -e 's/&/\\&/g' -e 's/\//\\\//g')

        # Replace both ${VAR} and $VAR forms. sed -i writes a new file in the
        # config's directory, so it fails on a run dir that is not writable or
        # a full disk; stop there instead of passing on the bare template.
        if ! sed -i -e "s/\${${var}}/${escaped_value}/g" -e "s/\$${var}/${escaped_value}/g" "$output_path"; then
            echo "ERROR: cannot write the config ${output_path}." >&2
            exit 1
        fi

        shift
    done

    echo "YAML config file created at $output_path"
}

# Add BABS's session placeholder only for session-wise projects. BABS defines
# $sesid in session job scripts, but not in subject job scripts.
# Usage: babs_configure_session_selection <config_path> <processing_level>
babs_configure_session_selection() {
    local config_path="$1"
    local processing_level="$2"

    if [ ! -f "$config_path" ]; then
        echo "ERROR: Config file not found: $config_path" >&2
        return 1
    fi

    # Idempotent: a config that already holds the flag ends up with one.
    sed -i '/^[[:space:]]*\$SESSION_SELECTION_FLAG:/d' "$config_path"

    if [ "$processing_level" = "session" ]; then
        if ! grep -q '^[[:space:]]*\$SUBJECT_SELECTION_FLAG:' "$config_path"; then
            echo "ERROR: \$SUBJECT_SELECTION_FLAG not found in $config_path" >&2
            return 1
        fi
        sed -i \
            '/^[[:space:]]*\$SUBJECT_SELECTION_FLAG:/a\    $SESSION_SELECTION_FLAG: "--session-label"' \
            "$config_path"
    fi
}

# Stop unless a version is <min> or later.
# Usage: babs_require_min_version <VAR_NAME> <version> <min> <what needs it>
babs_require_min_version() {
    local var_name="$1" version="$2" min="$3" needed_by="$4"
    if [ "$(printf '%s\n%s\n' "$min" "$version" | sort -V | head -1)" != "$min" ]; then
        echo "ERROR: ${needed_by} needs ${var_name} ${min} or later, got ${version}" >&2
        exit 1
    fi
}

# The input records and the PyNIDM inside the image must come from the same
# major PyNIDM release (README, NIDM versions). Judged only when
# BABS_NIDM_DERIV is named nidm_<X.Y.Z>; another name (nidm, nidm_5.0,
# nidm_5.0.0-fix) is deliberately not checked. Each wrapper passes the first
# app version built on PyNIDM 5; a later PyNIDM release needs a second
# boundary here, and until then its folders are refused.
# Usage: babs_require_nidm_match <VAR_NAME> <version> <first version on PyNIDM 5>
babs_require_nidm_match() {
    local var_name="$1" version="$2" pynidm5_from="$3" image_major deriv_major
    local versioned='^nidm_([0-9]+)\.[0-9]+\.[0-9]+$'
    # Matched first in the caller's locale: a name with other digits, such as
    # a fullwidth one, is then refused below instead of passing as a name that
    # is not checked.
    [[ "$BABS_NIDM_DERIV" =~ $versioned ]] || return 0
    if ! babs_ascii_match "$BABS_NIDM_DERIV" "$versioned"; then
        echo "ERROR: BABS_NIDM_DERIV must be written with ASCII digits, got '${BABS_NIDM_DERIV}'" >&2
        exit 1
    fi
    deriv_major=$((10#${BASH_REMATCH[1]}))
    if [ "$deriv_major" != 4 ] && [ "$deriv_major" != 5 ]; then
        echo "ERROR: BABS_NIDM_DERIV=${BABS_NIDM_DERIV} holds records written by PyNIDM ${deriv_major}, and no image boundary is known for that release. Add one to babs_require_nidm_match in babs_common.sh." >&2
        exit 1
    fi
    if [ "$(printf '%s\n%s\n' "$pynidm5_from" "$version" | sort -V | head -1)" = "$pynidm5_from" ]; then
        image_major=5
    else
        image_major=4
    fi
    if [ "$deriv_major" != "$image_major" ]; then
        echo "ERROR: ${var_name}=${version} runs PyNIDM ${image_major}, but BABS_NIDM_DERIV=${BABS_NIDM_DERIV} holds records written by PyNIDM ${deriv_major}. Use images from ${pynidm5_from} on with nidm_5.0.0, or earlier images with nidm_4.5.0." >&2
        exit 1
    fi
}

# Pass mriqc-nidm's --max-voxel-size through bids_app_args.
# Usage: babs_configure_max_voxel_size <config_path> <mm or empty> <mriqc_version>
# An empty value leaves every T1w, T2w and bold image rated. The option
# exists from mriqc-nidm 0.1.3; older images forward it to MRIQC, which
# rejects it in every job.
# The mriqc wrapper never reaches the check below with an older image: the
# --modalities floor (babs_require_min_version) and babs_require_nidm_match
# (under the default BABS_NIDM_DERIV=nidm_5.0.0, mriqc-nidm below 0.1.4)
# each refuse it first. The check stays because this function is callable on
# its own and the floors are independent requirements.
babs_configure_max_voxel_size() {
    local config_path="$1"
    local max_voxel_size="$2"
    local mriqc_version="$3"
    local min="0.1.3"

    if [ ! -f "$config_path" ]; then
        echo "ERROR: Config file not found: $config_path" >&2
        return 1
    fi

    # Idempotent: drop any limit already there, since YAML keeps the last of
    # two duplicate keys.
    sed -i '/^[[:space:]]*--max-voxel-size:/d' "$config_path"

    [ -n "$max_voxel_size" ] || return 0

    if ! babs_ascii_match "$max_voxel_size" '^[0-9]+([.][0-9]+)?$' \
        || [[ "$max_voxel_size" =~ ^0+([.]0+)?$ ]]; then
        echo "ERROR: MRIQC_MAX_VOXEL_SIZE must be a positive number of mm, got '$max_voxel_size'" >&2
        return 1
    fi
    if [ "$(printf '%s\n%s\n' "$min" "$mriqc_version" | sort -V | head -1)" != "$min" ]; then
        echo "ERROR: MRIQC_MAX_VOXEL_SIZE needs mriqc-nidm ${min} or later, got ${mriqc_version}" >&2
        return 1
    fi
    if ! grep -q '^[[:space:]]*\$SUBJECT_SELECTION_FLAG:' "$config_path"; then
        echo "ERROR: \$SUBJECT_SELECTION_FLAG not found in $config_path" >&2
        return 1
    fi
    sed -i \
        "/^[[:space:]]*\\\$SUBJECT_SELECTION_FLAG:/a\\    --max-voxel-size: \"${max_voxel_size}\"" \
        "$config_path"
}

# Resolve the NIDM input dataset for a dataset/site.
# Usage: babs_nidm_origin <dataset_name> <site_name>
babs_nidm_origin() {
    echo "${DATALAD_SET_DIR}/${1}/site-${2}/derivatives/${BABS_NIDM_DERIV}"
}

# Resolve the BABS project directory inside the study tree.
# The project must live beside the other derivatives (that is where the study
# layout expects results to land), NOT in scratch: scratch is only the compute
# space, and a project created there is invisible to anything reading the study.
# The folder is named <app>-<version> (e.g. ants-nidm-0.2.4): the version is the
# one that picks the image, container and zip suffix, so the name says what ran.
# Runs before this layout were named babs-<app>[-x-y-z]; babs_check_older_projects
# looks at those (and at other versions' <app>-<version> folders) before a run.
# Usage: babs_study_output_dir <dataset_name> <site_name> <app_name> <version>
babs_study_output_dir() {
    # BABS_OUTPUT_DIR wins when set: it places the project at an arbitrary path.
    # Renaming after `babs init` is not a simple `mv`: babs bakes absolute paths
    # into code/submit_job_template.yaml, so the final path has to be chosen up
    # front.
    if [ -n "${BABS_OUTPUT_DIR:-}" ]; then
        echo "$BABS_OUTPUT_DIR"
        return
    fi
    local version="${4:-}"
    if ! babs_ascii_match "$version" '^[0-9]+\.[0-9]+\.[0-9]+$'; then
        echo "ERROR: the project folder name needs the app version (ANTS_VERSION, FS_VERSION or MRIQC_VERSION) as X.Y.Z, got '${version}'" >&2
        return 1
    fi
    # Default is <app>-<version> with no date: the project's own git history
    # carries every date that matters, and a date suffix is what previously left
    # the study with parallel half-runs (babs-freesurfer-nidm_aug20 + _aug26)
    # that then had to be hand-merged and renamed. RUN_DATE still stamps the
    # scratch run dir, the compute space, the log file and the SLURM job name,
    # which are per-attempt rather than part of the deliverable. A new version
    # is a new folder, so it never collides with an earlier version's project.
    # If a project already exists here, the wrapper stops
    # (babs_check_no_project) -- deliberately: resuming a site is `babs submit`
    # in its project, and redoing the same version is a decision, made
    # explicit via BABS_OUTPUT_DIR.
    echo "${DATALAD_SET_DIR}/${1}/site-${2}/derivatives/${3}-${version}"
}

# Check NIDM directory for incremental building
# Usage: babs_check_nidm <dataset_name> <site_name>
babs_check_nidm() {
    local dataset_name="$1"
    local site_name="$2"
    local nidm_dir
    nidm_dir="$(babs_nidm_origin "$dataset_name" "$site_name")"

    # Per-subject layout: <nidm_deriv>/sub-<id>/nidm.ttl (there is no nidm.ttl at
    # the derivative root, so checking for one there always reported "not found").
    if [ -d "$nidm_dir" ] && compgen -G "${nidm_dir}/sub-*/nidm.ttl" >/dev/null; then
        local n
        n=$(compgen -G "${nidm_dir}/sub-*/nidm.ttl" | wc -l)
        echo "Found NIDM at $nidm_dir (${n} subject file(s)) - NIDM will be built incrementally"
    else
        echo "No NIDM found at $nidm_dir - NIDM will be created from scratch"
    fi
}

# Resolve the Unix group that should own write access to a BABS project.
#
# Why this matters: without `--shared_group`, `babs init` creates the analysis
# dataset with core.sharedRepository unset. git-annex then chmods every content
# directory under .git/annex/objects to 0555 (r-xr-xr-x). Adding or dropping a
# key requires *writing* that directory, and restoring the write bit requires
# chmod -- which only the file's OWNER may do, never a mere group member. The
# net effect is that a collaborator in the right Unix group can read the whole
# derivative but cannot write a single annexed file, which is why the only way
# to contribute was to clone it (the `_pub` clones under site-Caltech).
# With --shared_group, annex creates those directories 2775 instead and any
# group member can write in place.
#
# Default: inherit the group already owning the parent directory, so the project
# matches whatever the study tree uses instead of hardcoding a site-specific
# name. Override with BABS_SHARED_GROUP; set it to "none" to opt out entirely.
# Usage: babs_shared_group <output_dir>
babs_shared_group() {
    local output_dir="$1"

    if [ "${BABS_SHARED_GROUP:-}" = "none" ]; then
        return 0
    fi
    if [ -n "${BABS_SHARED_GROUP:-}" ]; then
        echo "$BABS_SHARED_GROUP"
        return 0
    fi

    # Walk up to the first existing ancestor -- output_dir itself does not exist
    # yet at `babs init` time.
    local probe="$output_dir"
    while [ -n "$probe" ] && [ ! -d "$probe" ]; do
        probe=$(dirname "$probe")
        [ "$probe" = "/" ] && break
    done
    [ -d "$probe" ] || return 0

    local grp
    grp=$(stat -c '%G' "$probe" 2>/dev/null) || return 0
    # A personal group (same name as the user) grants nothing to collaborators.
    if [ -z "$grp" ] || [ "$grp" = "UNKNOWN" ] || [ "$grp" = "$(id -un)" ]; then
        return 0
    fi
    echo "$grp"
}

# Stop if a BABS project already exists at the output directory. babs init
# refuses one, and a run that went on would submit into the old project, with
# the version, config and inputs of its own init, not this run's.
# Usage: babs_check_no_project <output_dir>
babs_check_no_project() {
    local output_dir="$1"
    # The wrapper changes into the run dir before babs init, so a relative
    # path would be checked here and used somewhere else.
    if [[ "$output_dir" != /* ]]; then
        echo "ERROR: the project path must be absolute, got '${output_dir}' (from BABS_OUTPUT_DIR or DATALAD_SET_DIR)." >&2
        exit 1
    fi
    if [ -e "$output_dir" ] || [ -L "$output_dir" ]; then
        # babs init makes .babs/ in the project once it has started; any other
        # directory here is not one, and may hold other work.
        if [ -d "$output_dir/.babs" ] && [ ! -L "$output_dir" ]; then
            echo "ERROR: a BABS project already exists at ${output_dir}." >&2
            echo "  To submit more of its jobs: cd \"${output_dir}\" && babs submit" >&2
            echo "  If an earlier run stopped at text2git or the push, run the commands its log printed first." >&2
            echo "  If babs submit there says to run babs init first, babs init did not finish and the directory holds no usable project: remove it and run the wrapper again." >&2
            echo "  To build a new project with this run's settings, set BABS_OUTPUT_DIR to a new absolute path." >&2
        elif [ -d "$output_dir" ] && [ ! -L "$output_dir" ] && [ -z "$(ls -A "$output_dir" 2>/dev/null)" ]; then
            echo "ERROR: ${output_dir} exists and is empty, as a babs init that did not finish can leave it." >&2
            echo "  Remove it with: rmdir \"${output_dir}\"" >&2
            echo "  then run the wrapper again, or set BABS_OUTPUT_DIR to a new absolute path." >&2
        else
            echo "ERROR: ${output_dir} already exists and is not a BABS project (it has no .babs/)." >&2
            echo "  Set BABS_OUTPUT_DIR to an absolute path that does not exist yet." >&2
        fi
        exit 1
    fi
}

# Look for this app's other BABS projects at the site before making a new one.
# babs_check_no_project only sees the folder this run would create, and older
# runs used other names (babs-<app>, babs-<app>-x-y-z, babs-<app>_<date>). A
# project whose registered container is this run's container already runs this
# version: stop, as for an existing project at the default path. So does one
# whose container cannot be read (no containers dataset, an unreadable config,
# or a copy of a project), since it may be the same version. Projects of other
# versions are listed and kept; the new version gets its own folder. The
# container is read from containers/ (analysis_path ".") or analysis/containers/
# (the layout before it). Skipped when BABS_OUTPUT_DIR is set: the path is then
# an explicit choice.
# Usage: babs_check_older_projects <dataset_name> <site_name> <app_name> <container_name> <output_dir>
babs_check_older_projects() {
    [ -n "${BABS_OUTPUT_DIR:-}" ] && return 0
    local app="$3" container_name="$4" output_dir="$5"
    local derivs="${DATALAD_SET_DIR}/${1}/site-${2}/derivatives"
    local dir cfg names same=() unknown=() other=()
    [ -d "$derivs" ] || return 0
    shopt -s nullglob
    for dir in "$derivs/babs-${app}" "$derivs/babs-${app}"[-_]* "$derivs/${app}"-[0-9]*; do
        # a symlink is followed: it may name the same project under another name
        [ -d "$dir/.babs" ] || continue
        names=""
        for cfg in "$dir/containers/.datalad/config" "$dir/analysis/containers/.datalad/config"; do
            names=$(git config -f "$cfg" --name-only \
                        --get-regexp '^datalad\.containers\..*\.image$' 2>/dev/null \
                    | sed -e 's/^datalad\.containers\.//' -e 's/\.image$//' | paste -sd, -)
            [ -n "$names" ] && break
        done
        if [ -z "$names" ]; then
            unknown+=("$dir")
        elif [[ ",${names}," == *",${container_name},"* ]]; then
            same+=("$dir")
        else
            other+=("${dir} (container: ${names})")
        fi
    done
    shopt -u nullglob
    if [ "${#same[@]}" -gt 0 ]; then
        echo "ERROR: a BABS project for ${container_name} already exists at this site, under an older folder name:" >&2
        printf '  %s\n' "${same[@]}" >&2
        echo "  To submit more of its jobs: cd \"${same[0]}\" && babs submit" >&2
        echo "  If that folder is a copy of a project rather than the project, or to build a second" >&2
        echo "  project of this version anyway, set BABS_OUTPUT_DIR=\"${output_dir}\" (or another new path)." >&2
        exit 1
    fi
    if [ "${#unknown[@]}" -gt 0 ]; then
        echo "ERROR: cannot tell which container these ${app} projects at this site register, so they may run this version (${container_name}):" >&2
        printf '  %s\n' "${unknown[@]}" >&2
        echo "  (no containers/.datalad/config or analysis/containers/.datalad/config could be read; a copy of a project often has none.)" >&2
        echo "  If none of them runs ${container_name}, set BABS_OUTPUT_DIR=\"${output_dir}\" to go on." >&2
        exit 1
    fi
    if [ "${#other[@]}" -gt 0 ]; then
        echo "Other ${app} projects at this site, kept as they are; this run makes its own folder:"
        printf '  %s\n' "${other[@]}"
    fi
}

# Initialize BABS and submit jobs
# Usage: babs_init_and_submit <container_ds_path> <container_name> <config_path> <output_dir> <processing_level>
babs_init_and_submit() {
    local container_ds_path="$1"
    local container_name="$2"
    local config_path="$3"
    local output_dir="$4"
    local processing_level="${5:-subject}"
    # The command to submit this run's jobs by hand, keeping the ramp.
    local submit_cmd="cd \"${output_dir}\" && babs submit${BABS_SUBMIT_COUNT:+ --count ${BABS_SUBMIT_COUNT}}"

    babs_check_no_project "$output_dir"

    echo "Initializing BABS with the dataset-specific output directory..."

    # Optional pilot / re-run subset: set BABS_LIST_SUB_FILE to a CSV with a
    # 'sub_id' column (plus 'ses_id' for session-level projects) to restrict the
    # project to those subjects. Unset means "every subject in the input".
    local list_sub_args=()
    if [ -n "${BABS_LIST_SUB_FILE:-}" ]; then
        if [ ! -f "$BABS_LIST_SUB_FILE" ]; then
            echo "ERROR: BABS_LIST_SUB_FILE not found: $BABS_LIST_SUB_FILE" >&2
            exit 1
        fi
        echo "Restricting project to subjects listed in $BABS_LIST_SUB_FILE:"
        cat "$BABS_LIST_SUB_FILE"
        list_sub_args=( --list_sub_file "$BABS_LIST_SUB_FILE" )
    fi

    # See babs_shared_group() for why an unshared annex is effectively
    # read-only for everyone except the user who ran `babs init`.
    local shared_args=()
    local shared_grp
    shared_grp=$(babs_shared_group "${output_dir}")
    if [ -n "$shared_grp" ]; then
        echo "Granting write access to Unix group: ${shared_grp}"
        shared_args=( --shared_group "$shared_grp" )
    else
        echo "NOTE: no shared group resolved; project will be writable only by $(id -un)."
    fi

    if ! babs init \
        --container_ds "${container_ds_path}" \
        --container_name "${container_name}" \
        --container_config "${config_path}" \
        --processing_level "${processing_level}" \
        --queue slurm \
        ${shared_args[@]+"${shared_args[@]}"} \
        ${list_sub_args[@]+"${list_sub_args[@]}"} \
        "${output_dir}"; then
        echo "ERROR: babs init failed for ${output_dir}; nothing was submitted." >&2
        exit 1
    fi

    cd "${output_dir}" || exit 1

    # Put text files in git instead of git-annex.
    #
    # BABS hardcodes cfg_proc='yoda' when it creates the analysis dataset
    # (bootstrap.py), so text2git cannot be passed through `babs init` and has to
    # be applied to the project afterwards. Without it EVERY output is annexed --
    # including the .ttl, .json and .tsv that are the point of these derivatives.
    # Annexed files are 0444 symlinks into .git/annex/objects, so they cannot be
    # read without `datalad get`, cannot be diffed by git, and cannot be edited by
    # anyone but the annex object owner. Applying it here (before any job runs)
    # means the rule is in .gitattributes ahead of the first harvested output.
    #
    # Binaries -- the per-subject zips, .nii.gz, .svg -- still go to annex, which
    # is what we want: this only changes where *text* lands.
    if [ "${BABS_TEXT2GIT:-1}" = "1" ]; then
        echo "Applying text2git so .ttl/.json/.tsv land in git, not annex..."
        if ! datalad run-procedure -d "${output_dir}" cfg_text2git; then
            echo "ERROR: text2git could not be applied to ${output_dir}; nothing was submitted." >&2
            echo "  After fixing the cause, in the project run:" >&2
            echo "    datalad run-procedure cfg_text2git" >&2
            echo "    datalad push --to input --data nothing && datalad push --to output --data nothing" >&2
            echo "  and then: ${submit_cmd}" >&2
            exit 1
        fi

        # Push the commit to both RIA siblings immediately. `babs init` already
        # published master to them BEFORE this commit existed, and nothing later
        # pushes it: `babs submit` does no push, jobs clone from the input RIA,
        # and `babs merge` advances the output RIA from the job branches. Left
        # unpushed, the rule (a) never reaches the job clones, and (b) strands
        # the local branch permanently one commit ahead of output/master -- a
        # root-level .gitattributes change, outside code/, which is exactly the
        # divergence post_babs.sh refuses to auto-replay at harvest time.
        # --data nothing: this is a git-history push, no annexed content.
        echo "Publishing the text2git commit to the RIA siblings..."
        if ! datalad push --to input --data nothing || ! datalad push --to output --data nothing; then
            echo "ERROR: the text2git commit could not be pushed to the RIA siblings of ${output_dir}; nothing was submitted." >&2
            echo "  After fixing the cause, in the project run:" >&2
            echo "    datalad push --to input --data nothing && datalad push --to output --data nothing" >&2
            echo "  and then: ${submit_cmd}" >&2
            exit 1
        fi
    fi

    # Check the setup before submitting.
    #
    # NOTE: `babs check-setup` currently crashes on the PR #369 BIDS-study layout
    # (analysis_path=".", inputs under sourcedata/). check_setup.py hardcodes a
    # pre-check on `<analysis_path>/inputs/data` that does not exist in that
    # layout, raising FileNotFoundError before it reaches the real per-input-
    # dataset validation. That pre-check is redundant with the per-dataset loop
    # that follows it, so bypassing check-setup does not lose validation of the
    # input datasets themselves.
    #
    # It DOES cost something, though, and not just dataset checks: `--job_test`
    # is documented in babs as "Whether to submit and run a test job", so
    # skipping it skips a real sbatch submission with this config's
    # cluster_resources. That is not hypothetical -- the ants config once asked
    # for --time=18:00:00 against mit_normal's 12h cap, which sbatch rejects
    # outright, and with this flag set the project built completely and then
    # submitted nothing. A test job would have surfaced it at setup time.
    #
    # So: use it to work around the upstream crash, not as a default. Set
    # BABS_SKIP_CHECK_SETUP=1 for study-layout projects until babs fixes
    # check_setup.py upstream.
    local check_setup_ok=0
    if [ "${BABS_SKIP_CHECK_SETUP:-0}" = "1" ]; then
        echo "BABS_SKIP_CHECK_SETUP=1: skipping 'babs check-setup'"
        echo "  (works around babs check_setup.py hardcoded 'inputs/data' check"
        echo "   that is incompatible with the PR #369 BIDS-study layout)."
        check_setup_ok=1
    else
        echo "Checking BABS setup..."
        if babs check-setup "${PWD}" --job_test; then
            check_setup_ok=1
        fi
    fi

    # Optional controlled ramp: set BABS_SUBMIT_COUNT=N to submit only the first
    # N jobs. Use it when an app's memory/wall-clock needs are still unverified --
    # measure MaxRSS/Elapsed from the first completions, size cluster_resources
    # from real data, then `babs submit` the rest into the same project. Unset
    # means "submit every remaining job".
    local submit_args=()
    if [ -n "${BABS_SUBMIT_COUNT:-}" ]; then
        if ! babs_ascii_match "$BABS_SUBMIT_COUNT" '^[1-9][0-9]*$'; then
            echo "ERROR: BABS_SUBMIT_COUNT must be a positive integer (got '$BABS_SUBMIT_COUNT')" >&2
            exit 1
        fi
        submit_args=( --count "$BABS_SUBMIT_COUNT" )
    fi
    # The command to submit this run's jobs by hand, keeping the ramp.

    if [ "$check_setup_ok" -eq 1 ]; then
        if [ -n "${BABS_SUBMIT_COUNT:-}" ]; then
            echo "Submitting first ${BABS_SUBMIT_COUNT} job(s) (BABS_SUBMIT_COUNT set)..."
            echo "  Submit the rest later with: babs submit \"${output_dir}\""
        else
            echo "Submitting all jobs..."
        fi
        if ! babs submit ${submit_args[@]+"${submit_args[@]}"}; then
            echo "ERROR: babs submit failed for ${output_dir}. Review the errors above, then submit with: ${submit_cmd}" >&2
            exit 1
        fi
    else
        echo "BABS setup check failed. Please review the errors above."
        echo "The project is built; nothing was submitted. If this is the known"
        echo "study-layout check_setup bug (FileNotFoundError on"
        echo "'<project>/inputs/data'), or once you have reviewed the errors, submit with:"
        echo "  ${submit_cmd}"
        echo "Set BABS_SKIP_CHECK_SETUP=1 on later runs to skip the check."
        exit 1
    fi
}

# Print completion message
# Usage: babs_print_completion <output_dir>
babs_print_completion() {
    local output_dir="$1"
    echo "=== Script completed at $(date) ===" | tee -a "$LOG_FILE"
    echo "Output directory: $output_dir" | tee -a "$LOG_FILE"
    echo "Log file: $LOG_FILE" | tee -a "$LOG_FILE"
}

# Print usage and examples to stderr. Call after an "ERROR: ..." line in any
# arg-handling failure path so users see a consistent message.
babs_print_usage() {
    echo "  Usage: $0 <site_name> <dataset_name> [processing_level]" >&2
    echo "    processing_level: 'subject' (default) or 'session'" >&2
    echo "  Example: $0 Caltech study-ABIDE subject" >&2
    echo "  Example: $0 Brown study-ADHD200 session" >&2
}

# Validate arguments
# Usage: babs_validate_args <site_name> <dataset_name> <processing_level>
# processing_level must be "subject" or "session" (no empty allowed; callers
# should default to "subject" before passing in).
babs_validate_args() {
    local site_name="$1"
    local dataset_name="$2"
    local processing_level="$3"
    # The name check below uses =~, whose A-Z, a-z and 0-9 follow the locale's
    # collation: under a UTF-8 locale they also match "é" or a fullwidth digit.
    # Local to this function: the caller's locale is unchanged.
    local LC_ALL=C

    if [ -z "$site_name" ] || [ -z "$dataset_name" ]; then
        echo "ERROR: Missing arguments." >&2
        babs_print_usage
        exit 1
    fi

    # Both names go into paths (run dir, log file), so a "/" or a space would
    # point them somewhere else or at nothing.
    local name
    for name in "$site_name" "$dataset_name"; do
        if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
            echo "ERROR: site and dataset names must start with a letter or digit and hold only letters, digits, '.', '_' and '-' (got '$name')" >&2
            babs_print_usage
            exit 1
        fi
    done

    if [ "$processing_level" != "subject" ] && [ "$processing_level" != "session" ]; then
        echo "ERROR: processing_level must be either 'subject' or 'session' (provided: '$processing_level')" >&2
        babs_print_usage
        exit 1
    fi
}

# Parse positional arguments for the wrapper scripts.
# Sets globals: SITE_NAME, DATASET_NAME, PROCESSING_LEVEL.
# Usage: babs_parse_args "$@"
babs_parse_args() {
    if [ "$#" -gt 3 ]; then
        echo "ERROR: Too many arguments ($#)." >&2
        babs_print_usage
        exit 1
    fi

    SITE_NAME="$1"
    DATASET_NAME="$2"
    PROCESSING_LEVEL="${3:-subject}"

    babs_validate_args "$SITE_NAME" "$DATASET_NAME" "$PROCESSING_LEVEL"
}
