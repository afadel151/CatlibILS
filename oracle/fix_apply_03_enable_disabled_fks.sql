-- ============================================================================
-- oracle/fix_apply_03_enable_disabled_fks.sql
-- Risk Order: 3 of 4 (MEDIUM RISK - Re-enable declared DISABLEd Foreign Keys)
-- Target: Oracle 11g Release 2 (11.2), schema MATAOUI
-- Prerequisite: Run fix_apply_01_indexes.sql first (ensures NOTICE.CDD is indexed).
--
-- WHY THIS MATTERS:
--   Ten foreign keys declared in DB_schema/REF_CONSTRAINTS/*.sql are currently
--   DISABLEd in production, including two on NOTICE itself (ID_SOURCE_ARTICLE
--   and CDD) and eight catalog link tables whose ON DELETE CASCADE never fires
--   while disabled.
--   Enabling them with ENABLE NOVALIDATE blocks any NEW orphan writes from the
--   Pascal app immediately without failing on historical orphan rows (which are
--   handled via librarian reports during the PostgreSQL migration).
--   Note: FK_NOTICE_T_LIEN_508_NOTICE on NOTICE_TERME is intentionally left out
--   (commented below) because NOTICE_TERME is a legacy full-text index table
--   retired in PostgreSQL and heavily written during Pascal catalog saves.
--
-- LOCKING NOTE (ORACLE 11.2):
--   - ENABLE NOVALIDATE does NOT scan existing table rows and requires only a
--     brief Sub-Exclusive / dictionary metadata lock (DDL_LOCK_TIMEOUT = 30
--     waits safely for in-flight transactions instead of failing with ORA-00054).
--   - Do NOT upgrade to ENABLE VALIDATE during open desk hours, as VALIDATE
--     locks and scans the child table.
-- ============================================================================

ALTER SESSION SET CURRENT_SCHEMA = MATAOUI;
ALTER SESSION SET DDL_LOCK_TIMEOUT = 30;

-- 1. Catalog agent links -> NOTICE
ALTER TABLE "MATAOUI"."AUTEUR"
  MODIFY CONSTRAINT "FK_AUTEUR_LIEN_140_NOTICE" ENABLE NOVALIDATE;

ALTER TABLE "MATAOUI"."CO_AUTEUR"
  MODIFY CONSTRAINT "FK_CO_AUTEU_LIEN_139_NOTICE" ENABLE NOVALIDATE;

ALTER TABLE "MATAOUI"."AUTEUR_SECONDAIRE"
  MODIFY CONSTRAINT "FK_AUTEUR_S_LIEN_138_NOTICE" ENABLE NOVALIDATE;

-- 2. Catalog metadata links -> NOTICE
ALTER TABLE "MATAOUI"."NOTICE_DIP_DIS_ETAB"
  MODIFY CONSTRAINT "FK_NOTICE_D_LIEN_158_NOTICE" ENABLE NOVALIDATE;

ALTER TABLE "MATAOUI"."NOTICE_LANGUE"
  MODIFY CONSTRAINT "FK_NOTICE_L_LIEN_152_NOTICE" ENABLE NOVALIDATE;

ALTER TABLE "MATAOUI"."NOTICE_MOT_CLE"
  MODIFY CONSTRAINT "FK_NOTICE_M_LIEN_159_NOTICE" ENABLE NOVALIDATE;

ALTER TABLE "MATAOUI"."PAYS_PUBLICATION"
  MODIFY CONSTRAINT "FK_PAYS_PUB_LIEN_148_NOTICE" ENABLE NOVALIDATE;

-- 3. NOTICE -> SOURCE_ARTICLE and TABLE_CDD (found disabled in REF_CONSTRAINTS/NOTICE.sql)
ALTER TABLE "MATAOUI"."NOTICE"
  MODIFY CONSTRAINT "FK_NOTICE_NOTICE_SO_SOURCE_A" ENABLE NOVALIDATE;

ALTER TABLE "MATAOUI"."NOTICE"
  MODIFY CONSTRAINT "NOTICE_TABLE_CDD_FK1" ENABLE NOVALIDATE;

-- Optional (uncomment only if desired; NOTICE_TERME is retired in PostgreSQL):
-- ALTER TABLE "MATAOUI"."NOTICE_TERME"
--   MODIFY CONSTRAINT "FK_NOTICE_T_LIEN_508_NOTICE" ENABLE NOVALIDATE;

-- ============================================================================
-- ROLLBACK STATEMENTS
-- ============================================================================
/*
ALTER TABLE "MATAOUI"."NOTICE"              MODIFY CONSTRAINT "NOTICE_TABLE_CDD_FK1" DISABLE;
ALTER TABLE "MATAOUI"."NOTICE"              MODIFY CONSTRAINT "FK_NOTICE_NOTICE_SO_SOURCE_A" DISABLE;
ALTER TABLE "MATAOUI"."PAYS_PUBLICATION"    MODIFY CONSTRAINT "FK_PAYS_PUB_LIEN_148_NOTICE" DISABLE;
ALTER TABLE "MATAOUI"."NOTICE_MOT_CLE"      MODIFY CONSTRAINT "FK_NOTICE_M_LIEN_159_NOTICE" DISABLE;
ALTER TABLE "MATAOUI"."NOTICE_LANGUE"       MODIFY CONSTRAINT "FK_NOTICE_L_LIEN_152_NOTICE" DISABLE;
ALTER TABLE "MATAOUI"."NOTICE_DIP_DIS_ETAB" MODIFY CONSTRAINT "FK_NOTICE_D_LIEN_158_NOTICE" DISABLE;
ALTER TABLE "MATAOUI"."AUTEUR_SECONDAIRE"   MODIFY CONSTRAINT "FK_AUTEUR_S_LIEN_138_NOTICE" DISABLE;
ALTER TABLE "MATAOUI"."CO_AUTEUR"           MODIFY CONSTRAINT "FK_CO_AUTEU_LIEN_139_NOTICE" DISABLE;
ALTER TABLE "MATAOUI"."AUTEUR"              MODIFY CONSTRAINT "FK_AUTEUR_LIEN_140_NOTICE" DISABLE;
*/
