-- ============================================================================
-- migration/transform/02_adherents.sql
-- Domain 2: Adherents (`ils.adherent`; adherent id == card number in `adherent_no`) and
-- `legacy_placeholder` Persons/Retired Cards for Unattributed History (21.3).
-- One transaction, strictly idempotent via `legacy.id_map`.
-- ============================================================================

BEGIN;

-- 1. Log adherents whose lookup references or byte widths needed safe repair
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'ORPHAN_ADHERENT_LOOKUP',
  'adherent',
  upper(btrim(a.id_adherent)),
  to_jsonb(a),
  'REPAIR',
  'REPAIR',
  'Invalid/NULL category, position, or state mapped to safe non-borrowing fallback (state_id=0)'
FROM legacy.adherent a
WHERE a.id_categorie IS NULL
   OR NOT EXISTS (SELECT 1 FROM ils.category c WHERE c.id = btrim(a.id_categorie))
   OR (a.id_position IS NOT NULL AND NOT EXISTS (SELECT 1 FROM ils.adherent_position p WHERE p.id = a.id_position::integer))
   OR a.etat_adherent IS NULL
   OR NOT EXISTS (SELECT 1 FROM ils.adherent_state s WHERE s.id = a.etat_adherent::integer AND s.id <> 0)
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload,
    applied_action = EXCLUDED.applied_action,
    reason = EXCLUDED.reason;

-- 2. Compute per-card boundary date from HISTORIQUE_AUTH + OPERATION (Contract 21.3)
-- Only explicit adherent creation operations establish a proven start date for the current holder.
CREATE TEMP TABLE tmp_card_boundary ON COMMIT DROP AS
SELECT
  upper(btrim(h.id_adherent)) AS card_code,
  MAX(h.date_operation AT TIME ZONE 'Africa/Algiers') AS holder_since
FROM legacy.historique_auth h
JOIN legacy.operation o ON o.id_operation = h.id_type_operation::bigint
WHERE upper(o.operation) LIKE '%CREATION%ADHERENT%'
GROUP BY upper(btrim(h.id_adherent));

-- 3. Upsert current holders into `ils.adherent`. Their legacy card code is kept as
-- `adherent_no` (physical cards stay valid); new adherents get E-2026-0001 style ids.
DO $$
DECLARE
  rec record;
  v_adherent_id bigint;
BEGIN
  FOR rec IN (
    SELECT DISTINCT ON (upper(btrim(a.id_adherent)))
      upper(btrim(a.id_adherent)) AS norm_code,
      COALESCE(NULLIF(btrim(a.nom), ''), 'INCONNU') AS last_name,
      COALESCE(btrim(a.prenom), '') AS first_name,
      c.id AS valid_category_id,
      pos.id AS valid_position_id,
      COALESCE(st.id, 0) AS valid_state_id,
      COALESCE(b.holder_since, '2026-01-01 00:00:00+01'::timestamptz) AS valid_from
    FROM legacy.adherent a
    LEFT JOIN ils.category c ON c.id = btrim(a.id_categorie)
    LEFT JOIN ils.adherent_position pos
      ON a.id_position IS NOT NULL
     AND a.id_position = trunc(a.id_position)
     AND pos.id = a.id_position::integer
    LEFT JOIN ils.adherent_state st
      ON a.etat_adherent IS NOT NULL
     AND a.etat_adherent = trunc(a.etat_adherent)
     AND st.id = a.etat_adherent::integer
     AND st.id <> 0
    LEFT JOIN tmp_card_boundary b ON b.card_code = upper(btrim(a.id_adherent))
    WHERE a.id_adherent IS NOT NULL AND btrim(a.id_adherent) <> ''
    ORDER BY upper(btrim(a.id_adherent)), a.id_adherent
  ) LOOP
    SELECT target_id INTO v_adherent_id
    FROM legacy.id_map
    WHERE domain = 'adherent_person' AND source_key = rec.norm_code;

    IF v_adherent_id IS NULL THEN
      INSERT INTO ils.adherent (
        kind, adherent_no, legacy_code, last_name, first_name,
        category_id, position_id, state_id, created_at
      ) VALUES (
        'adherent', rec.norm_code, rec.norm_code, rec.last_name, rec.first_name,
        rec.valid_category_id, rec.valid_position_id, rec.valid_state_id, rec.valid_from
      )
      RETURNING id INTO v_adherent_id;

      INSERT INTO legacy.id_map (domain, source_key, target_id)
      VALUES ('adherent_person', rec.norm_code, v_adherent_id);
    ELSE
      UPDATE ils.adherent
      SET last_name   = rec.last_name,
          first_name  = rec.first_name,
          category_id = rec.valid_category_id,
          position_id = rec.valid_position_id,
          state_id    = rec.valid_state_id,
          updated_at  = now()
      WHERE id = v_adherent_id;
    END IF;
  END LOOP;
END
$$;

-- 4. Upsert `legacy_placeholder` persons (no adherent_no: nobody can scan them) for codes that have
-- pre-boundary (or no-boundary) closed loans or historical penalties (Contract 21.3).
DO $$
DECLARE
  rec record;
  v_placeholder_id bigint;
BEGIN
  FOR rec IN (
    WITH unattributed_codes AS (
      SELECT DISTINCT
        upper(btrim(hp.id_adherent)) AS norm_code,
        COALESCE(b.holder_since, '2026-01-01 00:00:00+01'::timestamptz) AS retired_at
      FROM legacy.historique_pret hp
      JOIN legacy.adherent a ON upper(btrim(a.id_adherent)) = upper(btrim(hp.id_adherent))
      LEFT JOIN tmp_card_boundary b ON b.card_code = upper(btrim(hp.id_adherent))
      WHERE b.holder_since IS NULL
         OR (hp.date_pret AT TIME ZONE 'Africa/Algiers') < b.holder_since
      UNION
      SELECT DISTINCT
        upper(btrim(hpen.id_adherent)) AS norm_code,
        COALESCE(b.holder_since, '2026-01-01 00:00:00+01'::timestamptz) AS retired_at
      FROM (
        SELECT id_adherent, date_penalite FROM legacy.historique_penalite_adherent
        UNION ALL
        SELECT id_adherent, date_penalite FROM legacy.copie_histo_penalite_adherent
      ) hpen
      JOIN legacy.adherent a ON upper(btrim(a.id_adherent)) = upper(btrim(hpen.id_adherent))
      LEFT JOIN tmp_card_boundary b ON b.card_code = upper(btrim(hpen.id_adherent))
      WHERE b.holder_since IS NULL
         OR (hpen.date_penalite AT TIME ZONE 'Africa/Algiers') < b.holder_since
    )
    SELECT norm_code, MIN(retired_at) AS retired_at
    FROM unattributed_codes
    GROUP BY norm_code
    ORDER BY norm_code
  ) LOOP
    SELECT target_id INTO v_placeholder_id
    FROM legacy.id_map
    WHERE domain = 'placeholder_person' AND source_key = rec.norm_code;

    IF v_placeholder_id IS NULL THEN
      INSERT INTO ils.adherent (
        kind, legacy_code, last_name, first_name, state_id
      ) VALUES (
        'legacy_placeholder', rec.norm_code, 'LEGACY', rec.norm_code, 0
      )
      RETURNING id INTO v_placeholder_id;

      INSERT INTO legacy.id_map (domain, source_key, target_id)
      VALUES ('placeholder_person', rec.norm_code, v_placeholder_id);
    ELSE
      UPDATE ils.adherent
      SET last_name  = 'LEGACY',
          first_name = rec.norm_code,
          state_id   = 0,
          updated_at = now()
      WHERE id = v_placeholder_id;
    END IF;
  END LOOP;
END
$$;

COMMIT;
