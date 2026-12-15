-- ============================================================================
-- migration/transform/01_lookups.sql
-- Domain 1: Reference Lookups, Category Rules, Holidays & Settings
-- One transaction, strictly idempotent (safe to re-run N times).
-- ============================================================================

BEGIN;

-- 1. Categories + penalty multiplier (Contract 5.3, 5.4 & Assumption A-5)
-- Quarantine orphan PENALITE rows whose category does not exist in CATEGORIE.
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'ORPHAN_PENALITE_RULE_CAT',
  'penalite',
  btrim(p.id_categorie) || '|' || COALESCE(p.jours_retard::text, 'NULL'),
  to_jsonb(p),
  'DELETE',
  'DELETE',
  'PENALITE references ID_CATEGORIE absent from CATEGORIE'
FROM legacy.penalite p
WHERE NOT EXISTS (
  SELECT 1 FROM legacy.categorie c WHERE btrim(c.id_categorie) = btrim(p.id_categorie)
)
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload,
    applied_action = EXCLUDED.applied_action,
    reason = EXCLUDED.reason;

INSERT INTO ils.category (id, label, letter, max_loans, loan_days, penalty_days_per_late_day)
SELECT
  btrim(c.id_categorie) AS id,
  COALESCE(NULLIF(btrim(c.libelle_categorie), ''), btrim(c.id_categorie)) AS label,
  -- OPEN default: first letter of the legacy category code (ETU->E, ENS->E, ATS->A)
  upper(left(btrim(c.id_categorie), 1)) AS letter,
  GREATEST(COALESCE(c.nombre_document::integer, 0), 0) AS max_loans,
  GREATEST(COALESCE(c.duree_pret::integer, 15), 1) AS loan_days,
  COALESCE(p.multiplier, 7) AS penalty_days_per_late_day
FROM legacy.categorie c
LEFT JOIN (
  SELECT
    btrim(id_categorie) AS cat_id,
    GREATEST(MAX(ROUND(nombre_jours_retard / NULLIF(jours_retard, 0)))::integer, 0) AS multiplier
  FROM legacy.penalite
  GROUP BY btrim(id_categorie)
) p ON p.cat_id = btrim(c.id_categorie)
WHERE btrim(c.id_categorie) IS NOT NULL AND btrim(c.id_categorie) <> ''
ON CONFLICT (id) DO UPDATE
SET label                     = EXCLUDED.label,
    -- letter is deliberately NOT updated: ids already issued must stay valid
    max_loans                 = EXCLUDED.max_loans,
    loan_days                 = EXCLUDED.loan_days,
    penalty_days_per_late_day = EXCLUDED.penalty_days_per_late_day;

-- 2. Person states (from ETAT_ADHERENT + fallback state 0 for NULL/orphan legacy states)
-- Why state 0 has can_borrow = false: a patron with a corrupt/missing legacy state
-- must never gain borrowing privileges until staff inspect their profile at the desk.
INSERT INTO ils.adherent_state (id, code, label, can_borrow)
VALUES (0, 'legacy_unverified', 'Etat inconnu (a verifier au guichet)', false)
ON CONFLICT (id) DO UPDATE
SET code = EXCLUDED.code, label = EXCLUDED.label, can_borrow = EXCLUDED.can_borrow;

INSERT INTO ils.adherent_state (id, code, label, can_borrow)
SELECT
  e.id_etat,
  CASE
    WHEN e.id_etat = 1 OR lower(btrim(e.desc_etat)) IN ('actif', 'active', 'autorise') THEN 'active'
    WHEN e.id_etat = 2 OR lower(btrim(e.desc_etat)) LIKE 'suspend%' OR lower(btrim(e.desc_etat)) LIKE 'bloqu%' THEN 'suspended'
    WHEN e.id_etat = 3 OR lower(btrim(e.desc_etat)) LIKE 'quitt%' OR lower(btrim(e.desc_etat)) LIKE 'part%' THEN 'left_school'
    ELSE 'legacy_state_' || e.id_etat::text
  END AS code,
  COALESCE(NULLIF(btrim(e.desc_etat), ''), 'Etat ' || e.id_etat::text) AS label,
  -- Conservative default (OPEN item): only explicit state 1 / 'Actif' grants borrowing
  (e.id_etat = 1 AND lower(COALESCE(btrim(e.desc_etat), 'actif')) IN ('actif', 'active', 'autorise')) AS can_borrow
FROM legacy.etat_adherent e
ON CONFLICT (id) DO UPDATE
SET code       = EXCLUDED.code,
    label      = EXCLUDED.label,
    can_borrow = EXCLUDED.can_borrow;

-- 3. Person positions (from POSITION)
INSERT INTO ils.adherent_position (id, label)
SELECT
  p.id_position::integer,
  COALESCE(NULLIF(btrim(p.libelle_position), ''), 'Position ' || p.id_position::integer::text)
FROM legacy.position p
ON CONFLICT (id) DO UPDATE
SET label = EXCLUDED.label;

-- 4. Holidays (from JOURS_FERIES; Oracle DATE carries time-of-day, truncate to calendar date)
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'NON_MIDNIGHT_HOLIDAY',
  'jours_feries',
  to_char(j.date_jour_ferie, 'YYYY-MM-DD HH24:MI:SS'),
  to_jsonb(j),
  'REPAIR',
  'REPAIR',
  'Non-midnight Oracle DATE truncated to calendar date in ils.holiday'
FROM legacy.jours_feries j
WHERE j.date_jour_ferie <> date_trunc('day', j.date_jour_ferie)
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

INSERT INTO ils.holiday (date, label)
SELECT DISTINCT j.date_jour_ferie::date, 'Jour ferie (migre)'
FROM legacy.jours_feries j
WHERE j.date_jour_ferie IS NOT NULL
ON CONFLICT (date) DO NOTHING;

-- 5. System settings (from PARAMETRES_CATLIB_PRET + Contract 5.5 defaults)
INSERT INTO ils.setting (key, value)
VALUES
  ('library.timezone', '"Africa/Algiers"'::jsonb),
  ('calendar.weekend_days', '["friday", "saturday"]'::jsonb),
  ('loan.max_renewals', '1'::jsonb),
  ('reservation.hold_skips_closed_days', 'false'::jsonb),
  (
    'reservation.hold_hours',
    to_jsonb(COALESCE((SELECT MAX(duree_reservation)::integer FROM legacy.parametres_catlib_pret WHERE duree_reservation > 0), 48))
  )
ON CONFLICT (key) DO UPDATE
SET value = EXCLUDED.value;

-- 6. Catalog & Thesis Lookups (preserve Oracle numeric IDs with OVERRIDING SYSTEM VALUE)
INSERT INTO ils.notice_type (id, label) OVERRIDING SYSTEM VALUE
SELECT id_type, COALESCE(NULLIF(btrim(type_notice), ''), 'Type ' || id_type::text)
FROM legacy.type_notice
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.periodicity (id, label)
SELECT btrim(id_periodicite), COALESCE(NULLIF(btrim(periodicite), ''), btrim(id_periodicite))
FROM legacy.periodicite
WHERE btrim(id_periodicite) IS NOT NULL AND btrim(id_periodicite) <> ''
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.language (id, label)
SELECT btrim(id_langue), COALESCE(NULLIF(btrim(langue), ''), btrim(id_langue))
FROM legacy.langue
WHERE btrim(id_langue) IS NOT NULL AND btrim(id_langue) <> ''
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.country (id, label)
SELECT btrim(id_pays), COALESCE(NULLIF(btrim(pays), ''), btrim(id_pays))
FROM legacy.pays
WHERE btrim(id_pays) IS NOT NULL AND btrim(id_pays) <> ''
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.city (id, label) OVERRIDING SYSTEM VALUE
SELECT id_ville, COALESCE(NULLIF(btrim(ville), ''), 'Ville ' || id_ville::text)
FROM legacy.ville
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.publisher (id, label) OVERRIDING SYSTEM VALUE
SELECT id_editeur, COALESCE(NULLIF(btrim(editeur), ''), 'Editeur ' || id_editeur::text)
FROM legacy.editeur
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.agent_function (id, label) OVERRIDING SYSTEM VALUE
SELECT id_fonction, COALESCE(NULLIF(btrim(fonction), ''), 'Fonction ' || id_fonction::text)
FROM legacy.fonction
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.keyword (id, label) OVERRIDING SYSTEM VALUE
SELECT id_mot_cle, COALESCE(NULLIF(btrim(mot_cle), ''), 'Mot-cle ' || id_mot_cle::text)
FROM legacy.mots_cles
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.theme (id, label)
SELECT btrim(id_theme), COALESCE(NULLIF(btrim(theme), ''), btrim(id_theme))
FROM legacy.theme
WHERE btrim(id_theme) IS NOT NULL AND btrim(id_theme) <> ''
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.dewey_class (code, label)
SELECT btrim(cdd), COALESCE(NULLIF(btrim(libelle), ''), btrim(cdd))
FROM legacy.table_cdd
WHERE btrim(cdd) IS NOT NULL AND btrim(cdd) <> ''
ON CONFLICT (code) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.diploma (id, label) OVERRIDING SYSTEM VALUE
SELECT id_diplome, COALESCE(NULLIF(btrim(diplome), ''), 'Diplome ' || id_diplome::text)
FROM legacy.diplome
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.discipline (id, label) OVERRIDING SYSTEM VALUE
SELECT id_discipline, COALESCE(NULLIF(btrim(discipline), ''), 'Discipline ' || id_discipline::text)
FROM legacy.discipline
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

INSERT INTO ils.institution (id, label) OVERRIDING SYSTEM VALUE
SELECT id_etablissement, COALESCE(NULLIF(btrim(etablissement), ''), 'Etablissement ' || id_etablissement::text)
FROM legacy.etablissement
ON CONFLICT (id) DO UPDATE SET label = EXCLUDED.label;

COMMIT;
