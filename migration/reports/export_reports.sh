#!/usr/bin/env bash
# ============================================================================
# migration/reports/export_reports.sh
# Exports one CSV report per kind of bad row into migration/reports/out/
# so librarians can decide on each row: DELETE, REPAIR, or ARCHIVE_LEGACY.
#
# Supports either native `psql` (using PGHOST/PGPORT/PGUSER/PGDATABASE) or
# `MIGRATION_DOCKER_CONTAINER` (e.g. catlib-pg16).
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${1:-${SCRIPT_DIR}/out}"
mkdir -p "${OUT_DIR}"

run_psql_csv() {
  local sql="$1"
  if [[ -n "${MIGRATION_DOCKER_CONTAINER:-}" ]]; then
    docker exec -i "${MIGRATION_DOCKER_CONTAINER}" \
      psql -v ON_ERROR_STOP=1 -U "${PGUSER:-postgres}" -d "${PGDATABASE:-catlib_ils}" --csv -c "${sql}"
  else
    psql -v ON_ERROR_STOP=1 --csv -c "${sql}"
  fi
}

run_psql_csv "SELECT * FROM legacy.report_summary;"                        > "${OUT_DIR}/00_summary.csv"
run_psql_csv "SELECT * FROM legacy.report_orphans ORDER BY issue_code, source_key;" > "${OUT_DIR}/01_orphans.csv"
run_psql_csv "SELECT * FROM legacy.report_duplicate_keys ORDER BY issue_code, source_key;" > "${OUT_DIR}/02_duplicate_keys.csv"
run_psql_csv "SELECT * FROM legacy.report_truncated_and_overflow_values ORDER BY issue_code, source_key;" > "${OUT_DIR}/03_truncated_and_overflow_values.csv"
run_psql_csv "SELECT * FROM legacy.report_unparseable_dates_and_prices ORDER BY issue_code, source_key;" > "${OUT_DIR}/04_unparseable_dates_and_prices.csv"
run_psql_csv "SELECT * FROM legacy.report_malformed_isbns ORDER BY source_key;" > "${OUT_DIR}/05_malformed_isbns.csv"
run_psql_csv "SELECT * FROM legacy.report_account_collisions ORDER BY issue_code, source_key;" > "${OUT_DIR}/06_account_collisions.csv"

echo "Exported 7 librarian reports to ${OUT_DIR}:"
wc -l "${OUT_DIR}"/*.csv
