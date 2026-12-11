#!/bin/bash
# Build MIMIC-IV-Note in PostgreSQL: create the schema, load the data,
# then gather planner statistics.
#
# Usage:
#   ./build_mimic_note.sh [-U <user>] <mimic_data_dir>
#
# -U, --user is the PostgreSQL user to connect as. The default is that of psql:
# PGUSER if set, otherwise your operating system user.
#
# <mimic_data_dir> is either the directory holding the note/ subfolder, or that
# subfolder itself. Compressed (.csv.gz) and uncompressed (.csv) data are both
# supported.
#
# Each step is recorded in a progress table once it completes, so an
# interrupted build will resume where it stopped. The first run drops any
# existing mimiciv_note schema.
#
# Environment:
#   PGUSER               PostgreSQL user to connect as, if -U is not given
#   PGPASSWORD           its password; asked once if neither this nor .pgpass gives it
#   MIMIC_NOTE_DATA_DIR  used when <mimic_data_dir> is not given
#   MIMIC_VALIDATE       check tables against expected row counts (default true)
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIR
# shellcheck disable=SC2034  # used by build_common.sh
readonly PROGRESS_TABLE=public.mimiciv_note_build_progress

DATA_DIR=""

# shellcheck source=../../../mimic-iv/buildmimic/postgres/build_common.sh
source "${SCRIPT_DIR}/../../../mimic-iv/buildmimic/postgres/build_common.sh"

usage() {
    echo "Usage: $(basename "$0") [-U <user>] <mimic_data_dir>" >&2
    echo "       the directory containing the note/ subfolder" >&2
}

validate() { check_row_counts validate.sql; }

resolve_data_dir() {
    local dir=${1:-${MIMIC_NOTE_DATA_DIR:-}}

    if [ -z "${dir}" ]; then
        usage
        exit 1
    fi
    if [ -d "${dir}/note" ]; then
        dir="${dir}/note"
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
    run_step analyze analyze_tables mimiciv_note
    validate_step
    finish_build MIMIC-IV-Note
}

main "$@"
