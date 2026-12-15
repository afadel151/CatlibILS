-- ============================================================================
-- migration/verify/reconcile.sql
-- Loud Reconciliation & Verification Suite (Contract section 21.4)
-- Target: ZERO unexplained differences. Any discrepancy raises an exception
-- and aborts with a non-zero exit code.
-- ============================================================================

\pset pager off

-- 1. Build a transparent table-by-table accounting view and print it
CREATE OR REPLACE TEMP VIEW v_reconciliation_ledger AS
WITH q_counts AS (
  SELECT source_table, applied_action, COUNT(*) AS cnt
  FROM legacy.quarantine_archive
  GROUP BY source_table, applied_action
)
SELECT * FROM (
  -- Lookups
  SELECT '01_categorie'::text AS domain_table,
         (SELECT COUNT(*) FROM legacy.categorie) AS staged,
         (SELECT COUNT(*) FROM ils.category) AS migrated,
         0::bigint AS excluded_or_dedup,
         (SELECT COUNT(*) FROM legacy.categorie) - (SELECT COUNT(*) FROM ils.category) AS unexplained_delta

  UNION ALL
  -- People (current holders: 1 person with adherent_no per distinct normalized ADHERENT)
  SELECT '02_adherent_active_people',
         (SELECT COUNT(*) FROM legacy.adherent),
         (SELECT COUNT(*) FROM ils.person p WHERE p.kind = 'person' AND p.adherent_no IS NOT NULL),
         0::bigint,
         (SELECT COUNT(*) FROM legacy.adherent)
           - (SELECT COUNT(*) FROM ils.person p WHERE p.kind = 'person' AND p.adherent_no IS NOT NULL)

  UNION ALL
  -- Staff accounts (ADMIN + UTILISATEUR -> person WHERE school_uid IS NOT NULL, accounting for dual overlap & case collision)
  SELECT '03_staff_accounts',
         (SELECT COUNT(*) FROM legacy.admin) + (SELECT COUNT(*) FROM legacy.utilisateur),
         (SELECT COUNT(*) FROM ils.person WHERE school_uid IS NOT NULL),
         (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE issue_code IN ('DUAL_ADMIN_UTILISATEUR_ACCOUNT', 'INTRA_UTILISATEUR_CASE_COLLISION')),
         ((SELECT COUNT(*) FROM legacy.admin) + (SELECT COUNT(*) FROM legacy.utilisateur))
           - (SELECT COUNT(*) FROM ils.person WHERE school_uid IS NOT NULL)
           - (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE issue_code IN ('DUAL_ADMIN_UTILISATEUR_ACCOUNT', 'INTRA_UTILISATEUR_CASE_COLLISION'))

  UNION ALL
  -- Catalog: Notices (1:1 ID preservation; repairs keep notice row intact)
  SELECT '04_notice',
         (SELECT COUNT(*) FROM legacy.notice),
         (SELECT COUNT(*) FROM ils.notice),
         0::bigint,
         (SELECT COUNT(*) FROM legacy.notice) - (SELECT COUNT(*) FROM ils.notice)

  UNION ALL
  -- Catalog: Copies (staged = migrated + orphan/ambiguous COTE copies quarantined)
  SELECT '05_exemplaire_to_copy',
         (SELECT COUNT(*) FROM legacy.exemplaire),
         (SELECT COUNT(*) FROM ils.copy),
         (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE issue_code = 'ORPHAN_OR_AMBIGUOUS_EXEMPLAIRE_COTE'),
         (SELECT COUNT(*) FROM legacy.exemplaire)
           - (SELECT COUNT(*) FROM ils.copy)
           - (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE issue_code = 'ORPHAN_OR_AMBIGUOUS_EXEMPLAIRE_COTE')

  UNION ALL
  -- Catalog: Agents
  SELECT '06_mention_resp_to_agent',
         (SELECT COUNT(*) FROM legacy.mention_responsabilite),
         (SELECT COUNT(*) FROM ils.agent),
         0::bigint,
         (SELECT COUNT(*) FROM legacy.mention_responsabilite) - (SELECT COUNT(*) FROM ils.agent)

  UNION ALL
  -- Catalog: Notice Agents (AUTEUR + CO_AUTEUR + AUTEUR_SECONDAIRE)
  SELECT '07_authors_to_notice_agent',
         (SELECT COUNT(*) FROM legacy.auteur) + (SELECT COUNT(*) FROM legacy.co_auteur) + (SELECT COUNT(*) FROM legacy.auteur_secondaire),
         (SELECT COUNT(*) FROM ils.notice_agent),
         (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE issue_code = 'ORPHAN_CATALOG_CHILD_LINK' AND source_table IN ('auteur', 'co_auteur', 'auteur_secondaire')),
         ((SELECT COUNT(*) FROM legacy.auteur) + (SELECT COUNT(*) FROM legacy.co_auteur) + (SELECT COUNT(*) FROM legacy.auteur_secondaire))
           - (SELECT COUNT(*) FROM ils.notice_agent)
           - (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE issue_code = 'ORPHAN_CATALOG_CHILD_LINK' AND source_table IN ('auteur', 'co_auteur', 'auteur_secondaire'))

  UNION ALL
  -- Catalog: Theses
  SELECT '08_theses',
         (SELECT COUNT(*) FROM legacy.notice_dip_dis_etab),
         (SELECT COUNT(*) FROM ils.notice_thesis),
         (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE issue_code = 'ORPHAN_CATALOG_CHILD_LINK' AND source_table = 'notice_dip_dis_etab'),
         (SELECT COUNT(*) FROM legacy.notice_dip_dis_etab)
           - (SELECT COUNT(*) FROM ils.notice_thesis)
           - (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE issue_code = 'ORPHAN_CATALOG_CHILD_LINK' AND source_table = 'notice_dip_dis_etab')

  UNION ALL
  -- Circulation: Open Loans (`PRET` -> `loan WHERE returned_at IS NULL`)
  SELECT '09_pret_open_loans',
         (SELECT COUNT(*) FROM legacy.pret),
         (SELECT COUNT(*) FROM ils.loan WHERE returned_at IS NULL),
         (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE source_table = 'pret' AND applied_action IN ('ARCHIVE_LEGACY', 'DELETE')),
         (SELECT COUNT(*) FROM legacy.pret)
           - (SELECT COUNT(*) FROM ils.loan WHERE returned_at IS NULL)
           - (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE source_table = 'pret' AND applied_action IN ('ARCHIVE_LEGACY', 'DELETE'))

  UNION ALL
  -- Circulation: Closed Loans (`HISTORIQUE_PRET` -> `loan WHERE returned_at IS NOT NULL`)
  SELECT '10_hist_pret_closed_loans',
         (SELECT COUNT(*) FROM legacy.historique_pret),
         (SELECT COUNT(*) FROM ils.loan WHERE returned_at IS NOT NULL),
         COALESCE((SELECT SUM((raw_payload->>'extra_duplicates')::bigint) FROM legacy.quarantine_archive WHERE issue_code = 'DUP_HIST_PRET_EXACT'), 0)
           + (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE source_table = 'historique_pret' AND applied_action = 'ARCHIVE_LEGACY'),
         (SELECT COUNT(*) FROM legacy.historique_pret)
           - (SELECT COUNT(*) FROM ils.loan WHERE returned_at IS NOT NULL)
           - COALESCE((SELECT SUM((raw_payload->>'extra_duplicates')::bigint) FROM legacy.quarantine_archive WHERE issue_code = 'DUP_HIST_PRET_EXACT'), 0)
           - (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE source_table = 'historique_pret' AND applied_action = 'ARCHIVE_LEGACY')

  UNION ALL
  -- Circulation: Reservations
  SELECT '11_reservations',
         (SELECT COUNT(*) FROM legacy.reservation),
         (SELECT COUNT(*) FROM ils.reservation WHERE state = 'waiting'),
         (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE source_table = 'reservation'),
         (SELECT COUNT(*) FROM legacy.reservation)
           - (SELECT COUNT(*) FROM ils.reservation WHERE state = 'waiting')
           - (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE source_table = 'reservation')

  UNION ALL
  -- Circulation: Penalties (active + historical + copie_histo)
  SELECT '12_penalties_all',
         (SELECT COUNT(*) FROM legacy.penalite_adherent)
           + (SELECT COUNT(*) FROM legacy.historique_penalite_adherent)
           + (SELECT COUNT(*) FROM legacy.copie_histo_penalite_adherent),
         (SELECT COUNT(*) FROM ils.penalty),
         (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE source_table IN ('penalite_adherent', 'historique_penalite_adherent', 'copie_histo_penalite_adherent')),
         ((SELECT COUNT(*) FROM legacy.penalite_adherent)
           + (SELECT COUNT(*) FROM legacy.historique_penalite_adherent)
           + (SELECT COUNT(*) FROM legacy.copie_histo_penalite_adherent))
           - (SELECT COUNT(*) FROM ils.penalty)
           - (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE source_table IN ('penalite_adherent', 'historique_penalite_adherent', 'copie_histo_penalite_adherent'))

  UNION ALL
  -- Acquisition: Suppliers, Orders, Order Lines
  SELECT '13_fournisseur_to_supplier',
         (SELECT COUNT(*) FROM legacy.fournisseur),
         (SELECT COUNT(*) FROM ils.supplier),
         0::bigint,
         (SELECT COUNT(*) FROM legacy.fournisseur) - (SELECT COUNT(*) FROM ils.supplier)

  UNION ALL
  SELECT '14_commande_to_order',
         (SELECT COUNT(*) FROM legacy.commande),
         (SELECT COUNT(*) FROM ils.purchase_order),
         0::bigint,
         (SELECT COUNT(*) FROM legacy.commande) - (SELECT COUNT(*) FROM ils.purchase_order)

  UNION ALL
  SELECT '15_aquisition_to_order_line',
         (SELECT COUNT(*) FROM legacy.aquisition),
         (SELECT COUNT(*) FROM ils.purchase_order_line),
         (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE issue_code = 'ORPHAN_AQUISITION_LINE'),
         (SELECT COUNT(*) FROM legacy.aquisition)
           - (SELECT COUNT(*) FROM ils.purchase_order_line)
           - (SELECT COUNT(*) FROM legacy.quarantine_archive WHERE issue_code = 'ORPHAN_AQUISITION_LINE')

  UNION ALL
  -- Audit
  SELECT '16_historique_auth_to_audit',
         (SELECT COUNT(*) FROM legacy.historique_auth),
         (SELECT COUNT(*) FROM ils.audit_log),
         0::bigint,
         (SELECT COUNT(*) FROM legacy.historique_auth) - (SELECT COUNT(*) FROM ils.audit_log)
) t
ORDER BY domain_table;

SELECT * FROM v_reconciliation_ledger;

-- 2. Loud Assertions Block (aborts with EXCEPTION on ANY discrepancy)
DO $$
DECLARE
  v_bad_cnt bigint;
  v_detail  text;
BEGIN
  -- A. Security check: zero password columns in legacy or ils
  SELECT COUNT(*) INTO v_bad_cnt
  FROM information_schema.columns
  WHERE table_schema IN ('legacy', 'ils')
    AND (lower(column_name) LIKE '%password%' OR lower(column_name) LIKE '%motdepasse%');
  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'SECURITY CHECK FAILED: Found % password/motdepasse columns in PostgreSQL!', v_bad_cnt;
  END IF;

  -- B. Extract manifest check: all 61 Oracle tables accounted for with 0 count mismatch
  SELECT COUNT(*) INTO v_bad_cnt
  FROM legacy.extract_manifest
  WHERE oracle_row_count <> staged_row_count;
  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'EXTRACT MANIFEST FAILED: % tables have oracle_row_count <> staged_row_count!', v_bad_cnt;
  END IF;

  SELECT COUNT(*) INTO v_bad_cnt FROM legacy.extract_manifest;
  IF v_bad_cnt <> 61 THEN
    RAISE EXCEPTION 'EXTRACT MANIFEST FAILED: Expected 61 Oracle tables in manifest, found %!', v_bad_cnt;
  END IF;

  -- C. Table-by-table accounting ledger: zero unexplained differences
  SELECT COUNT(*), string_agg(domain_table || ' (delta=' || unexplained_delta || ')', ', ')
  INTO v_bad_cnt, v_detail
  FROM v_reconciliation_ledger
  WHERE unexplained_delta <> 0;
  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'RECONCILIATION LEDGER FAILED (% domains with unexplained delta): %', v_bad_cnt, v_detail;
  END IF;

  -- D. Open loans per person check (Contract 21.4)
  WITH expected_open AS (
    SELECT person_id, COUNT(*) AS cnt
    FROM (
      SELECT mp.target_id AS person_id,
             ROW_NUMBER() OVER (PARTITION BY mc.target_id ORDER BY p.date_pret DESC, upper(btrim(p.id_adherent))) AS rn
      FROM legacy.pret p
      JOIN legacy.id_map mp ON mp.domain = 'adherent_person' AND mp.source_key = upper(btrim(p.id_adherent))
      JOIN legacy.id_map mc ON mc.domain = 'copy'            AND mc.source_key = btrim(p.id_exemplaire)
    ) x WHERE rn = 1
    GROUP BY person_id
  ),
  actual_open AS (
    SELECT person_id, COUNT(*) AS cnt
    FROM ils.loan
    WHERE returned_at IS NULL
    GROUP BY person_id
  )
  SELECT COUNT(*) INTO v_bad_cnt
  FROM expected_open e
  FULL OUTER JOIN actual_open a USING (person_id)
  WHERE COALESCE(e.cnt, 0) <> COALESCE(a.cnt, 0);

  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'RECONCILIATION FAILED: Open loans per person mismatch on % person(s)!', v_bad_cnt;
  END IF;

  -- E. Active penalties per person check (Contract 21.4)
  WITH expected_pen AS (
    SELECT mp.target_id AS person_id, COUNT(*) AS cnt
    FROM legacy.penalite_adherent pa
    JOIN legacy.id_map mp ON mp.domain = 'adherent_person' AND mp.source_key = upper(btrim(pa.id_adherent))
    WHERE COALESCE(pa.nombre_jours_penalite, 0) > 0
    GROUP BY mp.target_id
  ),
  actual_pen AS (
    SELECT p.person_id, COUNT(*) AS cnt
    FROM ils.penalty p
    JOIN legacy.id_map m ON m.domain = 'penalty' AND m.target_id = p.id AND m.source_key LIKE 'active|%'
    WHERE p.revoked_at IS NULL
    GROUP BY p.person_id
  )
  SELECT COUNT(*) INTO v_bad_cnt
  FROM expected_pen e
  FULL OUTER JOIN actual_pen a USING (person_id)
  WHERE COALESCE(e.cnt, 0) <> COALESCE(a.cnt, 0);

  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'RECONCILIATION FAILED: Active penalties per person mismatch on % person(s)!', v_bad_cnt;
  END IF;

  -- F. Waiting reservations per notice check (Contract 21.4)
  WITH expected_res AS (
    SELECT n.id AS notice_id, COUNT(DISTINCT mp.target_id) AS cnt
    FROM legacy.reservation r
    JOIN legacy.id_map mp ON mp.domain = 'adherent_person' AND mp.source_key = upper(btrim(r.id_adherent))
    JOIN ils.notice n     ON n.cote = btrim(r.cote)
    WHERE btrim(r.cote) NOT IN (SELECT btrim(cote) FROM legacy.notice WHERE cote IS NOT NULL GROUP BY btrim(cote) HAVING COUNT(*) > 1)
    GROUP BY n.id
  ),
  actual_res AS (
    SELECT notice_id, COUNT(*) AS cnt
    FROM ils.reservation
    WHERE state = 'waiting'
    GROUP BY notice_id
  )
  SELECT COUNT(*) INTO v_bad_cnt
  FROM expected_res e
  FULL OUTER JOIN actual_res a USING (notice_id)
  WHERE COALESCE(e.cnt, 0) <> COALESCE(a.cnt, 0);

  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'RECONCILIATION FAILED: Waiting reservations per notice mismatch on % notice(s)!', v_bad_cnt;
  END IF;

  -- G. History attribution boundary invariant (Contract 21.3):
  -- No closed loan before a card's boundary date (or without a boundary date) may attach to a live `person`
  WITH boundary AS (
    SELECT upper(btrim(h.id_adherent)) AS card_code,
           MAX(h.date_operation AT TIME ZONE 'Africa/Algiers') AS holder_since
    FROM legacy.historique_auth h
    JOIN legacy.operation o ON o.id_operation = h.id_type_operation::bigint
    WHERE upper(o.operation) LIKE '%CREATION%ADHERENT%'
    GROUP BY upper(btrim(h.id_adherent))
  )
  SELECT COUNT(*) INTO v_bad_cnt
  FROM ils.loan l
  JOIN ils.person p ON p.id = l.person_id
  LEFT JOIN boundary b ON b.card_code = p.legacy_code
  WHERE l.returned_at IS NOT NULL
    AND p.kind = 'person' AND p.legacy_code IS NOT NULL
    AND (b.holder_since IS NULL OR l.loaned_at < b.holder_since);

  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'HISTORY ATTRIBUTION FAILED: % pre-boundary closed loan(s) leaked onto current adherents!', v_bad_cnt;
  END IF;

  -- H. Field-by-field sample verification across notices, copies, orders, and people
  SELECT COUNT(*) INTO v_bad_cnt
  FROM legacy.notice ln
  JOIN ils.notice tn ON tn.id = ln.id_notice
  WHERE btrim(ln.titre_propre) <> tn.title
     OR (ln.isbn IS NOT NULL AND btrim(ln.isbn) <> tn.isbn_raw)
     -- Verify longer edition statement won when both legacy tables had rows
     OR EXISTS (
       SELECT 1 FROM legacy.mention_edition me
       JOIN legacy.notice_mention_edition nme ON nme.id_notice = me.id_notice
       WHERE me.id_notice = tn.id
         AND length(COALESCE(tn.edition_statement, '')) < GREATEST(length(btrim(me.mention)), length(btrim(nme.mention_edition)))
     );

  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'FIELD SAMPLE CHECK FAILED: % notice(s) mismatched title, raw ISBN, or merged edition_statement!', v_bad_cnt;
  END IF;

  -- Verify no copy has an "on loan" status and all valid barcodes match 1:1
  SELECT COUNT(*) INTO v_bad_cnt
  FROM ils.copy c
  LEFT JOIN legacy.exemplaire e ON btrim(e.id_exemplaire) = c.barcode
  WHERE e.id_exemplaire IS NULL
     OR c.status NOT IN ('in_library', 'lost', 'damaged', 'withdrawn');

  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'FIELD SAMPLE CHECK FAILED: % copy row(s) mismatched barcode or status!', v_bad_cnt;
  END IF;

  -- I. Identity & OPAC onboarding invariants:
  --    1) Every staff user (in person_role) MUST have school_uid IS NOT NULL (registered in school auth server).
  --    2) Adherents without school_uid CAN hold an adherent_no, open loans, and waiting reservations at the desk.
  SELECT COUNT(*) INTO v_bad_cnt
  FROM ils.person_role pr
  JOIN ils.person p ON p.id = pr.person_id
  WHERE p.school_uid IS NULL;

  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'IDENTITY CHECK FAILED: % staff role row(s) belong to a person without school_uid!', v_bad_cnt;
  END IF;

  -- Adherent id invariants: no card table; every real adherent has a unique adherent_no;
  -- generated ids follow <LETTER>-<YEAR>-<4 digits> and the counter is never behind them.
  SELECT COUNT(*) INTO v_bad_cnt
  FROM information_schema.tables WHERE table_schema = 'ils' AND table_name = 'card';
  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'DESIGN CHECK FAILED: ils.card must not exist (adherent id is the card number)';
  END IF;

  SELECT COUNT(*) INTO v_bad_cnt
  FROM ils.person p
  WHERE p.kind = 'person' AND p.category_id IS NOT NULL AND p.adherent_no IS NULL;
  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'ADHERENT ID CHECK FAILED: % categorised person(s) without adherent_no!', v_bad_cnt;
  END IF;

  SELECT COUNT(*) INTO v_bad_cnt
  FROM ils.person p
  JOIN ils.adherent_counter c
    ON c.letter = split_part(p.adherent_no, '-', 1)
   AND c.year::text = split_part(p.adherent_no, '-', 2)
  WHERE p.adherent_no ~ '^[A-Z]-[0-9]{4}-[0-9]{4}$'
    AND split_part(p.adherent_no, '-', 3)::integer > c.last_seq;
  IF v_bad_cnt > 0 THEN
    RAISE EXCEPTION 'ADHERENT ID CHECK FAILED: % id(s) are above their counter!', v_bad_cnt;
  END IF;

  -- J. Sequence restart check: every non-empty identity table's sequence is >= MAX(id)
  FOR v_detail IN (
    SELECT c.table_name
    FROM information_schema.columns c
    WHERE c.table_schema = 'ils'
      AND c.is_identity = 'YES'
      AND c.table_name NOT LIKE 'audit_log_%'
  ) LOOP
    EXECUTE format(
      'SELECT CASE WHEN COALESCE(MAX(id), 0) > 0 AND (SELECT last_value FROM %s) < MAX(id) THEN 1 ELSE 0 END FROM ils.%I',
      pg_get_serial_sequence(format('ils.%I', v_detail), 'id'),
      v_detail
    ) INTO v_bad_cnt;

    IF v_bad_cnt > 0 THEN
      RAISE EXCEPTION 'SEQUENCE CHECK FAILED: sequence on ils.% is behind MAX(id)!', v_detail;
    END IF;
  END LOOP;

  RAISE NOTICE 'ALL RECONCILIATION & VERIFICATION CHECKS PASSED (0 unexplained differences).';
END
$$;
