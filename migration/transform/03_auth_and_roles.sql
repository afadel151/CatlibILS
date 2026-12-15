-- ============================================================================
-- migration/transform/03_auth_and_roles.sql
-- Domain 3: Roles, Permissions, and Delegated Staff Accounts (`ADMIN` + `UTILISATEUR`)
--
-- SECURITY & IDENTITY INVARIANTS:
--   - Zero passwords read, stored, or migrated.
--   - `compteUtilisateur` and `school_uid` are the same unified identifier:
--     staff logins from `ADMIN.ID_ADMIN` and `UTILISATEUR.COMPTE` populate
--     `ils.person.school_uid` (mandatory for all staff users).
--   - Adherents remain `school_uid IS NULL` (they can borrow and reserve books
--     at the library desk via `adherent_no`; when they want OPAC access, they
--     register at the school auth desk and return so library staff attach their
--     `school_uid` to their `ils.person` row).
--
-- RULES (Contract 4.4 & .agents/rules/ils-db-migration.md lines 36-38):
--   - Roles: ADMIN, CIRCULATION, ACQUISITION ("Adherent" is implicit, not a role).
--   - Admin implies no other role: an account present in BOTH `ADMIN` and
--     `UTILISATEUR` receives BOTH `ADMIN` and `CIRCULATION` explicitly.
--   - Case collisions inside `UTILISATEUR` keep the earliest created account
--     and quarantine colliding rows into `legacy.quarantine_archive`.
-- ============================================================================

BEGIN;

-- 1. Seed canonical roles (`app_role`), permissions (`permission`), and `role_permission`
INSERT INTO ils.app_role (code, label, description) VALUES
  ('ADMIN',       'Administrateur', 'Administration des utilisateurs, parametres, penalites et journal d''audit'),
  ('CIRCULATION', 'Circulation',    'Guichet de pret, retour, renouvellement, reservations et cartes'),
  ('ACQUISITION', 'Acquisition',    'Catalogage, exemplaires, fournisseurs, commandes et depot numerique')
ON CONFLICT (code) DO UPDATE
SET label       = EXCLUDED.label,
    description = EXCLUDED.description;

INSERT INTO ils.permission (code, description) VALUES
  ('admin.people.manage',    'Gerer les personnes, fusions et attributions de roles'),
  ('admin.settings.manage',  'Configurer les categories, jours feries et parametres'),
  ('admin.penalties.revoke', 'Revoquer une penalite avec motif audite'),
  ('admin.audit.read',       'Consulter le journal d''audit'),
  ('circulation.desk',       'Consulter un profil adherent par code carte et lier school_uid'),
  ('circulation.loans',      'Enregistrer prets, retours et renouvellements'),
  ('circulation.holds',      'Gerer la file d''attente des reservations'),
  ('acquisition.catalog',    'Creer et modifier notices et exemplaires'),
  ('acquisition.orders',     'Gerer fournisseurs et commandes'),
  ('acquisition.digital',    'Televerser et verifier les objets numeriques')
ON CONFLICT (code) DO UPDATE
SET description = EXCLUDED.description;

INSERT INTO ils.role_permission (role_id, permission_id)
SELECT r.id, p.id
FROM ils.app_role r
JOIN ils.permission p ON (
  (r.code = 'ADMIN'       AND p.code LIKE 'admin.%') OR
  (r.code = 'CIRCULATION' AND p.code LIKE 'circulation.%') OR
  (r.code = 'ACQUISITION' AND p.code LIKE 'acquisition.%')
)
ON CONFLICT (role_id, permission_id) DO NOTHING;

-- 2. Quarantine intra-table case collisions in UTILISATEUR & log dual ADMIN+UTILISATEUR merges
WITH ranked_users AS (
  SELECT
    u.*,
    lower(btrim(u.compte)) AS norm_compte,
    ROW_NUMBER() OVER (
      PARTITION BY lower(btrim(u.compte))
      ORDER BY u.datecrerationcompte NULLS LAST, u.compte
    ) AS rn
  FROM legacy.utilisateur u
  WHERE u.compte IS NOT NULL AND btrim(u.compte) <> ''
)
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'INTRA_UTILISATEUR_CASE_COLLISION',
  'utilisateur',
  ru.compte,
  to_jsonb(ru) - 'norm_compte' - 'rn',
  'ARCHIVE_LEGACY',
  'ARCHIVE_LEGACY',
  format('Case-collides on lower(compte)="%s" with an earlier UTILISATEUR account', ru.norm_compte)
FROM ranked_users ru
WHERE ru.rn > 1
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload,
    applied_action = EXCLUDED.applied_action,
    reason = EXCLUDED.reason;

INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'DUAL_ADMIN_UTILISATEUR_ACCOUNT',
  'admin+utilisateur',
  lower(btrim(a.id_admin)),
  jsonb_build_object('admin_id', a.id_admin, 'utilisateur_compte', u.compte, 'email', u.email),
  'REPAIR',
  'REPAIR',
  'Same login present in ADMIN and UTILISATEUR; merged into 1 person with both ADMIN and CIRCULATION roles'
FROM legacy.admin a
JOIN legacy.utilisateur u ON lower(btrim(a.id_admin)) = lower(btrim(u.compte))
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload,
    applied_action = EXCLUDED.applied_action,
    reason = EXCLUDED.reason;

-- 3. Upsert canonical staff persons & assign explicit roles in `ils.person_role`
DO $$
DECLARE
  rec record;
  v_person_id bigint;
  v_admin_role_id bigint;
  v_circ_role_id  bigint;
BEGIN
  SELECT id INTO v_admin_role_id FROM ils.app_role WHERE code = 'ADMIN';
  SELECT id INTO v_circ_role_id  FROM ils.app_role WHERE code = 'CIRCULATION';

  FOR rec IN (
    WITH dedup_admin AS (
      SELECT DISTINCT ON (lower(btrim(id_admin)))
        lower(btrim(id_admin)) AS norm_compte,
        btrim(id_admin) AS raw_admin_id
      FROM legacy.admin
      WHERE id_admin IS NOT NULL AND btrim(id_admin) <> ''
      ORDER BY lower(btrim(id_admin)), id_admin
    ),
    dedup_user AS (
      SELECT DISTINCT ON (lower(btrim(compte)))
        lower(btrim(compte)) AS norm_compte,
        btrim(compte) AS raw_user_compte,
        NULLIF(btrim(nom), '') AS last_name,
        COALESCE(btrim(column1), '') AS first_name,
        NULLIF(btrim(email), '') AS email,
        (datecrerationcompte AT TIME ZONE 'Africa/Algiers') AS created_at
      FROM legacy.utilisateur
      WHERE compte IS NOT NULL AND btrim(compte) <> ''
      ORDER BY lower(btrim(compte)), datecrerationcompte NULLS LAST, compte
    )
    SELECT
      COALESCE(a.norm_compte, u.norm_compte) AS school_uid,
      COALESCE(u.last_name, upper(a.raw_admin_id)) AS last_name,
      COALESCE(u.first_name, '') AS first_name,
      u.email AS email,
      COALESCE(u.created_at, now()) AS created_at,
      (a.norm_compte IS NOT NULL) AS is_admin,
      (u.norm_compte IS NOT NULL) AS is_circulation
    FROM dedup_admin a
    FULL OUTER JOIN dedup_user u ON u.norm_compte = a.norm_compte
    ORDER BY 1
  ) LOOP
    SELECT id INTO v_person_id
    FROM ils.person
    WHERE lower(school_uid) = rec.school_uid;

    IF v_person_id IS NULL THEN
      INSERT INTO ils.person (
        kind, school_uid, last_name, first_name, email, state_id, created_at
      ) VALUES (
        'person', rec.school_uid, rec.last_name, rec.first_name, rec.email, 1, rec.created_at
      )
      RETURNING id INTO v_person_id;
    ELSE
      UPDATE ils.person
      SET school_uid = rec.school_uid,
          last_name  = rec.last_name,
          first_name = rec.first_name,
          email      = rec.email,
          updated_at = now()
      WHERE id = v_person_id;
    END IF;

    INSERT INTO legacy.id_map (domain, source_key, target_id)
    VALUES ('staff_person', rec.school_uid, v_person_id)
    ON CONFLICT (domain, source_key) DO UPDATE SET target_id = EXCLUDED.target_id;

    IF rec.is_admin THEN
      INSERT INTO ils.person_role (person_id, role_id, granted_at)
      VALUES (v_person_id, v_admin_role_id, rec.created_at)
      ON CONFLICT (person_id, role_id) DO NOTHING;
    END IF;

    IF rec.is_circulation THEN
      INSERT INTO ils.person_role (person_id, role_id, granted_at)
      VALUES (v_person_id, v_circ_role_id, rec.created_at)
      ON CONFLICT (person_id, role_id) DO NOTHING;
    END IF;
  END LOOP;
END
$$;

COMMIT;
