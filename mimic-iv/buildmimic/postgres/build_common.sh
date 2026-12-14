#!/bin/bash
# Shared by the PostgreSQL build scripts of MIMIC-IV, MIMIC-IV-ED and
# MIMIC-IV-Note. Source it, do not run it. The sourcing script must set:
#
#   SCRIPT_DIR      directory holding that module's SQL files
#   PROGRESS_TABLE  table recording which steps have completed
#
# and, before calling load_data, DATA_DIR and LOADER.

# The data files are UTF-8.
export PGCLIENTENCODING=UTF8

# psql writes its own translated text in the Windows code page (CP949 on a
# Korean system) but passes server messages through in UTF-8, so no single
# encoding displays both. Ask for English, which is plain ASCII in either. The
# statement timings parsed by run_sql_file rely on this too.
# use_english_messages does the same for the server.
# LC_ALL would override LC_MESSAGES, so keep its value in LANG instead.
if [ -n "${LC_ALL:-}" ]; then
    export LANG="${LC_ALL}"
    unset LC_ALL
fi
export LC_MESSAGES=C LANGUAGE=en

export PGOPTIONS="${PGOPTIONS:-}"

# -X ignores the user's psqlrc, which may add to the output.
psql_run() { psql -X -v ON_ERROR_STOP=1 --quiet "$@"; }

# psql on Windows ends lines with \r\n
psql_val() { psql -X -v ON_ERROR_STOP=1 -Atq -c "$1" | tr -d '\r'; }

# Lowercase string before checking value
is_true() { [ "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" = "true" ]; }

# Parse the command line, setting DATA_ARG to the data directory if given.
# The sourcing script must define usage.
parse_args() {
    local end_of_options=false
    DATA_ARG=""
    while [ $# -gt 0 ]; do
        # after --, every argument is a data directory, even one starting with -
        if ${end_of_options}; then
            set_data_arg "$1"
            shift
            continue
        fi
        case "$1" in
            --) end_of_options=true ;;
            -h|--help) usage; exit 0 ;;
            -U|--user)
                if [ -z "${2:-}" ]; then
                    echo "ERROR: $1 needs a user name." >&2
                    usage
                    exit 1
                fi
                export PGUSER=$2
                shift
                ;;
            --user=?*) export PGUSER=${1#--user=} ;;
            -U?*) export PGUSER=${1#-U} ;;
            -*)
                echo "ERROR: unknown option $1." >&2
                usage
                exit 1
                ;;
            *) set_data_arg "$1" ;;
        esac
        shift
    done
}

set_data_arg() {
    if [ -n "${DATA_ARG}" ]; then
        echo "ERROR: more than one data directory given." >&2
        usage
        exit 1
    fi
    DATA_ARG=$1
}

# Seconds as hh:mm:ss
format_time() { printf '%02d:%02d:%02d' $(($1 / 3600)) $(($1 % 3600 / 60)) $(($1 % 60)); }

# Run a command, printing a line when it starts and another with the time it took.
# Each is a whole line so that notices from the server can appear in between.
run_timed() {
    local label=$1 start=${SECONDS}
    shift
    echo "   ${label}: starting"
    "$@"
    echo "   ${label}: done ($(format_time $((SECONDS - start))))"
}

# Run a SQL file, printing the time taken by each statement.
run_sql_file() {
    # -e echoes each statement as it starts, and \timing reports when it ends.
    # Notices and errors go down the same pipe, to keep them in order.
    psql_run -e -c '\timing on' -f "$1" 2>&1 | print_statement_times
}

print_statement_times() {
    local line stmt="" lower label="" in_message=false
    while IFS= read -r line; do
        line=${line%$'\r'}
        if [[ ${line} =~ ^Time:\ ([0-9]+) ]]; then
            if [ -n "${label}" ]; then
                echo "   ${label}: done ($(format_time $((BASH_REMATCH[1] / 1000))))"
            fi
            stmt=""
            label=""
            in_message=false
            continue
        fi

        # psql:<file>:<line>: starts a notice or error, which may have several
        # lines. It comes after the statement, and before its timing.
        if [[ ${line} == psql:* ]]; then
            in_message=true
            # a failed statement is not "done"
            [[ ${line} == *ERROR:* ]] && label=""
        fi
        if ${in_message}; then
            printf '%s\n' "${line}" >&2
            continue
        fi

        stmt+=" ${line%%--*}"
        if [[ ${stmt} == *\; ]]; then
            # strip block comments, then collapse the whitespace
            while [[ ${stmt} == *'/*'*'*/'* ]]; do
                stmt="${stmt%%'/*'*} ${stmt#*'*/'}"
            done
            stmt=$(tr -s '[:space:]' ' ' <<< "${stmt}")
            stmt=${stmt# }
            # SQL keywords may be in either case
            shopt -s nocasematch
            case "${stmt}" in
                SET\ * | DROP\ * | ALTER\ TABLE\ *\ DROP\ CONSTRAINT\ *) ;;
                *)
                    # drop the column lists and key definitions from the label:
                    # find where they start in a lowercase copy
                    stmt=${stmt% }
                    stmt=${stmt%;}
                    stmt=${stmt%% (*}
                    lower=${stmt,,}
                    lower=${lower%% primary key*}
                    lower=${lower%% foreign key*}
                    stmt=${stmt:0:${#lower}}
                    label=${stmt:0:80}
                    echo "   ${label}: starting"
                    ;;
            esac
            shopt -u nocasematch
        fi
    done
}

# lc_messages can only be set by a superuser, so check that it is accepted.
use_english_messages() {
    if PGOPTIONS="${PGOPTIONS} -c lc_messages=C" psql -X -Atqc 'SELECT 1' >/dev/null 2>&1; then
        export PGOPTIONS="${PGOPTIONS} -c lc_messages=C"
    fi
}

# Convert text to UTF-8 if it is in the Windows code page instead. Only on
# Windows (Git Bash, Cygwin): elsewhere the text is already in the terminal's
# encoding, so leave it alone.
to_utf8() {
    local text code_page
    text=$(cat)
    if [[ ${OSTYPE:-} == msys* || ${OSTYPE:-} == cygwin* ]] &&
        ! iconv -f UTF-8 -t UTF-8 <<< "${text}" >/dev/null 2>&1; then
        code_page=$(reg.exe query 'HKLM\SYSTEM\CurrentControlSet\Control\Nls\CodePage' -v ACP 2>/dev/null |
            tr -d '\r' | awk '$1 == "ACP" { print $3 }') || true
        text=$(iconv -c -f "CP${code_page:-949}" -t UTF-8 <<< "${text}") || true
    fi
    printf '%s\n' "${text}"
}

# Check that the database can be reached, and stop if not.
#
# Every step opens its own psql connection, so if a password is needed ask for
# it once and hand it to all of them.
connect() {
    local output
    if output=$(psql -X -w -Atqc 'SELECT 1' 2>&1); then
        return
    fi
    if [[ ${output} == *"no password supplied"* ]]; then
        # without IFS= any spaces around the password are lost
        IFS= read -rsp "Password${PGUSER:+ for PostgreSQL user ${PGUSER}}: " PGPASSWORD || true
        echo
        export PGPASSWORD
        if output=$(psql -X -w -Atqc 'SELECT 1' 2>&1); then
            return
        fi
    fi
    # Until a connection is made the server does not know our language or
    # encoding, so its errors need converting.
    to_utf8 <<< "${output}" >&2
    exit 1
}

# Connect, and create the table recording the completed steps.
#
# Since PostgreSQL 15 only the database owner and superusers may create objects
# in the public schema, so check first, to say why the build cannot start.
# (The table stays in public: the create step drops the module's own schema.)
start_build() {
    connect
    use_english_messages
    if ! psql_true "SELECT to_regclass('${PROGRESS_TABLE}') IS NOT NULL
            OR has_schema_privilege('${PROGRESS_TABLE%%.*}', 'CREATE')"; then
        echo "ERROR: ${PGUSER:-this user} may not create tables in the ${PROGRESS_TABLE%%.*} schema" \
            "of database $(psql_val 'SELECT current_database()')." >&2
        echo "   Run as the database owner or a superuser, for example with -U postgres." >&2
        exit 1
    fi
    psql_run -c "CREATE TABLE IF NOT EXISTS ${PROGRESS_TABLE} (
        step text PRIMARY KEY,
        completed_at timestamptz NOT NULL DEFAULT now()
    )"
}

# Run a query returning t or f. Stop if it fails, rather than taking that for
# an f: redoing the create step would drop the data already loaded.
psql_true() {
    local result
    result=$(psql_val "$1") || result="error"
    case "${result}" in
        t) return 0 ;;
        f) return 1 ;;
    esac
    echo "ERROR: could not query the database, stopping." >&2
    exit 1
}

# Completed steps are recorded in a table located on the public schema.
step_done() {
    psql_true "SELECT EXISTS (SELECT 1 FROM ${PROGRESS_TABLE} WHERE step = '$1')"
}

run_step() {
    local step=$1 start=${SECONDS}
    shift
    if step_done "${step}"; then
        echo "== ${step}: already done, skipping"
        return
    fi
    echo "== ${step}: starting"
    "$@"
    psql_run -c "INSERT INTO ${PROGRESS_TABLE} (step) VALUES ('${step}') ON CONFLICT DO NOTHING"
    echo "== ${step}: done ($(format_time $((SECONDS - start))))"
}

create_schema() { run_sql_file "${SCRIPT_DIR}/create.sql"; }
add_constraints() { run_sql_file "${SCRIPT_DIR}/constraint.sql"; }
build_indexes() { run_sql_file "${SCRIPT_DIR}/index.sql"; }

# Set LOADER according to the files in the given directory. Prefer the
# compressed data (the default distribution format).
select_loader() {
    if [ -n "$(find "$1" -maxdepth 1 -name '*.csv.gz' -print -quit)" ]; then
        LOADER=load_gz.sql
    elif [ -n "$(find "$1" -maxdepth 1 -name '*.csv' -print -quit)" ]; then
        LOADER=load.sql
    else
        echo "ERROR: no .csv or .csv.gz files found in $1." >&2
        exit 1
    fi
    echo "Loading from ${DATA_DIR} using ${LOADER}"
}

# To reduce redundancy, the build reads the \COPY statements to determine
# the tables to build, and builds them in order.
parse_copy_statements() {
    tr -d '\r' < "${SCRIPT_DIR}/${LOADER}" | awk '
        /^\\cd / {
            dir = $2
            if (dir ~ /^:/) { cur = "." }                # \cd :mimic_data_dir
            else { sub(/^\.\.\//, "", dir); cur = dir }  # \cd hosp, \cd ../icu
            next
        }
        /^\\(COPY|copy) / { print cur "\t" $2 "\t" $0 }
    '
}

# A \COPY is a single statement, so a table is either fully loaded or empty.
# Even a single row indicates completion of the data load.
table_has_rows() {
    psql_true "SELECT EXISTS (SELECT 1 FROM $1 LIMIT 1)"
}

load_table() {
    (cd "${DATA_DIR}/$1" && printf '%s\n' "$2" | psql_run)
}

load_data() {
    local statements subdir table statement
    statements=$(parse_copy_statements) || statements=""
    if [ -z "${statements}" ]; then
        echo "ERROR: no tables to load found in ${SCRIPT_DIR}/${LOADER}." >&2
        return 1
    fi
    while IFS=$'\t' read -r subdir table statement; do
        if table_has_rows "${table}"; then
            echo "   ${table}: already loaded, skipping"
            continue
        fi
        run_timed "${table}" load_table "${subdir}" "${statement}"
    done <<< "${statements}"
}

# Freshly loaded tables have no planner statistics until autovacuum gets to
# them, which on chartevents can take hours. Without them queries get poor
# plans (measurement/bg.sql can run for hours), so gather them now.
#
# Arguments: the schemas to analyze.
analyze_tables() {
    local schemas tables table
    schemas=$(printf ",'%s'" "$@")
    tables=$(psql_val "SELECT format('%I.%I', schemaname, tablename)
        FROM pg_tables WHERE schemaname IN (${schemas#,}) ORDER BY 1")
    for table in ${tables}; do
        run_timed "${table}" psql_run -c "ANALYZE ${table}"
    done
}

# Compare the row counts against those expected, using the given SQL file.
check_row_counts() {
    local output
    output=$(psql_run -f "${SCRIPT_DIR}/$1")
    echo "${output}"

    # Mismatches indicate (1) failure to load (zero rows) or (2) mismatch mimic version.
    # Fail, so that the step is not recorded as done and the next run checks again.
    if grep -q FAILED <<< "${output}"; then
        echo "ERROR: some tables do not have the expected number of rows." >&2
        echo "   The expected counts are those of one release. If the counts are right" >&2
        echo "   for the release you loaded, skip this check with MIMIC_VALIDATE=false." >&2
        return 1
    fi
}

validate_step() {
    if is_true "${MIMIC_VALIDATE:-true}"; then
        run_step validate validate
    else
        echo "== validate: MIMIC_VALIDATE is not 'true', skipping"
    fi
}

finish_build() { echo "$1 build complete ($(format_time "${SECONDS}"))."; }
