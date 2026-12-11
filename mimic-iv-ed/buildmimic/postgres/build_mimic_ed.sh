#!/bin/bash
# Build MIMIC-IV-ED in PostgreSQL: create the schema, load the data, add the
# constraints and indexes, then gather planner statistics.
#
# Usage:
#   ./build_mimic_ed.sh [-U <user>] <mimic_data_dir>
#
# -U, --user is the PostgreSQL user to connect as. The default is that of psql:
# PGUSER if set, otherwise your operating system user.
#
# <mimic_data_dir> is either the directory holding the ed/ subfolder, or that
# subfolder itself. Compressed (.csv.gz) and uncompressed (.csv) data are both
# supported.
#
# Each step is recorded in a progress table once it completes, so an
# interrupted build will resume where it stopped. The first run drops any
# existing mimiciv_ed schema.
#
# Environment:
#   PGUSER             PostgreSQL user to connect as, if -U is not given
#   PGPASSWORD         its password; asked once if neither this nor .pgpass gives it
#   MIMIC_ED_DATA_DIR  used when <mimic_data_dir> is not given
#   MIMIC_VALIDATE     check tables against expected row counts (default true)
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIR
# shellcheck disable=SC2034  # used by build_common.sh
readonly PROGRESS_TABLE=public.mimiciv_ed_build_progress

DATA_DIR=""

# shellcheck source=../../../mimic-iv/buildmimic/postgres/build_common.sh
source "${SCRIPT_DIR}/../../../mimic-iv/buildmimic/postgres/build_common.sh"

# load.sql and load_gz.sql do not qualify the table names with the schema.
export PGOPTIONS="${PGOPTIONS} -c search_path=mimiciv_ed"

usage() {
    echo "Usage: $(basename "$0") [-U <user>] <mimic_data_dir>" >&2
    echo "       the directory containing the ed/ subfolder" >&2
}

validate() {
    # The demo is a 100 patient subset of MIMIC-IV-ED, so it has its own set of
    # expected row counts.
    if [ "$(psql_val 'SELECT count(DISTINCT subject_id) FROM mimiciv_ed.edstays')" -le 100 ]; then
        echo "   at most 100 patients found, validating against the MIMIC-IV-ED demo counts"
        check_row_counts validate_demo.sql
    else
        check_row_counts validate.sql
    fi
}

resolve_data_dir() {
    local dir=${1:-${MIMIC_ED_DATA_DIR:-}}

    if [ -z "${dir}" ]; then
        usage
        exit 1
    fi
    if [ -d "${dir}/ed" ]; then
        dir="${dir}/ed"
    elif [ ! -d "${dir}" ]; then
        echo "ERROR: ${dir} does not exist." >&2
        exit 1
    fi

    DATA_DIR=$(cd -- "${dir}" && pwd)
}

main() {
    parse_args "$@"
    resolve_data_dir "${DATA_ARG}"
    select_loader "${DATA_DIR}"
    start_build

    run_step create create_schema
    run_step load load_data
    run_step constraint add_constraints
    run_step index build_indexes
    run_step analyze analyze_tables mimiciv_ed
    validate_step
    finish_build MIMIC-IV-ED
}

main "$@"
