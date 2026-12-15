-- ============================================================================
-- migration/seed/synthetic_dirty_oracle.sql
-- Populates `legacy.*` staging tables with realistic multilingual (French,
-- Arabic, English) library records PLUS every dirty production edge case:
--   1. Orphans on missing & disabled FKs (circulation, catalog, people, orders)
--   2. Reused card codes (with and without HISTORIQUE_AUTH boundary dates)
--   3. Case-colliding accounts within UTILISATEUR and across ADMIN/UTILISATEUR
--   4. Width overflows (ID_CATEGORIE > 10, NOTICE.COTE > 15) & 2048B RESUME
--   5. Duplicate keys (duplicate NOTICE.COTE, double open loan on 1 copy,
--      exact duplicates in HISTORIQUE_PRET, NEWACQUIS, COPIE_HISTO_PENALITE)
--   6. Unparseable dates, DATE_RETOUR < DATE_PRET, non-midnight JOURS_FERIES,
--      unparseable text prices, comma prices, ISBN-10, ISBN-13, malformed ISBN
-- ============================================================================

BEGIN;

-- Clean all legacy staging & bookkeeping tables so seeding is repeatable
DO $$
DECLARE
  r record;
BEGIN
  FOR r IN (SELECT tablename FROM pg_tables WHERE schemaname = 'legacy') LOOP
    EXECUTE format('TRUNCATE TABLE legacy.%I CASCADE', r.tablename);
  END LOOP;
END
$$;

-- 1. LOOKUPS & PARAMETERS
INSERT INTO legacy.categorie (id_categorie, libelle_categorie, nombre_document, duree_pret) VALUES
  ('ETU', 'Etudiant', 3, 15),
  ('ENS', 'Enseignant', 5, 30),
  ('ATS', 'Personnel ATS', 2, 15);

INSERT INTO legacy.penalite (id_categorie, jours_retard, nombre_jours_retard) VALUES
  ('ETU', 1, 7),
  ('ENS', 1, 3),
  ('ATS', 1, 7),
  ('GHOST_CAT', 1, 7); -- DIRTY: orphan PENALITE -> missing CATEGORIE

INSERT INTO legacy.etat_adherent (id_etat, desc_etat) VALUES
  (1, 'Actif'),
  (2, 'Suspendu'),
  (3, 'Quitte');

INSERT INTO legacy.position (id_position, libelle_position) VALUES
  (1, 'Inscrit 1ere Annee'),
  (2, 'Cycle Ingenieur'),
  (3, 'Permanent');

INSERT INTO legacy.etat_exemplaire (id_etat, libelle_etat) VALUES
  (1, 'Disponible'),
  (2, 'Emprunte'),      -- dropped state in PG (computed from loan)
  (3, 'Perdu'),
  (4, 'Endommage'),
  (5, 'Pilon');

-- DIRTY: includes non-midnight timestamp + exact same calendar day duplicate if truncated
INSERT INTO legacy.jours_feries (date_jour_ferie) VALUES
  ('2026-01-01 00:00:00'),
  ('2026-05-01 00:00:00'),
  ('2026-07-05 00:00:00'),
  ('2026-11-01 14:30:00'); -- DIRTY: non-midnight DATE in Oracle

INSERT INTO legacy.parametres_catlib_pret (duree_reservation) VALUES (48);

INSERT INTO legacy.operation (id_operation, operation) VALUES
  (1, 'CREATION_ADHERENT'),
  (2, 'MODIFICATION_ADHERENT'),
  (3, 'SUPPRESSION_PENALITE');

INSERT INTO legacy.type_notice (id_type, type_notice) VALUES
  (1, 'Monographie'),
  (2, 'These / Memoire'),
  (3, 'Article de periodique');

INSERT INTO legacy.periodicite (id_periodicite, periodicite) VALUES
  ('M', 'Mensuel'),
  ('T', 'Trimestriel');

INSERT INTO legacy.langue (id_langue, langue) VALUES
  ('fre', 'Francais'),
  ('ara', 'Arabe'),
  ('eng', 'Anglais');

INSERT INTO legacy.pays (id_pays, pays) VALUES
  ('DZ', 'Algerie'),
  ('FR', 'France'),
  ('US', 'Etats-Unis');

INSERT INTO legacy.ville (id_ville, ville) VALUES
  (1, 'Alger'),
  (2, 'Paris'),
  (3, 'Cambridge');

INSERT INTO legacy.editeur (id_editeur, editeur) VALUES
  (1, 'OPU'),
  (2, 'Eyrolles'),
  (3, 'MIT Press');

INSERT INTO legacy.fonction (id_fonction, fonction) VALUES
  (1, 'Directeur de these'),
  (2, 'Traducteur');

INSERT INTO legacy.mots_cles (id_mot_cle, mot_cle, is_indexed) VALUES
  (1, 'Bases de donnees', 1),
  (2, 'Intelligence artificielle', 1),
  (3, 'Algorithmique', 1);

INSERT INTO legacy.theme (id_theme, theme) VALUES
  ('INF', 'Informatique'),
  ('MAT', 'Mathematiques');

INSERT INTO legacy.table_cdd (cdd, libelle) VALUES
  ('005.74', 'Bases de donnees et fichiers'),
  ('006.3', 'Intelligence artificielle'),
  ('510', 'Mathematiques');

INSERT INTO legacy.diplome (id_diplome, diplome) VALUES (1, 'Master Informatique');
INSERT INTO legacy.discipline (id_discipline, discipline) VALUES (1, 'Systemes d''information');
INSERT INTO legacy.etablissement (id_etablissement, etablissement) VALUES (1, 'Ecole Superieure d''Informatique');

-- 2. PEOPLE & STAFF ACCOUNTS (NO PASSWORDS)
INSERT INTO legacy.adherent (id_adherent, nom, prenom, id_position, id_categorie, etat_adherent) VALUES
  ('E-122',  'BENALI',   'Yasmine', 2,   'ETU', 1), -- Reused card WITH boundary date 2025-09-15 in HISTORIQUE_AUTH
  ('e-205 ', 'AMRANI',   'Karim',   1,   'ETU', 1), -- Lowercase + trailing space; reused card WITHOUT boundary date
  ('P-010',  'HADJADJ',  'Nabil',   3,   'ENS', 1), -- Clean professor
  ('E-310',  'KHELIFI',  'amina',   2,   'ETU', 2), -- Suspended student
  -- DIRTY: ID_CATEGORIE > 10 chars & missing from CATEGORIE, ID_POSITION=999 missing from POSITION, ETAT_ADHERENT=99 outside NUMBER(1,0)
  ('E-991',  'ZERROUKI', 'Sami',    999, 'FANTOME_CATEGORIE_TRES_LONGUE_DEPASSE_10', 99),
  -- DIRTY: NULL critical fields (id_categorie, etat_adherent)
  ('E-992',  'BOUZID',   'Meriem',  NULL, NULL, NULL);

INSERT INTO legacy.admin (id_admin) VALUES
  ('mataoui'),
  ('rootadm');

INSERT INTO legacy.utilisateur (compte, nom, column1, email, datecrerationcompte) VALUES
  -- Overlap with ADMIN ('mataoui' vs 'MATAOUI'): same staff person holds ADMIN + CIRCULATION
  ('MATAOUI',             'MATAOUI',  'Fadel',   'f.mataoui@school.dz',   '2021-09-01 08:30:00'),
  -- Intra-table case collision ('biblio1' vs 'Biblio1')
  ('biblio1',             'SAIDI',    'Leila',   'l.saidi@school.dz',     '2022-10-01 09:00:00'),
  ('Biblio1',             'SAIDI_DUP','Leila',   'dup.saidi@school.dz',   '2023-01-15 11:00:00'),
  -- >10 chars COMPTE (19 chars, valid in UTILISATEUR VARCHAR2(20))
  ('circulation_desk_01', 'MEZIANE',  'Rachid',  'r.meziane@school.dz',   '2024-02-01 08:00:00');

INSERT INTO legacy.historique_auth (id_admin, date_operation, id_adherent, id_type_operation) VALUES
  ('mataoui',  '2025-09-15 10:00:00', 'E-122', 1), -- Boundary date for current holder of E-122!
  ('mataoui',  '2025-10-01 14:20:00', 'P-010', 2),
  ('oldadmin', '2023-04-12 09:15:00', 'E-122', 2); -- DIRTY: orphan ID_ADMIN not in ADMIN

-- 3. CATALOG (NOTICES, COPIES, AGENTS, THESES, ARTICLES, TERMS)
INSERT INTO legacy.source_article (id_source_article, titre_source_article, date_pub_article, intervale_page, numero_revue, issn_revue) VALUES
  (10, 'Revue Algerienne d''Informatique', 'Avril 2024', 'pp. 12-28', 'Vol. 14 No. 2', '1111-2222');

INSERT INTO legacy.notice (
  id_notice, id_source_article, id_type, id_periodicite, titre_propre, sous_titre,
  n_partie, collation_imp_materielle, collation_autres_car_mat, collation_format,
  nbr_exemple, cote, localisation, cdd, resume, isbn, date_1er_pub, titre_cle,
  numero_vol, issn_notice, note_generale, is_indexed, accessibilite, exemplaire_existe,
  type_donnees_resource_elec
) VALUES
  -- 101: Clean French book, valid ISBN-13 with hyphens, has both MENTION_EDITION and NOTICE_MENTION_EDITION
  (101, NULL, 1, NULL, ' Conception de bases de donnees ', 'De Merise a PostgreSQL',
   NULL, '412 p.', 'ill.', '24 cm',
   2, 'INF-001', 'Salle A', '005.74', 'Manuel complet sur la modelisation relationnelle et PostgreSQL.',
   '978-2-212-13543-5', '2021', NULL, NULL, NULL, NULL, 1, '1', 1, NULL),

  -- 102: Clean English book, valid ISBN-10 (converts to 9780262033848)
  (102, NULL, 1, NULL, 'Introduction to Algorithms', 'Third Edition',
   NULL, '1292 p.', 'diagrs.', '26 cm',
   2, 'INF-002', 'Salle A', '006.3', 'Comprehensive textbook covering modern algorithms.',
   '0-262-03384-4', 'c2009', NULL, NULL, NULL, NULL, 1, '1', 1, NULL),

  -- 103: Arabic book, COTE > 15 chars ('LONG-COTE-123456789' = 19 chars), RESUME padded to exact 2048 bytes, unparseable DATE_1ER_PUB, malformed ISBN
  (103, NULL, 1, NULL, 'مقدمة في الذكاء الاصطناعي وتعلم الآلة', 'مقاربة تطبيقية',
   NULL, '350 ص', NULL, '24 cm',
   0, 'LONG-COTE-123456789', 'Salle B', '006.3',
   repeat('كتاب مرجعي في الذكاء الاصطناعي ', 35) || repeat('A', 2048 - octet_length(repeat('كتاب مرجعي في الذكاء الاصطناعي ', 35))),
   '978-INVALID / 12345', 's.d. (circa ?)', NULL, NULL, NULL, NULL, 1, '1', 0, NULL),

  -- 104: Thesis + DIRTY disabled FKs: orphan CDD ('999.999') and orphan ID_SOURCE_ARTICLE (888)
  (104, 888, 2, NULL, 'Migration securisee des systemes documentaires vers PostgreSQL', NULL,
   NULL, '145 p.', NULL, '30 cm',
   1, 'TH-2025-01', 'Fonds Theses', '999.999', 'Memoire de Master sur la qualite des donnees.',
   NULL, '2025', NULL, NULL, NULL, NULL, 0, '1', 1, 'PDF'),

  -- 105 & 106: DIRTY duplicate NOTICE.COTE ('DUP-100')
  (105, 10, 3, 'T', 'Optimisation des requetes SQL', NULL,
   NULL, '17 p.', NULL, NULL, 1, 'DUP-100', 'Periodiques', '005.74', NULL, NULL, '2024', NULL, '14', '1111-2222', NULL, 1, '1', 1, NULL),
  (106, NULL, 1, NULL, 'Notice doublon de cote DUP-100', NULL,
   NULL, '90 p.', NULL, NULL, 0, 'DUP-100', 'Reserve', '510', NULL, NULL, '2020', NULL, NULL, NULL, NULL, 0, '1', 0, NULL);

-- Both edition statement tables populated for 101 (longer one must win)
INSERT INTO legacy.mention_edition (id_notice, mention) VALUES
  (101, '2e ed.'),
  (102, '3rd ed.');

INSERT INTO legacy.notice_mention_edition (id_notice, mention_edition) VALUES
  (101, '2e edition revue et augmentee'),
  (9999, 'Edition orpheline'); -- DIRTY: orphan ID_NOTICE=9999

INSERT INTO legacy.notice_edition (id_ville, id_editeur, id_notice, date_edition) VALUES
  (2, 2, 101, '2021'),
  (3, 3, 102, '20/99/??'); -- DIRTY: unparseable DATE_EDITION

INSERT INTO legacy.notice_dip_dis_etab (id_diplome, id_etablissement, id_discipline, id_notice, note_texte, anne_soutenance) VALUES
  (1, 1, 1, 104, 'Mention Tres Bien', '202X'), -- DIRTY: unparseable ANNE_SOUTENANCE
  (1, 1, 1, 9999, 'These orpheline', '2020');  -- DIRTY: disabled FK orphan ID_NOTICE=9999

INSERT INTO legacy.mention_responsabilite (id_mention_res, nom, autre_partie, collectivite) VALUES
  (1, 'Gardarin', 'Georges', 0),
  (2, 'Cormen', 'Thomas H.', 0),
  (3, 'Leiserson', 'Charles E.', 0),
  (4, 'بوزيد', 'أحمد', 0),
  (5, 'Laboratoire LSI', NULL, 1);

INSERT INTO legacy.auteur (id_notice, id_mention_res) VALUES
  (101, 1),
  (102, 2),
  (103, 4),
  (104, 5),
  (9999, 1); -- DIRTY: disabled FK orphan ID_NOTICE=9999

INSERT INTO legacy.co_auteur (id_notice, id_mention_res) VALUES
  (102, 3);

INSERT INTO legacy.auteur_secondaire (id_notice, id_mention_res, id_fonction) VALUES
  (104, 1, 1);

INSERT INTO legacy.collection (id_collection, titre_collection, sous_titre_collection, issn_collection) VALUES
  (1, 'Collection Informatique', 'Serie Bases de Donnees', '1234-5678');

INSERT INTO legacy.mention_res_collection (id_collection, id_mention_res) VALUES (1, 1);
INSERT INTO legacy.notice_collection (id_notice, id_collection, numero_dans_collection) VALUES (101, 1, 'Vol. 12');

INSERT INTO legacy.notice_langue (id_notice, id_langue) VALUES
  (101, 'fre'), (102, 'eng'), (103, 'ara'), (104, 'fre'),
  (9999, 'fre'); -- DIRTY: disabled FK orphan

INSERT INTO legacy.pays_publication (id_notice, id_pays) VALUES
  (101, 'FR'), (102, 'US'), (103, 'DZ'), (104, 'DZ');

INSERT INTO legacy.notice_mot_cle (id_notice, id_mot_cle) VALUES
  (101, 1), (102, 3), (103, 2);

INSERT INTO legacy.notice_theme (id_notice, id_theme) VALUES
  (101, 'INF'), (102, 'INF'), (103, 'INF'),
  (101, 'TH-MISSING'); -- DIRTY: orphan ID_THEME

INSERT INTO legacy.selection (id_selection, libelle_selection) VALUES
  (1, 'Essentiels Rentrée 2026');

INSERT INTO legacy.selection_notice (id_selection, id_notice) VALUES
  (1, 101), (1, 102);

-- DIRTY: duplicate ID_NOTICE=101 + orphan ID_NOTICE=9999 in PK-less NEWACQUIS
INSERT INTO legacy.newacquis (id_notice) VALUES
  (101), (101), (103), (9999);

-- Legacy full-text index tables (must stay archived in `legacy`, NOT migrated to `ils`)
INSERT INTO legacy.mots_vides (mot_vide) VALUES ('le'), ('la'), ('de');
INSERT INTO legacy.terme (id_terme, terme) VALUES (1, 'base'), (2, 'algorithme');
INSERT INTO legacy.notice_terme (id_terme, id_notice, poids_terme) VALUES (1, 101, 5), (2, 102, 8);
INSERT INTO legacy.terme_exact (id_terme_exact, terme_exact) VALUES (1, 'postgresql');
INSERT INTO legacy.notice_terme_exact (id_terme_exact, id_notice, poids_terme) VALUES (1, 101, 10);

-- COPIES (EXEMPLAIRE)
INSERT INTO legacy.exemplaire (id_exemplaire, id_etat, cote) VALUES
  ('INF-001/1',  2, 'INF-001'),    -- ID_ETAT=2 ('Emprunte') -> maps to physical 'in_library'
  ('INF-001/2',  1, 'INF-001'),
  ('INF-002/1',  2, 'INF-002'),
  ('INF-002/2',  3, 'INF-002'),    -- ID_ETAT=3 ('Perdu') -> 'lost'
  ('TH-2025-01/1', 1, 'TH-2025-01'),
  ('DUP-100/1',  1, 'DUP-100'),    -- References ambiguous duplicate COTE 'DUP-100'
  ('ORP-01/1',   1, 'ORP-01'),     -- DIRTY: orphan COTE not in NOTICE
  ('NULLCOTE/1', 1, NULL);         -- DIRTY: NULL COTE

-- 4. CIRCULATION (OPEN LOANS, CLOSED LOANS, PENALTIES, RESERVATIONS)
INSERT INTO legacy.pret (id_adherent, id_exemplaire, date_pret, etat_duree) VALUES
  -- Valid open loan for E-122 on INF-001/1
  ('E-122', 'INF-001/1', '2026-12-05 10:15:00', 'F'),
  -- DIRTY: Double open loan on the same copy INF-002/1! (P-010 later loan wins or earlier wins + second quarantined!)
  ('P-010', 'INF-002/1', '2026-12-01 09:00:00', 'R'),
  ('E-310', 'INF-002/1', '2026-12-03 11:30:00', 'F'),
  -- DIRTY: Orphan open loans (missing adherent E-404, missing copy INF-999/1)
  ('E-404', 'INF-001/2', '2026-12-02 14:00:00', 'F'),
  ('P-010', 'INF-999/1', '2026-12-02 15:00:00', 'F');

INSERT INTO legacy.historique_pret (id_adherent, id_exemplaire, date_pret, date_retour) VALUES
  -- Reused card E-122 BEFORE boundary date 2025-09-15 -> must go to E-122's legacy_placeholder!
  ('E-122', 'INF-001/2', '2023-03-10 09:00:00', '2023-03-20 16:00:00'),
  -- Reused card E-122 AFTER boundary date 2025-09-15 -> must go to current holder BENALI Yasmine!
  ('E-122', 'INF-001/2', '2025-10-05 10:00:00', '2025-10-18 11:00:00'),
  -- Reused card e-205 WITHOUT boundary date -> must go to E-205's legacy_placeholder!
  ('e-205 ', 'TH-2025-01/1', '2024-04-01 10:00:00', '2024-04-10 15:00:00'),
  -- DIRTY: Exact duplicate row in PK-less HISTORIQUE_PRET!
  ('e-205 ', 'TH-2025-01/1', '2024-04-01 10:00:00', '2024-04-10 15:00:00'),
  -- DIRTY: Corrupt DATE_RETOUR < DATE_PRET!
  ('P-010', 'INF-001/2', '2024-05-10 10:00:00', '2024-05-01 10:00:00'),
  -- DIRTY: Orphan copy DEL-001/1
  ('P-010', 'DEL-001/1', '2023-11-01 09:00:00', '2023-11-12 09:00:00');

INSERT INTO legacy.penalite_adherent (id_adherent, date_penalite, nombre_jours_penalite) VALUES
  ('E-310', '2026-12-10 00:00:00', 14), -- Active penalty on current holder E-310
  ('E-405', '2026-12-08 00:00:00', 7);  -- DIRTY: orphan adherent E-405

INSERT INTO legacy.historique_penalite_adherent (id_adherent, date_penalite, nombre_jours_penalite) VALUES
  ('E-122', '2023-03-20 00:00:00', 35), -- Pre-boundary -> legacy_placeholder for E-122
  ('E-122', '2025-11-02 00:00:00', 7);  -- Post-boundary -> current holder E-122

-- Duplicate clone + one unique historical row in COPIE_HISTO_PENALITE_ADHERENT
INSERT INTO legacy.copie_histo_penalite_adherent (id_adherent, date_penalite, nombre_jours_penalite) VALUES
  ('E-122', '2023-03-20 00:00:00', 35), -- Exact duplicate of HISTORIQUE_PENALITE_ADHERENT
  ('P-010', '2022-06-15 00:00:00', 6);  -- Unique row only present in COPIE_HISTO

-- Scratch row in PENALITE_ADHERENT_TEMP (reported & archived, not migrated)
INSERT INTO legacy.penalite_adherent_temp (id_adherent, date_penalite, nombre_jours_penalite) VALUES
  ('E-310', '2026-12-10 00:00:00', 14);

INSERT INTO legacy.reservation (id_adherent, cote, heure_reservation) VALUES
  ('P-010', 'INF-001',      '2026-12-14 09:30:00'), -- Valid waiting reservation
  ('E-122', 'NO-SUCH-COTE', '2026-12-14 11:00:00'); -- DIRTY: orphan COTE

-- 5. ACQUISITION
INSERT INTO legacy.fournisseur (id_fournisseur, raison_sociale, adresse, num_tel, mail) VALUES
  (1, 'TechnoLivre Alger', '12 Rue Didouche Mourad, Alger', '021-00-11-22', 'contact@technolivre.dz');

INSERT INTO legacy.commande (num_commande, observation, date_reception, montant_global, id_fournisseur) VALUES
  ('CMD-2025-01', 'Dotation annuelle informatique', '2025-09-20 00:00:00', '15400.50', 1),
  ('CMD-2025-02', 'Don ambassade',                  '2025-10-10 00:00:00', 'N/A - don', 1); -- DIRTY: unparseable MONTANT_GLOBAL

INSERT INTO legacy.aquisition (num_commande, id_exemplaire, prix_unitaire) VALUES
  ('CMD-2025-01', 'INF-001/1', '2450.00'),
  ('CMD-2025-01', 'INF-001/2', '2450,50'),  -- Repairable comma decimal -> 2450.50
  ('CMD-2025-01', 'INF-002/1', '3200 DA'),  -- DIRTY: currency text suffix
  ('CMD-2025-02', 'TH-2025-01/1', 'gratuit'), -- DIRTY: word instead of price
  ('CMD-GHOST',   'INF-001/1', '1000.00');  -- DIRTY: orphan NUM_COMMANDE

-- Populate extract_manifest simulating verified 1:1 Oracle extraction counts
INSERT INTO legacy.extract_manifest (table_name, oracle_row_count, staged_row_count)
SELECT c.relname,
       (xpath('/row/cnt/text()', query_to_xml(format('SELECT COUNT(*) AS cnt FROM legacy.%I', c.relname), false, true, '')))[1]::text::bigint,
       (xpath('/row/cnt/text()', query_to_xml(format('SELECT COUNT(*) AS cnt FROM legacy.%I', c.relname), false, true, '')))[1]::text::bigint
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'legacy'
  AND c.relkind = 'r'
  AND c.relname NOT IN ('extract_manifest', 'librarian_decision', 'quarantine_archive', 'id_map')
ORDER BY c.relname;

COMMIT;
