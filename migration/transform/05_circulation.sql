-- ============================================================================
-- migration/transform/05_circulation.sql
-- Domain 5: Circulation (`loan`, `reservation`, `penalty`)
-- Implements Contract sections 5.3, 5.4, 6.4, and 21.3 (history attribution).
-- One transaction, strictly idempotent via `legacy.id_map`.
-- ============================================================================

BEGIN;

-- Helper: roll a candidate date forward past weekends (Fri/Sat default) and `ils.holiday`
CREATE OR REPLACE FUNCTION ils.roll_to_open_day(p_date date)
RETURNS date
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
  v_d date := p_date;
BEGIN
  IF v_d IS NULL THEN
    RETURN NULL;
  END IF;
  -- ISODOW: 5 = Friday, 6 = Saturday (matches setting `calendar.weekend_days`)
  WHILE EXTRACT(ISODOW FROM v_d) IN (5, 6)
     OR EXISTS (SELECT 1 FROM ils.holiday h WHERE h.date = v_d)
  LOOP
    v_d := v_d + 1;
  END LOOP;
  RETURN v_d;
END;
$$;

-- Recompute per-card boundary timestamp from HISTORIQUE_AUTH + OPERATION (Contract 21.3)
CREATE TEMP TABLE tmp_circ_boundary ON COMMIT DROP AS
SELECT
  upper(btrim(h.id_adherent)) AS card_code,
  MAX(h.date_operation AT TIME ZONE 'Africa/Algiers') AS holder_since
FROM legacy.historique_auth h
JOIN legacy.operation o ON o.id_operation = h.id_type_operation::bigint
WHERE upper(o.operation) LIKE '%CREATION%ADHERENT%'
GROUP BY upper(btrim(h.id_adherent));

-- ============================================================================
-- 1. OPEN LOANS (`legacy.pret` -> `ils.loan` with `returned_at IS NULL`)
-- ============================================================================

-- Quarantine orphan open loans (missing adherent or missing/quarantined copy)
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  CASE
    WHEN mp.target_id IS NULL THEN 'ORPHAN_PRET_ADHERENT'
    ELSE 'ORPHAN_PRET_EXEMPLAIRE'
  END,
  'pret',
  upper(btrim(p.id_adherent)) || '|' || btrim(p.id_exemplaire) || '|' || to_char(p.date_pret, 'YYYY-MM-DD HH24:MI:SS'),
  to_jsonb(p),
  'ARCHIVE_LEGACY',
  'ARCHIVE_LEGACY',
  CASE
    WHEN mp.target_id IS NULL THEN format('Open loan references missing adherent "%s"', p.id_adherent)
    ELSE format('Open loan references missing or quarantined copy "%s"', p.id_exemplaire)
  END
FROM legacy.pret p
LEFT JOIN legacy.id_map mp ON mp.domain = 'adherent_person' AND mp.source_key = upper(btrim(p.id_adherent))
LEFT JOIN legacy.id_map mc ON mc.domain = 'copy'            AND mc.source_key = btrim(p.id_exemplaire)
WHERE mp.target_id IS NULL OR mc.target_id IS NULL
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action, reason = EXCLUDED.reason;

-- Quarantine older conflicting open loans when >1 PRET row references the same copy
WITH ranked_open AS (
  SELECT
    p.*,
    ROW_NUMBER() OVER (PARTITION BY btrim(p.id_exemplaire) ORDER BY p.date_pret DESC, upper(btrim(p.id_adherent))) AS rn
  FROM legacy.pret p
  JOIN legacy.id_map mp ON mp.domain = 'adherent_person' AND mp.source_key = upper(btrim(p.id_adherent))
  JOIN legacy.id_map mc ON mc.domain = 'copy'            AND mc.source_key = btrim(p.id_exemplaire)
)
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'DUP_OPEN_LOAN_SAME_COPY',
  'pret',
  upper(btrim(ro.id_adherent)) || '|' || btrim(ro.id_exemplaire) || '|' || to_char(ro.date_pret, 'YYYY-MM-DD HH24:MI:SS'),
  to_jsonb(ro) - 'rn',
  'REPAIR',
  'ARCHIVE_LEGACY',
  format('Conflicting older open loan on copy "%s"; newer open loan kept active in ils.loan', btrim(ro.id_exemplaire))
FROM ranked_open ro
WHERE ro.rn > 1
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action, reason = EXCLUDED.reason;

DO $$
DECLARE
  rec record;
  v_loan_id bigint;
BEGIN
  FOR rec IN (
    WITH ranked_open AS (
      SELECT
        upper(btrim(p.id_adherent)) || '|' || btrim(p.id_exemplaire) || '|' || to_char(p.date_pret, 'YYYY-MM-DD HH24:MI:SS') AS src_key,
        mp.target_id AS adherent_id,
        mc.target_id AS copy_id,
        (p.date_pret AT TIME ZONE 'Africa/Algiers') AS loaned_at,
        COALESCE(cat.loan_days, 15) AS loan_days,
        ils.roll_to_open_day(p.date_pret::date + COALESCE(cat.loan_days, 15)) AS due_on,
        CASE WHEN COALESCE(btrim(p.etat_duree), 'F') <> 'F' THEN 1::smallint ELSE 0::smallint END AS renewals,
        NULLIF(btrim(p.etat_duree), '') AS legacy_etat_duree,
        ROW_NUMBER() OVER (PARTITION BY mc.target_id ORDER BY p.date_pret DESC, upper(btrim(p.id_adherent))) AS rn
      FROM legacy.pret p
      JOIN legacy.id_map mp ON mp.domain = 'adherent_person' AND mp.source_key = upper(btrim(p.id_adherent))
      JOIN legacy.id_map mc ON mc.domain = 'copy'            AND mc.source_key = btrim(p.id_exemplaire)
      JOIN ils.adherent per   ON per.id = mp.target_id
      LEFT JOIN ils.category cat ON cat.id = per.category_id
    )
    SELECT * FROM ranked_open WHERE rn = 1 ORDER BY src_key
  ) LOOP
    SELECT target_id INTO v_loan_id FROM legacy.id_map WHERE domain = 'open_loan' AND source_key = rec.src_key;

    IF v_loan_id IS NULL THEN
      INSERT INTO ils.loan (
        adherent_id, copy_id, loaned_at, due_on, loan_days, renewals,
        returned_at, late_days, legacy_etat_duree
      ) VALUES (
        rec.adherent_id, rec.copy_id, rec.loaned_at, rec.due_on, rec.loan_days, rec.renewals,
        NULL, NULL, rec.legacy_etat_duree
      )
      RETURNING id INTO v_loan_id;

      INSERT INTO legacy.id_map (domain, source_key, target_id)
      VALUES ('open_loan', rec.src_key, v_loan_id);
    ELSE
      UPDATE ils.loan
      SET adherent_id         = rec.adherent_id,
          copy_id           = rec.copy_id,
          loaned_at         = rec.loaned_at,
          due_on            = rec.due_on,
          loan_days         = rec.loan_days,
          renewals          = rec.renewals,
          legacy_etat_duree = rec.legacy_etat_duree
      WHERE id = v_loan_id;
    END IF;
  END LOOP;
END
$$;

-- ============================================================================
-- 2. CLOSED LOANS (`legacy.historique_pret` -> `ils.loan` with §21.3 attribution)
-- ============================================================================

-- Record exact duplicate rows in PK-less HISTORIQUE_PRET
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'DUP_HIST_PRET_EXACT',
  'historique_pret',
  upper(btrim(id_adherent)) || '|' || btrim(id_exemplaire) || '|' || to_char(date_pret, 'YYYY-MM-DD HH24:MI:SS') || '|' || COALESCE(to_char(date_retour, 'YYYY-MM-DD HH24:MI:SS'), 'NULL'),
  jsonb_build_object(
    'id_adherent', upper(btrim(id_adherent)),
    'id_exemplaire', btrim(id_exemplaire),
    'date_pret', date_pret,
    'date_retour', date_retour,
    'extra_duplicates', COUNT(*) - 1
  ),
  'DELETE',
  'DEDUPLICATED',
  format('Collapsed %s exact duplicate row(s) in PK-less HISTORIQUE_PRET', COUNT(*) - 1)
FROM legacy.historique_pret
GROUP BY upper(btrim(id_adherent)), btrim(id_exemplaire), date_pret, date_retour
HAVING COUNT(*) > 1
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

-- Quarantine closed loans that are orphans or have NULL / inverted return dates
WITH dedup_hist AS (
  SELECT DISTINCT
    upper(btrim(id_adherent)) AS norm_code,
    btrim(id_exemplaire) AS barcode,
    date_pret,
    date_retour
  FROM legacy.historique_pret
)
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  CASE
    WHEN mp_cur.target_id IS NULL OR mc.target_id IS NULL THEN 'ORPHAN_HIST_PRET'
    ELSE 'INVERTED_OR_NULL_LOAN_DATES'
  END,
  'historique_pret',
  dh.norm_code || '|' || dh.barcode || '|' || to_char(dh.date_pret, 'YYYY-MM-DD HH24:MI:SS') || '|' || COALESCE(to_char(dh.date_retour, 'YYYY-MM-DD HH24:MI:SS'), 'NULL'),
  to_jsonb(dh),
  'ARCHIVE_LEGACY',
  'ARCHIVE_LEGACY',
  CASE
    WHEN mp_cur.target_id IS NULL THEN format('Closed loan references missing adherent "%s"', dh.norm_code)
    WHEN mc.target_id IS NULL     THEN format('Closed loan references missing/quarantined copy "%s"', dh.barcode)
    WHEN dh.date_retour IS NULL   THEN 'Closed loan in HISTORIQUE_PRET has NULL DATE_RETOUR'
    ELSE format('Closed loan has DATE_RETOUR (%s) < DATE_PRET (%s)', dh.date_retour, dh.date_pret)
  END
FROM dedup_hist dh
LEFT JOIN legacy.id_map mp_cur ON mp_cur.domain = 'adherent_person' AND mp_cur.source_key = dh.norm_code
LEFT JOIN legacy.id_map mc     ON mc.domain = 'copy'                AND mc.source_key = dh.barcode
WHERE mp_cur.target_id IS NULL
   OR mc.target_id IS NULL
   OR dh.date_retour IS NULL
   OR dh.date_retour < dh.date_pret
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action, reason = EXCLUDED.reason;

DO $$
DECLARE
  rec record;
  v_loan_id bigint;
BEGIN
  FOR rec IN (
    WITH dedup_hist AS (
      SELECT DISTINCT
        upper(btrim(id_adherent)) AS norm_code,
        btrim(id_exemplaire) AS barcode,
        date_pret,
        date_retour
      FROM legacy.historique_pret
    )
    SELECT
      dh.norm_code || '|' || dh.barcode || '|' || to_char(dh.date_pret, 'YYYY-MM-DD HH24:MI:SS') || '|' || to_char(dh.date_retour, 'YYYY-MM-DD HH24:MI:SS') AS src_key,
      -- Contract 21.3 attribution: post-boundary -> current holder; pre/no-boundary -> legacy_placeholder
      CASE
        WHEN b.holder_since IS NOT NULL AND (dh.date_pret AT TIME ZONE 'Africa/Algiers') >= b.holder_since
          THEN mp_cur.target_id
        ELSE mp_ph.target_id
      END AS attributed_adherent_id,
      mc.target_id AS copy_id,
      (dh.date_pret AT TIME ZONE 'Africa/Algiers') AS loaned_at,
      (dh.date_retour AT TIME ZONE 'Africa/Algiers') AS returned_at,
      COALESCE(cat.loan_days, 15) AS loan_days,
      ils.roll_to_open_day(dh.date_pret::date + COALESCE(cat.loan_days, 15)) AS due_on
    FROM dedup_hist dh
    JOIN legacy.id_map mp_cur ON mp_cur.domain = 'adherent_person' AND mp_cur.source_key = dh.norm_code
    JOIN legacy.id_map mc     ON mc.domain = 'copy'                AND mc.source_key = dh.barcode
    JOIN ils.adherent cur_per   ON cur_per.id = mp_cur.target_id
    LEFT JOIN ils.category cat ON cat.id = cur_per.category_id
    LEFT JOIN tmp_circ_boundary b ON b.card_code = dh.norm_code
    LEFT JOIN legacy.id_map mp_ph ON mp_ph.domain = 'placeholder_person' AND mp_ph.source_key = dh.norm_code
    WHERE dh.date_retour IS NOT NULL
      AND dh.date_retour >= dh.date_pret
    ORDER BY 1
  ) LOOP
    SELECT target_id INTO v_loan_id FROM legacy.id_map WHERE domain = 'closed_loan' AND source_key = rec.src_key;

    IF v_loan_id IS NULL THEN
      INSERT INTO ils.loan (
        adherent_id, copy_id, loaned_at, due_on, loan_days, renewals,
        returned_at, late_days
      ) VALUES (
        rec.attributed_adherent_id,
        rec.copy_id,
        rec.loaned_at,
        rec.due_on,
        rec.loan_days,
        0,
        rec.returned_at,
        GREATEST(0, (rec.returned_at AT TIME ZONE 'Africa/Algiers')::date - rec.due_on)
      )
      RETURNING id INTO v_loan_id;

      INSERT INTO legacy.id_map (domain, source_key, target_id)
      VALUES ('closed_loan', rec.src_key, v_loan_id);
    ELSE
      UPDATE ils.loan
      SET adherent_id   = rec.attributed_adherent_id,
          copy_id     = rec.copy_id,
          loaned_at   = rec.loaned_at,
          due_on      = rec.due_on,
          loan_days   = rec.loan_days,
          returned_at = rec.returned_at,
          late_days   = GREATEST(0, (rec.returned_at AT TIME ZONE 'Africa/Algiers')::date - rec.due_on)
      WHERE id = v_loan_id;
    END IF;
  END LOOP;
END
$$;

-- ============================================================================
-- 3. RESERVATIONS (`legacy.reservation` -> `ils.reservation` in state `waiting`)
-- ============================================================================

INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'ORPHAN_RESERVATION_COTE',
  'reservation',
  upper(btrim(r.id_adherent)) || '|' || btrim(r.cote) || '|' || to_char(r.heure_reservation, 'YYYY-MM-DD HH24:MI:SS'),
  to_jsonb(r),
  'DELETE',
  'DELETE',
  'Reservation references unknown/ambiguous NOTICE.COTE or missing ADHERENT'
FROM legacy.reservation r
LEFT JOIN legacy.id_map mp ON mp.domain = 'adherent_person' AND mp.source_key = upper(btrim(r.id_adherent))
LEFT JOIN ils.notice n     ON n.cote = btrim(r.cote)
WHERE mp.target_id IS NULL
   OR n.id IS NULL
   OR btrim(r.cote) IN (SELECT btrim(cote) FROM legacy.notice WHERE cote IS NOT NULL GROUP BY btrim(cote) HAVING COUNT(*) > 1)
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

DO $$
DECLARE
  rec record;
  v_res_id bigint;
BEGIN
  FOR rec IN (
    SELECT DISTINCT ON (mp.target_id, n.id)
      mp.target_id || '|' || n.id AS src_key,
      mp.target_id AS adherent_id,
      n.id AS notice_id,
      (r.heure_reservation AT TIME ZONE 'Africa/Algiers') AS created_at
    FROM legacy.reservation r
    JOIN legacy.id_map mp ON mp.domain = 'adherent_person' AND mp.source_key = upper(btrim(r.id_adherent))
    JOIN ils.notice n     ON n.cote = btrim(r.cote)
    WHERE btrim(r.cote) NOT IN (SELECT btrim(cote) FROM legacy.notice WHERE cote IS NOT NULL GROUP BY btrim(cote) HAVING COUNT(*) > 1)
    ORDER BY mp.target_id, n.id, r.heure_reservation ASC
  ) LOOP
    SELECT target_id INTO v_res_id FROM legacy.id_map WHERE domain = 'reservation' AND source_key = rec.src_key;

    IF v_res_id IS NULL THEN
      INSERT INTO ils.reservation (adherent_id, notice_id, created_at, state)
      VALUES (rec.adherent_id, rec.notice_id, rec.created_at, 'waiting')
      RETURNING id INTO v_res_id;

      INSERT INTO legacy.id_map (domain, source_key, target_id)
      VALUES ('reservation', rec.src_key, v_res_id);
    ELSE
      UPDATE ils.reservation
      SET created_at = rec.created_at
      WHERE id = v_res_id;
    END IF;
  END LOOP;
END
$$;

-- ============================================================================
-- 4. PENALTIES (`PENALITE_ADHERENT`, `HISTORIQUE_PENALITE_ADHERENT`,
--    `COPIE_HISTO_PENALITE_ADHERENT` -> `ils.penalty`, `source = 'legacy'`)
--    `PENALITE_ADHERENT_TEMP` is inspected/archived and dropped from target.
-- ============================================================================

INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'TEMP_PENALTY_SCRATCH_ROW',
  'penalite_adherent_temp',
  upper(btrim(t.id_adherent)) || '|' || to_char(t.date_penalite, 'YYYY-MM-DD HH24:MI:SS'),
  to_jsonb(t),
  'DELETE',
  'DELETE',
  'Contract 5.3: PENALITE_ADHERENT_TEMP inspected and archived in legacy only'
FROM legacy.penalite_adherent_temp t
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'DUP_COPIE_HIST_PENALITE',
  'copie_histo_penalite_adherent',
  upper(btrim(c.id_adherent)) || '|' || to_char(c.date_penalite, 'YYYY-MM-DD'),
  to_jsonb(c),
  'DELETE',
  'DEDUPLICATED',
  'Exact duplicate of row already present in HISTORIQUE_PENALITE_ADHERENT'
FROM legacy.copie_histo_penalite_adherent c
JOIN legacy.historique_penalite_adherent h
  ON upper(btrim(h.id_adherent)) = upper(btrim(c.id_adherent))
 AND h.date_penalite::date = c.date_penalite::date
 AND COALESCE(h.nombre_jours_penalite, 0) = COALESCE(c.nombre_jours_penalite, 0)
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'ORPHAN_OR_ZERO_PENALITE_ADHERENT',
  'penalite_adherent',
  upper(btrim(pa.id_adherent)) || '|' || to_char(pa.date_penalite, 'YYYY-MM-DD'),
  to_jsonb(pa),
  'DELETE',
  'DELETE',
  CASE
    WHEN mp.target_id IS NULL THEN format('Active penalty references missing adherent "%s"', pa.id_adherent)
    ELSE 'Penalty has non-positive NOMBRE_JOURS_PENALITE <= 0'
  END
FROM legacy.penalite_adherent pa
LEFT JOIN legacy.id_map mp ON mp.domain = 'adherent_person' AND mp.source_key = upper(btrim(pa.id_adherent))
WHERE mp.target_id IS NULL OR COALESCE(pa.nombre_jours_penalite, 0) <= 0
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

DO $$
DECLARE
  rec record;
  v_pen_id bigint;
BEGIN
  FOR rec IN (
    WITH all_penalties AS (
      -- Active penalties always belong to the current holder
      SELECT
        'active|' || upper(btrim(pa.id_adherent)) || '|' || to_char(pa.date_penalite, 'YYYY-MM-DD') AS src_key,
        mp_cur.target_id AS adherent_id,
        COALESCE(cat.penalty_days_per_late_day, 7) AS mult,
        pa.nombre_jours_penalite::integer AS penalty_days,
        pa.date_penalite::date AS starts_on
      FROM legacy.penalite_adherent pa
      JOIN legacy.id_map mp_cur ON mp_cur.domain = 'adherent_person' AND mp_cur.source_key = upper(btrim(pa.id_adherent))
      JOIN ils.adherent cur_per   ON cur_per.id = mp_cur.target_id
      LEFT JOIN ils.category cat ON cat.id = cur_per.category_id
      WHERE COALESCE(pa.nombre_jours_penalite, 0) > 0

      UNION ALL

      -- Deduplicated historical penalties attributed via §21.3 boundary date
      SELECT
        'hist|' || h.norm_code || '|' || to_char(h.pen_date, 'YYYY-MM-DD') || '|' || h.pen_days::text AS src_key,
        CASE
          WHEN b.holder_since IS NOT NULL AND (h.pen_ts AT TIME ZONE 'Africa/Algiers') >= b.holder_since
            THEN mp_cur.target_id
          ELSE mp_ph.target_id
        END AS adherent_id,
        COALESCE(cat.penalty_days_per_late_day, 7) AS mult,
        h.pen_days AS penalty_days,
        h.pen_date AS starts_on
      FROM (
        SELECT DISTINCT
          upper(btrim(id_adherent)) AS norm_code,
          date_penalite AS pen_ts,
          date_penalite::date AS pen_date,
          nombre_jours_penalite::integer AS pen_days
        FROM (
          SELECT id_adherent, date_penalite, nombre_jours_penalite FROM legacy.historique_penalite_adherent
          UNION
          SELECT id_adherent, date_penalite, nombre_jours_penalite FROM legacy.copie_histo_penalite_adherent
        ) u
        WHERE COALESCE(nombre_jours_penalite, 0) > 0
      ) h
      JOIN legacy.id_map mp_cur ON mp_cur.domain = 'adherent_person' AND mp_cur.source_key = h.norm_code
      JOIN ils.adherent cur_per   ON cur_per.id = mp_cur.target_id
      LEFT JOIN ils.category cat ON cat.id = cur_per.category_id
      LEFT JOIN tmp_circ_boundary b ON b.card_code = h.norm_code
      LEFT JOIN legacy.id_map mp_ph ON mp_ph.domain = 'placeholder_person' AND mp_ph.source_key = h.norm_code
    )
    SELECT
      src_key,
      adherent_id,
      GREATEST(1, CEIL(penalty_days::numeric / GREATEST(mult, 1))::integer) AS late_days,
      mult AS days_per_late_day,
      penalty_days,
      starts_on,
      ils.roll_to_open_day(starts_on + penalty_days) AS ends_on
    FROM all_penalties
    ORDER BY src_key
  ) LOOP
    SELECT target_id INTO v_pen_id FROM legacy.id_map WHERE domain = 'penalty' AND source_key = rec.src_key;

    IF v_pen_id IS NULL THEN
      INSERT INTO ils.penalty (
        adherent_id, loan_id, late_days, days_per_late_day, penalty_days,
        starts_on, ends_on, source
      ) VALUES (
        rec.adherent_id, NULL, rec.late_days, rec.days_per_late_day, rec.penalty_days,
        rec.starts_on, rec.ends_on, 'legacy'
      )
      RETURNING id INTO v_pen_id;

      INSERT INTO legacy.id_map (domain, source_key, target_id)
      VALUES ('penalty', rec.src_key, v_pen_id);
    ELSE
      UPDATE ils.penalty
      SET adherent_id         = rec.adherent_id,
          late_days         = rec.late_days,
          days_per_late_day = rec.days_per_late_day,
          penalty_days      = rec.penalty_days,
          starts_on         = rec.starts_on,
          ends_on           = rec.ends_on
      WHERE id = v_pen_id;
    END IF;
  END LOOP;
END
$$;

COMMIT;
