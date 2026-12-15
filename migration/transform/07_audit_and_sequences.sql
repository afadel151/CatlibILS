-- ============================================================================
-- migration/transform/07_audit_and_sequences.sql
-- Domain 7: Audit (`audit_action`, monthly-partitioned append-only `audit_log`)
-- and Identity Sequence Restarts (Contract 5.1, 5.3, 21.6).
--
-- IDEMPOTENCY + APPEND-ONLY INVARIANT:
--   `ils.audit_log` forbids UPDATE and DELETE via trigger + privileges.
--   Each legacy `HISTORIQUE_AUTH` row is tracked in `legacy.id_map`
--   (`domain = 'audit_log'`); re-running this script inserts 0 duplicate rows
--   and performs 0 updates/deletes on `ils.audit_log`.
-- ============================================================================

BEGIN;

-- 1. `OPERATION` -> `ils.audit_action`
INSERT INTO ils.audit_action (code, label, legacy_op_id, creates_adherent)
VALUES ('legacy.unknown_operation', 'Operation historique non referencee', NULL, false)
ON CONFLICT (code) DO NOTHING;

INSERT INTO ils.audit_action (code, label, legacy_op_id, creates_adherent)
SELECT
  'legacy.' || lower(regexp_replace(COALESCE(NULLIF(btrim(o.operation), ''), 'op_' || o.id_operation::text), '[^a-zA-Z0-9]+', '_', 'g')),
  COALESCE(NULLIF(btrim(o.operation), ''), 'Operation #' || o.id_operation::text),
  o.id_operation,
  (upper(COALESCE(o.operation, '')) LIKE '%CREATION%ADHERENT%')
FROM legacy.operation o
ON CONFLICT (legacy_op_id) DO UPDATE
SET code             = EXCLUDED.code,
    label            = EXCLUDED.label,
    creates_adherent = EXCLUDED.creates_adherent;

-- 2. Log orphan admin references in HISTORIQUE_AUTH (repaired by preserving raw admin code in JSONB)
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'ORPHAN_HIST_AUTH_ADMIN',
  'historique_auth',
  lower(btrim(h.id_admin)) || '|' || to_char(h.date_operation, 'YYYY-MM-DD HH24:MI:SS.US') || '|' || upper(btrim(h.id_adherent)),
  to_jsonb(h),
  'REPAIR',
  'REPAIR',
  format('Audit row references deleted ADMIN "%s"; migrated with actor_person_id=NULL and raw admin in after JSON', h.id_admin)
FROM legacy.historique_auth h
WHERE NOT EXISTS (SELECT 1 FROM ils.person p WHERE lower(p.school_uid) = lower(btrim(h.id_admin)))
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

-- 3. Create monthly partitions & append missing audit rows once
DO $$
DECLARE
  rec record;
  v_audit_id bigint;
BEGIN
  FOR rec IN (
    SELECT DISTINCT ON (lower(btrim(h.id_admin)), h.date_operation, upper(btrim(h.id_adherent)))
      lower(btrim(h.id_admin)) || '|' || to_char(h.date_operation, 'YYYY-MM-DD HH24:MI:SS.US') || '|' || upper(btrim(h.id_adherent)) AS src_key,
      (h.date_operation AT TIME ZONE 'Africa/Algiers') AS at_ts,
      actor.id AS actor_person_id,
      COALESCE(aa.id, aa_fallback.id) AS action_id,
      COALESCE(aa.code, aa_fallback.code) AS action_code,
      COALESCE(mp_adh.target_id::text, upper(btrim(h.id_adherent))) AS entity_id,
      jsonb_build_object(
        'legacy_source', 'HISTORIQUE_AUTH',
        'legacy_admin', btrim(h.id_admin),
        'legacy_card_code', upper(btrim(h.id_adherent)),
        'legacy_type_operation', h.id_type_operation
      ) AS after_payload
    FROM legacy.historique_auth h
    LEFT JOIN ils.person actor ON lower(actor.school_uid) = lower(btrim(h.id_admin))
    LEFT JOIN ils.audit_action aa ON aa.legacy_op_id = h.id_type_operation::bigint
    CROSS JOIN (SELECT id, code FROM ils.audit_action WHERE code = 'legacy.unknown_operation') aa_fallback
    LEFT JOIN legacy.id_map mp_adh ON mp_adh.domain = 'adherent_person' AND mp_adh.source_key = upper(btrim(h.id_adherent))
    ORDER BY lower(btrim(h.id_admin)), h.date_operation, upper(btrim(h.id_adherent))
  ) LOOP
    PERFORM ils.ensure_audit_partition(rec.at_ts);

    SELECT target_id INTO v_audit_id
    FROM legacy.id_map
    WHERE domain = 'audit_log' AND source_key = rec.src_key;

    IF v_audit_id IS NULL THEN
      INSERT INTO ils.audit_log (
        at, actor_person_id, action_id, action, entity_type, entity_id, after
      ) VALUES (
        rec.at_ts, rec.actor_person_id, rec.action_id, rec.action_code,
        'person', rec.entity_id, rec.after_payload
      )
      RETURNING id INTO v_audit_id;

      INSERT INTO legacy.id_map (domain, source_key, target_id)
      VALUES ('audit_log', rec.src_key, v_audit_id);
    END IF;
  END LOOP;
END
$$;

-- 4. Restart all GENERATED ALWAYS AS IDENTITY sequences in schema `ils` above MAX(id)
-- (Contract 5.1 & 21.6: ensures new runtime inserts never collide with preserved Oracle IDs)
DO $$
DECLARE
  rec record;
  v_max bigint;
BEGIN
  FOR rec IN (
    SELECT
      c.table_name,
      c.column_name,
      pg_get_serial_sequence(format('ils.%I', c.table_name), c.column_name) AS seq_name
    FROM information_schema.columns c
    WHERE c.table_schema = 'ils'
      AND c.is_identity = 'YES'
      -- Skip child partitions of audit_log; only restart the parent partitioned table's sequence
      AND c.table_name NOT LIKE 'audit_log_%'
    ORDER BY c.table_name
  ) LOOP
    IF rec.seq_name IS NOT NULL THEN
      EXECUTE format('SELECT COALESCE(MAX(%I), 0) FROM ils.%I', rec.column_name, rec.table_name)
        INTO v_max;
      IF v_max > 0 THEN
        PERFORM setval(rec.seq_name, v_max, true);
      ELSE
        PERFORM setval(rec.seq_name, 1, false);
      END IF;
    END IF;
  END LOOP;
END
$$;

COMMIT;
