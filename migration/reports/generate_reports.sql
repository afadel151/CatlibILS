-- ============================================================================
-- migration/reports/generate_reports.sql
-- Builds librarian-actionable bad-row views (one per anomaly kind) in schema
-- `legacy` so librarians can review and choose: DELETE, REPAIR, or ARCHIVE_LEGACY.
--
-- Views created:
--   1. legacy.report_orphans
--   2. legacy.report_duplicate_keys
--   3. legacy.report_truncated_and_overflow_values
--   4. legacy.report_unparseable_dates_and_prices
--   5. legacy.report_malformed_isbns
--   6. legacy.report_account_collisions
--   7. legacy.report_summary (overview across all 6 reports)
-- ============================================================================

BEGIN;

-- 1. ORPHANS REPORT (every missing parent across circulation, people, catalog, acquisition, audit)
CREATE OR REPLACE VIEW legacy.report_orphans AS
SELECT 'ORPHAN_PRET_ADHERENT'::text AS issue_code,
       'pret'::text AS source_table,
       (id_adherent || '|' || id_exemplaire || '|' || to_char(date_pret, 'YYYY-MM-DD HH24:MI:SS')) AS source_key,
       format('Open loan copy=%s references missing adherent=%s', id_exemplaire, id_adherent) AS description,
       'ARCHIVE_LEGACY'::text AS recommended_action,
       'Investigate physical shelf / desk log; create patron or check in copy'::text AS librarian_guidance
FROM legacy.pret c
WHERE NOT EXISTS (SELECT 1 FROM legacy.adherent p WHERE upper(btrim(p.id_adherent)) = upper(btrim(c.id_adherent)))
UNION ALL
SELECT 'ORPHAN_PRET_EXEMPLAIRE', 'pret',
       (id_adherent || '|' || id_exemplaire || '|' || to_char(date_pret, 'YYYY-MM-DD HH24:MI:SS')),
       format('Open loan adherent=%s references missing copy=%s', id_adherent, id_exemplaire),
       'ARCHIVE_LEGACY',
       'Verify barcode on physical book; add copy record or clear phantom loan'
FROM legacy.pret c
WHERE NOT EXISTS (
  SELECT 1 FROM legacy.exemplaire e
  JOIN legacy.notice n ON btrim(n.cote) = btrim(e.cote)
  WHERE btrim(e.id_exemplaire) = btrim(c.id_exemplaire)
    AND btrim(e.cote) NOT IN (SELECT btrim(cote) FROM legacy.notice WHERE cote IS NOT NULL GROUP BY btrim(cote) HAVING COUNT(*) > 1)
)
UNION ALL
SELECT 'ORPHAN_HIST_PRET', 'historique_pret',
       (id_adherent || '|' || id_exemplaire || '|' || to_char(date_pret, 'YYYY-MM-DD HH24:MI:SS')),
       format('Closed loan references missing adherent (%s) or unmigrated copy (%s)', id_adherent, id_exemplaire),
       'ARCHIVE_LEGACY',
       'Keep in legacy schema for historical audit; do not invent dummy catalog copies'
FROM legacy.historique_pret c
WHERE NOT EXISTS (SELECT 1 FROM legacy.adherent p WHERE upper(btrim(p.id_adherent)) = upper(btrim(c.id_adherent)))
   OR NOT EXISTS (
     SELECT 1 FROM legacy.exemplaire e
     JOIN legacy.notice n ON btrim(n.cote) = btrim(e.cote)
     WHERE btrim(e.id_exemplaire) = btrim(c.id_exemplaire)
       AND btrim(e.cote) NOT IN (SELECT btrim(cote) FROM legacy.notice WHERE cote IS NOT NULL GROUP BY btrim(cote) HAVING COUNT(*) > 1)
   )
UNION ALL
SELECT 'ORPHAN_PENALITE_ADHERENT', 'penalite_adherent',
       (id_adherent || '|' || to_char(date_penalite, 'YYYY-MM-DD HH24:MI:SS')),
       format('Active penalty (%s days) references missing adherent=%s', nombre_jours_penalite, id_adherent),
       'DELETE',
       'Card no longer exists in ADHERENT; archive and drop active penalty'
FROM legacy.penalite_adherent c
WHERE NOT EXISTS (SELECT 1 FROM legacy.adherent p WHERE upper(btrim(p.id_adherent)) = upper(btrim(c.id_adherent)))
UNION ALL
SELECT 'ORPHAN_PENALITE_RULE_CAT', 'penalite',
       (id_categorie || '|' || jours_retard::text),
       format('Penalty multiplier row references missing category=%s', id_categorie),
       'DELETE',
       'Obsolete category code not present in CATEGORIE'
FROM legacy.penalite c
WHERE NOT EXISTS (SELECT 1 FROM legacy.categorie p WHERE btrim(p.id_categorie) = btrim(c.id_categorie))
UNION ALL
SELECT 'ORPHAN_ADHERENT_LOOKUP', 'adherent',
       upper(btrim(id_adherent)),
       format('Adherent %s %s has invalid/missing category=%s, position=%s, or state=%s',
              nom, prenom, COALESCE(id_categorie, 'NULL'), COALESCE(id_position::text, 'NULL'), COALESCE(etat_adherent::text, 'NULL')),
       'REPAIR',
       'Mapped to safe fallback state (blocked) and NULL category/position until staff repair at desk'
FROM legacy.adherent c
WHERE c.id_categorie IS NULL
   OR NOT EXISTS (SELECT 1 FROM legacy.categorie p WHERE btrim(p.id_categorie) = btrim(c.id_categorie))
   OR (c.id_position IS NOT NULL AND NOT EXISTS (SELECT 1 FROM legacy.position p WHERE p.id_position = c.id_position))
   OR c.etat_adherent IS NULL
   OR NOT EXISTS (SELECT 1 FROM legacy.etat_adherent p WHERE p.id_etat = c.etat_adherent)
UNION ALL
SELECT 'ORPHAN_EXEMPLAIRE_COTE', 'exemplaire',
       btrim(id_exemplaire),
       format('Copy %s has NULL or unknown/ambiguous COTE=%s', id_exemplaire, COALESCE(cote, 'NULL')),
       'ARCHIVE_LEGACY',
       'Link copy to a valid notice COTE or withdraw physical item'
FROM legacy.exemplaire c
WHERE c.cote IS NULL
   OR NOT EXISTS (SELECT 1 FROM legacy.notice n WHERE btrim(n.cote) = btrim(c.cote))
UNION ALL
SELECT 'ORPHAN_RESERVATION_COTE', 'reservation',
       (id_adherent || '|' || cote || '|' || to_char(heure_reservation, 'YYYY-MM-DD HH24:MI:SS')),
       format('Reservation by %s references unknown COTE=%s', id_adherent, cote),
       'DELETE',
       'Target notice does not exist; cancel orphan reservation'
FROM legacy.reservation c
WHERE NOT EXISTS (SELECT 1 FROM legacy.notice n WHERE btrim(n.cote) = btrim(c.cote))
   OR NOT EXISTS (SELECT 1 FROM legacy.adherent a WHERE upper(btrim(a.id_adherent)) = upper(btrim(c.id_adherent)))
UNION ALL
SELECT 'ORPHAN_NOTICE_LOOKUPS', 'notice',
       id_notice::text,
       format('Notice %s (%s) references missing CDD=%s or missing ID_SOURCE_ARTICLE=%s',
              id_notice, left(titre_propre, 40), COALESCE(cdd, 'OK'), COALESCE(id_source_article::text, 'OK')),
       'REPAIR',
       'Notice migrated with orphan CDD/serial_source_id nulled out; repair classification in catalog UI'
FROM legacy.notice n
WHERE (n.cdd IS NOT NULL AND NOT EXISTS (SELECT 1 FROM legacy.table_cdd d WHERE btrim(d.cdd) = btrim(n.cdd)))
   OR (n.id_source_article IS NOT NULL AND NOT EXISTS (SELECT 1 FROM legacy.source_article s WHERE s.id_source_article = n.id_source_article))
UNION ALL
SELECT 'ORPHAN_CATALOG_CHILD_LINK', src_tbl, src_key, descr, 'DELETE', 'Orphan child link left behind by disabled ON DELETE CASCADE FK'
FROM (
  SELECT 'auteur'::text AS src_tbl, (id_notice || '|' || id_mention_res) AS src_key,
         format('AUTEUR link to deleted notice %s', id_notice) AS descr
  FROM legacy.auteur c WHERE NOT EXISTS (SELECT 1 FROM legacy.notice n WHERE n.id_notice = c.id_notice)
  UNION ALL
  SELECT 'notice_mention_edition', id_notice::text, format('NOTICE_MENTION_EDITION for deleted notice %s', id_notice)
  FROM legacy.notice_mention_edition c WHERE NOT EXISTS (SELECT 1 FROM legacy.notice n WHERE n.id_notice = c.id_notice)
  UNION ALL
  SELECT 'notice_dip_dis_etab', id_notice::text, format('Thesis metadata for deleted notice %s', id_notice)
  FROM legacy.notice_dip_dis_etab c WHERE NOT EXISTS (SELECT 1 FROM legacy.notice n WHERE n.id_notice = c.id_notice)
  UNION ALL
  SELECT 'notice_langue', (id_notice || '|' || id_langue), format('Language %s for deleted notice %s', id_langue, id_notice)
  FROM legacy.notice_langue c WHERE NOT EXISTS (SELECT 1 FROM legacy.notice n WHERE n.id_notice = c.id_notice)
  UNION ALL
  SELECT 'notice_theme', (id_notice || '|' || id_theme), format('Theme link (%s, %s) missing notice or theme', id_notice, id_theme)
  FROM legacy.notice_theme c
  WHERE NOT EXISTS (SELECT 1 FROM legacy.notice n WHERE n.id_notice = c.id_notice)
     OR NOT EXISTS (SELECT 1 FROM legacy.theme t WHERE btrim(t.id_theme) = btrim(c.id_theme))
  UNION ALL
  SELECT 'newacquis', id_notice::text, format('NEWACQUIS entry for deleted notice %s', id_notice)
  FROM legacy.newacquis c WHERE NOT EXISTS (SELECT 1 FROM legacy.notice n WHERE n.id_notice = c.id_notice)
) q
UNION ALL
SELECT 'ORPHAN_AQUISITION_ORDER', 'aquisition',
       (num_commande || '|' || id_exemplaire),
       format('Order line for copy %s references missing NUM_COMMANDE=%s', id_exemplaire, num_commande),
       'ARCHIVE_LEGACY',
       'Verify paper invoice before creating missing purchase order'
FROM legacy.aquisition a
WHERE NOT EXISTS (SELECT 1 FROM legacy.commande c WHERE btrim(c.num_commande) = btrim(a.num_commande))
UNION ALL
SELECT 'ORPHAN_HIST_AUTH_ADMIN', 'historique_auth',
       (id_admin || '|' || to_char(date_operation, 'YYYY-MM-DD HH24:MI:SS') || '|' || id_adherent),
       format('Audit event references deleted admin=%s (migrated with actor_person_id=NULL, raw actor in JSON)', id_admin),
       'REPAIR',
       'Audit row preserved with raw legacy admin code in after JSON payload'
FROM legacy.historique_auth h
WHERE NOT EXISTS (SELECT 1 FROM legacy.admin a WHERE lower(btrim(a.id_admin)) = lower(btrim(h.id_admin)))
  AND NOT EXISTS (SELECT 1 FROM legacy.utilisateur u WHERE lower(btrim(u.compte)) = lower(btrim(h.id_admin)));


-- 2. DUPLICATE KEYS & CARDINALITY VIOLATIONS REPORT
CREATE OR REPLACE VIEW legacy.report_duplicate_keys AS
SELECT 'DUP_NOTICE_COTE'::text AS issue_code,
       'notice'::text AS source_table,
       btrim(cote) AS source_key,
       format('COTE %s is shared by %s notices (IDs: %s)',
              btrim(cote), COUNT(*), string_agg(id_notice::text, ', ' ORDER BY id_notice)) AS description,
       'ARCHIVE_LEGACY'::text AS recommended_action,
       'Lowest ID_NOTICE keeps COTE; duplicate notices get COTE=NULL (and copies on ambiguous COTE are quarantined until re-labeled)'::text AS librarian_guidance
FROM legacy.notice
WHERE cote IS NOT NULL AND btrim(cote) <> ''
GROUP BY btrim(cote)
HAVING COUNT(*) > 1
UNION ALL
SELECT 'DUP_OPEN_LOAN_SAME_COPY', 'pret',
       btrim(id_exemplaire),
       format('Copy %s has %s simultaneous open loans in PRET (adherents: %s)',
              btrim(id_exemplaire), COUNT(*), string_agg(id_adherent || '@' || to_char(date_pret, 'YYYY-MM-DD'), ', ' ORDER BY date_pret)),
       'REPAIR',
       'Most recent open loan kept active; older conflicting PRET row quarantined in legacy.quarantine_archive for desk check'
FROM legacy.pret
GROUP BY btrim(id_exemplaire)
HAVING COUNT(*) > 1
UNION ALL
SELECT 'DUP_HIST_PRET_EXACT', 'historique_pret',
       (upper(btrim(id_adherent)) || '|' || btrim(id_exemplaire) || '|' || to_char(date_pret, 'YYYY-MM-DD HH24:MI:SS')),
       format('Exact duplicate closed-loan row (%s copies of same loan)', COUNT(*)),
       'DELETE',
       'Deduplicated to 1 loan row during migration'
FROM legacy.historique_pret
GROUP BY upper(btrim(id_adherent)), btrim(id_exemplaire), date_pret, date_retour
HAVING COUNT(*) > 1
UNION ALL
SELECT 'DUP_NEWACQUIS_NOTICE', 'newacquis',
       id_notice::text,
       format('Notice %s appears %s times in PK-less NEWACQUIS', id_notice, COUNT(*)),
       'DELETE',
       'Deduplicated to 1 list item in new_acquisitions'
FROM legacy.newacquis
GROUP BY id_notice
HAVING COUNT(*) > 1
UNION ALL
SELECT 'DUP_COPIE_HIST_PENALITE', 'copie_histo_penalite_adherent',
       (upper(btrim(c.id_adherent)) || '|' || to_char(c.date_penalite, 'YYYY-MM-DD')),
       'Duplicate historical penalty already present in HISTORIQUE_PENALITE_ADHERENT',
       'DELETE',
       'Deduplicated across HISTORIQUE_PENALITE_ADHERENT and COPIE_HISTO_PENALITE_ADHERENT'
FROM legacy.copie_histo_penalite_adherent c
JOIN legacy.historique_penalite_adherent h
  ON upper(btrim(h.id_adherent)) = upper(btrim(c.id_adherent))
 AND h.date_penalite::date = c.date_penalite::date
 AND COALESCE(h.nombre_jours_penalite, 0) = COALESCE(c.nombre_jours_penalite, 0);


-- 3. TRUNCATED & CROSS-TABLE WIDTH OVERFLOW VALUES REPORT
CREATE OR REPLACE VIEW legacy.report_truncated_and_overflow_values AS
SELECT 'OVERFLOW_ADHERENT_CATEGORIE'::text AS issue_code,
       'adherent'::text AS source_table,
       upper(btrim(id_adherent)) AS source_key,
       format('ID_CATEGORIE (%s bytes: "%s") exceeds CATEGORIE.ID_CATEGORIE VARCHAR2(10)',
              octet_length(id_categorie), id_categorie) AS description,
       'REPAIR'::text AS recommended_action
FROM legacy.adherent
WHERE octet_length(id_categorie) > 10
UNION ALL
SELECT 'OVERFLOW_NOTICE_COTE_15B', 'notice',
       id_notice::text,
       format('NOTICE.COTE (%s bytes: "%s") exceeded legacy EXEMPLAIRE/RESERVATION 15-byte limit (preserved intact in PostgreSQL text)',
              octet_length(cote), cote),
       'REPAIR'
FROM legacy.notice
WHERE octet_length(cote) > 15
UNION ALL
SELECT 'TRUNCATED_NOTICE_RESUME_2048B', 'notice',
       id_notice::text,
       format('NOTICE.RESUME hits legacy 2048-byte ceiling (%s bytes) and was likely truncated on insert in Oracle',
              octet_length(resume)),
       'REPAIR'
FROM legacy.notice
WHERE octet_length(resume) >= 2040
UNION ALL
SELECT 'EDITION_STATEMENT_MERGED', 'notice',
       m.id_notice::text,
       format('Both MENTION_EDITION ("%s") and NOTICE_MENTION_EDITION ("%s") exist; keeping longer value',
              m.mention, nm.mention_edition),
       'REPAIR'
FROM legacy.mention_edition m
JOIN legacy.notice_mention_edition nm ON nm.id_notice = m.id_notice;


-- 4. UNPARSEABLE DATES, INVERTED DATE RANGES & UNPARSEABLE PRICES REPORT
CREATE OR REPLACE VIEW legacy.report_unparseable_dates_and_prices AS
SELECT 'UNPARSEABLE_FIRST_PUB_DATE'::text AS issue_code,
       'notice'::text AS source_table,
       id_notice::text AS source_key,
       date_1er_pub AS raw_value,
       'Raw string kept in first_pub_date_raw; first_pub_year set to NULL'::text AS resolution,
       'REPAIR'::text AS recommended_action
FROM legacy.notice
WHERE btrim(date_1er_pub) IS NOT NULL AND btrim(date_1er_pub) <> ''
  AND substring(date_1er_pub FROM '(1[5-9][0-9]{2}|20[0-9]{2})') IS NULL
UNION ALL
SELECT 'UNPARSEABLE_EDITION_DATE', 'notice_edition',
       (id_notice || '|' || id_editeur || '|' || id_ville),
       date_edition,
       'Raw string kept in pub_date_raw; pub_year set to NULL',
       'REPAIR'
FROM legacy.notice_edition
WHERE btrim(date_edition) IS NOT NULL AND btrim(date_edition) <> ''
  AND substring(date_edition FROM '(1[5-9][0-9]{2}|20[0-9]{2})') IS NULL
UNION ALL
SELECT 'UNPARSEABLE_THESIS_YEAR', 'notice_dip_dis_etab',
       id_notice::text,
       anne_soutenance,
       'Raw string kept in defense_year_raw; defense_year set to NULL',
       'REPAIR'
FROM legacy.notice_dip_dis_etab
WHERE btrim(anne_soutenance) IS NOT NULL AND btrim(anne_soutenance) <> ''
  AND btrim(anne_soutenance) !~ '^(19[0-9]{2}|20[0-9]{2})$'
UNION ALL
SELECT 'INVERTED_LOAN_DATES', 'historique_pret',
       (upper(btrim(id_adherent)) || '|' || btrim(id_exemplaire) || '|' || to_char(date_pret, 'YYYY-MM-DD HH24:MI:SS')),
       format('date_pret=%s > date_retour=%s', to_char(date_pret, 'YYYY-MM-DD'), to_char(date_retour, 'YYYY-MM-DD')),
       'Violates returned_at >= loaned_at; archived in legacy.quarantine_archive for librarian date correction',
       'ARCHIVE_LEGACY'
FROM legacy.historique_pret
WHERE date_retour IS NOT NULL AND date_retour < date_pret
UNION ALL
SELECT 'NON_MIDNIGHT_HOLIDAY', 'jours_feries',
       to_char(date_jour_ferie, 'YYYY-MM-DD HH24:MI:SS'),
       to_char(date_jour_ferie, 'YYYY-MM-DD HH24:MI:SS'),
       'Truncated to calendar date in ils.holiday',
       'REPAIR'
FROM legacy.jours_feries
WHERE date_jour_ferie <> date_trunc('day', date_jour_ferie)
UNION ALL
SELECT 'UNPARSEABLE_ORDER_TOTAL', 'commande',
       btrim(num_commande),
       montant_global,
       'Order migrated with total_amount = NULL; raw text logged in quarantine_archive',
       'REPAIR'
FROM legacy.commande
WHERE btrim(montant_global) IS NOT NULL AND btrim(montant_global) <> ''
  AND replace(btrim(montant_global), ',', '.') !~ '^[0-9]+(\.[0-9]{1,2})?$'
UNION ALL
SELECT 'UNPARSEABLE_UNIT_PRICE', 'aquisition',
       (btrim(num_commande) || '|' || btrim(id_exemplaire)),
       prix_unitaire,
       'Order line migrated with unit_price = NULL; raw text logged in quarantine_archive',
       'REPAIR'
FROM legacy.aquisition
WHERE btrim(prix_unitaire) IS NOT NULL AND btrim(prix_unitaire) <> ''
  AND replace(btrim(prix_unitaire), ',', '.') !~ '^[0-9]+(\.[0-9]{1,2})?$';


-- 5. MALFORMED ISBNS REPORT
CREATE OR REPLACE VIEW legacy.report_malformed_isbns AS
SELECT 'MALFORMED_ISBN'::text AS issue_code,
       'notice'::text AS source_table,
       id_notice::text AS source_key,
       isbn AS raw_isbn,
       'Kept in notice.isbn_raw; notice.isbn13 set to NULL until cataloger enters valid ISBN-13'::text AS resolution,
       'REPAIR'::text AS recommended_action
FROM legacy.notice
WHERE btrim(isbn) IS NOT NULL AND btrim(isbn) <> ''
  AND upper(regexp_replace(btrim(isbn), '[- ]', '', 'g')) !~ '^([0-9]{9}[0-9X]|97[89][0-9]{10})$';


-- 6. ACCOUNT COLLISIONS REPORT (ADMIN vs UTILISATEUR & case collisions)
CREATE OR REPLACE VIEW legacy.report_account_collisions AS
SELECT 'DUAL_ADMIN_UTILISATEUR_ACCOUNT'::text AS issue_code,
       'admin+utilisateur'::text AS source_table,
       lower(btrim(a.id_admin)) AS source_key,
       format('Account exists in both ADMIN ("%s") and UTILISATEUR ("%s", email=%s): merged into 1 person with ADMIN + CIRCULATION roles',
              a.id_admin, u.compte, COALESCE(u.email, 'NULL')) AS description,
       'REPAIR'::text AS recommended_action
FROM legacy.admin a
JOIN legacy.utilisateur u ON lower(btrim(a.id_admin)) = lower(btrim(u.compte))
UNION ALL
SELECT 'INTRA_UTILISATEUR_CASE_COLLISION', 'utilisateur',
       lower(btrim(compte)),
       format('Multiple UTILISATEUR rows collide on lower(compte)="%s": %s (earliest created account kept; duplicates quarantined)',
              lower(btrim(compte)),
              string_agg(compte || ' <' || COALESCE(email, 'no-email') || '>', ', ' ORDER BY datecrerationcompte, compte)),
       'ARCHIVE_LEGACY'
FROM legacy.utilisateur
GROUP BY lower(btrim(compte))
HAVING COUNT(*) > 1;


-- 7. CONSOLIDATED SUMMARY VIEW
CREATE OR REPLACE VIEW legacy.report_summary AS
SELECT '1_orphans' AS report_name, issue_code, recommended_action, COUNT(*) AS row_count
FROM legacy.report_orphans GROUP BY issue_code, recommended_action
UNION ALL
SELECT '2_duplicate_keys', issue_code, recommended_action, COUNT(*)
FROM legacy.report_duplicate_keys GROUP BY issue_code, recommended_action
UNION ALL
SELECT '3_truncated_and_overflow', issue_code, recommended_action, COUNT(*)
FROM legacy.report_truncated_and_overflow_values GROUP BY issue_code, recommended_action
UNION ALL
SELECT '4_unparseable_dates_prices', issue_code, recommended_action, COUNT(*)
FROM legacy.report_unparseable_dates_and_prices GROUP BY issue_code, recommended_action
UNION ALL
SELECT '5_malformed_isbns', issue_code, recommended_action, COUNT(*)
FROM legacy.report_malformed_isbns GROUP BY issue_code, recommended_action
UNION ALL
SELECT '6_account_collisions', issue_code, recommended_action, COUNT(*)
FROM legacy.report_account_collisions GROUP BY issue_code, recommended_action
ORDER BY report_name, issue_code;

COMMIT;
