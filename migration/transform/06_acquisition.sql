-- ============================================================================
-- migration/transform/06_acquisition.sql
-- Domain 6: Acquisition (`supplier`, `purchase_order`, `purchase_order_line`)
-- Converts text prices (`PRIX_UNITAIRE`, `MONTANT_GLOBAL`) to `numeric(12,2)`
-- and logs unparseable text prices and orphan lines into `quarantine_archive`.
-- One transaction, strictly idempotent.
-- ============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION ils.try_parse_money_12_2(p_raw text)
RETURNS numeric(12, 2)
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_norm text;
BEGIN
  IF p_raw IS NULL OR btrim(p_raw) = '' THEN
    RETURN NULL;
  END IF;
  v_norm := replace(btrim(p_raw), ',', '.');
  IF v_norm ~ '^[0-9]{1,10}(\.[0-9]{1,2})?$' THEN
    RETURN v_norm::numeric(12, 2);
  END IF;
  RETURN NULL;
END;
$$;

-- 1. `FOURNISSEUR` -> `ils.supplier` (preserve numeric IDs)
INSERT INTO ils.supplier (id, name, address, phone, email)
OVERRIDING SYSTEM VALUE
SELECT
  f.id_fournisseur::bigint,
  COALESCE(NULLIF(btrim(f.raison_sociale), ''), 'Fournisseur #' || f.id_fournisseur::bigint::text),
  NULLIF(btrim(f.adresse), ''),
  NULLIF(btrim(f.num_tel), ''),
  NULLIF(btrim(f.mail), '')
FROM legacy.fournisseur f
ON CONFLICT (id) DO UPDATE
SET name    = EXCLUDED.name,
    address = EXCLUDED.address,
    phone   = EXCLUDED.phone,
    email   = EXCLUDED.email;

-- 2. `COMMANDE` -> `ils.purchase_order`
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'UNPARSEABLE_ORDER_TOTAL',
  'commande',
  btrim(c.num_commande),
  to_jsonb(c),
  'REPAIR',
  'REPAIR',
  format('Unparseable MONTANT_GLOBAL "%s" set to NULL on purchase_order; raw value preserved here', c.montant_global)
FROM legacy.commande c
WHERE btrim(c.montant_global) IS NOT NULL
  AND btrim(c.montant_global) <> ''
  AND ils.try_parse_money_12_2(c.montant_global) IS NULL
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action, reason = EXCLUDED.reason;

INSERT INTO ils.purchase_order (order_number, supplier_id, received_on, total_amount, notes)
SELECT
  btrim(c.num_commande),
  s.id,
  c.date_reception::date,
  ils.try_parse_money_12_2(c.montant_global),
  NULLIF(btrim(c.observation), '')
FROM legacy.commande c
LEFT JOIN ils.supplier s
  ON c.id_fournisseur IS NOT NULL
 AND s.id = c.id_fournisseur::bigint
WHERE c.num_commande IS NOT NULL AND btrim(c.num_commande) <> ''
ON CONFLICT (order_number) DO UPDATE
SET supplier_id  = EXCLUDED.supplier_id,
    received_on  = EXCLUDED.received_on,
    total_amount = EXCLUDED.total_amount,
    notes        = EXCLUDED.notes;

-- 3. `AQUISITION` -> `ils.purchase_order_line`
INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'ORPHAN_AQUISITION_LINE',
  'aquisition',
  btrim(a.num_commande) || '|' || btrim(a.id_exemplaire),
  to_jsonb(a),
  'ARCHIVE_LEGACY',
  'ARCHIVE_LEGACY',
  CASE
    WHEN po.id IS NULL THEN format('AQUISITION references missing COMMANDE "%s"', a.num_commande)
    ELSE format('AQUISITION references missing or quarantined copy "%s"', a.id_exemplaire)
  END
FROM legacy.aquisition a
LEFT JOIN ils.purchase_order po ON po.order_number = btrim(a.num_commande)
LEFT JOIN legacy.id_map mc      ON mc.domain = 'copy' AND mc.source_key = btrim(a.id_exemplaire)
WHERE po.id IS NULL OR mc.target_id IS NULL
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action, reason = EXCLUDED.reason;

INSERT INTO legacy.quarantine_archive (
  issue_code, source_table, source_key, raw_payload,
  recommended_action, applied_action, reason
)
SELECT
  'UNPARSEABLE_UNIT_PRICE',
  'aquisition',
  btrim(a.num_commande) || '|' || btrim(a.id_exemplaire),
  to_jsonb(a),
  'REPAIR',
  'REPAIR',
  format('Unparseable PRIX_UNITAIRE "%s" set to NULL on purchase_order_line; raw value preserved here', a.prix_unitaire)
FROM legacy.aquisition a
JOIN ils.purchase_order po ON po.order_number = btrim(a.num_commande)
JOIN legacy.id_map mc      ON mc.domain = 'copy' AND mc.source_key = btrim(a.id_exemplaire)
WHERE btrim(a.prix_unitaire) IS NOT NULL
  AND btrim(a.prix_unitaire) <> ''
  AND ils.try_parse_money_12_2(a.prix_unitaire) IS NULL
ON CONFLICT (issue_code, source_table, source_key) DO UPDATE
SET raw_payload = EXCLUDED.raw_payload, applied_action = EXCLUDED.applied_action, reason = EXCLUDED.reason;

INSERT INTO ils.purchase_order_line (purchase_order_id, copy_id, unit_price)
SELECT
  po.id,
  mc.target_id,
  ils.try_parse_money_12_2(a.prix_unitaire)
FROM legacy.aquisition a
JOIN ils.purchase_order po ON po.order_number = btrim(a.num_commande)
JOIN legacy.id_map mc      ON mc.domain = 'copy' AND mc.source_key = btrim(a.id_exemplaire)
ON CONFLICT (purchase_order_id, copy_id) DO UPDATE
SET unit_price = EXCLUDED.unit_price;

COMMIT;
