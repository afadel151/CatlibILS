-- ============================================================================
-- migration/ddl/02_target_ils_schema.sql
-- Target PostgreSQL 16 schema `ils` implementing ILS Architecture Contract v1.0
-- sections 4, 5.1-5.6, 6, 7 and .agents/rules/ils-db-migration.md.
--
-- CONVENTIONS ENFORCED:
--   - Every surrogate key is `bigint GENERATED ALWAYS AS IDENTITY`.
--   - Text is `text`, timestamps are `timestamptz` (UTC), business dates `date`,
--     prices `numeric(12,2)`.
--   - Every FK is declared and enforced; every FK column is indexed.
--   - No password column exists anywhere.
--   - `audit_log` is append-only (enforced by privileges + trigger) and
--     range-partitioned by month on `at`.
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. LOOKUPS & SYSTEM SETTINGS
-- ============================================================================

CREATE TABLE IF NOT EXISTS ils.category (
  id                        text PRIMARY KEY CHECK (id = btrim(id) AND id <> ''),
  label                     text NOT NULL,
  -- Letter used in generated adherent ids (E-2026-0001). Several categories may share a letter.
  letter                    text NOT NULL CHECK (letter ~ '^[A-Z]$'),
  max_loans                 integer NOT NULL CHECK (max_loans >= 0),
  loan_days                 integer NOT NULL CHECK (loan_days > 0),
  penalty_days_per_late_day integer NOT NULL CHECK (penalty_days_per_late_day >= 0)
);

CREATE TABLE IF NOT EXISTS ils.adherent_state (
  id         integer PRIMARY KEY,
  code       text UNIQUE NOT NULL,
  label      text NOT NULL,
  can_borrow boolean NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.adherent_position (
  id    integer PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.holiday (
  date  date PRIMARY KEY,
  label text NOT NULL DEFAULT 'Jour ferie'
);

CREATE TABLE IF NOT EXISTS ils.notice_type (
  id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.periodicity (
  id    text PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.language (
  id    text PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.country (
  id    text PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.city (
  id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.publisher (
  id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.agent_function (
  id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.keyword (
  id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.theme (
  id    text PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.dewey_class (
  code  text PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.diploma (
  id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.discipline (
  id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  label text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.institution (
  id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  label text NOT NULL
);

-- ============================================================================
-- 2. SEPARATED IDENTITY: `ils.adherent` (CARD = adherent_no) & `ils.staff` (RBAC)
--    Unified school auth identifier: school_uid == compteUtilisateur.
--    - `ils.staff.school_uid` is NOT NULL (every staff user MUST be registered
--      in the school auth server).
--    - `ils.adherent.school_uid` is NULLABLE (adherents can borrow & reserve
--      at the desk via `adherent_no` without a school account; for OPAC access
--      they register at the school auth desk and staff link `school_uid`).
--    - If a staff member also borrows books, they have a row in `ils.adherent`
--      with the same `school_uid`.
-- ============================================================================

CREATE TABLE IF NOT EXISTS ils.staff (
  id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  school_uid text NOT NULL UNIQUE
             CHECK (school_uid = btrim(school_uid) AND school_uid <> ''),
  last_name  text NOT NULL,
  first_name text NOT NULL DEFAULT '',
  email      text,
  is_active  boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS staff_school_uid_lower_uq
  ON ils.staff (lower(school_uid));

CREATE TABLE IF NOT EXISTS ils.adherent (
  id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  -- Adherent id == library card number, typed/scanned at the desk. Immutable, never reused.
  -- Generated: <CATEGORY_LETTER>-<YEAR>-<0001..9999>. Legacy adherents keep their old code.
  adherent_no    text UNIQUE CHECK (adherent_no IS NULL OR (adherent_no = upper(btrim(adherent_no)) AND adherent_no <> '')),
  -- Unified school auth identifier (school_uid == compteUtilisateur), NULL until linked for OPAC.
  school_uid     text UNIQUE CHECK (school_uid IS NULL OR (school_uid = btrim(school_uid) AND school_uid <> '')),
  -- Old Oracle ID_ADHERENT. For kind='legacy_placeholder' it is the reused code whose
  -- unattributable past history this row holds (Contract 21.3).
  legacy_code    text,
  kind           text NOT NULL DEFAULT 'adherent'
                 CHECK (kind IN ('adherent', 'legacy_placeholder')),
  last_name      text NOT NULL,
  first_name     text NOT NULL DEFAULT '',
  email          text,
  category_id    text REFERENCES ils.category(id),
  position_id    integer REFERENCES ils.adherent_position(id),
  state_id       integer NOT NULL REFERENCES ils.adherent_state(id),
  merged_into_id bigint REFERENCES ils.adherent(id),
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now(),
  CHECK (kind = 'adherent' OR (school_uid IS NULL AND adherent_no IS NULL AND legacy_code IS NOT NULL))
);

CREATE UNIQUE INDEX IF NOT EXISTS adherent_school_uid_lower_uq
  ON ils.adherent (lower(school_uid)) WHERE school_uid IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS adherent_legacy_code_uq
  ON ils.adherent (legacy_code, kind) WHERE legacy_code IS NOT NULL;
CREATE INDEX IF NOT EXISTS adherent_category_fk_idx    ON ils.adherent (category_id);
CREATE INDEX IF NOT EXISTS adherent_position_fk_idx    ON ils.adherent (position_id);
CREATE INDEX IF NOT EXISTS adherent_state_fk_idx       ON ils.adherent (state_id);
CREATE INDEX IF NOT EXISTS adherent_merged_into_fk_idx ON ils.adherent (merged_into_id) WHERE merged_into_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS adherent_name_trgm_idx      ON ils.adherent USING gin ((last_name || ' ' || first_name) gin_trgm_ops)
  WHERE kind = 'adherent';

-- No `card` table (decision): the card number IS `adherent.adherent_no`.
-- New ids are generated as <CATEGORY_LETTER>-<CREATION_YEAR>-<4-digit counter>, e.g. E-2026-0001.
-- The counter restarts every year per category letter, so ids are never reused.
CREATE TABLE IF NOT EXISTS ils.adherent_counter (
  letter   text    NOT NULL CHECK (letter ~ '^[A-Z]$'),
  year     integer NOT NULL CHECK (year BETWEEN 2000 AND 2999),
  last_seq integer NOT NULL CHECK (last_seq BETWEEN 0 AND 9999),
  PRIMARY KEY (letter, year)
);

CREATE OR REPLACE FUNCTION ils.next_adherent_no(p_category_id text, p_at timestamptz)
RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
  v_letter text;
  v_year   integer := EXTRACT(YEAR FROM p_at AT TIME ZONE 'Africa/Algiers')::integer;
  v_seq    integer;
BEGIN
  SELECT letter INTO v_letter FROM ils.category WHERE id = p_category_id;
  IF v_letter IS NULL THEN
    RAISE EXCEPTION 'Unknown category % : cannot generate adherent id', p_category_id;
  END IF;

  -- Row lock on the counter row serializes concurrent registrations (no duplicate ids).
  INSERT INTO ils.adherent_counter (letter, year, last_seq)
  VALUES (v_letter, v_year, 1)
  ON CONFLICT (letter, year) DO UPDATE SET last_seq = ils.adherent_counter.last_seq + 1
  RETURNING last_seq INTO v_seq;

  IF v_seq > 9999 THEN
    RAISE EXCEPTION 'Adherent id space exhausted for %-%', v_letter, v_year;
  END IF;
  RETURN format('%s-%s-%s', v_letter, v_year, lpad(v_seq::text, 4, '0'));
END;
$$;

-- Auto-assign the id to every new real adherent that has a category and no explicit id.
-- Migrated legacy adherents insert their old card code explicitly (physical cards stay valid).
CREATE OR REPLACE FUNCTION ils.assign_adherent_no()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  IF NEW.kind = 'adherent' AND NEW.adherent_no IS NULL AND NEW.category_id IS NOT NULL THEN
    NEW.adherent_no := ils.next_adherent_no(NEW.category_id, NEW.created_at);
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_adherent_assign_adherent_no ON ils.adherent;
CREATE TRIGGER trg_adherent_assign_adherent_no
  BEFORE INSERT ON ils.adherent
  FOR EACH ROW EXECUTE FUNCTION ils.assign_adherent_no();

-- Staff roles & permissions (ADMIN, CIRCULATION, ACQUISITION; "Adherent" is implicit)
CREATE TABLE IF NOT EXISTS ils.app_role (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  code        text UNIQUE NOT NULL CHECK (code = upper(btrim(code)) AND code <> ''),
  label       text NOT NULL,
  description text
);

CREATE TABLE IF NOT EXISTS ils.permission (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  code        text UNIQUE NOT NULL CHECK (code = lower(btrim(code)) AND code <> ''),
  description text NOT NULL
);

CREATE TABLE IF NOT EXISTS ils.role_permission (
  role_id       bigint NOT NULL REFERENCES ils.app_role(id) ON DELETE CASCADE,
  permission_id bigint NOT NULL REFERENCES ils.permission(id) ON DELETE CASCADE,
  PRIMARY KEY (role_id, permission_id)
);
CREATE INDEX IF NOT EXISTS role_permission_perm_fk_idx ON ils.role_permission (permission_id);

CREATE TABLE IF NOT EXISTS ils.staff_role (
  staff_id   bigint NOT NULL REFERENCES ils.staff(id) ON DELETE CASCADE,
  role_id    bigint NOT NULL REFERENCES ils.app_role(id),
  granted_by bigint REFERENCES ils.staff(id),
  granted_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (staff_id, role_id)
);
CREATE INDEX IF NOT EXISTS staff_role_role_fk_idx       ON ils.staff_role (role_id);
CREATE INDEX IF NOT EXISTS staff_role_granted_by_fk_idx ON ils.staff_role (granted_by) WHERE granted_by IS NOT NULL;

CREATE TABLE IF NOT EXISTS ils.staff_refresh_token (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  staff_id    bigint NOT NULL REFERENCES ils.staff(id) ON DELETE CASCADE,
  family_id   uuid NOT NULL,
  token_hash  bytea UNIQUE NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  expires_at  timestamptz NOT NULL,
  used_at     timestamptz,
  revoked_at  timestamptz,
  replaced_by bigint REFERENCES ils.staff_refresh_token(id),
  created_ip  text,
  CHECK (expires_at > created_at)
);
CREATE INDEX IF NOT EXISTS staff_rt_staff_fk_idx       ON ils.staff_refresh_token (staff_id);
CREATE INDEX IF NOT EXISTS staff_rt_family_idx         ON ils.staff_refresh_token (family_id);
CREATE INDEX IF NOT EXISTS staff_rt_replaced_by_fk_idx ON ils.staff_refresh_token (replaced_by) WHERE replaced_by IS NOT NULL;

CREATE TABLE IF NOT EXISTS ils.adherent_refresh_token (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  adherent_id bigint NOT NULL REFERENCES ils.adherent(id) ON DELETE CASCADE,
  family_id   uuid NOT NULL,
  token_hash  bytea UNIQUE NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  expires_at  timestamptz NOT NULL,
  used_at     timestamptz,
  revoked_at  timestamptz,
  replaced_by bigint REFERENCES ils.adherent_refresh_token(id),
  created_ip  text,
  CHECK (expires_at > created_at)
);
CREATE INDEX IF NOT EXISTS adherent_rt_adherent_fk_idx    ON ils.adherent_refresh_token (adherent_id);
CREATE INDEX IF NOT EXISTS adherent_rt_family_idx         ON ils.adherent_refresh_token (family_id);
CREATE INDEX IF NOT EXISTS adherent_rt_replaced_by_fk_idx ON ils.adherent_refresh_token (replaced_by) WHERE replaced_by IS NOT NULL;

-- `setting` references `staff` for `updated_by`
CREATE TABLE IF NOT EXISTS ils.setting (
  key        text PRIMARY KEY,
  value      jsonb NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by bigint REFERENCES ils.staff(id)
);
CREATE INDEX IF NOT EXISTS setting_updated_by_fk_idx ON ils.setting (updated_by) WHERE updated_by IS NOT NULL;

-- ============================================================================
-- 3. CATALOG (NOTICES, COPIES, AGENTS, PUBLICATIONS, THESES, LISTS)
-- ============================================================================

CREATE TABLE IF NOT EXISTS ils.serial_source (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  title             text NOT NULL,
  pub_date_raw      text,
  pub_year          integer CHECK (pub_year IS NULL OR (pub_year BETWEEN 1400 AND 2100)),
  page_range        text,
  issue_number      text,
  issn              text
);

CREATE TABLE IF NOT EXISTS ils.notice (
  id                       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  cote                     text UNIQUE, -- NULL permitted only for repaired/electronic-only items if any; unique among physical notices
  notice_type_id           bigint NOT NULL REFERENCES ils.notice_type(id),
  periodicity_id           text REFERENCES ils.periodicity(id),
  serial_source_id         bigint REFERENCES ils.serial_source(id),
  dewey_code               text REFERENCES ils.dewey_class(code),
  title                    text NOT NULL,
  subtitle                 text,
  part_number              text,
  key_title                text,
  volume_number            text,
  edition_statement        text,        -- merged from MENTION_EDITION + NOTICE_MENTION_EDITION (longer kept)
  collation_extent         text,
  collation_other          text,
  collation_format         text,
  location                 text,
  summary                  text,
  general_note             text,
  electronic_resource_type text,
  isbn_raw                 text,
  isbn13                   text CHECK (isbn13 IS NULL OR isbn13 ~ '^97[89][0-9]{10}$'),
  issn_raw                 text,
  first_pub_date_raw       text,
  first_pub_year           integer CHECK (first_pub_year IS NULL OR (first_pub_year BETWEEN 1400 AND 2100)),
  search_version           bigint NOT NULL DEFAULT 1 CHECK (search_version >= 1),
  created_at               timestamptz NOT NULL DEFAULT now(),
  updated_at               timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS notice_type_fk_idx          ON ils.notice (notice_type_id);
CREATE INDEX IF NOT EXISTS notice_periodicity_fk_idx   ON ils.notice (periodicity_id) WHERE periodicity_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS notice_serial_source_fk_idx ON ils.notice (serial_source_id) WHERE serial_source_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS notice_dewey_fk_idx         ON ils.notice (dewey_code) WHERE dewey_code IS NOT NULL;
CREATE INDEX IF NOT EXISTS notice_isbn13_idx           ON ils.notice (isbn13) WHERE isbn13 IS NOT NULL;

CREATE TABLE IF NOT EXISTS ils.copy (
  id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  notice_id bigint NOT NULL REFERENCES ils.notice(id),
  copy_no   integer NOT NULL CHECK (copy_no > 0),
  barcode   text NOT NULL UNIQUE CHECK (barcode = btrim(barcode) AND barcode <> ''),
  status    text NOT NULL DEFAULT 'in_library'
            CHECK (status IN ('in_library', 'lost', 'damaged', 'withdrawn')),
  UNIQUE (notice_id, copy_no)
);
-- Composite UNIQUE (notice_id, copy_no) already indexes leading column `notice_id`

CREATE TABLE IF NOT EXISTS ils.agent (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name         text NOT NULL,
  other_part   text,
  is_corporate boolean NOT NULL DEFAULT false
);

CREATE TABLE IF NOT EXISTS ils.notice_agent (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  notice_id   bigint NOT NULL REFERENCES ils.notice(id) ON DELETE CASCADE,
  agent_id    bigint NOT NULL REFERENCES ils.agent(id),
  role        text NOT NULL CHECK (role IN ('primary', 'co_author', 'secondary')),
  function_id bigint REFERENCES ils.agent_function(id),
  position    integer NOT NULL DEFAULT 1 CHECK (position >= 1)
);
CREATE UNIQUE INDEX IF NOT EXISTS notice_agent_natural_uq
  ON ils.notice_agent (notice_id, agent_id, role, COALESCE(function_id, 0));
CREATE INDEX IF NOT EXISTS notice_agent_agent_fk_idx    ON ils.notice_agent (agent_id);
CREATE INDEX IF NOT EXISTS notice_agent_function_fk_idx ON ils.notice_agent (function_id) WHERE function_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS ils.notice_publication (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  notice_id    bigint NOT NULL REFERENCES ils.notice(id) ON DELETE CASCADE,
  city_id      bigint REFERENCES ils.city(id),
  publisher_id bigint REFERENCES ils.publisher(id),
  pub_date_raw text,
  pub_year     integer CHECK (pub_year IS NULL OR (pub_year BETWEEN 1400 AND 2100))
);
CREATE UNIQUE INDEX IF NOT EXISTS notice_publication_natural_uq
  ON ils.notice_publication (notice_id, COALESCE(city_id, 0), COALESCE(publisher_id, 0), COALESCE(pub_date_raw, ''));
CREATE INDEX IF NOT EXISTS notice_pub_city_fk_idx      ON ils.notice_publication (city_id) WHERE city_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS notice_pub_publisher_fk_idx ON ils.notice_publication (publisher_id) WHERE publisher_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS ils.notice_thesis (
  notice_id        bigint PRIMARY KEY REFERENCES ils.notice(id) ON DELETE CASCADE,
  diploma_id       bigint NOT NULL REFERENCES ils.diploma(id),
  institution_id   bigint NOT NULL REFERENCES ils.institution(id),
  discipline_id    bigint NOT NULL REFERENCES ils.discipline(id),
  note             text,
  defense_year_raw text,
  defense_year     integer CHECK (defense_year IS NULL OR (defense_year BETWEEN 1900 AND 2100))
);
CREATE INDEX IF NOT EXISTS notice_thesis_diploma_fk_idx     ON ils.notice_thesis (diploma_id);
CREATE INDEX IF NOT EXISTS notice_thesis_institution_fk_idx ON ils.notice_thesis (institution_id);
CREATE INDEX IF NOT EXISTS notice_thesis_discipline_fk_idx  ON ils.notice_thesis (discipline_id);

CREATE TABLE IF NOT EXISTS ils.collection (
  id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  title    text NOT NULL,
  subtitle text,
  issn     text
);

CREATE TABLE IF NOT EXISTS ils.collection_agent (
  collection_id bigint NOT NULL REFERENCES ils.collection(id) ON DELETE CASCADE,
  agent_id      bigint NOT NULL REFERENCES ils.agent(id),
  PRIMARY KEY (collection_id, agent_id)
);
CREATE INDEX IF NOT EXISTS collection_agent_agent_fk_idx ON ils.collection_agent (agent_id);

CREATE TABLE IF NOT EXISTS ils.notice_collection (
  notice_id          bigint NOT NULL REFERENCES ils.notice(id) ON DELETE CASCADE,
  collection_id      bigint NOT NULL REFERENCES ils.collection(id),
  number_in_series   text,
  PRIMARY KEY (notice_id, collection_id)
);
CREATE INDEX IF NOT EXISTS notice_collection_coll_fk_idx ON ils.notice_collection (collection_id);

CREATE TABLE IF NOT EXISTS ils.notice_language (
  notice_id   bigint NOT NULL REFERENCES ils.notice(id) ON DELETE CASCADE,
  language_id text NOT NULL REFERENCES ils.language(id),
  PRIMARY KEY (notice_id, language_id)
);
CREATE INDEX IF NOT EXISTS notice_language_lang_fk_idx ON ils.notice_language (language_id);

CREATE TABLE IF NOT EXISTS ils.notice_country (
  notice_id  bigint NOT NULL REFERENCES ils.notice(id) ON DELETE CASCADE,
  country_id text NOT NULL REFERENCES ils.country(id),
  PRIMARY KEY (notice_id, country_id)
);
CREATE INDEX IF NOT EXISTS notice_country_country_fk_idx ON ils.notice_country (country_id);

CREATE TABLE IF NOT EXISTS ils.notice_keyword (
  notice_id  bigint NOT NULL REFERENCES ils.notice(id) ON DELETE CASCADE,
  keyword_id bigint NOT NULL REFERENCES ils.keyword(id),
  PRIMARY KEY (notice_id, keyword_id)
);
CREATE INDEX IF NOT EXISTS notice_keyword_kw_fk_idx ON ils.notice_keyword (keyword_id);

CREATE TABLE IF NOT EXISTS ils.notice_theme (
  notice_id bigint NOT NULL REFERENCES ils.notice(id) ON DELETE CASCADE,
  theme_id  text NOT NULL REFERENCES ils.theme(id),
  PRIMARY KEY (notice_id, theme_id)
);
CREATE INDEX IF NOT EXISTS notice_theme_theme_fk_idx ON ils.notice_theme (theme_id);

CREATE TABLE IF NOT EXISTS ils.notice_list (
  id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  kind       text NOT NULL DEFAULT 'curated' CHECK (kind IN ('curated', 'new_acquisitions')),
  label      text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS ils.notice_list_item (
  list_id   bigint NOT NULL REFERENCES ils.notice_list(id) ON DELETE CASCADE,
  notice_id bigint NOT NULL REFERENCES ils.notice(id) ON DELETE CASCADE,
  PRIMARY KEY (list_id, notice_id)
);
CREATE INDEX IF NOT EXISTS notice_list_item_notice_fk_idx ON ils.notice_list_item (notice_id);

-- ============================================================================
-- 4. CIRCULATION (LOANS, PENALTIES, RESERVATIONS) - CONTRACT 5.4
-- ============================================================================

CREATE TABLE IF NOT EXISTS ils.loan (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  adherent_id       bigint NOT NULL REFERENCES ils.adherent(id),
  copy_id           bigint NOT NULL REFERENCES ils.copy(id),
  loaned_at         timestamptz NOT NULL,
  due_on            date NOT NULL,
  loan_days         integer NOT NULL CHECK (loan_days > 0),
  renewals          smallint NOT NULL DEFAULT 0 CHECK (renewals >= 0),
  returned_at       timestamptz,
  late_days         integer CHECK (late_days IS NULL OR late_days >= 0),
  loaned_by         bigint REFERENCES ils.staff(id),
  returned_by       bigint REFERENCES ils.staff(id),
  legacy_etat_duree text,
  CHECK (returned_at IS NULL OR returned_at >= loaned_at)
);
CREATE UNIQUE INDEX IF NOT EXISTS loan_one_open_per_copy ON ils.loan (copy_id) WHERE returned_at IS NULL;
CREATE INDEX IF NOT EXISTS loan_copy_fk_idx        ON ils.loan (copy_id);
CREATE INDEX IF NOT EXISTS loan_open_by_adherent   ON ils.loan (adherent_id) WHERE returned_at IS NULL;
CREATE INDEX IF NOT EXISTS loan_adherent_history   ON ils.loan (adherent_id, loaned_at DESC);
CREATE INDEX IF NOT EXISTS loan_loaned_by_fk_idx   ON ils.loan (loaned_by) WHERE loaned_by IS NOT NULL;
CREATE INDEX IF NOT EXISTS loan_returned_by_fk_idx ON ils.loan (returned_by) WHERE returned_by IS NOT NULL;

CREATE TABLE IF NOT EXISTS ils.penalty (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  adherent_id       bigint NOT NULL REFERENCES ils.adherent(id),
  loan_id           bigint REFERENCES ils.loan(id),
  late_days         integer NOT NULL CHECK (late_days > 0),
  days_per_late_day integer NOT NULL CHECK (days_per_late_day >= 0),
  penalty_days      integer NOT NULL CHECK (penalty_days > 0),
  starts_on         date NOT NULL,
  ends_on           date NOT NULL,
  source            text NOT NULL DEFAULT 'return'
                    CHECK (source IN ('return', 'manual', 'legacy')),
  revoked_at        timestamptz,
  revoked_by        bigint REFERENCES ils.staff(id),
  revoke_reason     text,
  created_at        timestamptz NOT NULL DEFAULT now(),
  CHECK (ends_on >= starts_on)
);
CREATE UNIQUE INDEX IF NOT EXISTS penalty_one_per_loan ON ils.penalty (loan_id) WHERE loan_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS penalty_adherent_fk_idx     ON ils.penalty (adherent_id);
CREATE INDEX IF NOT EXISTS penalty_by_adherent         ON ils.penalty (adherent_id, ends_on) WHERE revoked_at IS NULL;
CREATE INDEX IF NOT EXISTS penalty_revoked_by_fk_idx   ON ils.penalty (revoked_by) WHERE revoked_by IS NOT NULL;

CREATE TABLE IF NOT EXISTS ils.reservation (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  adherent_id       bigint NOT NULL REFERENCES ils.adherent(id),
  notice_id         bigint NOT NULL REFERENCES ils.notice(id),
  created_at        timestamptz NOT NULL DEFAULT now(),
  state             text NOT NULL DEFAULT 'waiting'
                    CHECK (state IN ('waiting', 'ready', 'fulfilled', 'expired', 'cancelled')),
  copy_id           bigint REFERENCES ils.copy(id),
  ready_at          timestamptz,
  hold_expires_at   timestamptz,
  fulfilled_loan_id bigint REFERENCES ils.loan(id),
  closed_at         timestamptz,
  close_reason      text,
  CHECK (state <> 'ready' OR (copy_id IS NOT NULL AND hold_expires_at IS NOT NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS reservation_one_open_per_adherent_notice
  ON ils.reservation (adherent_id, notice_id) WHERE state IN ('waiting', 'ready');
CREATE UNIQUE INDEX IF NOT EXISTS reservation_one_hold_per_copy
  ON ils.reservation (copy_id) WHERE state = 'ready';
CREATE INDEX IF NOT EXISTS reservation_adherent_fk_idx       ON ils.reservation (adherent_id);
CREATE INDEX IF NOT EXISTS reservation_notice_fk_idx         ON ils.reservation (notice_id);
CREATE INDEX IF NOT EXISTS reservation_copy_fk_idx           ON ils.reservation (copy_id) WHERE copy_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS reservation_fulfilled_loan_fk_idx ON ils.reservation (fulfilled_loan_id) WHERE fulfilled_loan_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS reservation_queue                 ON ils.reservation (notice_id, created_at, id) WHERE state = 'waiting';
CREATE INDEX IF NOT EXISTS reservation_expiry                ON ils.reservation (hold_expires_at) WHERE state = 'ready';

-- ============================================================================
-- 5. ACQUISITION
-- ============================================================================

CREATE TABLE IF NOT EXISTS ils.supplier (
  id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name    text NOT NULL,
  address text,
  phone   text,
  email   text
);

CREATE TABLE IF NOT EXISTS ils.purchase_order (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  order_number text UNIQUE NOT NULL CHECK (order_number = btrim(order_number) AND order_number <> ''),
  supplier_id  bigint REFERENCES ils.supplier(id),
  received_on  date,
  total_amount numeric(12, 2) CHECK (total_amount IS NULL OR total_amount >= 0),
  notes        text
);
CREATE INDEX IF NOT EXISTS purchase_order_supplier_fk_idx ON ils.purchase_order (supplier_id) WHERE supplier_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS ils.purchase_order_line (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  purchase_order_id bigint NOT NULL REFERENCES ils.purchase_order(id) ON DELETE CASCADE,
  copy_id           bigint NOT NULL REFERENCES ils.copy(id),
  unit_price        numeric(12, 2) CHECK (unit_price IS NULL OR unit_price >= 0),
  UNIQUE (purchase_order_id, copy_id)
);
CREATE INDEX IF NOT EXISTS purchase_order_line_copy_fk_idx ON ils.purchase_order_line (copy_id);

-- ============================================================================
-- 6. AUDIT LOG (APPEND-ONLY, PARTITIONED BY MONTH)
-- ============================================================================

CREATE TABLE IF NOT EXISTS ils.audit_action (
  id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  code             text UNIQUE NOT NULL,
  label            text NOT NULL,
  legacy_op_id     bigint UNIQUE,
  creates_adherent boolean NOT NULL DEFAULT false
);

CREATE TABLE IF NOT EXISTS ils.audit_log (
  id             bigint GENERATED ALWAYS AS IDENTITY,
  at             timestamptz NOT NULL DEFAULT now(),
  actor_staff_id bigint REFERENCES ils.staff(id),
  action_id      bigint NOT NULL REFERENCES ils.audit_action(id),
  action         text NOT NULL,
  entity_type    text NOT NULL,
  entity_id      text NOT NULL,
  before         jsonb,
  after          jsonb,
  ip             text,
  request_id     text,
  PRIMARY KEY (id, at)
) PARTITION BY RANGE (at);

CREATE INDEX IF NOT EXISTS audit_log_actor_fk_idx  ON ils.audit_log (actor_staff_id) WHERE actor_staff_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS audit_log_action_fk_idx ON ils.audit_log (action_id);
CREATE INDEX IF NOT EXISTS audit_log_entity_idx    ON ils.audit_log (entity_type, entity_id, at DESC);

-- Helper to create a monthly partition idempotently for any timestamp
CREATE OR REPLACE FUNCTION ils.ensure_audit_partition(p_ts timestamptz)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
  v_start timestamptz := date_trunc('month', p_ts AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
  v_end   timestamptz := (date_trunc('month', p_ts AT TIME ZONE 'UTC') + interval '1 month') AT TIME ZONE 'UTC';
  v_name  text        := format('audit_log_%s', to_char(p_ts AT TIME ZONE 'UTC', 'YYYY_MM'));
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'ils' AND c.relname = v_name
  ) THEN
    EXECUTE format(
      'CREATE TABLE ils.%I PARTITION OF ils.audit_log FOR VALUES FROM (%L) TO (%L)',
      v_name, v_start, v_end
    );
  END IF;
END;
$$;

-- Default catch-all partition so out-of-window historical timestamps never fail insertion
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'ils' AND c.relname = 'audit_log_default'
  ) THEN
    CREATE TABLE ils.audit_log_default PARTITION OF ils.audit_log DEFAULT;
  END IF;
END
$$;

-- Append-only guard: blocks UPDATE and DELETE even by schema owner unless migration session explicitly bypasses
CREATE OR REPLACE FUNCTION ils.forbid_audit_mutation()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'ils.audit_log is append-only; % is forbidden', TG_OP;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_log_append_only ON ils.audit_log;
CREATE TRIGGER trg_audit_log_append_only
  BEFORE UPDATE OR DELETE ON ils.audit_log
  FOR EACH ROW EXECUTE FUNCTION ils.forbid_audit_mutation();

-- ============================================================================
-- 7. PLATFORM TABLES (CONTRACT 5.4) & ROLE PRIVILEGES (CONTRACT 5.2)
-- ============================================================================

CREATE TABLE IF NOT EXISTS ils.outbox_message (
  id           uuid PRIMARY KEY,
  topic        text NOT NULL,
  payload      jsonb NOT NULL,
  dedupe_key   text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  available_at timestamptz NOT NULL DEFAULT now(),
  published_at timestamptz,
  attempts     integer NOT NULL DEFAULT 0,
  last_error   text
);
CREATE INDEX IF NOT EXISTS outbox_pending ON ils.outbox_message (available_at) WHERE published_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS outbox_dedupe ON ils.outbox_message (topic, dedupe_key)
  WHERE dedupe_key IS NOT NULL AND published_at IS NULL;

CREATE TABLE IF NOT EXISTS ils.idempotency_key (
  scope           text NOT NULL,
  key             text NOT NULL,
  request_hash    bytea NOT NULL,
  state           text NOT NULL CHECK (state IN ('in_progress', 'completed')),
  response_status integer,
  response_body   jsonb,
  created_at      timestamptz NOT NULL DEFAULT now(),
  expires_at      timestamptz NOT NULL,
  PRIMARY KEY (scope, key)
);

CREATE TABLE IF NOT EXISTS ils.notification (
  id                    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  recipient_adherent_id bigint NOT NULL REFERENCES ils.adherent(id),
  school_uid            text,
  type                  text NOT NULL,
  params                jsonb NOT NULL,
  dedupe_key            text UNIQUE,
  created_at            timestamptz NOT NULL DEFAULT now(),
  acked_at              timestamptz
);
CREATE INDEX IF NOT EXISTS notification_recipient_fk_idx ON ils.notification (recipient_adherent_id);
CREATE INDEX IF NOT EXISTS notification_unacked          ON ils.notification (id) WHERE acked_at IS NULL;

-- Least-privilege grants per Contract section 5.2
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA ils TO ils_api;
REVOKE UPDATE, DELETE ON ils.audit_log FROM ils_api;

GRANT SELECT ON ALL TABLES IN SCHEMA ils TO ils_worker, ils_readonly, ils_backup;
REVOKE SELECT ON ils.staff_refresh_token, ils.adherent_refresh_token FROM ils_readonly;
GRANT INSERT, UPDATE, DELETE ON ils.outbox_message, ils.notification, ils.reservation, ils.idempotency_key TO ils_worker;

COMMIT;
