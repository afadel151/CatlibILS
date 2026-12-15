-- ============================================================================
-- migration/transform/04_catalog.sql
-- Domain 4: Catalog (`serial_source`, `notice`, `copy`, `agent`, `notice_agent`,
-- `notice_publication`, `notice_thesis`, `collection*`, links, `notice_list*`).
-- Legacy full-text tables (`TERME*`, `MOTS_VIDES`) stay archived in `legacy`.
-- One transaction, strictly idempotent.
-- ============================================================================

BEGIN;

-- Helper: validate/convert ISBN-10 or ISBN-13 into canonical 13-digit ISBN-13 (Contract 5.6)
CREATE OR REPLACE FUNCTION ils.normalize_isbn13(p_raw text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_clean text;
  v_sum   integer := 0;
  v_i     integer;
  v_d     integer;
  v_chk   integer;
  v_base  text;
BEGIN
  IF p_raw IS NULL OR btrim(p_raw) = '' THEN
    RETURN NULL;
  END IF;

  v_clean := upper(regexp_replace(btrim(p_raw), '[- ]', '', 'g'));

  -- Case 1: 13-digit EAN / ISBN-13
  IF v_clean ~ '^97[89][0-9]{10}$' THEN
    FOR v_i IN 1..12 LOOP
      v_d := substring(v_clean FROM v_i FOR 1)::integer;
      v_sum := v_sum + CASE WHEN v_i % 2 = 1 THEN v_d ELSE v_d * 3 END;
    END LOOP;
    v_chk := (10 - (v_sum % 10)) % 10;
    IF v_chk = substring(v_clean FROM 13 FOR 1)::integer THEN
      RETURN v_clean;
    END IF;
    RETURN NULL;
  END IF;

  -- Case 2: Valid 10-character ISBN-10 -> convert to 978 ISBN-13
  IF v_clean ~ '^[0-9]{9}[0-9X]$' THEN
    FOR v_i IN 1..9 LOOP
      v_sum := v_sum + (11 - v_i) * substring(v_clean FROM v_i FOR 1)::integer;
    END LOOP;
    v_d := CASE WHEN substring(v_clean FROM 10 FOR 1) = 'X' THEN 10 ELSE substring(v_clean FROM 10 FOR 1)::integer END;
    IF (v_sum + v_d) % 11 <> 0 THEN
      RETURN NULL;
    END IF;

    v_base := '978' || substring(v_clean FROM 1 FOR 9);
    v_sum := 0;
    FOR v_i IN 1..12 LOOP
      v_d := substring(v_base FROM v_i FOR 1)::integer;
      v_sum := v_sum + CASE WHEN v_i % 2 = 1 THEN v_d ELSE v_d * 3 END;
    END LOOP;
    v_chk := (10 - (v_sum % 10)) % 10;
    RETURN v_base || v_chk::text;
  END IF;

  RETURN NULL;
END;
$$;

-- 1. `SOURCE_ARTICLE` -> `ils.serial_source` (preserve IDs)
INSERT INTO ils.serial_source (id, title, pub_date_raw, pub_year, page_range, issue_number, issn)
OVERRIDING SYSTEM VALUE
SELECT
  s.id_source_article,
  COALESCE(NULLIF(btrim(s.titre_source_article), ''), 'Source #' || s.id_source_article::text),
  NULLIF(btrim(s.date_pub_article), ''),
  substring(s.date_pub_article FROM '(1[5-9][0-9]{2}|20[0-9]{2})')::integer,
  NULLIF(btrim(s.intervale_page), ''),
  NULLIF(btrim(s.numero_revue), ''),
  NULLIF(btrim(s.issn_revue), '')
FROM legacy.source_article s
ON CONFLICT (id) DO UPDATE
SET title        = EXCLUDED.title,
    pub_date_raw = EXCLUDED.pub_date_raw,
    pub_year     = EXCLUDED.pub_year,
    page_range   = EXCLUDED.page_range,
    issue_number = EXCLUDED.issue_number,
    issn         = EXCLUDED.issn;

-- 2. Quarantine/log notice anomalies (duplicate COTE, orphan lookups, malformed ISBN, unparseable date, 2048B resume)
WITH ranked_cote AS (
  SELECT n.*,
         ROW_NUMBER() OVER (PARTITION BY btrim(n.cote) ORDER BY n.id_notice) AS cote_rn
  FROM legacy.notice n
  WHERE n.cote IS NOT NULL AND btrim(n.cote) <> ''
)
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'DUP_NOTICE_COTE',
  'notice',
  rc.id_notice::text,
  to_jsonb(rc) - 'cote_rn',
  'ARCHIVE_LEGACY',
  'REPAIR',
  format('Duplicate NOTICE.COTE "%s"; notice migrated with cote=NULL pending cataloger re-labeling', btrim(rc.cote))
FROM ranked_cote rc
WHERE rc.cote_rn > 1
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action, reason = EXCLUDED.reason;

INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'ORPHAN_NOTICE_LOOKUPS', 'notice', n.id_notice::text, to_jsonb(n),
  'REPAIR', 'REPAIR',
  'Orphan CDD or ID_SOURCE_ARTICLE nulled out on ils.notice while preserving notice record'
FROM legacy.notice n
WHERE (n.cdd IS NOT NULL AND NOT EXISTS (SELECT 1 FROM ils.dewey_class d WHERE d.code = btrim(n.cdd)))
   OR (n.id_source_article IS NOT NULL AND NOT EXISTS (SELECT 1 FROM ils.serial_source s WHERE s.id = n.id_source_article))
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'MALFORMED_ISBN', 'notice', n.id_notice::text, jsonb_build_object('id_notice', n.id_notice, 'isbn', n.isbn),
  'REPAIR', 'REPAIR',
  'Malformed or multi-value ISBN preserved in isbn_raw; isbn13 set to NULL'
FROM legacy.notice n
WHERE btrim(n.isbn) IS NOT NULL AND btrim(n.isbn) <> ''
  AND ils.normalize_isbn13(n.isbn) IS NULL
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'TRUNCATED_NOTICE_RESUME_2048B', 'notice', n.id_notice::text,
  jsonb_build_object('id_notice', n.id_notice, 'octet_length', octet_length(n.resume)),
  'REPAIR', 'REPAIR',
  'RESUME reached legacy 2048-byte limit; migrated intact and flagged for cataloger check'
FROM legacy.notice n
WHERE octet_length(n.resume) >= 2040
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

-- 3. `NOTICE` (+ merged `MENTION_EDITION` / `NOTICE_MENTION_EDITION`) -> `ils.notice` (preserve ID_NOTICE)
WITH ranked_notice AS (
  SELECT
    n.*,
    CASE
      WHEN n.cote IS NULL OR btrim(n.cote) = '' THEN NULL
      WHEN ROW_NUMBER() OVER (PARTITION BY btrim(n.cote) ORDER BY n.id_notice) = 1 THEN btrim(n.cote)
      ELSE NULL
    END AS resolved_cote
  FROM legacy.notice n
)
INSERT INTO ils.notice (
  id, cote, notice_type_id, periodicity_id, serial_source_id, dewey_code,
  title, subtitle, part_number, key_title, volume_number, edition_statement,
  collation_extent, collation_other, collation_format, location, summary,
  general_note, electronic_resource_type, isbn_raw, isbn13, issn_raw,
  first_pub_date_raw, first_pub_year
)
OVERRIDING SYSTEM VALUE
SELECT
  rn.id_notice,
  rn.resolved_cote,
  rn.id_type,
  p.id AS periodicity_id,
  ss.id AS serial_source_id,
  dc.code AS dewey_code,
  COALESCE(NULLIF(btrim(rn.titre_propre), ''), '[Sans titre #' || rn.id_notice::text || ']'),
  NULLIF(btrim(rn.sous_titre), ''),
  NULLIF(btrim(rn.n_partie), ''),
  NULLIF(btrim(rn.titre_cle), ''),
  NULLIF(btrim(rn.numero_vol), ''),
  -- Contract 5.3: merge MENTION_EDITION and NOTICE_MENTION_EDITION keeping the longer value
  CASE
    WHEN length(COALESCE(btrim(nme.mention_edition), '')) >= length(COALESCE(btrim(me.mention), ''))
      THEN NULLIF(btrim(nme.mention_edition), '')
    ELSE NULLIF(btrim(me.mention), '')
  END AS edition_statement,
  NULLIF(btrim(rn.collation_imp_materielle), ''),
  NULLIF(btrim(rn.collation_autres_car_mat), ''),
  NULLIF(btrim(rn.collation_format), ''),
  NULLIF(btrim(rn.localisation), ''),
  NULLIF(btrim(rn.resume), ''),
  NULLIF(btrim(rn.note_generale), ''),
  NULLIF(btrim(rn.type_donnees_resource_elec), ''),
  NULLIF(btrim(rn.isbn), ''),
  ils.normalize_isbn13(rn.isbn),
  NULLIF(btrim(rn.issn_notice), ''),
  NULLIF(btrim(rn.date_1er_pub), ''),
  substring(rn.date_1er_pub FROM '(1[5-9][0-9]{2}|20[0-9]{2})')::integer
FROM ranked_notice rn
LEFT JOIN ils.periodicity p     ON p.id = btrim(rn.id_periodicite)
LEFT JOIN ils.serial_source ss  ON ss.id = rn.id_source_article
LEFT JOIN ils.dewey_class dc    ON dc.code = btrim(rn.cdd)
LEFT JOIN legacy.mention_edition me         ON me.id_notice = rn.id_notice
LEFT JOIN legacy.notice_mention_edition nme ON nme.id_notice = rn.id_notice
ON CONFLICT (id) DO UPDATE
SET cote                     = EXCLUDED.cote,
    notice_type_id           = EXCLUDED.notice_type_id,
    periodicity_id           = EXCLUDED.periodicity_id,
    serial_source_id         = EXCLUDED.serial_source_id,
    dewey_code               = EXCLUDED.dewey_code,
    title                    = EXCLUDED.title,
    subtitle                 = EXCLUDED.subtitle,
    part_number              = EXCLUDED.part_number,
    key_title                = EXCLUDED.key_title,
    volume_number            = EXCLUDED.volume_number,
    edition_statement        = EXCLUDED.edition_statement,
    collation_extent         = EXCLUDED.collation_extent,
    collation_other          = EXCLUDED.collation_other,
    collation_format         = EXCLUDED.collation_format,
    location                 = EXCLUDED.location,
    summary                  = EXCLUDED.summary,
    general_note             = EXCLUDED.general_note,
    electronic_resource_type = EXCLUDED.electronic_resource_type,
    isbn_raw                 = EXCLUDED.isbn_raw,
    isbn13                   = EXCLUDED.isbn13,
    issn_raw                 = EXCLUDED.issn_raw,
    first_pub_date_raw       = EXCLUDED.first_pub_date_raw,
    first_pub_year           = EXCLUDED.first_pub_year,
    updated_at               = now();

-- 4. `EXEMPLAIRE` -> `ils.copy`
-- Quarantine copies whose COTE is NULL, missing from NOTICE, or ambiguous (shared by >1 legacy NOTICE)
CREATE TEMP TABLE tmp_ambiguous_cotes ON COMMIT DROP AS
SELECT btrim(cote) AS cote
FROM legacy.notice
WHERE cote IS NOT NULL AND btrim(cote) <> ''
GROUP BY btrim(cote)
HAVING COUNT(*) > 1;

INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'ORPHAN_OR_AMBIGUOUS_EXEMPLAIRE_COTE',
  'exemplaire',
  btrim(e.id_exemplaire),
  to_jsonb(e),
  'ARCHIVE_LEGACY',
  'ARCHIVE_LEGACY',
  CASE
    WHEN e.cote IS NULL OR btrim(e.cote) = '' THEN 'EXEMPLAIRE has NULL COTE'
    WHEN EXISTS (SELECT 1 FROM tmp_ambiguous_cotes ac WHERE ac.cote = btrim(e.cote))
      THEN format('EXEMPLAIRE references ambiguous duplicate NOTICE.COTE "%s"', btrim(e.cote))
    ELSE format('EXEMPLAIRE references missing NOTICE.COTE "%s"', btrim(e.cote))
  END
FROM legacy.exemplaire e
WHERE e.cote IS NULL
   OR btrim(e.cote) = ''
   OR EXISTS (SELECT 1 FROM tmp_ambiguous_cotes ac WHERE ac.cote = btrim(e.cote))
   OR NOT EXISTS (SELECT 1 FROM ils.notice n WHERE n.cote = btrim(e.cote))
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action, reason = EXCLUDED.reason;

DO $$
DECLARE
  rec record;
  v_copy_id bigint;
BEGIN
  FOR rec IN (
    WITH valid_copies AS (
      SELECT
        btrim(e.id_exemplaire) AS barcode,
        n.id AS notice_id,
        substring(btrim(e.id_exemplaire) FROM '/([0-9]+)$')::integer AS parsed_no,
        ROW_NUMBER() OVER (PARTITION BY n.id ORDER BY btrim(e.id_exemplaire))::integer AS seq_no,
        -- Contract 5.3: drop "on loan" state ('Emprunte'); keep physical status only
        CASE
          WHEN lower(COALESCE(ee.libelle_etat, '')) LIKE 'perd%'  THEN 'lost'
          WHEN lower(COALESCE(ee.libelle_etat, '')) LIKE 'endom%' THEN 'damaged'
          WHEN lower(COALESCE(ee.libelle_etat, '')) LIKE 'pilon%' OR lower(COALESCE(ee.libelle_etat, '')) LIKE 'retir%' THEN 'withdrawn'
          ELSE 'in_library'
        END AS status
      FROM legacy.exemplaire e
      JOIN ils.notice n ON n.cote = btrim(e.cote)
      LEFT JOIN legacy.etat_exemplaire ee ON ee.id_etat = e.id_etat
      WHERE NOT EXISTS (SELECT 1 FROM tmp_ambiguous_cotes ac WHERE ac.cote = btrim(e.cote))
    )
    SELECT
      barcode,
      notice_id,
      COALESCE(NULLIF(parsed_no, 0), 1000 + seq_no) AS copy_no,
      status
    FROM valid_copies
    ORDER BY notice_id, copy_no
  ) LOOP
    SELECT id INTO v_copy_id FROM ils.copy WHERE barcode = rec.barcode;

    IF v_copy_id IS NULL THEN
      INSERT INTO ils.copy (notice_id, copy_no, barcode, status)
      VALUES (rec.notice_id, rec.copy_no, rec.barcode, rec.status)
      RETURNING id INTO v_copy_id;
    ELSE
      UPDATE ils.copy
      SET notice_id = rec.notice_id,
          copy_no   = rec.copy_no,
          status    = rec.status
      WHERE id = v_copy_id;
    END IF;

    INSERT INTO legacy.id_map (domain, source_key, target_id)
    VALUES ('copy', rec.barcode, v_copy_id)
    ON CONFLICT (domain, source_key) DO UPDATE SET target_id = EXCLUDED.target_id;
  END LOOP;
END
$$;

-- 5. `MENTION_RESPONSABILITE` + `AUTEUR` / `CO_AUTEUR` / `AUTEUR_SECONDAIRE` -> `ils.agent` + `ils.notice_agent`
INSERT INTO ils.agent (id, name, other_part, is_corporate)
OVERRIDING SYSTEM VALUE
SELECT
  m.id_mention_res,
  COALESCE(NULLIF(btrim(m.nom), ''), 'Auteur #' || m.id_mention_res::text),
  NULLIF(btrim(m.autre_partie), ''),
  (COALESCE(m.collectivite, 0) <> 0)
FROM legacy.mention_responsabilite m
ON CONFLICT (id) DO UPDATE
SET name         = EXCLUDED.name,
    other_part   = EXCLUDED.other_part,
    is_corporate = EXCLUDED.is_corporate;

-- Quarantine disabled-FK catalog child orphans so every staged row is accounted for
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT 'ORPHAN_CATALOG_CHILD_LINK', src_tbl, src_key, payload, 'DELETE', 'DELETE', reason
FROM (
  SELECT 'auteur'::text AS src_tbl, (id_notice || '|' || id_mention_res) AS src_key, to_jsonb(c) AS payload,
         'Orphan AUTEUR row referencing deleted NOTICE' AS reason
  FROM legacy.auteur c WHERE NOT EXISTS (SELECT 1 FROM ils.notice n WHERE n.id = c.id_notice)
  UNION ALL
  SELECT 'co_auteur', (id_notice || '|' || id_mention_res), to_jsonb(c), 'Orphan CO_AUTEUR row'
  FROM legacy.co_auteur c WHERE NOT EXISTS (SELECT 1 FROM ils.notice n WHERE n.id = c.id_notice)
  UNION ALL
  SELECT 'auteur_secondaire', (id_notice || '|' || id_mention_res || '|' || id_fonction), to_jsonb(c), 'Orphan AUTEUR_SECONDAIRE row'
  FROM legacy.auteur_secondaire c WHERE NOT EXISTS (SELECT 1 FROM ils.notice n WHERE n.id = c.id_notice)
  UNION ALL
  SELECT 'notice_mention_edition', id_notice::text, to_jsonb(c), 'Orphan NOTICE_MENTION_EDITION row'
  FROM legacy.notice_mention_edition c WHERE NOT EXISTS (SELECT 1 FROM ils.notice n WHERE n.id = c.id_notice)
  UNION ALL
  SELECT 'notice_dip_dis_etab', id_notice::text, to_jsonb(c), 'Orphan NOTICE_DIP_DIS_ETAB row'
  FROM legacy.notice_dip_dis_etab c WHERE NOT EXISTS (SELECT 1 FROM ils.notice n WHERE n.id = c.id_notice)
  UNION ALL
  SELECT 'notice_langue', (id_notice || '|' || id_langue), to_jsonb(c), 'Orphan NOTICE_LANGUE row'
  FROM legacy.notice_langue c WHERE NOT EXISTS (SELECT 1 FROM ils.notice n WHERE n.id = c.id_notice) OR NOT EXISTS (SELECT 1 FROM ils.language l WHERE l.id = btrim(c.id_langue))
  UNION ALL
  SELECT 'notice_theme', (id_notice || '|' || id_theme), to_jsonb(c), 'Orphan NOTICE_THEME row'
  FROM legacy.notice_theme c WHERE NOT EXISTS (SELECT 1 FROM ils.notice n WHERE n.id = c.id_notice) OR NOT EXISTS (SELECT 1 FROM ils.theme t WHERE t.id = btrim(c.id_theme))
  UNION ALL
  SELECT 'newacquis', id_notice::text, to_jsonb(c), 'Orphan NEWACQUIS row referencing deleted NOTICE'
  FROM (SELECT DISTINCT id_notice FROM legacy.newacquis) c WHERE NOT EXISTS (SELECT 1 FROM ils.notice n WHERE n.id = c.id_notice)
) q
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

INSERT INTO ils.notice_agent (notice_id, agent_id, role, function_id, position)
SELECT
  u.id_notice,
  u.id_mention_res,
  u.role,
  u.id_fonction,
  ROW_NUMBER() OVER (PARTITION BY u.id_notice, u.role ORDER BY u.id_mention_res, COALESCE(u.id_fonction, 0))::integer AS position
FROM (
  SELECT id_notice, id_mention_res, 'primary'::text AS role, NULL::bigint AS id_fonction FROM legacy.auteur
  UNION ALL
  SELECT id_notice, id_mention_res, 'co_author'::text, NULL::bigint FROM legacy.co_auteur
  UNION ALL
  SELECT id_notice, id_mention_res, 'secondary'::text, id_fonction FROM legacy.auteur_secondaire
) u
JOIN ils.notice n ON n.id = u.id_notice
JOIN ils.agent ag ON ag.id = u.id_mention_res
LEFT JOIN ils.agent_function af ON af.id = u.id_fonction
WHERE u.id_fonction IS NULL OR af.id IS NOT NULL
ON CONFLICT (notice_id, agent_id, role, COALESCE(function_id, 0)) DO UPDATE
SET position = EXCLUDED.position;

-- 6. Publications (`NOTICE_EDITION` -> `ils.notice_publication`) & Theses (`NOTICE_DIP_DIS_ETAB` -> `ils.notice_thesis`)
INSERT INTO ils.notice_publication (notice_id, city_id, publisher_id, pub_date_raw, pub_year)
SELECT
  ne.id_notice,
  ci.id,
  pu.id,
  NULLIF(btrim(ne.date_edition), ''),
  substring(ne.date_edition FROM '(1[5-9][0-9]{2}|20[0-9]{2})')::integer
FROM legacy.notice_edition ne
JOIN ils.notice n ON n.id = ne.id_notice
LEFT JOIN ils.city ci ON ci.id = ne.id_ville
LEFT JOIN ils.publisher pu ON pu.id = ne.id_editeur
ON CONFLICT (notice_id, COALESCE(city_id, 0), COALESCE(publisher_id, 0), COALESCE(pub_date_raw, '')) DO UPDATE
SET pub_year = EXCLUDED.pub_year;

INSERT INTO ils.notice_thesis (notice_id, diploma_id, institution_id, discipline_id, note, defense_year_raw, defense_year)
SELECT
  t.id_notice,
  t.id_diplome,
  t.id_etablissement,
  t.id_discipline,
  NULLIF(btrim(t.note_texte), ''),
  NULLIF(btrim(t.anne_soutenance), ''),
  CASE WHEN btrim(t.anne_soutenance) ~ '^(19[0-9]{2}|20[0-9]{2})$' THEN btrim(t.anne_soutenance)::integer ELSE NULL END
FROM legacy.notice_dip_dis_etab t
JOIN ils.notice n ON n.id = t.id_notice
JOIN ils.diploma dip ON dip.id = t.id_diplome
JOIN ils.institution inst ON inst.id = t.id_etablissement
JOIN ils.discipline disc ON disc.id = t.id_discipline
ON CONFLICT (notice_id) DO UPDATE
SET diploma_id       = EXCLUDED.diploma_id,
    institution_id   = EXCLUDED.institution_id,
    discipline_id    = EXCLUDED.discipline_id,
    note             = EXCLUDED.note,
    defense_year_raw = EXCLUDED.defense_year_raw,
    defense_year     = EXCLUDED.defense_year;

-- 7. Collections & Catalog Link Tables
INSERT INTO ils.collection (id, title, subtitle, issn)
OVERRIDING SYSTEM VALUE
SELECT
  c.id_collection,
  COALESCE(NULLIF(btrim(c.titre_collection), ''), 'Collection #' || c.id_collection::text),
  NULLIF(btrim(c.sous_titre_collection), ''),
  NULLIF(btrim(c.issn_collection), '')
FROM legacy.collection c
ON CONFLICT (id) DO UPDATE
SET title = EXCLUDED.title, subtitle = EXCLUDED.subtitle, issn = EXCLUDED.issn;

INSERT INTO ils.collection_agent (collection_id, agent_id)
SELECT mrc.id_collection, mrc.id_mention_res
FROM legacy.mention_res_collection mrc
JOIN ils.collection c ON c.id = mrc.id_collection
JOIN ils.agent a ON a.id = mrc.id_mention_res
ON CONFLICT (collection_id, agent_id) DO NOTHING;

INSERT INTO ils.notice_collection (notice_id, collection_id, number_in_series)
SELECT nc.id_notice, nc.id_collection, NULLIF(btrim(nc.numero_dans_collection), '')
FROM legacy.notice_collection nc
JOIN ils.notice n ON n.id = nc.id_notice
JOIN ils.collection c ON c.id = nc.id_collection
ON CONFLICT (notice_id, collection_id) DO UPDATE
SET number_in_series = EXCLUDED.number_in_series;

INSERT INTO ils.notice_language (notice_id, language_id)
SELECT nl.id_notice, btrim(nl.id_langue)
FROM legacy.notice_langue nl
JOIN ils.notice n ON n.id = nl.id_notice
JOIN ils.language l ON l.id = btrim(nl.id_langue)
ON CONFLICT (notice_id, language_id) DO NOTHING;

INSERT INTO ils.notice_country (notice_id, country_id)
SELECT pp.id_notice, btrim(pp.id_pays)
FROM legacy.pays_publication pp
JOIN ils.notice n ON n.id = pp.id_notice
JOIN ils.country c ON c.id = btrim(pp.id_pays)
ON CONFLICT (notice_id, country_id) DO NOTHING;

INSERT INTO ils.notice_keyword (notice_id, keyword_id)
SELECT nmk.id_notice, nmk.id_mot_cle
FROM legacy.notice_mot_cle nmk
JOIN ils.notice n ON n.id = nmk.id_notice
JOIN ils.keyword k ON k.id = nmk.id_mot_cle
ON CONFLICT (notice_id, keyword_id) DO NOTHING;

INSERT INTO ils.notice_theme (notice_id, theme_id)
SELECT nt.id_notice, btrim(nt.id_theme)
FROM legacy.notice_theme nt
JOIN ils.notice n ON n.id = nt.id_notice
JOIN ils.theme t ON t.id = btrim(nt.id_theme)
ON CONFLICT (notice_id, theme_id) DO NOTHING;

-- 8. Curated Selections (`SELECTION*`) + `NEWACQUIS` -> `ils.notice_list` & `ils.notice_list_item`
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'DUP_NEWACQUIS_NOTICE', 'newacquis', id_notice::text,
  jsonb_build_object('id_notice', id_notice, 'duplicate_count', COUNT(*) - 1),
  'DELETE', 'DEDUPLICATED',
  format('Deduplicated %s extra occurrences of notice %s in PK-less NEWACQUIS', COUNT(*) - 1, id_notice)
FROM legacy.newacquis
GROUP BY id_notice
HAVING COUNT(*) > 1
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action;

DO $$
DECLARE
  rec record;
  v_list_id bigint;
BEGIN
  -- Curated selections
  FOR rec IN (SELECT id_selection, COALESCE(NULLIF(btrim(libelle_selection), ''), 'Selection #' || id_selection::text) AS label FROM legacy.selection ORDER BY id_selection) LOOP
    SELECT target_id INTO v_list_id FROM legacy.id_map WHERE domain = 'selection_list' AND source_key = rec.id_selection::text;
    IF v_list_id IS NULL THEN
      INSERT INTO ils.notice_list (kind, label) VALUES ('curated', rec.label) RETURNING id INTO v_list_id;
      INSERT INTO legacy.id_map (domain, source_key, target_id) VALUES ('selection_list', rec.id_selection::text, v_list_id);
    ELSE
      UPDATE ils.notice_list SET label = rec.label WHERE id = v_list_id;
    END IF;

    INSERT INTO ils.notice_list_item (list_id, notice_id)
    SELECT v_list_id, sn.id_notice
    FROM legacy.selection_notice sn
    JOIN ils.notice n ON n.id = sn.id_notice
    WHERE sn.id_selection = rec.id_selection
    ON CONFLICT (list_id, notice_id) DO NOTHING;
  END LOOP;

  -- New acquisitions list (Contract 5.3)
  IF EXISTS (SELECT 1 FROM legacy.newacquis) THEN
    SELECT target_id INTO v_list_id FROM legacy.id_map WHERE domain = 'newacquis_list' AND source_key = 'NEWACQUIS';
    IF v_list_id IS NULL THEN
      INSERT INTO ils.notice_list (kind, label) VALUES ('new_acquisitions', 'Nouvelles acquisitions') RETURNING id INTO v_list_id;
      INSERT INTO legacy.id_map (domain, source_key, target_id) VALUES ('newacquis_list', 'NEWACQUIS', v_list_id);
    END IF;

    INSERT INTO ils.notice_list_item (list_id, notice_id)
    SELECT DISTINCT v_list_id, na.id_notice
    FROM legacy.newacquis na
    JOIN ils.notice n ON n.id = na.id_notice
    ON CONFLICT (list_id, notice_id) DO NOTHING;
  END IF;
END
$$;

COMMIT;
