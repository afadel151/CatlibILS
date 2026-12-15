#!/usr/bin/env bash
# ============================================================================
# migration/run_migration.sh
# End-to-end staged PostgreSQL migration runner for CatlibILS.
#
# Modes:
#   ./migration/run_migration.sh --init-synthetic
#       Applies DDL (`00..02`), loads `synthetic_dirty_oracle.sql`, generates
#       librarian CSV reports, runs all 7 domain transforms, and reconciles.
#
#   ./migration/run_migration.sh --run
#       Runs report views + all 7 idempotent domain transforms + loud
#       reconciliation against the existing `legacy` and `ils` schemas
#       (production rehearsal / cutover after `oracle_extract.py`, OR second
#       consecutive run to prove idempotency!).
#
#   ./migration/run_migration.sh --fingerprint
#       Prints a deterministic MD5 content digest of every `ils.*` table
#       (excluding volatile `updated_at` timestamps) to prove Run 1 == Run 2.
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODE="${1:---run}"

run_sql_file() {
  local file="$1"
  echo "--> Running ${file#${SCRIPT_DIR}/} ..."
  if [[ -n "${MIGRATION_DOCKER_CONTAINER:-}" ]]; then
    docker exec -i "${MIGRATION_DOCKER_CONTAINER}" \
      psql -v ON_ERROR_STOP=1 -U "${PGUSER:-postgres}" -d "${PGDATABASE:-catlib_ils}" < "${file}"
  else
    psql -v ON_ERROR_STOP=1 -f "${file}"
  fi
}

run_sql_cmd() {
  local sql="$1"
  if [[ -n "${MIGRATION_DOCKER_CONTAINER:-}" ]]; then
    docker exec -i "${MIGRATION_DOCKER_CONTAINER}" \
      psql -v ON_ERROR_STOP=1 -U "${PGUSER:-postgres}" -d "${PGDATABASE:-catlib_ils}" -t -A -c "${sql}"
  else
    psql -v ON_ERROR_STOP=1 -t -A -c "${sql}"
  fi
}

if [[ "${MODE}" == "--fingerprint" ]]; then
  run_sql_cmd "
    WITH tbl_hashes AS (
      SELECT 'category' AS t, COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') AS h FROM ils.category t UNION ALL
      SELECT 'adherent_state', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.adherent_state t UNION ALL
      SELECT 'adherent_position', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.adherent_position t UNION ALL
      SELECT 'holiday', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY date)), 'empty') FROM ils.holiday t UNION ALL
      SELECT 'setting', COUNT(*)::text || ':' || COALESCE(md5(string_agg(key || '=' || value::text, '|' ORDER BY key)), 'empty') FROM ils.setting UNION ALL
      SELECT 'adherent', COUNT(*)::text || ':' || COALESCE(md5(string_agg((to_jsonb(t) - 'updated_at' - 'created_at')::text, '|' ORDER BY id)), 'empty') FROM ils.adherent t UNION ALL
      SELECT 'staff', COUNT(*)::text || ':' || COALESCE(md5(string_agg((to_jsonb(t) - 'updated_at' - 'created_at')::text, '|' ORDER BY id)), 'empty') FROM ils.staff t UNION ALL
      SELECT 'app_role', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.app_role t UNION ALL
      SELECT 'staff_role', COUNT(*)::text || ':' || COALESCE(md5(string_agg(staff_id || ':' || role_id, '|' ORDER BY staff_id, role_id)), 'empty') FROM ils.staff_role UNION ALL
      SELECT 'notice', COUNT(*)::text || ':' || COALESCE(md5(string_agg((to_jsonb(t) - 'updated_at' - 'created_at')::text, '|' ORDER BY id)), 'empty') FROM ils.notice t UNION ALL
      SELECT 'copy', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.copy t UNION ALL
      SELECT 'agent', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.agent t UNION ALL
      SELECT 'notice_agent', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.notice_agent t UNION ALL
      SELECT 'notice_publication', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.notice_publication t UNION ALL
      SELECT 'notice_thesis', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY notice_id)), 'empty') FROM ils.notice_thesis t UNION ALL
      SELECT 'notice_list_item', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY list_id, notice_id)), 'empty') FROM ils.notice_list_item t UNION ALL
      SELECT 'loan', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.loan t UNION ALL
      SELECT 'penalty', COUNT(*)::text || ':' || COALESCE(md5(string_agg((to_jsonb(t) - 'created_at')::text, '|' ORDER BY id)), 'empty') FROM ils.penalty t UNION ALL
      SELECT 'reservation', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.reservation t UNION ALL
      SELECT 'supplier', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.supplier t UNION ALL
      SELECT 'purchase_order', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.purchase_order t UNION ALL
      SELECT 'purchase_order_line', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.purchase_order_line t UNION ALL
      SELECT 'audit_action', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.audit_action t UNION ALL
      SELECT 'audit_log', COUNT(*)::text || ':' || COALESCE(md5(string_agg((t.*)::text, '|' ORDER BY id)), 'empty') FROM ils.audit_log t
    )
    SELECT t || '=' || h FROM tbl_hashes ORDER BY t;
  "
  exit 0
fi

if [[ "${MODE}" == "--init-synthetic" ]]; then
  run_sql_file "${SCRIPT_DIR}/ddl/00_roles_and_extensions.sql"
  run_sql_file "${SCRIPT_DIR}/ddl/01_staging_schema.sql"
  run_sql_file "${SCRIPT_DIR}/ddl/02_target_ils_schema.sql"
  run_sql_file "${SCRIPT_DIR}/seed/synthetic_dirty_oracle.sql"
fi

run_sql_file "${SCRIPT_DIR}/reports/generate_reports.sql"
"${SCRIPT_DIR}/reports/export_reports.sh" "${SCRIPT_DIR}/reports/out"

for step in \
  "${SCRIPT_DIR}/transform/01_lookups.sql" \
  "${SCRIPT_DIR}/transform/02_adherents.sql" \
  "${SCRIPT_DIR}/transform/03_auth_and_roles.sql" \
  "${SCRIPT_DIR}/transform/04_catalog.sql" \
  "${SCRIPT_DIR}/transform/05_circulation.sql" \
  "${SCRIPT_DIR}/transform/06_acquisition.sql" \
  "${SCRIPT_DIR}/transform/07_audit_and_sequences.sql"
do
  run_sql_file "${step}"
done

run_sql_file "${SCRIPT_DIR}/verify/reconcile.sql"
echo "=== MIGRATION & RECONCILIATION SUCCEEDED ==="
