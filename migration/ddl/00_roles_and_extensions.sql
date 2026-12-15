-- ============================================================================
-- migration/ddl/00_roles_and_extensions.sql
-- Target: PostgreSQL 14+ (verified on PostgreSQL 16)
-- Creates required extensions, schemas (legacy + ils), and least-privilege
-- database roles per ILS Architecture Contract v1.0 section 5.1 & 5.2.
-- ============================================================================

BEGIN;

CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS unaccent;

CREATE SCHEMA IF NOT EXISTS legacy;
CREATE SCHEMA IF NOT EXISTS ils;

DO $$
DECLARE
  r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['ils_owner', 'ils_api', 'ils_worker', 'ils_readonly', 'ils_backup']
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('CREATE ROLE %I NOLOGIN', r);
    END IF;
  END LOOP;
END
$$;

GRANT USAGE ON SCHEMA ils TO ils_owner, ils_api, ils_worker, ils_readonly, ils_backup;
GRANT USAGE ON SCHEMA legacy TO ils_owner, ils_readonly, ils_backup;
GRANT ALL ON SCHEMA ils TO ils_owner;
GRANT ALL ON SCHEMA legacy TO ils_owner;

COMMIT;
