-- ============================================================================
-- migration/ddl/01_staging_schema.sql
-- Raw Oracle 11g staging tables in PostgreSQL schema `legacy` (all 61 tables).
--
-- SECURITY INVARIANT:
--   ADMIN.PASSWORD and UTILISATEUR.MOTDEPASSE do NOT exist in staging.
--   They are never read, transmitted, stored, or migrated.
--
-- DESIGN NOTES:
--   - Staging tables accept dirty Oracle data without constraints so every row
--     from Oracle lands intact for profiling, librarian reporting, and
--     deterministic reconciliation.
--   - `legacy.extract_manifest` records Oracle vs staged row counts.
--   - `legacy.librarian_decision` holds explicit human overrides (DELETE,
--     REPAIR, ARCHIVE_LEGACY); `legacy.quarantine_archive` stores every bad or
--     deduplicated row with its reason so `staged = migrated + accounted_for`.
--   - `legacy.id_map` maps natural/source keys to `ils` surrogate IDs so every
--     transform step can run repeatedly with identical IDs.
-- ============================================================================

BEGIN;

-- Migration bookkeeping & auditability tables in `legacy`
CREATE TABLE IF NOT EXISTS legacy.extract_manifest (
  table_name        text PRIMARY KEY,
  oracle_row_count  bigint NOT NULL CHECK (oracle_row_count >= 0),
  staged_row_count  bigint NOT NULL CHECK (staged_row_count >= 0),
  extracted_at      timestamptz NOT NULL DEFAULT now(),
  CHECK (oracle_row_count = staged_row_count)
);

CREATE TABLE IF NOT EXISTS legacy.librarian_decision (
  issue_code     text NOT NULL,
  source_table   text NOT NULL,
  source_key     text NOT NULL,
  action         text NOT NULL CHECK (action IN ('DELETE', 'REPAIR', 'ARCHIVE_LEGACY')),
  repair_value   text,
  decided_by     text NOT NULL DEFAULT 'DEFAULT_POLICY',
  decided_at     timestamptz NOT NULL DEFAULT now(),
  notes          text,
  PRIMARY KEY (issue_code, source_table, source_key)
);

CREATE TABLE IF NOT EXISTS legacy.quarantine_archive (
  issue_code          text NOT NULL,
  source_table        text NOT NULL,
  source_key          text NOT NULL,
  raw_payload         jsonb NOT NULL,
  recommended_action  text NOT NULL CHECK (recommended_action IN ('DELETE', 'REPAIR', 'ARCHIVE_LEGACY')),
  applied_action      text NOT NULL CHECK (applied_action IN ('DELETE', 'REPAIR', 'ARCHIVE_LEGACY', 'DEDUPLICATED')),
  reason              text NOT NULL,
  recorded_at         timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (issue_code, source_table, source_key)
);

CREATE TABLE IF NOT EXISTS legacy.id_map (
  domain      text NOT NULL,
  source_key  text NOT NULL,
  target_id   bigint NOT NULL,
  PRIMARY KEY (domain, source_key)
);

-- ============================================================================
-- All 61 Oracle MATAOUI tables (passwords omitted by design)
-- ============================================================================

CREATE TABLE IF NOT EXISTS legacy.adherent (
  id_adherent   text,
  nom           text,
  prenom        text,
  id_position   numeric,
  id_categorie  text,
  etat_adherent numeric
);

-- ADMIN.PASSWORD intentionally omitted
CREATE TABLE IF NOT EXISTS legacy.admin (
  id_admin      text
);

CREATE TABLE IF NOT EXISTS legacy.aquisition (
  num_commande  text,
  id_exemplaire text,
  prix_unitaire text
);

CREATE TABLE IF NOT EXISTS legacy.auteur (
  id_notice      bigint,
  id_mention_res bigint
);

CREATE TABLE IF NOT EXISTS legacy.auteur_secondaire (
  id_notice      bigint,
  id_mention_res bigint,
  id_fonction    bigint
);

CREATE TABLE IF NOT EXISTS legacy.categorie (
  id_categorie      text,
  libelle_categorie text,
  nombre_document   numeric,
  duree_pret        numeric
);

CREATE TABLE IF NOT EXISTS legacy.collection (
  id_collection         bigint,
  titre_collection      text,
  sous_titre_collection text,
  issn_collection       text
);

CREATE TABLE IF NOT EXISTS legacy.commande (
  num_commande   text,
  observation    text,
  date_reception timestamp,
  montant_global text,
  id_fournisseur numeric
);

CREATE TABLE IF NOT EXISTS legacy.copie_histo_penalite_adherent (
  id_adherent           text,
  date_penalite         timestamp,
  nombre_jours_penalite numeric
);

CREATE TABLE IF NOT EXISTS legacy.co_auteur (
  id_notice      bigint,
  id_mention_res bigint
);

CREATE TABLE IF NOT EXISTS legacy.diplome (
  id_diplome bigint,
  diplome    text
);

CREATE TABLE IF NOT EXISTS legacy.discipline (
  id_discipline bigint,
  discipline    text
);

CREATE TABLE IF NOT EXISTS legacy.editeur (
  id_editeur bigint,
  editeur    text
);

CREATE TABLE IF NOT EXISTS legacy.etablissement (
  id_etablissement bigint,
  etablissement    text
);

CREATE TABLE IF NOT EXISTS legacy.etat_adherent (
  id_etat   integer,
  desc_etat text
);

CREATE TABLE IF NOT EXISTS legacy.etat_exemplaire (
  id_etat      numeric,
  libelle_etat text
);

CREATE TABLE IF NOT EXISTS legacy.exemplaire (
  id_exemplaire text,
  id_etat       numeric,
  cote          text
);

CREATE TABLE IF NOT EXISTS legacy.fonction (
  id_fonction bigint,
  fonction    text
);

CREATE TABLE IF NOT EXISTS legacy.fournisseur (
  id_fournisseur numeric,
  raison_sociale text,
  adresse        text,
  num_tel        text,
  mail           text
);

CREATE TABLE IF NOT EXISTS legacy.historique_auth (
  id_admin          text,
  date_operation    timestamp,
  id_adherent       text,
  id_type_operation numeric
);

CREATE TABLE IF NOT EXISTS legacy.historique_penalite_adherent (
  id_adherent           text,
  date_penalite         timestamp,
  nombre_jours_penalite numeric
);

CREATE TABLE IF NOT EXISTS legacy.historique_pret (
  id_adherent   text,
  id_exemplaire text,
  date_pret     timestamp,
  date_retour   timestamp
);

CREATE TABLE IF NOT EXISTS legacy.jours_feries (
  date_jour_ferie timestamp
);

CREATE TABLE IF NOT EXISTS legacy.langue (
  id_langue text,
  langue    text
);

CREATE TABLE IF NOT EXISTS legacy.mention_edition (
  id_notice bigint,
  mention   text
);

CREATE TABLE IF NOT EXISTS legacy.mention_responsabilite (
  id_mention_res bigint,
  nom            text,
  autre_partie   text,
  collectivite   numeric
);

CREATE TABLE IF NOT EXISTS legacy.mention_res_collection (
  id_collection  bigint,
  id_mention_res bigint
);

CREATE TABLE IF NOT EXISTS legacy.mots_cles (
  id_mot_cle bigint,
  mot_cle    text,
  is_indexed bigint
);

CREATE TABLE IF NOT EXISTS legacy.mots_vides (
  mot_vide text
);

CREATE TABLE IF NOT EXISTS legacy.newacquis (
  id_notice bigint
);

CREATE TABLE IF NOT EXISTS legacy.notice (
  id_notice                  bigint,
  id_source_article          bigint,
  id_type                    bigint,
  id_periodicite             text,
  titre_propre               text,
  sous_titre                 text,
  n_partie                   text,
  collation_imp_materielle   text,
  collation_autres_car_mat   text,
  collation_format           text,
  nbr_exemple                bigint,
  cote                       text,
  localisation               text,
  cdd                        text,
  resume                     text,
  isbn                       text,
  date_1er_pub               text,
  titre_cle                  text,
  numero_vol                 text,
  issn_notice                text,
  note_generale              text,
  is_indexed                 bigint,
  accessibilite              text,
  exemplaire_existe          numeric,
  type_donnees_resource_elec text
);

CREATE TABLE IF NOT EXISTS legacy.notice_collection (
  id_notice              bigint,
  id_collection          bigint,
  numero_dans_collection text
);

CREATE TABLE IF NOT EXISTS legacy.notice_dip_dis_etab (
  id_diplome       bigint,
  id_etablissement bigint,
  id_discipline    bigint,
  id_notice        bigint,
  note_texte       text,
  anne_soutenance  text
);

CREATE TABLE IF NOT EXISTS legacy.notice_edition (
  id_ville     bigint,
  id_editeur   bigint,
  id_notice    bigint,
  date_edition text
);

CREATE TABLE IF NOT EXISTS legacy.notice_langue (
  id_notice bigint,
  id_langue text
);

CREATE TABLE IF NOT EXISTS legacy.notice_mention_edition (
  id_notice       bigint,
  mention_edition text
);

CREATE TABLE IF NOT EXISTS legacy.notice_mot_cle (
  id_notice  bigint,
  id_mot_cle bigint
);

CREATE TABLE IF NOT EXISTS legacy.notice_terme (
  id_terme    bigint,
  id_notice   bigint,
  poids_terme bigint
);

CREATE TABLE IF NOT EXISTS legacy.notice_terme_exact (
  id_terme_exact bigint,
  id_notice      bigint,
  poids_terme    bigint
);

CREATE TABLE IF NOT EXISTS legacy.notice_theme (
  id_notice bigint,
  id_theme  text
);

CREATE TABLE IF NOT EXISTS legacy.operation (
  id_operation bigint,
  operation    text
);

CREATE TABLE IF NOT EXISTS legacy.parametres_catlib_pret (
  duree_reservation numeric
);

CREATE TABLE IF NOT EXISTS legacy.pays (
  id_pays text,
  pays    text
);

CREATE TABLE IF NOT EXISTS legacy.pays_publication (
  id_notice bigint,
  id_pays   text
);

CREATE TABLE IF NOT EXISTS legacy.penalite (
  id_categorie        text,
  jours_retard        numeric,
  nombre_jours_retard numeric
);

CREATE TABLE IF NOT EXISTS legacy.penalite_adherent (
  id_adherent           text,
  date_penalite         timestamp,
  nombre_jours_penalite numeric
);

CREATE TABLE IF NOT EXISTS legacy.penalite_adherent_temp (
  id_adherent           text,
  date_penalite         timestamp,
  nombre_jours_penalite numeric
);

CREATE TABLE IF NOT EXISTS legacy.periodicite (
  id_periodicite text,
  periodicite    text
);

CREATE TABLE IF NOT EXISTS legacy.position (
  id_position      numeric,
  libelle_position text
);

CREATE TABLE IF NOT EXISTS legacy.pret (
  id_adherent   text,
  id_exemplaire text,
  date_pret     timestamp,
  etat_duree    text
);

CREATE TABLE IF NOT EXISTS legacy.reservation (
  id_adherent       text,
  cote              text,
  heure_reservation timestamp
);

CREATE TABLE IF NOT EXISTS legacy.selection (
  id_selection      bigint,
  libelle_selection text
);

CREATE TABLE IF NOT EXISTS legacy.selection_notice (
  id_selection bigint,
  id_notice    bigint
);

CREATE TABLE IF NOT EXISTS legacy.source_article (
  id_source_article    bigint,
  titre_source_article text,
  date_pub_article     text,
  intervale_page       text,
  numero_revue         text,
  issn_revue           text
);

CREATE TABLE IF NOT EXISTS legacy.table_cdd (
  cdd     text,
  libelle text
);

CREATE TABLE IF NOT EXISTS legacy.terme (
  id_terme bigint,
  terme    text
);

CREATE TABLE IF NOT EXISTS legacy.terme_exact (
  id_terme_exact bigint,
  terme_exact    text
);

CREATE TABLE IF NOT EXISTS legacy.theme (
  id_theme text,
  theme    text
);

CREATE TABLE IF NOT EXISTS legacy.type_notice (
  id_type     bigint,
  type_notice text
);

-- UTILISATEUR.MOTDEPASSE intentionally omitted
CREATE TABLE IF NOT EXISTS legacy.utilisateur (
  compte              text,
  nom                 text,
  column1             text,
  email               text,
  datecrerationcompte timestamp
);

CREATE TABLE IF NOT EXISTS legacy.ville (
  id_ville bigint,
  ville    text
);

COMMIT;
