#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TEST_TMPDIR"' EXIT

# babs_common.sh sources ./.env when there is one. Start in the temp dir so
# the result does not depend on a .env in the repo root.
cd "$TEST_TMPDIR"
source "$REPO_ROOT/babs_common.sh"

for template in "$REPO_ROOT"/config_*-nidm.yaml; do
    config_path="$TEST_TMPDIR/$(basename "$template")"
    babs_prepare_yaml_config \
        "$template" \
        "$config_path" \
        "BIDS_ORIGIN=/tmp/BIDS" \
        "NIDM_ORIGIN=/tmp/NIDM" \
        "COMPUTE_SPACE=/tmp/compute" \
        "RUN_DATE=260722"

    grep -q '^analysis_path: "\."$' "$config_path"
    grep -q '^input_ria_path: "\.babs/input_ria"$' "$config_path"
    grep -q '^output_ria_path: "\.babs/output_ria"$' "$config_path"
    grep -q 'path_in_babs: sourcedata/BIDS' "$config_path"
    grep -q 'path_in_babs: sourcedata/NIDM' "$config_path"

    # MRIQC rates T1w, T2w and bold only: without --modalities it adds dwi,
    # whose IQM JSON mriqc-nidm cannot convert, so every subject with a dwi
    # image would fail and lose its other IQMs too.
    # BABS passes only the bids_app_args block to the app, so the line has to
    # be in that block.
    if [ "$(basename "$template")" = config_mriqc-nidm.yaml ]; then
        app_args=$(awk '/^bids_app_args:/ {f = 1; next} /^[^[:space:]#]/ {f = 0} f' "$config_path")
        if [ "$(grep -c '^[[:space:]]*--modalities:' "$config_path")" -ne 1 ] \
            || ! grep -qx '    --modalities: "T1w T2w bold"' <<< "$app_args"; then
            echo "$template must hold one line under bids_app_args: --modalities: \"T1w T2w bold\"" >&2
            exit 1
        fi

        # babs_require_min_version: the mriqc wrapper's floor for --modalities.
        # It exits on a version below the floor, so each call runs in a subshell.
        min_failures=0
        for v in 0.1.3 0.1.4 0.1.10 1.0.0; do
            if ! ( babs_require_min_version MRIQC_VERSION "$v" 0.1.3 test ) 2>/dev/null; then
                echo "MRIQC_VERSION=$v was refused by a 0.1.3 floor" >&2
                min_failures=$((min_failures + 1))
            fi
        done
        for v in 0.1.0 0.1.2 0.0.9; do
            if ( babs_require_min_version MRIQC_VERSION "$v" 0.1.3 test ) 2>/dev/null; then
                echo "MRIQC_VERSION=$v was accepted by a 0.1.3 floor" >&2
                min_failures=$((min_failures + 1))
            fi
        done
        # The mriqc wrapper applies the floor before anything else runs: with
        # MRIQC_VERSION=0.1.2 it stops with the floor's message and does not
        # get as far as choosing the run date.
        floor_dir="$TEST_TMPDIR/floor_cwd"
        mkdir -p "$floor_dir"
        floor_out=$(cd "$floor_dir" && env -i PATH=/usr/bin:/bin HOME="$floor_dir" MRIQC_VERSION=0.1.2 \
            bash "$REPO_ROOT/mriqc-nidm_babs_script.sh" A study-TEST 2>&1) && floor_status=0 || floor_status=$?
        if [ "$floor_status" -eq 0 ] || [[ "$floor_out" != *"needs MRIQC_VERSION 0.1.3 or later, got 0.1.2"* ]] \
            || [[ "$floor_out" == *"Using RUN_DATE"* ]]; then
            echo "mriqc-nidm_babs_script.sh with MRIQC_VERSION=0.1.2 (exit $floor_status) did not stop at the 0.1.3 floor: $floor_out" >&2
            min_failures=$((min_failures + 1))
        fi
        test "$min_failures" -eq 0
    fi

    # The per-subject zip scheme depends on ${subid} SURVIVING templating:
    # babs_prepare_yaml_config only substitutes the vars passed to it, so
    # ${subid} must reach the rendered participant_job.sh where bash expands it
    # per job. If a future change ever substitutes it, every job would zip the
    # same literal folder name and the subjects would collide again.
    grep -q '^[[:space:]]*\${subid}: ' "$config_path"

    babs_configure_session_selection "$config_path" subject
    if grep -q '^[[:space:]]*\$SESSION_SELECTION_FLAG:' "$config_path"; then
        echo "Session selection leaked into subject config: $config_path" >&2
        exit 1
    fi

    babs_configure_session_selection "$config_path" session
    test "$(grep -c '^[[:space:]]*\$SESSION_SELECTION_FLAG: "--session-label"$' "$config_path")" -eq 1

    # Reconfiguration must be idempotent.
    babs_configure_session_selection "$config_path" session
    test "$(grep -c '^[[:space:]]*\$SESSION_SELECTION_FLAG: "--session-label"$' "$config_path")" -eq 1
done

# --max-voxel-size: a config that already holds a limit must end up with exactly the current
# setting, never a second line.
config_path="$TEST_TMPDIR/config_mriqc-nidm.yaml"
count_voxel_lines() { grep -c '^[[:space:]]*--max-voxel-size:' "$config_path" || true; }
babs_configure_max_voxel_size "$config_path" 2 0.1.3
test "$(grep -c '^    --max-voxel-size: "2"$' "$config_path")" -eq 1
babs_configure_max_voxel_size "$config_path" 3 0.1.3
test "$(count_voxel_lines)" -eq 1
grep -q '^    --max-voxel-size: "3"$' "$config_path"
babs_configure_max_voxel_size "$config_path" "" 0.1.3
test "$(count_voxel_lines)" -eq 0
for bad in 0 00 0.0 -1 2mm abc; do
    if babs_configure_max_voxel_size "$config_path" "$bad" 0.1.3 2>/dev/null; then
        echo "MRIQC_MAX_VOXEL_SIZE='$bad' was accepted" >&2
        exit 1
    fi
done
if babs_configure_max_voxel_size "$config_path" 2 0.1.2 2>/dev/null; then
    echo "--max-voxel-size was accepted for mriqc-nidm 0.1.2" >&2
    exit 1
fi
babs_configure_max_voxel_size "$config_path" 1.5 0.1.10
grep -q '^    --max-voxel-size: "1.5"$' "$config_path"
test "$(count_voxel_lines)" -eq 1

# Without the line it inserts after, it must fail instead of dropping the limit.
no_anchor="$TEST_TMPDIR/config_no_anchor.yaml"
grep -v '^[[:space:]]*\$SUBJECT_SELECTION_FLAG:' "$config_path" > "$no_anchor"
if babs_configure_max_voxel_size "$no_anchor" 2 0.1.3 2>/dev/null; then
    echo "--max-voxel-size was accepted without \$SUBJECT_SELECTION_FLAG" >&2
    exit 1
fi

# babs_check_zip_version: the rendered config must zip under this run's version.
# The check exits on a mismatch, so each call runs in a subshell.
zip_check() {  # <ZIP_VERSION> <config>
    ( ZIP_VERSION="$1"; babs_check_zip_version "$2" ANTS_VERSION ) >/dev/null 2>&1
}
zip_config="$TEST_TMPDIR/zip_config.yaml"
write_zip_config() {  # <value of an unrelated option> <zip version>
    printf '%s\n' \
        'bids_app_args:' \
        '    --skip-bids-validation: ""' \
        "    --some-option: \"$1\"" \
        'zip_foldernames:' \
        "    \${subid}: \"$2\"" > "$zip_config"
}
zip_failures=0
write_zip_config other 0-2-2
if ! zip_check 0-2-2 "$zip_config"; then
    echo "a config zipping as 0-2-2 was rejected for ZIP_VERSION=0-2-2" >&2
    zip_failures=$((zip_failures + 1))
fi
if zip_check 0-2-3 "$zip_config"; then
    echo "a config zipping as 0-2-2 was accepted for ZIP_VERSION=0-2-3" >&2
    zip_failures=$((zip_failures + 1))
fi
# A wrapper that never resolved its version has an empty ZIP_VERSION. The
# config rendered with it zips as "", and other options hold "" too, so an
# empty version must not count as a match.
if zip_check "" "$zip_config"; then
    echo "an empty ZIP_VERSION was accepted" >&2
    zip_failures=$((zip_failures + 1))
fi
write_zip_config other ""
if zip_check "" "$zip_config"; then
    echo "an empty ZIP_VERSION was accepted for a config with an empty zip version" >&2
    zip_failures=$((zip_failures + 1))
fi
# The version has to be the one on the zip line, not any quoted value.
write_zip_config 0-2-3 0-2-2
if zip_check 0-2-3 "$zip_config"; then
    echo "ZIP_VERSION=0-2-3 was accepted because another option holds \"0-2-3\"" >&2
    zip_failures=$((zip_failures + 1))
fi
# The remaining cases write the config lines directly.
write_zip_lines() { printf '%s\n' 'bids_app_args:' '    --skip-bids-validation: ""' "$@" > "$zip_config"; }
# A comment after the value is the same YAML.
write_zip_lines 'zip_foldernames:' '    ${subid}: "0-2-2"  # the version that ran'
if ! zip_check 0-2-2 "$zip_config"; then
    echo "a zip line with a trailing comment was rejected" >&2
    zip_failures=$((zip_failures + 1))
fi
# YAML keeps the last of two equal keys, so two ${subid} lines leave it open
# which version babs zips under: neither may be accepted.
write_zip_lines '    ${subid}: "0-2-3"' 'zip_foldernames:' '    ${subid}: "0-2-2"'
for v in 0-2-3 0-2-2; do
    if zip_check "$v" "$zip_config"; then
        echo "ZIP_VERSION=$v was accepted for a config with two \${subid} lines" >&2
        zip_failures=$((zip_failures + 1))
    fi
done
# The same holds when the second key is written with quotes.
write_zip_lines 'zip_foldernames:' '    ${subid}: "0-2-2"' '    "${subid}": "0-2-3"'
if zip_check 0-2-2 "$zip_config"; then
    echo "ZIP_VERSION=0-2-2 was accepted although a quoted \"\${subid}\" key holds 0-2-3" >&2
    zip_failures=$((zip_failures + 1))
fi
# Single quotes and a space before the colon name the same key.
for second in "    '\${subid}': \"0-2-3\"" '    ${subid} : "0-2-3"'; do
    write_zip_lines 'zip_foldernames:' '    ${subid}: "0-2-2"' "$second"
    if zip_check 0-2-2 "$zip_config"; then
        echo "ZIP_VERSION=0-2-2 was accepted although a second key (${second# *}) holds 0-2-3" >&2
        zip_failures=$((zip_failures + 1))
    fi
done
# A config that is missing or cannot be read is reported as such, not as a
# config with no zip line.
zip_message=$( ( ZIP_VERSION=0-2-2; babs_check_zip_version "$TEST_TMPDIR/no_such.yaml" ANTS_VERSION ) 2>&1 ) && zip_status=0 || zip_status=$?
if [ "$zip_status" -eq 0 ] || [[ "$zip_message" != *"cannot read the config"* ]]; then
    echo "a missing config gave exit $zip_status and: $zip_message" >&2
    zip_failures=$((zip_failures + 1))
fi
# A commented-out zip line is not the zip line.
write_zip_lines 'zip_foldernames:' '    # ${subid}: "0-2-3"' '    ${subid}: "0-2-2"'
if zip_check 0-2-3 "$zip_config"; then
    echo "ZIP_VERSION=0-2-3 was accepted from a commented-out zip line" >&2
    zip_failures=$((zip_failures + 1))
fi
if ! zip_check 0-2-2 "$zip_config"; then
    echo "a commented-out zip line made the live one be rejected" >&2
    zip_failures=$((zip_failures + 1))
fi
# No zip line at all.
write_zip_lines 'zip_foldernames:'
if zip_check 0-2-2 "$zip_config"; then
    echo "a config with no \${subid} line was accepted" >&2
    zip_failures=$((zip_failures + 1))
fi
# ZIP_VERSION has to be X-Y-Z, even when the config holds the same string.
for v in 0.2.2 0-2 0-2-2rc1; do
    write_zip_lines 'zip_foldernames:' "    \${subid}: \"$v\""
    if zip_check "$v" "$zip_config"; then
        echo "ZIP_VERSION=$v, which is not X-Y-Z, was accepted" >&2
        zip_failures=$((zip_failures + 1))
    fi
done
test "$zip_failures" -eq 0

# babs_prepare_yaml_config stops when it cannot write the config, instead of
# passing on an old config or the bare template. In a run dir that cannot be
# written to, a read-only old config cannot be replaced (cp fails; the sed
# check after it stops this case too), and a writable one can be copied over
# but not edited (sed -i needs a new file in that dir). Skipped when the dir stays writable (running as root).
render_failures=0
ro_dir="$TEST_TMPDIR/ro_run_dir"
mkdir -p "$ro_dir"
for old_mode in a-w u+w; do
    echo 'old: "nidm_4.5.0"' > "$ro_dir/config.yaml"
    chmod "$old_mode" "$ro_dir/config.yaml"
    chmod a-w "$ro_dir"
    if [ -w "$ro_dir" ]; then
        chmod u+w "$ro_dir"
        echo "skipping the unwritable run dir case: the dir stays writable" >&2
        break
    fi
    render_message=$( ( babs_prepare_yaml_config "$REPO_ROOT/config_mriqc-nidm.yaml" "$ro_dir/config.yaml" \
        "BIDS_ORIGIN=/tmp/BIDS" "NIDM_ORIGIN=/tmp/NIDM" "COMPUTE_SPACE=/tmp/compute" "RUN_DATE=260722" ) 2>&1 ) \
        && render_status=0 || render_status=$?
    chmod u+w "$ro_dir" "$ro_dir/config.yaml"
    if [ "$render_status" -eq 0 ] || [[ "$render_message" != *"cannot write the config"* ]] \
        || [[ "$render_message" == *"YAML config file created"* ]]; then
        echo "rendering over a config ($old_mode) in an unwritable run dir gave exit $render_status and: $render_message" >&2
        render_failures=$((render_failures + 1))
    fi
done
test "$render_failures" -eq 0

# The version, voxel size and job count checks under a UTF-8 locale, where
# bash's =~ lets [0-9] match digits such as the fullwidth "１". Each takes ASCII
# digits only and leaves the caller's locale alone. Without the locale the
# cases cannot fail, so they are skipped.
UTF8_LOCALE=en_US.UTF-8
if [ "$(LC_ALL=$UTF8_LOCALE locale charmap 2>/dev/null)" = "UTF-8" ]; then
    digit_failures=0
    # refused <label> <message fragment> <command>: the command, run in a
    # subshell under the UTF-8 locale, must fail with that message.
    refused() {
        local out status=0
        out=$( ( export LC_ALL=$UTF8_LOCALE; eval "$3" ) 2>&1 ) || status=$?
        if [ "$status" -eq 0 ] || [[ "$out" != *"$2"* ]]; then
            echo "UTF-8 locale: $1 was not refused with '$2' (exit $status): $out" >&2
            digit_failures=$((digit_failures + 1))
        fi
    }
    # accepted <label> <command>: the command succeeds and LC_ALL is unchanged.
    accepted() {
        local out status=0
        out=$( ( export LC_ALL=$UTF8_LOCALE; eval "$2" >/dev/null; echo "LC_ALL_AFTER=$LC_ALL" ) 2>&1 ) || status=$?
        if [ "$status" -ne 0 ] || ! grep -qx "LC_ALL_AFTER=$UTF8_LOCALE" <<< "$out"; then
            echo "UTF-8 locale: $1 was refused or changed the locale (exit $status): $out" >&2
            digit_failures=$((digit_failures + 1))
        fi
    }

    refused "version 0.2.１" "V must be X.Y.Z" 'babs_resolve_version V 0.2.１'
    accepted "version 0.2.1" 'babs_resolve_version V 0.2.1'

    write_zip_config other 0-2-１
    refused "ZIP_VERSION 0-2-１" "ZIP_VERSION must be X-Y-Z" 'ZIP_VERSION=0-2-１; babs_check_zip_version "$zip_config" V'
    write_zip_config other 0-2-1
    accepted "ZIP_VERSION 0-2-1" 'ZIP_VERSION=0-2-1; babs_check_zip_version "$zip_config" V'

    refused "project folder version 0.2.１" "the project folder name needs the app version" \
        'DATALAD_SET_DIR=/x; babs_study_output_dir study-A B ants-nidm 0.2.１'
    accepted "project folder version 0.2.1" 'DATALAD_SET_DIR=/x; babs_study_output_dir study-A B ants-nidm 0.2.1'

    config_path="$TEST_TMPDIR/config_mriqc-nidm.yaml"
    for v in １ 1.１; do
        refused "max voxel size $v" "must be a positive number of mm" \
            "babs_configure_max_voxel_size \"\$config_path\" $v 0.1.4"
    done
    accepted "max voxel size 1.5" 'babs_configure_max_voxel_size "$config_path" 1.5 0.1.4'

    # With a fullwidth digit in the release, arithmetic failed with a bash
    # error; with one elsewhere, a matching image was accepted.
    for v in nidm_１.0.0 nidm_5.０.0 nidm_5.0.０; do
        refused "BABS_NIDM_DERIV $v" "BABS_NIDM_DERIV must be written with ASCII digits" \
            "BABS_NIDM_DERIV=$v; babs_require_nidm_match V 0.2.4 0.2.3"
    done
    # A mismatched release stays refused, and a name that is not nidm_<X.Y.Z>
    # stays unchecked.
    refused "BABS_NIDM_DERIV nidm_4.０.0 with a PyNIDM 5 image" "ASCII digits" \
        'BABS_NIDM_DERIV=nidm_4.０.0; babs_require_nidm_match V 0.2.4 0.2.3'
    accepted "BABS_NIDM_DERIV nidm_5.0.0" 'BABS_NIDM_DERIV=nidm_5.0.0; babs_require_nidm_match V 0.2.4 0.2.3'
    accepted "BABS_NIDM_DERIV nidm_5.０" 'BABS_NIDM_DERIV=nidm_5.０; babs_require_nidm_match V 0.2.4 0.2.3'

    # BABS_SUBMIT_COUNT is read after babs init, so stand in for babs.
    submit_run() {  # <count>
        babs() {
            case "$1" in
                init) mkdir -p "${@: -1}" ;;
                submit) echo "submitted: $*" ;;
            esac
        }
        BABS_SUBMIT_COUNT="$1" BABS_SKIP_CHECK_SETUP=1 BABS_TEXT2GIT=0 BABS_SHARED_GROUP=none
        rm -rf "$TEST_TMPDIR/submit_project"
        babs_init_and_submit cds container config "$TEST_TMPDIR/submit_project" subject
    }
    refused "BABS_SUBMIT_COUNT 1１" "BABS_SUBMIT_COUNT must be a positive integer" 'submit_run 1１'
    accepted "BABS_SUBMIT_COUNT 11" 'submit_run 11'
    test "$digit_failures" -eq 0
else
    echo "SKIP: $UTF8_LOCALE is not installed; the UTF-8 locale cases did not run"
fi

echo "BABS PR #369 configuration checks passed"
