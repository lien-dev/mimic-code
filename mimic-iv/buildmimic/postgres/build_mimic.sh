#!/bin/bash
# Build MIMIC-IV in PostgreSQL: create the schema, load the data, add the
# constraints and indexes, gather planner statistics, then derive the concepts.
#
# Usage:
#   ./build_mimic.sh [-U <user>] <mimic_data_dir>
#
# -U, --user is the PostgreSQL user to connect as. The default is that of psql:
# PGUSER if set, otherwise your operating system user.
#
# <mimic_data_dir> is the directory holding the hosp/ and icu/ subfolders.
# Compressed (.csv.gz) and uncompressed (.csv) data are both supported.
#
# Each step is recorded in a progress table once it completes, so an
# interrupted build will resume where it stopped.
#
# Environment:
#   PGUSER               PostgreSQL user to connect as, if -U is not given
#   PGPASSWORD           its password; asked once if neither this nor .pgpass gives it
#   MIMIC_DATA_DIR       used when <mimic_data_dir> is not given
#   MIMIC_MAKE_CONCEPTS  derive the concepts into mimiciv_derived (default true)
#   MIMIC_VALIDATE       check tables against expected row counts (default true)
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIR
readonly CONCEPTS_DIR="${SCRIPT_DIR}/../../concepts_postgres"
# shellcheck disable=SC2034  # used by build_common.sh
readonly PROGRESS_TABLE=public.mimiciv_build_progress

DATA_DIR=""

# shellcheck source=build_common.sh
source "${SCRIPT_DIR}/build_common.sh"

usage() {
    echo "Usage: $(basename "$0") [-U <user>] <mimic_data_dir>" >&2
    echo "       the directory containing the hosp/ and icu/ subfolders" >&2
}

# postgres-make-concepts.sql sets the search path and then pulls in the
# individual concepts with \i. Run each of them separately in order to time it.
make_concepts() {
    local main_file="${CONCEPTS_DIR}/postgres-make-concepts.sql" search_path files file
    search_path=$(tr -d '\r' < "${main_file}" | grep -i '^ *SET search_path') || search_path=""
    if [ -z "${search_path}" ]; then
        echo "ERROR: no SET search_path line found in ${main_file}." >&2
        return 1
    fi
    files=$(tr -d '\r' < "${main_file}" | sed -n 's/^\\i //p')
    if [ -z "${files}" ]; then
        echo "ERROR: no concepts found in ${main_file}." >&2
        return 1
    fi
    while read -r file; do
        run_timed "${file}" psql_run -c "${search_path}" -f "${CONCEPTS_DIR}/${file}"
    done <<< "${files}"
}

validate() {
    local patients
    # Assigned on its own line, so that a failed query stops the build.
    patients=$(psql_val 'SELECT count(*) FROM mimiciv_hosp.patients')
    # The demo is a 100 patient subset of MIMIC-IV, so it has its own set of
    # expected row counts.
    if [ "${patients}" -eq 100 ]; then
        echo "   100 patients found, validating against the MIMIC-IV demo counts"
        check_row_counts validate_demo.sql
    else
        check_row_counts validate.sql
    fi
}

resolve_data_dir() {
    local dir=${1:-${MIMIC_DATA_DIR:-}}

    if [ -z "${dir}" ]; then
        usage
        exit 1
    fi
    if [ ! -d "${dir}/hosp" ] || [ ! -d "${dir}/icu" ]; then
        echo "ERROR: ${dir} must contain the hosp/ and icu/ subfolders of MIMIC-IV." >&2
        exit 1
    fi

    DATA_DIR=$(cd -- "${dir}" && pwd)
}

main() {
    parse_args "$@"
    resolve_data_dir "${DATA_ARG}"
    select_loader "${DATA_DIR}/hosp"
    start_build

    run_step create create_schema
    run_step load load_data
    run_step constraint add_constraints
    run_step index build_indexes
    run_step analyze analyze_tables mimiciv_hosp mimiciv_icu

    if is_true "${MIMIC_MAKE_CONCEPTS:-true}"; then
        run_step concepts make_concepts
    else
        echo "== concepts: MIMIC_MAKE_CONCEPTS is not 'true', skipping"
    fi

    validate_step
    finish_build MIMIC-IV
}

main "$@"
