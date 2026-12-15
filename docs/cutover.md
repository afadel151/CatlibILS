# Production Cutover & Rollback Runbook (Oracle 11g / Pascal → PostgreSQL / CatlibILS)

Aligned with `ILS Architecture Contract v1.0.pdf` (§20, §21.4–21.6) and `.agents/rules/ils-db-migration.md`.

---

## 1. Timeline & Dry-Run Rehearsals

### T-14 Days: First Full Rehearsal on a Restored Copy
1. Export an Oracle Data Pump dump (`expdp MATAOUI/... SCHEMAS=MATAOUI DUMPFILE=catlib_rehearsal1.dmp`) and import it into an isolated scratch Oracle 11g instance (**never test against live production**).
2. Run `oracle/profile_readonly.sql` against production (read-only) and paste the spooled report to review actual row counts, `NLS_CHARACTERSET`, duplicate keys, and orphans.
3. Apply `oracle/fix_apply_01_indexes.sql` → `04_missing_fks_novalidate.sql` on the scratch Oracle copy first, verify Pascal desk flows against the scratch copy, then schedule applying `01..04` on production during a closed-desk evening.
4. Run the full PostgreSQL extraction, reporting, transformation, and verification pipeline against the scratch Oracle copy:
   ```bash
   psql -v ON_ERROR_STOP=1 -f migration/ddl/00_roles_and_extensions.sql
   psql -v ON_ERROR_STOP=1 -f migration/ddl/01_staging_schema.sql
   psql -v ON_ERROR_STOP=1 -f migration/ddl/02_target_ils_schema.sql
   python3 migration/extract/oracle_extract.py
   ./migration/run_migration.sh --run
   ```
5. Deliver the 6 CSV files in `migration/reports/out/` (`01_orphans.csv` .. `06_account_collisions.csv`) to the head librarian to record `DELETE`, `REPAIR`, or `ARCHIVE_LEGACY` decisions before cutover week.

### T-7 Days: Second Rehearsal, Backup Restore Drill & Staff Training
1. Refresh the test PostgreSQL instance from a fresh Oracle snapshot and re-run `./migration/run_migration.sh --run` twice consecutively to confirm `0` unexplained differences and identical `--fingerprint` digests.
2. **Mandatory backup drill (§11.4, §21.6):** Run `pg_dump -Fc` on the migrated PostgreSQL database, restore into a scratch database, and run `migration/verify/reconcile.sql` on the restored copy.
3. Enter verified production rules in the Admin UI / `ils.setting` & `ils.category` & `ils.holiday` (loan days, quotas, penalty multipliers, weekend days, academic holidays).
4. Train circulation and cataloging staff on the Nuxt Staff app against the migrated test environment — including desk loans/reservations by `adherent_no` (the card number, generated as `<CATEGORY_LETTER>-<CREATION_YEAR>-<4-DIGIT>` for new adherents and never reused) for adherents without a `school_uid`, and the OPAC onboarding desk flow (after an adherent gets an account created at the school auth desk, library staff verify the adherent and link their `school_uid` [= `compteUtilisateur`] onto their existing `ils.adherent` profile).

### T-1 Day: Freeze Announcement
- Announce the circulation & cataloging freeze window to students, faculty, and library staff.
- Prepare the **7-day paper circulation log** sheets at the circulation desk (card code, copy barcode, student `school_uid`/name, timestamp, staff initials).

---

## 2. Cutover Day Execution (Freeze Window — Library Closed)

1. **Close the circulation desk and stop writes to Oracle 11g:**
   - Instruct all staff workstations to exit the Pascal application.
   - Terminate active `MATAOUI` client sessions (excluding your DBA session) and place the Oracle schema into **strict read-only mode** (Section 3 below).
2. **Take a final pre-cutover Oracle backup:**
   - Run `expdp` of `MATAOUI` and verify the dump file checksum.
3. **Extract Oracle 11g → PostgreSQL `legacy` staging:**
   - Set environment variables (`ORACLE_CLIENT_LIB_DIR`, `ORACLE_DSN`, `ORACLE_USER`, `ORACLE_AUTH_SECRET`, `PG_DSN`, `NLS_LANG=AMERICAN_AMERICA.AL32UTF8`).
   - Run `python3 migration/extract/oracle_extract.py` (uses `SET TRANSACTION READ ONLY` and verifies all 61 table row counts against `legacy.extract_manifest`; reads zero passwords).
4. **Transform & Reconcile (run twice to verify idempotency):**
   ```bash
   ./migration/run_migration.sh --run
   ./migration/run_migration.sh --fingerprint > /var/log/ils/cutover_fp_1.txt
   ./migration/run_migration.sh --run
   ./migration/run_migration.sh --fingerprint > /var/log/ils/cutover_fp_2.txt
   diff -u /var/log/ils/cutover_fp_1.txt /var/log/ils/cutover_fp_2.txt
   ```
5. **Trigger initial Elasticsearch full reindex (§9.4)** via the Worker and run smoke checks on `ils-api`, `ils-worker`, `ils-opac`, and `ils-staff`.
6. **Execute Go/No-Go Sign-Off (Section 4)** with the circulation lead before opening the desk.

---

## 3. Keeping the Old Pascal App & Oracle 11g Strictly Read-Only After Cutover

Keep Oracle 11g available **read-only for 90 days** (§21.5) so librarians can visually cross-check historical records in the old Pascal screens without any risk of split-brain loans or returns.

### Primary Mechanism: Put Tablespace `"USERS"` Read-Only
Every single table and index in `DB_schema/TABLES/*.sql` and `DB_schema/INDEXES/*.sql` resides in `TABLESPACE "USERS"`. Placing that tablespace read-only blocks all `INSERT`, `UPDATE`, `DELETE`, and `TRUNCATE` statements across all 61 tables (even when the Pascal executable connects directly as schema owner `MATAOUI`!) while allowing every `SELECT` query in the Pascal UI to continue working normally:

```sql
-- 1. Check for any active write transactions first
SELECT s.SID, s.SERIAL#, s.PROGRAM, s.MACHINE, s.STATUS
FROM V$SESSION s
WHERE s.USERNAME = 'MATAOUI';

-- 2. Lock out writes at the storage engine level (Oracle 11.2)
ALTER TABLESPACE "USERS" READ ONLY;
```

**Behavior in the Pascal app:**
- Searching notices, viewing copies, viewing adherent cards, and viewing loan/penalty lists (`SELECT`) continue to work immediately.
- Any accidental checkout, return, penalty edit, or catalog save in Pascal fails atomically with `ORA-00372: file ... cannot be modified at this time` — zero silent divergence is possible.

> **Edge-case note (if another non-ILS Oracle schema shares `TABLESPACE "USERS"` on the same DB instance, or if Pascal writes a mandatory row to `PENALITE_ADHERENT_TEMP` on startup):**
> Instead of locking the whole `USERS` tablespace, lock `MATAOUI` directly and provide a dedicated `MATAOUI_RO` Oracle user (`GRANT CREATE SESSION TO MATAOUI_RO;` + `GRANT SELECT ON MATAOUI.<table_name> TO MATAOUI_RO;` + `ALTER SESSION SET CURRENT_SCHEMA = MATAOUI` logon trigger) in the Pascal BDE/OCI connection config, **or** attach a `BEFORE INSERT OR UPDATE OR DELETE` trigger raising `RAISE_APPLICATION_ERROR(-20099, 'CATLIB EN LECTURE SEULE - UTILISER LE NOUVEL ILS')` on the mutable tables (`PRET`, `HISTORIQUE_PRET`, `ADHERENT`, `PENALITE_ADHERENT`, `RESERVATION`, `NOTICE`, `EXEMPLAIRE`, `COMMANDE`, `AQUISITION`).

---

## 4. Go / No-Go Checklist (All Must Be YES to Open New System)

- [ ] **Oracle freeze verified:** `SELECT STATUS FROM DBA_TABLESPACES WHERE TABLESPACE_NAME = 'USERS';` returns `READ ONLY` (and zero transactions occurred after extraction SCN).
- [ ] **Extract manifest clean:** `SELECT COUNT(*) FROM legacy.extract_manifest WHERE oracle_row_count = staged_row_count;` equals `61`.
- [ ] **Zero password leakage:** `reconcile.sql` confirmed `0` password/motdepasse columns in `legacy` and `ils`.
- [ ] **Zero unexplained differences:** `reconcile.sql` exited `0` with `unexplained_delta = 0` across all 16 domain checks, open loans per person, active penalties per person, waiting reservations per notice, and field-by-field samples.
- [ ] **Idempotency verified:** `cutover_fp_1.txt` and `cutover_fp_2.txt` have `0` diff lines.
- [ ] **Identity sequences above max:** Verified by `reconcile.sql` Check I; test creating and rolling back one new transaction in staging/smoke check.
- [ ] **School Auth & Photo proxy live:** One real staff member (`ADMIN` + `CIRCULATION`) and one student successfully complete login and desk lookup by `adherent_no`.
- [ ] **Backups active:** Nightly `pg_dump` + WAL archiving enabled and verified; **7-day paper loan log** placed at the circulation desk.
- [ ] **Circulation Lead Sign-Off:** Head librarian spot-checked 10 open loans, 5 active penalties, and 10 notices (Arabic & French) in the Staff UI and signed off.

---

## 5. Rollback Plan (First 3 Days Only)

Per Contract §21.5:
- **First 7 days:** Staff record every checkout, return, renewal, and manual penalty revocation on the **paper loan log** alongside the new ILS.
- **Rollback window: Days 1–3.** Rollback is triggered **only** if go/no-go reconciliation fails on cutover day or a critical production defect in circulation/auth has no safe workaround within desk SLA.
- **After Day 3:** There is no rollback to Oracle 11g — any defect is fixed forward in PostgreSQL / .NET.

### Rollback Procedure (Within the 3-Day Window)
1. Stop the new system (`systemctl stop ils-opac ils-staff ils-api ils-worker`).
2. Take a full `pg_dump -Fc` snapshot of PostgreSQL so any work done during Days 1–3 is preserved for post-mortem analysis.
3. Re-enable writes on Oracle 11g:
   ```sql
   ALTER TABLESPACE "USERS" READ WRITE;
   ```
4. Re-enter every checkout, return, and penalty action recorded on the **paper loan log** since cutover into the Pascal application, and verify counts against the paper log before reopening the desk.
5. Keep `oracle/fix_apply_01..04.sql` in place on Oracle 11g so production remains protected against new orphans and double open loans while the CatlibILS issue is resolved for the next cutover window.
