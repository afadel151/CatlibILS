# Task List: ILS Database Audit & Production Migration to PostgreSQL

- [x] **Phase 0: Pre-Planning Discovery**
  - [x] Inspect `DB_schema/{TABLES,CONSTRAINTS,REF_CONSTRAINTS,INDEXES}` (all 61 Oracle tables)
  - [x] Inspect `db_diagram.drawio` and `db_changes.drawio` (`FK*` and disabled FK edges)
  - [x] Read `ILS Architecture Contract v1.0.pdf` (§4, §5, §21, §23) and `.agents/rules/ils-db-migration.md`
  - [x] Inspect `AccountController.cs`, `MockAuthController.cs`, and `ImageController.cs`
  - [x] Produce Implementation Plan & Task List and receive user approval

- [x] **Phase 1: Oracle 11g Database Audit & Safe Production Scripts**
  - [x] Write `docs/db-audit.md` (prioritized High/Medium/Low table citing exact `DB_schema/` files, impact, fix, and Oracle-now vs Migration-only disposition)
  - [x] Write `oracle/profile_readonly.sql` (Oracle 11.2 read-only profiling: `NLS_CHARACTERSET`, row counts, 33 relationship orphan checks, duplicate keys, width/truncation checks, unparseable dates/prices/ISBNs, lookup dumps — zero password reads)
  - [x] Write `oracle/fix_apply_01_indexes.sql` (online FK & circulation/catalog join indexes + locking notes + rollbacks)
  - [x] Write `oracle/fix_apply_02_unique_guards.sql` (`PRET(ID_EXEMPLAIRE)` single-open-loan guard, `NOTICE(COTE)` uniqueness guard, `NEWACQUIS` PK guard + pre-checks + rollbacks)
  - [x] Write `oracle/fix_apply_03_enable_disabled_fks.sql` (`ENABLE NOVALIDATE` for existing disabled FKs + locking notes + rollbacks)
  - [x] Write `oracle/fix_apply_04_missing_fks_novalidate.sql` (`ENABLE NOVALIDATE` for missing core FKs + locking notes + rollbacks)

- [x] **Phase 2: PostgreSQL Target/Staging Foundation, Extract & Dirty Synthetic Dataset**
  - [x] Author compatible auth/staging/audit DDL & scripts matching `.agents/rules/ils-db-migration.md` (recorded missing pre-existing files as OPEN #1)
  - [x] Build `migration/ddl/` (`legacy` staging schema for all 61 tables without passwords + `ils` target schema, roles, extensions, partial unique indexes, monthly-partitioned `audit_log`)
  - [x] Build `migration/extract/` (thick-mode `python-oracledb` extractor + SQL*Plus CSV fallback, explicit column lists, row-count check, zero password reads)
  - [x] Start local PostgreSQL 16 (`postgres:16-alpine`) and load `migration/seed/synthetic_dirty_oracle.sql`
  - [x] Build and run `migration/reports/` (7 librarian bad-row decision CSVs in `migration/reports/out/`)

- [x] **Phase 3: Domain-by-Domain Idempotent Transformation (Ran & Verified Twice Each on PG 16)**
  - [x] Domain 1: Lookups (`01_lookups.sql`)
  - [x] Domain 2: People & Cards (`02_people_and_cards.sql`)
  - [x] Domain 3: Authentication & Roles (`03_auth_and_roles.sql`)
  - [x] Domain 4: Catalog (`04_catalog.sql`)
  - [x] Domain 5: Circulation (`05_circulation.sql`)
  - [x] Domain 6: Acquisition (`06_acquisition.sql`)
  - [x] Domain 7: Audit & Sequences (`07_audit_and_sequences.sql`)

- [x] **Phase 4: Reconciliation, Double-Run Idempotency Proof & Cutover Documentation**
  - [x] Build `migration/verify/reconcile.sql` & `migration/run_migration.sh`
  - [x] Run full `migration/` pipeline **twice in a row** on clean PostgreSQL 16 synthetic dataset and prove zero differences & zero MD5 table-fingerprint drift
  - [x] Write `docs/cutover.md`
  - [x] Produce final Walkthrough artifact and consolidated prioritized OPEN items list
