-- ============================================================================
-- oracle/fix_apply_02_unique_guards.sql
-- Risk Order: 2 of 4 (MEDIUM RISK - Uniqueness guards against data corruption)
-- Target: Oracle 11g Release 2 (11.2), schema MATAOUI
-- Prerequisite: Run fix_apply_01_indexes.sql AND confirm in profile_readonly.sql
--   Section [05] that:
--     - PRET_MULTI_OPEN_PER_COPY = 0  (otherwise resolve duplicate open loans first)
--     - NOTICE_DUP_COTE_GROUPS   = 0  (if > 0, ENABLE NOVALIDATE still works ONLY
--       because IDX_NOTICE_COTE from script 01 is non-unique! See note below.)
--     - NEWACQUIS_DUP_ID_NOTICE  = 0
--
-- WHY THIS MATTERS:
--   1. PRET_PK is (ID_ADHERENT, ID_EXEMPLAIRE, DATE_PRET) — nothing prevents
--      two simultaneous open loans on the same physical copy ID_EXEMPLAIRE.
--   2. NOTICE.COTE has no UNIQUE constraint, yet EXEMPLAIRE.COTE and
--      RESERVATION.COTE link to NOTICE exclusively by COTE. In Oracle 11g,
--      adding a UNIQUE constraint backed by a NON-UNIQUE index (IDX_NOTICE_COTE
--      from script 01) lets us use ENABLE NOVALIDATE if legacy duplicates exist,
--      OR ENABLE VALIDATE once clean, and allows COTE FKs in script 04
--      (provided NOTICE_DUP_COTE_GROUPS = 0 for FK target uniqueness).
--   3. NEWACQUIS has no primary key, allowing duplicate ID_NOTICE rows.
--
-- LOCKING NOTE (ORACLE 11.2):
--   - Backing the UNIQUE constraints with the already-built non-unique indexes
--     from fix_apply_01_indexes.sql (USING INDEX) avoids rebuilding an index.
--   - ENABLE NOVALIDATE takes only a brief metadata lock without scanning the
--     table. However, an Oracle FOREIGN KEY can reference a UNIQUE key only
--     when the UNIQUE constraint is ENABLE VALIDATE (or has 0 duplicates so we
--     validate it). Therefore UQ_NOTICE_COTE uses ENABLE VALIDATE after the
--     pre-check below passes.
-- ============================================================================

ALTER SESSION SET CURRENT_SCHEMA = MATAOUI;
ALTER SESSION SET DDL_LOCK_TIMEOUT = 30;

-- Pre-flight abort block: raises ORA-20001 before touching DDL if duplicates exist
DECLARE
  v_dup_pret      NUMBER;
  v_dup_cote      NUMBER;
  v_dup_newacquis NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_dup_pret
  FROM (SELECT ID_EXEMPLAIRE FROM "MATAOUI"."PRET" GROUP BY ID_EXEMPLAIRE HAVING COUNT(*) > 1);

  IF v_dup_pret > 0 THEN
    RAISE_APPLICATION_ERROR(-20001, 'ABORT: PRET has ' || v_dup_pret || ' copies with >1 open loan. Resolve before UQ_PRET_ONE_OPEN_COPY.');
  END IF;

  SELECT COUNT(*) INTO v_dup_cote
  FROM (SELECT COTE FROM "MATAOUI"."NOTICE" WHERE COTE IS NOT NULL GROUP BY COTE HAVING COUNT(*) > 1);

  IF v_dup_cote > 0 THEN
    RAISE_APPLICATION_ERROR(-20002, 'ABORT: NOTICE has ' || v_dup_cote || ' duplicate COTE values. Deduplicate before UQ_NOTICE_COTE.');
  END IF;

  SELECT COUNT(*) INTO v_dup_newacquis
  FROM (SELECT ID_NOTICE FROM "MATAOUI"."NEWACQUIS" GROUP BY ID_NOTICE HAVING COUNT(*) > 1);

  IF v_dup_newacquis > 0 THEN
    RAISE_APPLICATION_ERROR(-20003, 'ABORT: NEWACQUIS has ' || v_dup_newacquis || ' duplicate ID_NOTICE values. Deduplicate before PK_NEWACQUIS.');
  END IF;
END;
/

-- 1. Guarantee at most one open loan per physical copy in PRET
ALTER TABLE "MATAOUI"."PRET"
  ADD CONSTRAINT "UQ_PRET_ONE_OPEN_COPY" UNIQUE ("ID_EXEMPLAIRE")
  USING INDEX "MATAOUI"."IDX_PRET_EXEMPLAIRE_FK"
  ENABLE VALIDATE;

-- 2. Guarantee NOTICE.COTE uniqueness (Oracle treats multiple NULLs as distinct in single-col UNIQUE)
ALTER TABLE "MATAOUI"."NOTICE"
  ADD CONSTRAINT "UQ_NOTICE_COTE" UNIQUE ("COTE")
  USING INDEX "MATAOUI"."IDX_NOTICE_COTE"
  ENABLE VALIDATE;

-- 3. Add Primary Key to NEWACQUIS (reuses IDX_NEWACQUIS_ID_NOTICE_FK from script 01)
ALTER TABLE "MATAOUI"."NEWACQUIS"
  ADD CONSTRAINT "PK_NEWACQUIS" PRIMARY KEY ("ID_NOTICE")
  USING INDEX "MATAOUI"."IDX_NEWACQUIS_ID_NOTICE_FK"
  ENABLE VALIDATE;

-- ============================================================================
-- ROLLBACK STATEMENTS (KEEP INDEX preserve the non-unique indexes from script 01)
-- ============================================================================
/*
ALTER TABLE "MATAOUI"."NEWACQUIS" DROP CONSTRAINT "PK_NEWACQUIS" KEEP INDEX;
ALTER TABLE "MATAOUI"."NOTICE"    DROP CONSTRAINT "UQ_NOTICE_COTE" KEEP INDEX;
ALTER TABLE "MATAOUI"."PRET"      DROP CONSTRAINT "UQ_PRET_ONE_OPEN_COPY" KEEP INDEX;
*/
