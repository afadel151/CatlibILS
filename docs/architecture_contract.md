# ILS Architecture Contract v1.0

*Next-Generation Integrated Library System. Baseline for implementation, October 26, 2026. Confidence tags: \[Certain\] hard evidence, \[Likely\] strong inference, \[Guessing\] filling a gap. Words: MUST = contract, SHOULD = default you may override with a written reason, MAY = optional. Items marked (OPEN) wait on information listed in section 23.*

This document defines how the system is built. When code and this document disagree, one of them is wrong and must be fixed on purpose, not by drift.

## 0. Decisions already fixed

These come from your answers and are treated as requirements.

- **D-01 Identity.** The school's permanent ID (`school_uid`, e.g. 202102133) becomes the identity of a person. Card numbers (like `E-122`) are reused by the library and become lookup keys only.
- **D-02 History is not anonymized.** Loan and penalty history stays attached to the person. No retention-based anonymization in v1.
- **D-03 Auth.** Login goes through the school auth server. The app then issues its own JWT with refresh.
- **D-04 Staff and photos.** Staff type a card number at the desk and the adherent profile appears. The photo comes from the school image endpoint, keyed by the encrypted school ID.
- **D-05 Roles.** Admin, Circulation, Acquisition, Adherent. All have accounts in the auth server. Roles are assigned locally.
- **D-06 MARC 21 is a field vocabulary only.** No MARC import or export.
- **D-07 Storage.** Files live on the .NET-managed file system, behind an interface. No S3 store in v1.
- **D-08 Backup.** Built as an interface with a mock implementation. A real implementation comes later.
- **D-09 Notifications.** No email. The school's notification service pulls from an endpoint we expose. Details are agreed with the school team later.
- **D-10 Native install.** PostgreSQL and the other services run natively under systemd. No Docker in production.
- **D-11 Exposure.** The VM exposes only the two or three frontend ports and the API port.
- **D-12 Rate limits.** No global load balancer. A narrow per-session limiter protects only the OPAC's expensive endpoints (section 16).
- **D-13 Pilot scale.** 100-200 useful notices first. PDFs and images are fetched manually for tests. Production PDFs come only from legal sources.
- **D-14 Model server.** Embeddings, LLM and summaries are optional and arrive when a capable workstation exists. Everything is built so the system works without them.
- **D-15 Penalties.** Each late return creates an independent penalty. A user can borrow again when all penalties have ended (section 6.4).
- **D-16 Idempotency is a first-class requirement** (section 7).
- **D-17 RabbitMQ** stays, with a defined and limited role (section 8).
- **D-18 The Circulation logic of the mini-project is the baseline.** It changes only where this document says so.

## 1. Blocking dependencies and working assumptions

### 1.1 Blocking dependencies

- **B-1 What the auth server returns. (OPEN)** Your mock returns only `compteUtilisateur`, a login name. D-01 needs the permanent school ID. Section 4.2 lists exactly what to ask the auth developer for, since they offered to build endpoints.
- **B-2 Notification pull contract. (OPEN)** Section 17 defines our side. The school team must confirm authentication, polling interval and payload.
- **B-3 HTTP or HTTPS on campus. (OPEN)** It decides the cookie `Secure` flag and whether a TLS terminator is needed. The code reads this from configuration (section 3.3).
- **B-4 The service layer. (OPEN)** You uploaded controllers only. The real rules live in `PretService`, `PenaliteAdherentService`, `ReservationService`, `NoticeService` and `AdherentService`. Section 6 encodes your stated rules and MUST be checked against those services before coding.

### 1.2 Working assumptions

Each is marked so you can overturn it.

- **A-1** `ETAT_DUREE` in `PRET` ('F' by default) is a renewal flag. Its exact meaning is OPEN.
- **A-2** `PARAMETRES_CATLIB_PRET.DUREE_RESERVATION` is the reservation hold length. The unit is OPEN. Your spec says 48 hours.
- **A-3** Late days are counted in calendar days between the due date and the return date.
- **A-4** Weekend days are configurable. The current rule "add a day while the date is a weekend or holiday" uses that setting.
- **A-5** The old `PENALITE` table (category, late days to penalty days) is replaced by one multiplier per category, as you described: normal users get 7 penalty days per late day. If the old table has several rows per category that encode steps, tell me before migrating.
- **A-6** `NOTICE.COTE` identifies a notice and is unique. `EXEMPLAIRE.COTE` links copies to it, and `ID_EXEMPLAIRE` is `COTE/<n>`. Migration profiling must confirm uniqueness.

## 2. System topology

### 2.1 Components

- **OPAC app (Nuxt 4, SSR).** Public catalogue, search, chatbot, online reading, and the logged-in user area.
- **Staff app (Nuxt 4).** One app with role-gated modules: administration, circulation, acquisition.
- **API (.NET 10, ASP.NET Core).** The only entry point for browsers.
- **Worker (.NET 10 Generic Host).** Background processing. Detailed in section 9.
- **PostgreSQL.** The only source of truth.
- **Elasticsearch.** A derived search index, rebuildable at any time.
- **RabbitMQ.** Delivery of pipeline jobs between the Worker and Python (section 8).
- **Blob store.** A directory tree managed by .NET (section 11).
- **Python workers (uv project).** Stateless extraction, OCR, chunking and embedding.
- **Model server (later).** An OpenAI-compatible HTTP service on the school workstation.

### 2.2 Rules of ownership

1. Only the API and the Worker write to PostgreSQL.
2. Only the Worker writes to Elasticsearch.
3. Python never touches PostgreSQL or Elasticsearch. It reads and writes blobs and talks to RabbitMQ.
4. Every effect that crosses a system boundary (indexing, notifications, queue publishing) is recorded first in the PostgreSQL outbox, in the same transaction as the business change.
5. PostgreSQL decides the truth. If PostgreSQL and any other system disagree, PostgreSQL wins and the other is rebuilt.

### 2.3 Deployment on the school VM

- Ubuntu LTS, one VM. Every service is a systemd unit running as a dedicated non-login OS user `ils`.
- **Exposed ports:** OPAC, Staff, API. Suggested 3000, 3001 and 5000, but they are configuration.
- **Bound to 127.0.0.1 only:** PostgreSQL, Elasticsearch, RabbitMQ (AMQP and management), Python health ports.
- **Firewall (ufw):** deny inbound by default, allow only the three exposed ports and SSH from admin addresses.
- **Layout:**
  - `/opt/ils/{api,worker,opac,staff,py}` for releases
  - `/var/lib/ils/blobs` for files
  - `/var/log/ils` for logs
  - `/etc/ils/*.env` for configuration and secrets, mode 0600, owner `ils`
- **Release method:** publish self-contained .NET builds and `nuxt build` output, then switch a `current` symlink and restart the unit. Keep the previous release for instant rollback.
- **Environments:** dev (your machine), test (a copy of production data, refreshed by restore) and production. Never test against production.

## 3. Technology choices and justification

### 3.1 Modular monolith, not microservices

One API solution with modules (Identity, Catalog, Circulation, Acquisition, Digital, Search, Platform) and one Worker host sharing the same domain and infrastructure libraries.

- **Why:** one team, one VM, one database. Microservices would add network failure modes and deployment cost for no benefit at your scale.
- **Cost:** modules can become tangled. Mitigate with one rule: a module reaches another only through its public interface, never its tables.

### 3.2 Docker: not in production

- **Decision:** production runs native packages under systemd. Developers MAY use docker compose locally so everyone has the same Postgres, Elasticsearch and RabbitMQ.
- **Why not production Docker:** \[Certain\] the I/O overhead of a container on a Linux volume is small, so that is not the main reason. The reasons that decide it are that you have one VM, backups and WAL archiving are simpler against a native Postgres, there is one less layer to debug, and school operators know systemd.
- **What to give up:** reproducible images. Compensate with pinned versions and a written install runbook (section 20).

### 3.3 Reverse proxy: not required in v1

- **What it would do:** terminate TLS in one place, give one origin and port, add the client IP header, buffer slow clients.
- **Why you can skip it:** you expose three ports. The browser talks to the API directly (CORS allowlist for the two Nuxt origins). Kestrel can read the real client IP itself, because nothing sits in front of it. That matters for `ipClient` in the auth protocol.
- **Where it will hurt:** \[Likely\] if the network policy later requires HTTPS on all three apps, the Nuxt Node server is the awkward one to give a certificate. A proxy (Caddy or nginx) then makes TLS uniform.
- **Contract:** the code MUST NOT assume a proxy or its absence. The base URL of each app comes from configuration. Forwarded-header handling is off by default and enabled only with an explicit trusted-proxy list.
- **Cookie `Secure` flag:** configuration key `Auth:CookieSecure`. It MUST be true as soon as HTTPS exists. Over plain HTTP, the refresh cookie travels in clear text on the campus network. Decide this under B-3.

### 3.4 PostgreSQL native, version 17 or 18 from the PGDG repository

- Chosen over staying on Oracle 11g (unsupported, in your own words not ready for the new system).
- Managed with EF Core migrations plus raw SQL for features EF cannot express (partial unique indexes, exclusion constraints). The API does not auto-migrate in production. Migrations run as a deployment step with a separate owner role.

### 3.5 Elasticsearch 9.x, single node

- Chosen for multilingual analyzers (Arabic, French, English), autocomplete, and later hybrid keyword plus vector search in one engine. That removes the need for a separate vector database.
- Security stays on (the default), bound to localhost, with an API key for the Worker.
- Single node means no replicas. Safety comes from rebuilding, not redundancy (section 12.5).

### 3.6 Files on the file system

- Behind `IBlobStore` (section 11) so a future S3 store is a new class, not a rewrite.
- MinIO is dropped because its community edition is no longer maintained.

### 3.7 RabbitMQ

Section 8 justifies it and limits what it may carry.

### 3.8 Python workers

Section 10. They are consumer processes, not web servers.

### 3.9 Nuxt 4

- Two apps (OPAC and Staff) sharing a Nuxt layer for the UI kit, API client, i18n and auth handling.
- Three staff apps were reduced to one because the roles share layout and login, and three pipelines add maintenance with no security gain. Authorization is enforced by the API, never by hiding menus.

### 3.10 Model server (later)

Behind `ILlmClient` and `IEmbeddingClient` with an OpenAI-compatible protocol. Feature flags default to off (section 14).

## 4. Identity, authentication and authorization

### 4.1 The auth server as it exists

From your mock and the old `AuthController`:

1. App calls `RequestAuth(idApp, key, compteUtilisateur, ipClient)` and receives an `idRequest`.
2. The browser is sent to `Login?IdRequest=...`.
3. After login, the auth server redirects the browser to the app with `AuthToken` in the query string.
4. The app calls `CheckAuthToken(idApp, token)` server to server and receives the account.
5. `Logout(compteUtilisateur, ipClient)` ends the session.

### 4.2 What to request from the auth developer

They offered to build endpoints. This is the exact list, in priority order:

- **A1. `CheckAuthToken` returns JSON.** It MUST contain the permanent `uid` and the `compte`. It SHOULD contain `nom`, `prenom`, `category`, `status` and an optional `email`.
- **A2. Directory search for staff.** `GET persons?query=<name>` returns `uid`, `nom`, `prenom`, `category`, `status`. It needs a service credential. This powers the desk linking flow (section 4.5).
- **A3. Directory lookup.** `GET persons/{uid}` and `GET persons?compte=<compte>`. The second is the fallback if A1 cannot carry `uid`.
- **A4. Token properties.** State the token lifetime and whether it is single-use.
- **A5. Secret handling.** The `key` MUST be accepted in a header or POST body, not only in the URL. Today it appears in the query string and in logs.
- **A6. (Optional) Change feed.** `GET persons/changes?since=` for new and departed people. It lets us flag stale accounts.
- **A7. Photo endpoint** (exists). Document the key and IV handling, and the URL contract.

If A1 and A3 are both impossible, the whole identity design in D-01 fails. This is the single most important question to put to the auth team.

### 4.3 Login flow in the new system

1. The browser opens `GET /api/auth/login`. The API calls `RequestAuth` with its app ID and secret and the client IP, then redirects the browser to the auth server login page.
2. The auth server redirects to `GET /api/auth/response?AuthToken=...`.
3. The API calls `CheckAuthToken` server to server, then immediately redirects the browser to the app. No token remains in the URL.
4. The API finds or creates the person by `school_uid` (section 4.5), reads local roles, and issues:
   - **Access token:** a JWT valid 10-15 minutes. The frontend keeps it in memory only, never in localStorage or a readable cookie.
   - **Refresh token:** random 256-bit, sent as an httpOnly cookie with `SameSite=Lax`, limited to the path `/api/auth/refresh`. Stored hashed in `refresh_token`. Rotated on every use, with reuse detection that revokes the whole family.
5. The access token carries: `sub` (person id), `uid`, `roles`, `jti`, `exp`. It carries no personal data beyond that.
6. Logout revokes the refresh family and calls the auth server's `Logout`.

**Why not cookie-only sessions:** an access token in an Authorization header means API calls need no CSRF protection. Only the refresh endpoint uses a cookie, and it is protected by `SameSite`, a custom header requirement and an origin check.

&#91;Likely\] With one API on one VM, opaque server-side sessions would be simpler and instantly revocable. The JWT design is kept because it is your requirement.

### 4.4 Authorization

- Policies are default-deny. Every endpoint states its policy, so no controller is left implicitly open.
- **Roles** (stored in `person_role`): `ADMIN`, `CIRCULATION`, `ACQUISITION`. Every authenticated person is an adherent implicitly.
- **Self-service rule:** an adherent can read and act only on their own person id. The id comes from the token, never from a request parameter.
- Staff are also persons, so a staff member can also borrow.
- Admin implies no other role. Grant roles explicitly.

### 4.5 Linking people, cards and the school ID

**Data model.** `person` (surrogate id, nullable unique `school_uid`), `card` (code, person, validity window). A card code is unique only among **active** cards.

**First login.** A person logging in with an unknown `school_uid` gets a `person` row created automatically from directory data (status `no_card`). They can search, use the wishlist and read online. They cannot borrow.

**Desk flows**, all by staff, all audited:

- **F1 Link a legacy adherent.** Staff types the card number. The system finds the legacy person (no `school_uid`) and shows the old name. Staff searches the directory (A2), compares the **photo** with the person at the desk, and confirms. The system sets `school_uid`. If a self-created person with that `school_uid` already exists, the system merges the legacy row into it (`merge_person`: move cards, loans, penalties, reservations, wishlist, and mark the source `merged_into_id`).
- **F2 Issue a card to a new person.** Staff selects the person from the directory, types the card number, and the system creates the card. If that code is active on someone else, the system asks staff to retire the old card first: `valid_to = now`, with a reason (left school, lost, replaced).
- **F3 Retire a card.** Sets `valid_to`. History is untouched, because it hangs on the person, not the code.

**Hints, never automatic matching.** The auth team MAY supply a one-time export (uid, name, category). The system uses it only to suggest matches in the desk UI. Staff always confirm against the photo.

### 4.6 The desk lookup

`GET /api/circulation/card/{code}` returns the profile (name, category, state, quota used, active loans, active penalties, reservations ready) and a photo URL.

- **Photo URL:** the API builds the encrypted school image URL itself and serves `GET /api/people/{id}/photo` as a small cached proxy (10 minutes). The AES key and IV never reach the browser.
- It goes behind `IPhotoProvider` with a mock implementation backed by a local folder.
- Card codes are normalized (trim, upper-case) before lookup.

### 4.7 Mock auth hardening

- The mock controller MUST live in a test-only project or behind a compile symbol. It MUST NOT exist in a production build, because \[Certain\] `CheckAuthToken` accepts any string starting with `MOCK_TOKEN_`, so "ignored" is not enough.
- `AuthSettings:UseMock` defaults to false. A startup check fails if it is true outside the Development environment.

## 5. Database design (PostgreSQL)

The DDL below is illustrative and defines the constraints the schema MUST enforce. It does not include ORM mappings, triggers or seed data. Those are written during implementation and MUST preserve every constraint shown.

### 5.1 Conventions

- **Types:** `text` instead of `varchar(n)` unless a business length limit exists. `timestamptz` for instants, always stored in UTC. `date` for business dates (due dates, penalty end dates) interpreted in the library timezone, set by `setting` key `library.timezone` (an IANA name).
- **Keys:** `bigint GENERATED ALWAYS AS IDENTITY` for domain tables. UUIDv7 (`Guid.CreateVersion7()`) generated by the app for messaging and idempotency tables.
- **Notice ids are preserved** from Oracle so nothing that references them breaks. After migration, restart each identity sequence above its maximum.
- **Foreign keys:** every relationship has a real FK, and every FK column gets an index, because PostgreSQL does not create one automatically.
- **Soft state, not deletes,** for anything that has history: penalties are revoked, cards are closed, people are merged or marked left.
- **Extensions:** `pg_trgm` and `unaccent` (name search at the desk), `pgcrypto` only if needed.
- **Naming:** English snake\_case. The French business terms stay in comments and in the migration map (5.3), so nobody has to guess what `cote` or `exemplaire` became.

### 5.2 Database roles

This fixes the "poor user management" problem of the old database.

- `ils_owner`: owns the schema and runs migrations. Used only by the deploy step.
- `ils_api`: DML on business tables. No DDL. No UPDATE or DELETE on `audit_log`.
- `ils_worker`: DML on pipeline, outbox, notification and statistics tables. Read on the rest.
- `ils_readonly`: SELECT for ad-hoc statistics and developers. No access to `refresh_token`.
- `ils_backup`: read-only role for dumps.
- `pg_hba.conf`: `scram-sha-256` only, and only from `127.0.0.1`. No application uses the `postgres` superuser.

### 5.3 Old to new migration map

Old Oracle tables, then what they become.

**People and access**

- `ADHERENT` becomes `person` plus one active `card`. The old `ID_ADHERENT` (the card code) goes into `card.code`. `school_uid` stays empty until linked (section 4.5). `ETAT_ADHERENT`, `POSITION` and `CATEGORIE` become lookups with real FKs.
- `ADMIN` and `UTILISATEUR` become `person` rows with `person_role`. **The password columns are not migrated.** Authentication belongs to the auth server. The old `COMPTE` goes to `person.compte`.
- `HISTORIQUE_AUTH` and `OPERATION` become `audit_log` rows. `OPERATION` is kept as a lookup in the `legacy` schema until its values are reviewed.

**Circulation**

- `PRET` and `HISTORIQUE_PRET` become one table, `loan`. Open loans have `returned_at IS NULL`. History is a state, not a second table, so a return never moves rows between tables.
- `EXEMPLAIRE` becomes `copy`. Its `ID_EXEMPLAIRE` (`COTE/<n>`) is kept as `copy.barcode`. The notice link is derived from the cote. **The "on loan" copy state is dropped:** availability is computed from `loan` and `reservation`, which removes the double write the old PretController performed.
- `RESERVATION` (adherent, cote, time) becomes `reservation` in state `waiting`, with `notice_id` resolved from the cote.
- `PENALITE_ADHERENT`, `HISTORIQUE_PENALITE_ADHERENT` and `COPIE_HISTO_PENALITE_ADHERENT` become `penalty` rows (`source = legacy`). `PENALITE_ADHERENT_TEMP` is inspected, then dropped.
- `PENALITE` plus `CATEGORIE` become `category` with a `penalty_days_per_late_day` column (see A-5).
- `PARAMETRES_CATLIB_PRET` becomes `setting` rows. `JOURS_FERIES` becomes `holiday`.

**Catalog**

- `NOTICE` becomes `notice`. The derived flags `NBR_EXEMPLE`, `EXEMPLAIRE_EXISTE`, `IS_INDEXED` and `ACCESSIBILITE` are dropped and computed.
- `MENTION_RESPONSABILITE` becomes `agent` (name, other part, corporate flag).
- `AUTEUR`, `CO_AUTEUR` and `AUTEUR_SECONDAIRE` become one table, `notice_agent(notice_id, agent_id, role, function_id, position)`.
- `NOTICE_EDITION` becomes `notice_publication` (city, publisher, date text, parsed year).
- `MENTION_EDITION` and `NOTICE_MENTION_EDITION` both hold an edition statement. They merge into `notice.edition_statement`, keeping the longer value.
- `NOTICE_DIP_DIS_ETAB` becomes `notice_thesis` (one per notice). `SOURCE_ARTICLE` becomes `serial_source`.
- `COLLECTION`, `NOTICE_COLLECTION` and `MENTION_RES_COLLECTION` become `collection` with link tables.
- `NOTICE_LANGUE`, `PAYS_PUBLICATION`, `NOTICE_MOT_CLE` and `NOTICE_THEME` become link tables with real FKs.
- `TABLE_CDD` becomes `dewey_class`. `SELECTION` and `SELECTION_NOTICE` become `notice_list` and `notice_list_item`. `NEWACQUIS` becomes a list of kind `new_acquisitions`.
- **Not migrated:** `TERME`, `TERME_EXACT`, `NOTICE_TERME`, `NOTICE_TERME_EXACT` and `MOTS_VIDES`. They are a home-made full-text index that Elasticsearch replaces. They are archived in the `legacy` schema, not used.

**Acquisition**

- `FOURNISSEUR` becomes `supplier`. `COMMANDE` becomes `purchase_order`, `AQUISITION` becomes `purchase_order_line` (copy, unit price). Prices stored as text in the old schema (`PRIX_UNITAIRE`, `MONTANT_GLOBAL` as `VARCHAR`) are converted to `numeric(12,2)` with a rejection report for values that do not parse.

### 5.4 Core tables with their constraints

**People, cards, categories**

```sql
CREATE TABLE category (
  id            text PRIMARY KEY,                -- 'E', 'P', ...
  label         text NOT NULL,
  max_loans     integer NOT NULL CHECK (max_loans >= 0),
  loan_days     integer NOT NULL CHECK (loan_days > 0),
  penalty_days_per_late_day integer NOT NULL CHECK (penalty_days_per_late_day >= 0)
);

CREATE TABLE person_state (            -- from ETAT_ADHERENT
  id integer PRIMARY KEY, code text UNIQUE NOT NULL, label text NOT NULL,
  can_borrow boolean NOT NULL
);

CREATE TABLE person (
  id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  school_uid     text UNIQUE,                    -- NULL until linked
  kind           text NOT NULL DEFAULT 'person' CHECK (kind IN ('person','legacy_placeholder')),
  compte         text UNIQUE,                    -- auth login name (staff)
  last_name      text NOT NULL,
  first_name     text NOT NULL DEFAULT '',
  email          text,
  category_id    text REFERENCES category(id),
  position_id    integer REFERENCES person_position(id),
  state_id       integer NOT NULL REFERENCES person_state(id),
  merged_into_id bigint REFERENCES person(id),
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now(),
  CHECK (kind = 'person' OR school_uid IS NULL)
);

CREATE TABLE card (
  id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  code       text NOT NULL CHECK (code = upper(btrim(code)) AND code <> ''),
  person_id  bigint NOT NULL REFERENCES person(id),
  valid_from timestamptz NOT NULL DEFAULT now(),
  valid_to   timestamptz,
  end_reason text,
  CHECK (valid_to IS NULL OR valid_to >= valid_from)
);
CREATE UNIQUE INDEX card_one_active_per_code   ON card (code)      WHERE valid_to IS NULL;
CREATE UNIQUE INDEX card_one_active_per_person ON card (person_id) WHERE valid_to IS NULL;
```

`kind = 'legacy_placeholder'` rows are described in section 21.3. They stand in for unknown past holders of a code so every historical loan keeps a valid foreign key. They are excluded from every people search.

**Copies, loans, penalties, reservations**

```sql
CREATE TABLE copy (
  id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  notice_id bigint NOT NULL REFERENCES notice(id),
  copy_no   integer NOT NULL,
  barcode   text NOT NULL UNIQUE,                -- 'COTE/3' (old ID_EXEMPLAIRE)
  status    text NOT NULL DEFAULT 'in_library'
            CHECK (status IN ('in_library','lost','damaged','withdrawn')),
  UNIQUE (notice_id, copy_no)
);

CREATE TABLE loan (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  person_id    bigint NOT NULL REFERENCES person(id),
  copy_id      bigint NOT NULL REFERENCES copy(id),
  loaned_at    timestamptz NOT NULL,
  due_on       date NOT NULL,
  loan_days    integer NOT NULL,                 -- snapshot of category.loan_days
  renewals     smallint NOT NULL DEFAULT 0,
  returned_at  timestamptz,
  late_days    integer CHECK (late_days >= 0),
  loaned_by    bigint REFERENCES person(id),
  returned_by  bigint REFERENCES person(id),
  legacy_etat_duree text,                        -- old PRET.ETAT_DUREE, kept until A-1 is settled
  CHECK (returned_at IS NULL OR returned_at >= loaned_at)
);
CREATE UNIQUE INDEX loan_one_open_per_copy ON loan (copy_id)   WHERE returned_at IS NULL;
CREATE INDEX loan_open_by_person      ON loan (person_id)      WHERE returned_at IS NULL;
CREATE INDEX loan_person_history      ON loan (person_id, loaned_at DESC);

CREATE TABLE penalty (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  person_id         bigint NOT NULL REFERENCES person(id),
  loan_id           bigint REFERENCES loan(id),  -- NULL for legacy rows
  late_days         integer NOT NULL CHECK (late_days > 0),
  days_per_late_day integer NOT NULL,            -- snapshot of the category rule
  penalty_days      integer NOT NULL CHECK (penalty_days > 0),
  starts_on         date NOT NULL,               -- return date
  ends_on           date NOT NULL,               -- computed, section 6.4
  source            text NOT NULL DEFAULT 'return' CHECK (source IN ('return','manual','legacy')),
  revoked_at        timestamptz, revoked_by bigint REFERENCES person(id), revoke_reason text,
  created_at        timestamptz NOT NULL DEFAULT now(),
  CHECK (ends_on >= starts_on)
);
CREATE UNIQUE INDEX penalty_one_per_loan ON penalty (loan_id) WHERE loan_id IS NOT NULL;
CREATE INDEX penalty_by_person ON penalty (person_id, ends_on) WHERE revoked_at IS NULL;

CREATE TABLE reservation (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  person_id         bigint NOT NULL REFERENCES person(id),
  notice_id         bigint NOT NULL REFERENCES notice(id),
  created_at        timestamptz NOT NULL DEFAULT now(),
  state             text NOT NULL DEFAULT 'waiting'
                    CHECK (state IN ('waiting','ready','fulfilled','expired','cancelled')),
  copy_id           bigint REFERENCES copy(id),  -- the held copy while ready
  ready_at          timestamptz,
  hold_expires_at   timestamptz,
  fulfilled_loan_id bigint REFERENCES loan(id),
  closed_at         timestamptz, close_reason text,
  CHECK (state <> 'ready' OR (copy_id IS NOT NULL AND hold_expires_at IS NOT NULL))
);
CREATE UNIQUE INDEX reservation_one_open_per_person_notice
  ON reservation (person_id, notice_id) WHERE state IN ('waiting','ready');
CREATE UNIQUE INDEX reservation_one_hold_per_copy ON reservation (copy_id) WHERE state = 'ready';
CREATE INDEX reservation_queue  ON reservation (notice_id, created_at, id) WHERE state = 'waiting';
CREATE INDEX reservation_expiry ON reservation (hold_expires_at)           WHERE state = 'ready';
```

The partial unique indexes are the last line of defense. They make double checkout, double holds and duplicate reservations impossible even if application code has a bug.

**Platform tables**

```sql
CREATE TABLE outbox_message (
  id           uuid PRIMARY KEY,                 -- UUIDv7 from the app
  topic        text NOT NULL,                    -- 'search.notice.changed', 'pipeline.job.requested', ...
  payload      jsonb NOT NULL,
  dedupe_key   text,                             -- coalesces pending duplicates
  created_at   timestamptz NOT NULL DEFAULT now(),
  available_at timestamptz NOT NULL DEFAULT now(),
  published_at timestamptz,
  attempts     integer NOT NULL DEFAULT 0,
  last_error   text
);
CREATE INDEX outbox_pending ON outbox_message (available_at) WHERE published_at IS NULL;
CREATE UNIQUE INDEX outbox_dedupe ON outbox_message (topic, dedupe_key)
  WHERE dedupe_key IS NOT NULL AND published_at IS NULL;

CREATE TABLE idempotency_key (
  scope           text NOT NULL,                 -- 'person:42'
  key             text NOT NULL,
  request_hash    bytea NOT NULL,                -- SHA-256 of method + path + body
  state           text NOT NULL CHECK (state IN ('in_progress','completed')),
  response_status integer, response_body jsonb,
  created_at      timestamptz NOT NULL DEFAULT now(),
  expires_at      timestamptz NOT NULL,
  PRIMARY KEY (scope, key)
);

CREATE TABLE notification (
  id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  recipient_person_id bigint NOT NULL REFERENCES person(id),
  school_uid          text,                      -- snapshot for the school platform
  type                text NOT NULL,
  params              jsonb NOT NULL,
  dedupe_key          text UNIQUE,               -- 'reservation_ready:123'
  created_at          timestamptz NOT NULL DEFAULT now(),
  acked_at            timestamptz
);
CREATE INDEX notification_unacked ON notification (id) WHERE acked_at IS NULL;
```

### 5.5 Other tables (columns that must exist)

- **`person_role`**: `person_id`, `role` (`ADMIN`, `CIRCULATION`, `ACQUISITION`), `granted_by`, `granted_at`. Unique on (person, role).
- **`refresh_token`**: `id`, `person_id`, `family_id`, `token_hash`, `created_at`, `expires_at`, `used_at`, `revoked_at`, `replaced_by`, `created_ip`.
- **`audit_log`**: append only. `id`, `at`, `actor_person_id`, `action`, `entity_type`, `entity_id`, `before jsonb`, `after jsonb`, `ip`, `request_id`. Written in the same transaction as the change.
- **`setting`**: `key`, `value jsonb`, `updated_at`, `updated_by`. Keys include `library.timezone`, `calendar.weekend_days`, `reservation.hold_hours`, `loan.max_renewals`.
- **`holiday`**: `date` (primary key), `label`.
- **`blob`**: `id uuid`, `key`, `sha256`, `size`, `mime`, `kind`, `created_at`, `deleted_at`. The file system holds bytes. This table is the index.
- **`digital_object`**: `id`, `notice_id`, `blob_id`, `kind` (`pdf`, `epub`, `scan_set`), `source` (`manual_upload`, `open_access`), `source_url`, `license`, `match_status` (`unverified`, `exact`, `other_edition`, `partial`), `verified_by`, `verified_at`, `language`, `page_count`, `access_level` (0 staff only, 1 logged in, 2 anyone on campus), `state` (section 13).
- **`ingest_job`** and **`ingest_stage_run`**: pipeline state (section 13). Unique on (job, stage, attempt).
- **`metadata_proposal`**: extracted values awaiting staff review.
- **`reading_session`** and **`reading_log`**: per-session page budgets and a trace of every page served (section 15).
- **`wishlist_item`**: `person_id`, `notice_id`, `created_at`.
- **`scheduled_job_run`**: name, started, finished, status, message.
- **`backup_run`**: scope, started, finished, status, location, size, verified\_at.
- **`notice`**: the old `NOTICE` columns with fixes (section 5.6) plus `search_version bigint`, bumped on every change and used as the Elasticsearch external version.

### 5.6 Cleanup rules applied during migration

- Types aligned: `ID_CATEGORIE` is `varchar(100)` in `ADHERENT` but `varchar(10)` in `CATEGORIE`. `COTE` is 25 characters in `NOTICE` but 15 in `EXEMPLAIRE`. Both normalize to `text`, and values longer than the target are reported, never truncated silently.
- `DATE_1ER_PUB`, `DATE_EDITION` and `ANNE_SOUTENANCE` are text. Keep the raw value and add a parsed `*_year` integer, with a report of the unparseable ones.
- `ISBN` is `varchar(255)` and may hold several or malformed values. Keep the raw text, and add `isbn13` (validated and normalized) used for lookup and matching.
- `RESUME` was limited to 2048 characters. The new column is unlimited, but check whether existing values were truncated.
- Foreign keys that were disabled or missing (`AUTEUR`, `CO_AUTEUR`, `AUTEUR_SECONDAIRE`, `NOTICE_LANGUE`, `NOTICE_MOT_CLE`, `NOTICE_TERME`, `PAYS_PUBLICATION`, `NOTICE_DIP_DIS_ETAB`, `NOTICE_THEME`, `PRET`, `EXEMPLAIRE`, `ADHERENT`, `RESERVATION`) are validated by an orphan report before the new FK is created. A human decides each orphan: delete, repair, or archive to `legacy`.
- Old `PENALITE_ADHERENT` allowed one row per adherent. The new `penalty` table allows many (D-15).

## 6. Circulation contract

This encodes your stated rules on top of the mini-project's flow. B-4 applies: check it against the service layer before coding.

### 6.1 Principles

- **One transaction per action.** Checking eligibility, writing the loan, updating reservations, writing the audit row, and queueing notifications all commit together or not at all.
- **Availability is derived.** A copy is available when its status is `in_library`, it has no open loan, and it is not the held copy of a `ready` reservation.
- **Business refusals are not HTTP 200.** The mini-project returned 200 with `Done = false`. The new API returns `409` or `422` with a machine-readable code (RFC 7807 `problem+json`), so the frontend and the idempotency layer can tell success from refusal.
- **Time:** instants in UTC. Dates are business dates in the library timezone.

### 6.2 Borrow eligibility, in this order

Each failed check returns a distinct code.

1. `PERSON_NOT_FOUND` or `NO_ACTIVE_CARD`.
2. `PERSON_BLOCKED`: the person's state has `can_borrow = false`.
3. `ACTIVE_PENALTY`: any penalty with `revoked_at IS NULL` and `ends_on > today`. The response includes the latest `ends_on`.
4. `QUOTA_EXCEEDED`: open loans reached `category.max_loans`.
5. `ALREADY_BORROWED_NOTICE` (assumed from the old `CheckNotice`, B-4).
6. `COPY_NOT_AVAILABLE` or `COPY_HELD_FOR_OTHER` (the copy is the held copy of someone else's `ready` reservation).

### 6.3 Borrow transaction

1. Lock the person row (`SELECT ... FOR UPDATE`). This serializes concurrent borrows by the same person so the quota cannot be raced.
2. Lock the copy row.
3. Re-check 6.2 inside the transaction.
4. Insert `loan` with `due_on` = business date + `category.loan_days`, and snapshot `loan_days`. If that date falls on a weekend or holiday it moves to the next open day (OPEN, A-7: confirm against the old service).
5. If the person holds a `ready` reservation on this copy, mark it `fulfilled` with `fulfilled_loan_id`.
6. Write the audit row and any outbox events. Commit.

The unique index `loan_one_open_per_copy` makes a second simultaneous loan of the same copy fail even if step 2 were skipped by mistake.

### 6.4 Return and penalty

1. Lock the loan row. If it is already returned, return the same successful result (domain-level idempotency).
2. Set `returned_at`, `returned_by`, and `late_days = max(0, return_date - due_on)` in calendar days (A-3).
3. If `late_days > 0`:
   - `penalty_days = late_days x category.penalty_days_per_late_day`. Example: 3 late days with a multiplier of 7 gives 21 penalty days.
   - `candidate = return_date + penalty_days`.
   - While `candidate` is a configured weekend day or a `holiday`, add one day.
   - `ends_on = candidate`. Insert a `penalty` row with the snapshot of the multiplier.
4. Penalties are independent. The person can borrow again when no penalty has `ends_on > today`, which means after the latest `ends_on`.
5. Hand the copy to the reservation queue (6.5), or leave it available.

**Worked example** with Saturday and Sunday as the weekend. A loan is due Monday 2026-11-02 and returned Thursday 2026-11-05. `late_days = 3`. With multiplier 7, `penalty_days = 21`. `candidate = 2026-11-26`, a Thursday, so `ends_on = 2026-11-26`. If the candidate were a Saturday, `ends_on` would roll to the Monday.

**Admin revoke:** `POST /api/penalties/{id}/revoke` sets `revoked_at`, `revoked_by` and `revoke_reason` and writes an audit row. The old hard delete of `PENALITE_ADHERENT` is removed.

**Renewal:** allowed when `renewals < loan.max_renewals`, no one is `waiting` on that notice, and the person has no active penalty. The new `due_on` is computed like a new loan. The exact old rule is OPEN (A-1).

### 6.5 Reservations

- **Create:** only when the notice has no available copy. The person has no open loan or open reservation on that notice. \[Likely\] A person with an active penalty SHOULD NOT reserve, because the hold would be wasted (OPEN: confirm).
- **Queue:** first come, first served, ordered by `created_at` and `id`.
- **On return (same transaction as the return):** pick the oldest `waiting` reservation for the notice with `FOR UPDATE SKIP LOCKED`. Set `state = ready`, `copy_id`, `ready_at = now`, `hold_expires_at = now + reservation.hold_hours`. Queue a `reservation_ready` notification. Nobody else can borrow that copy.
- **Expiry:** the Worker checks every minute. For each `ready` reservation past `hold_expires_at` it sets `expired` with reason `not_collected`, notifies the person, and runs the same hand-off to the next waiting person, or frees the copy.
- **Closed days:** whether the 48-hour clock pauses while the library is closed is OPEN. The default is that it does not pause. It is one setting (`reservation.hold_skips_closed_days`).
- **Cancel:** by the person or staff. If the reservation was `ready`, the copy goes to the next person.
- **Statistics:** expired reservations per person and per notice answer "who reserves and never collects".

### 6.6 Concurrency rules

- Default isolation is READ COMMITTED with explicit row locks. Lock order is always person, then copy, then reservation, so two requests cannot deadlock each other.
- Retry a transaction up to 3 times with jitter on PostgreSQL errors `40001` and `40P01`.
- A unique-violation on one of the partial indexes in 5.4 is translated into the matching business code, not a 500.

### 6.7 Staff API surface

- `GET /api/circulation/card/{code}`: lookup.
- `POST /api/circulation/loans`: borrow (idempotent).
- `POST /api/circulation/returns`: return (idempotent).
- `POST /api/circulation/renewals`: renew (idempotent).
- `GET /api/loans`, `GET /api/penalties`, `GET /api/reservations`: paged lists.
- `POST /api/reservations` and `DELETE /api/reservations/{id}`.
- `POST /api/penalties/{id}/revoke`: ADMIN only.
- Adherent self-service: `GET /api/me/loans`, `/api/me/reservations`, `/api/me/penalties`, `/api/me/wishlist`.

### 6.8 Statistics

Materialized views refreshed by the Worker nightly (and on demand from the admin UI): top loaned notices, late returns per category, penalties per period, reservations not collected, and copies currently held.

### 6.9 Behaviors changed from the mini-project

- Loan creation and copy state update were two non-atomic writes with a compensating delete. They are now one transaction.
- The card number was the person's key everywhere. Now `person.id` is, and the card is a lookup.
- Failures returned 200. Now they return typed errors.
- Penalty deletion is revocation with an audit trail.
- The placeholder photo URL in `RestitutionController` becomes the real photo proxy (4.6).

## 7. Idempotency contract

### 7.1 Scope

A mutating request that is not naturally idempotent MUST carry an `Idempotency-Key` header: loans, returns, renewals, reservations, acquisitions, admin changes. The Nuxt apps generate a UUID when a form opens and reuse it on every retry of that action. A new user action gets a new key.

### 7.2 Server behavior

1. Compute the scope (caller's person id) and `request_hash` (SHA-256 of method, path and body).
2. Insert `(scope, key)` with state `in_progress` and a 24-hour expiry.
3. On conflict:
   - Different `request_hash` returns `422 IDEMPOTENCY_KEY_REUSED`.
   - State `in_progress` returns `409` with `Retry-After`.
   - State `completed` replays the stored status and body with the header `Idempotent-Replay: true`.
4. Run the business transaction. The idempotency row is set to `completed` with the response **in the same transaction**, so a crash cannot leave work done but unrecorded.
5. If the transaction fails with a retriable error, the row is removed so a retry can proceed.
6. The Worker deletes expired keys daily.

### 7.3 Defense in depth

Idempotency keys are not the only guard. The domain is idempotent too: returning an already-returned loan succeeds with the same result, and the partial unique indexes reject duplicates. A client that forgets the header can never create a double loan.

### 7.4 Messages and pipeline

- Every message carries a `message_id`. Consumers record `(job_id, stage, attempt)` in `ingest_stage_run` under a unique constraint, so a redelivered message is detected and ignored.
- Outbox publishes are at-least-once. Every consumer MUST tolerate duplicates.
- Python writes outputs to deterministic paths and a `_SUCCESS` marker. A redelivered job that finds the marker acknowledges and does nothing.
- Elasticsearch documents use deterministic ids and external versioning (section 12.4). Notifications use `dedupe_key` (for example `reservation_ready:123`).

### 7.5 Required tests

- The same borrow request sent twice concurrently creates exactly one loan.
- Same key with a different body is rejected.
- A crash between commit and response replays correctly on retry.
- Redelivering every pipeline message twice produces the same final state.

## 8. RabbitMQ: role, justification and limits

### 8.1 Why RabbitMQ is in the system

&#91;Likely\] At 200 documents, a job table in PostgreSQL would be enough. RabbitMQ stays because of four concrete needs, and it is used only for these:

1. **Python may leave the VM.** When the school workstation arrives, OCR and embedding workers run on another machine. A broker with push delivery lets them connect over the network without database credentials. With a job table they would need to poll PostgreSQL.
2. **Crash safety per job.** If a worker dies mid-OCR, the unacknowledged message is redelivered automatically.
3. **Backpressure.** A prefetch of 1 means a worker takes one heavy job at a time, and a burst of uploads queues instead of overloading the CPU.
4. **Language boundary.** .NET and Python exchange small, versioned JSON messages instead of sharing a database.

**Accepted cost:** one more service to operate. **Mitigation:** RabbitMQ holds no business truth (8.6). Losing it loses nothing permanent.

### 8.2 What it carries and what it never carries

- **Carries:** pipeline stage requests (Worker to Python) and stage results (Python to Worker). Nothing else.
- **Never carries:** circulation events, reservation expiry, notifications, search indexing, emails. Those use the PostgreSQL outbox and in-process handlers in the Worker.

### 8.3 Topology

- One vhost `ils`, three users with least privilege: `ils_worker` (publish to jobs, consume results), `ils_py` (consume jobs, publish results), `ils_admin` (management, localhost only).
- **Exchanges (direct, durable):** `ils.jobs`, `ils.results`, `ils.dlx`.
- **Job queues** (durable, classic, one per stage, routing key = stage): `jobs.classify`, `jobs.extract`, `jobs.ocr`, `jobs.render`, `jobs.chunk`, `jobs.embed`, `jobs.summarize`. Each has a dead-letter exchange `ils.dlx`, and `x-max-priority: 3`.
- **Result queue:** `results.pipeline`, consumed by the Worker.
- **Dead-letter queues:** `dlq.<stage>`, alarmed in the admin dashboard when non-empty.
- Classic durable queues are enough on a single node. Quorum queues need a cluster.
- `consumer_timeout` is raised to 60 minutes in `rabbitmq.conf`. \[Certain\] the default is 30 minutes, after which a slow consumer's channel is closed. Jobs are also kept short (page ranges) so they stay far below the limit.

### 8.4 Message envelope (schema version `v1`)

JSON, UTF-8, persistent delivery. The same JSON Schema files are used by both languages, and contract tests validate every message in CI.

- `schema` (`ils.job.v1`, `ils.result.v1`), `message_id` (UUIDv7), `correlation_id` (the ingest job id), `job_id`, `digital_object_id`, `stage`, `attempt`, `created_at`.
- `payload` by stage. It holds blob keys, never URLs or paths, plus options such as `page_from`, `page_to`, `languages`.
- Results add `status` (`succeeded`, `failed`), `retryable` (bool), `error`, and an `artifacts` manifest (key, sha256, size).

### 8.5 Delivery and retry rules

- **Publisher confirms** on. A row leaves the outbox only after RabbitMQ confirms it.
- **Manual acknowledgements.** A consumer acknowledges only after its output is durable.
- **Retries are decided in one place, the Worker.** Python reports `failed` with `retryable`. The Worker applies the backoff schedule (1 min, 5 min, 20 min, then fail) and republishes from the database. There are no TTL retry queues.
- **Poison messages** (unparseable, wrong schema) are rejected without requeue and land in the DLQ.
- **Ordering is not relied upon.** Every handler is order-independent per (job, stage, attempt).

### 8.6 RabbitMQ is not authoritative

The database is. A reconciliation loop in the Worker republishes any stage that PostgreSQL says is `queued` or `running` but is overdue. If RabbitMQ were wiped, one reconciliation pass restores the flow. The broker's data directory is not backed up.

## 9. Worker service in detail

### 9.1 What it is

A .NET Generic Host process (`ils-worker.service`), separate from the API but sharing the domain and data libraries. It contains independent background components. No component may block another: each runs its own loop, catches its own exceptions, and reports its own heartbeat. One poison item never stops a loop.

### 9.2 Outbox relay

- **Purpose:** turn "something changed in PostgreSQL" into a reliable side effect. The API writes the business change and an `outbox_message` row in one transaction. This is how the system avoids the classic bug where the database commits but the message is lost.
- **Loop:** select up to 100 rows where `published_at IS NULL AND available_at <= now()` ordered by `created_at`, with `FOR UPDATE SKIP LOCKED`. Route each row by topic:
  - `pipeline.*` topics are published to RabbitMQ with a confirm.
  - `search.*` and `notification.*` topics go to in-process handlers.
- On success set `published_at`. On failure increment `attempts` and set `available_at = now + min(2^attempts seconds, 5 minutes)`. After 10 attempts keep the row and surface it as failed in the admin dashboard.
- **Wake-up:** the API sends `NOTIFY outbox` after commit for near-instant relay, and the loop also polls every 2 seconds as a fallback.
- **Guarantee:** at-least-once. Duplicates are harmless by the idempotency rules of section 7.4.
- **Coalescing:** rows with the same `(topic, dedupe_key)` that are still unpublished collapse into one. Fifty edits to a notice in a minute cause one reindex.

### 9.3 Pipeline orchestrator

Owns every `ingest_job` and its state machine (section 13).

- **Start:** the API stores the upload, creates the `digital_object`, the `ingest_job` and the first outbox row `pipeline.stage.requested(classify)` in one transaction.
- **On a result** from `results.pipeline`: begin a transaction, insert `ingest_stage_run` (unique on job, stage, attempt). If it already exists, acknowledge and stop. Otherwise update the job, decide the next stage from the stage graph and feature flags, insert the next outbox row, commit, then acknowledge.
- **Stage graph:** `classify`, then `extract` or `ocr`, then `needs_review` (when required), then `render`, `chunk`, `embed` (flag), `index`, `summarize` (flag), `done`.
- **Fan-out:** for `ocr` the orchestrator splits the document into page ranges (default 25 pages) and waits for all ranges.
- **The `index` stage runs inside the Worker**, not Python: it reads `chunks.jsonl` and the notice, and bulk-indexes into Elasticsearch.
- **Reaper (every 60 s):** a stage `running` past its timeout is counted as a failed attempt and republished. A late result for an old attempt is recorded but ignored if a newer attempt exists.
- **Human gates:** `needs_review` waits for a staff action (approve, reject, mark pages for rescan). The action goes through the API and resumes the job through the outbox.
- **Cancel:** staff can cancel a job. The orchestrator ignores later results for it.

### 9.4 Search indexer

- Handles `search.notice.changed`, `search.notice.deleted`, `search.digital.access_changed` and `search.reindex`.
- For a changed notice it loads the full aggregate with a fixed set of queries, builds the document, and writes it with the external version `notice.search_version`. A `version_conflict` means a newer copy already exists and is ignored.
- Bulk size 500. On HTTP 429 or 5xx it retries with backoff. On a mapping error it marks the outbox row failed and shows it in the admin dashboard.
- **Full reindex:** build `notices_vN`, bulk load everything from PostgreSQL, compare counts, swap the alias in one atomic call, keep the old index for 7 days.
- **Drift check (nightly):** compare counts and a random sample between PostgreSQL and Elasticsearch, and show the result in the admin dashboard.

### 9.5 Schedulers

Each job implements `IScheduledJob` (name, schedule, `RunAsync`), takes a PostgreSQL advisory lock by name so it never runs twice at once, and records itself in `scheduled_job_run`. Jobs MUST be idempotent. After downtime a missed job runs once, not once per missed tick.

- `reservation_expiry`: every 60 s (section 6.5).
- `pipeline_reaper`: every 60 s.
- `due_soon_reminders`: daily, loans due in 2 days, creates `loan_due_soon` notifications.
- `overdue_reminders`: daily, creates `loan_overdue` notifications (replaces the old "relances" screens).
- `penalty_ended`: daily, creates `penalty_ended` notifications.
- `stats_refresh`: nightly, refreshes materialized views and the `popularity` field.
- `cleanup`: expired refresh tokens and idempotency keys, old outbox, acknowledged notifications, old `reading_log`.
- `blob_gc`: weekly. Blobs with no `digital_object` for 7 days are reported first (dry run), then removed on admin approval.
- `backup`: runs the active `IBackupProvider` on its schedule (section 11.6).
- `es_drift_check`: nightly.

### 9.6 Notification production

Event-based notifications (reservation ready, reservation expired) are created inside the business transaction through `INotificationService`. Time-based ones are created by the schedulers above. Insert uses `ON CONFLICT (dedupe_key) DO NOTHING`. The Worker sends nothing outward in v1. The school platform pulls (section 17).

### 9.7 Failure and shutdown behavior

- **Every item is wrapped:** an exception marks that item failed and the loop continues.
- **systemd:** `Restart=always` with a short delay. On SIGTERM the Worker stops taking new work and finishes in-flight items for up to 30 seconds.
- **Singleton work** (schedulers) is protected by advisory locks. The outbox relay is safe to run in more than one instance because of `SKIP LOCKED`.

### 9.8 Observability

- Structured JSON logs with `correlation_id`, `job_id` and `message_id`.
- `GET /healthz` on `127.0.0.1` only: database, RabbitMQ connection, age of the oldest unpublished outbox row, last scheduler heartbeat, Elasticsearch reachability.
- The admin dashboard shows queue depth, failed jobs, DLQ counts, drift, and "BACKUPS NOT CONFIGURED" while the mock provider is active.

## 10. Python workers

### 10.1 What they are

**Not a web server.** Each worker is a long-running consumer process that connects to RabbitMQ, takes one message at a time, does the work, and publishes a result. Nothing needs to call into it, so there is no HTTP framework. A tiny health endpoint on `127.0.0.1` is optional.

### 10.2 Layout and running

- One `uv` project, `ils-workers`, locked with `uv.lock` and installed with `uv sync --frozen`.
- Modules: `config`, `mq`, `blobs`, `stages/{classify,extract,ocr,render,chunk,embed,summarize}`, `lang`, `logging`.
- One command, `ils-worker --stage <name>`, run as systemd template units `ils-py@classify`, `ils-py@ocr`, and so on. The number of OCR processes follows the CPU count, and each gets `Nice=10`, `CPUQuota` and `MemoryMax` so OCR cannot starve PostgreSQL or the API.

### 10.3 Message loop rules

- Prefetch 1 for heavy stages. Use an async client (`aio-pika`) and run CPU work in an executor, so heartbeats keep flowing during long jobs.
- Acknowledge only after the outputs and `_SUCCESS` marker are written and the result is published.
- Any exception is converted into a `failed` result with `retryable` true or false, then acknowledged. There is no requeue loop. Unparseable messages are rejected to the DLQ.
- Output paths are deterministic. If `_SUCCESS` already exists for the same (job, stage, range), acknowledge and return success without redoing the work.

### 10.4 Stages

- **classify:** sniff the real type. For PDFs read the page count and sample up to 10 pages for a text layer. Measure characters per page and a garbage ratio (including reversed-order Arabic). Detect encryption. Output `classify.json` with the kind (`born_digital`, `scanned`, `mixed`, `epub`, `images`) and the pages needing OCR.
- **extract (born-digital, EPUB):** one JSON per page (`text`, `lang`, `source: text_layer`) plus metadata candidates (PDF info, ISBN patterns, year).
- **ocr (scanned, mixed, images):** render, preprocess (deskew, denoise), recognize with Tesseract using `ara+fra+eng`, detect the language per page, record a confidence per page, and flag pages below the threshold in `quality.json`.
- **render:** produce reading copies (`reading/{page}.webp`, long edge about 1,200 px) for objects with `access_level` 1 or 2. It is independent of OCR.
- **chunk:** merge page text, split by paragraphs to about 400 tokens with about 10% overlap. Never cross a language change. Record `page_start`, `page_end`, and a deterministic `chunk_id` (`{digital_object_id}:{ordinal}`). Output `chunks.jsonl`.
- **embed (flag):** call the embedding endpoint in batches and write vectors with the model id and dimension.
- **summarize (flag):** a map-reduce summary through the LLM, saved with the model and prompt version.

### 10.5 Libraries

- `pypdfium2` for rendering and text. \[Likely\] PyMuPDF is avoided because of its AGPL license.
- Tesseract 5 with `ara`, `fra`, `eng` language data from the OS packages.
- OpenCV (headless) and Pillow for preprocessing. `ebooklib` with an HTML parser for EPUB. A language-identification library (`lingua` or fastText).
- Tool and model versions are written into every output manifest, so results are reproducible.
- &#91;Guessing\] Tesseract is the baseline, not the final word on dirty Arabic. Compare other engines on your pilot pages before scaling (section 13.6).

### 10.6 Blob access

Python reaches files only through `BlobClient`, never by building paths.

- **local mode** (same VM): reads `raw/` from the shared directory, writes `artifacts/`.
- **remote mode** (workstation later): HTTP to the API's internal endpoints, `GET /internal/blobs/{key}` with range support and `PUT /internal/blobs/{key}` (create-only, idempotent by sha256). These require `X-Service-Key` plus an allowlisted source address and answer 404 otherwise.

### 10.7 Testing

Golden fixtures per language (Arabic, French, English; clean and dirty) with similarity thresholds. Unit tests per stage with small PDFs. Schema contract tests for every message.

## 11. Storage and backup

### 11.1 The `IBlobStore` contract

- `PutAsync(kind, stream, mime)` returns `{id, key, sha256, size}`. `OpenReadAsync(key, range)`. `ExistsAsync`. `StatAsync`. `DeleteAsync` (marks deleted, and physical removal happens only in `blob_gc`).
- **Write once.** Bytes stream to a temp file on the same file system, are fsynced, and are renamed into place atomically. SHA-256 is computed while streaming and stored in `blob`.
- **Keys are generated, never derived from user input:** `{kind}/{yyyy}/{id[0..2]}/{id}`. Original filenames are metadata only. Path traversal is impossible by construction.
- Reads can verify the hash on demand. A mismatch is logged as corruption.

### 11.2 Layout and classes

- `/var/lib/ils/blobs/raw/`: uploaded originals. **Irreplaceable.** Always backed up.
- `/var/lib/ils/blobs/artifacts/{digital_object_id}/{stage}/`: pipeline outputs. Rebuildable from raw.
- `/var/lib/ils/blobs/reading/{digital_object_id}/`: reading copies. Rebuildable.
- Owner `ils`, mode 0750, on the same file system as the temp directory.

### 11.3 Upload safety

- Type is detected from magic bytes, not the extension. Allowed: PDF, EPUB, JPEG, PNG, TIFF, and a ZIP of images.
- ZIPs: limit entry count and total size, and reject entries containing `..` or absolute paths.
- Size limit configurable (default 500 MB per file). Large scan sets use resumable multipart upload: `POST /api/digital/uploads` (init), `PUT .../parts/{n}`, `POST .../complete` with the final SHA-256. Each step is idempotent.
- `IFileScanner` (antivirus hook) with a no-op implementation now. ClamAV can be plugged in later.
- Disk watch: the Worker warns the admin below 20% free space and the API refuses new uploads below 5%.

### 11.4 Backup interface (built now, implemented later)

`IBackupProvider`:

- `RunAsync(scope)` where scope is `Database`, `Blobs` or `Config`.
- `ListAsync()`, `VerifyAsync(backupId)`.
- `RestoreAsync(backupId, target)`. The target is always a scratch location. Restoring over production requires an explicit flag.
- `ApplyRetentionAsync()`, `GetStatusAsync()` (last success, last verified).

**`MockBackupProvider` behavior:** logs a loud warning, records `backup_run` rows with status `mock_skipped`, and the admin dashboard shows "BACKUPS NOT CONFIGURED" in red. It never reports success.

**Design notes for the real provider:**

- PostgreSQL: nightly `pg_dump -Fc` plus continuous WAL archiving through `archive_command` (PostgreSQL configuration, not .NET). pgBackRest is the natural tool.
- Blobs: incremental copy of `raw/` by SHA-256. Raw files are immutable, so only new ones copy.
- Target: a second local disk or a remote host (SSH or SMB), encrypted for remote targets.
- Retention: 7 daily, 4 weekly, 6 monthly.
- **Acceptance rule:** the system is not production-ready until one restore drill into a scratch database has passed. After that, repeat quarterly.

## 12. Search design (Elasticsearch)

### 12.1 Indices

- Aliases `notices` and `chunks`, pointing to versioned indices `notices_v1` and `chunks_v1`. Single shard, no replicas.

### 12.2 Notice document

- **Identity and type:** `id`, `cote`, `type`.
- **Titles:** `title` with subfields `.ar`, `.fr`, `.en` (language analyzers) and `.std` (standard plus lowercase plus ASCII folding), plus `subtitle`, `key_title`, and `title_suggest` as `search_as_you_type`.
- **People and publishing:** `authors` (same subfields) and `authors_keyword`, `publisher`, `pub_year`.
- **Identifiers:** `isbn13`, `issn`, `dewey` (with hierarchical prefix tokens).
- **Description:** `summary`, `keywords`, `themes`, `languages`, `countries`.
- **Thesis and articles:** `thesis` object (diploma, discipline, institution, year) and `source_title`.
- **Flags:** `has_digital`, `digital_access_max`, `new_acquisition`.
- **Ranking:** `popularity` (loans in the last 12 months, refreshed nightly).
- **Availability is not indexed.** The API reads it live from PostgreSQL for the 20 results on screen.

### 12.3 Analyzers and query strategy

- Arabic subfields use the `arabic` analyzer (normalization and stemming) with a `decimal_digit` filter. French uses `french` (elision, light stemming) with ASCII folding. `.std` catches mixed or unlabeled text.
- Free text goes through `multi_match` over all language subfields with boosts (title highest, then authors, keywords, summary). Fuzziness `AUTO` with `prefix_length 1` applies only to `.std` fields.
- Query shape detection: an ISBN pattern routes to a `term` query on `isbn13`, and a cote pattern routes to `cote`.
- Filters and facets: type, language, year range, Dewey prefix, `has_digital`.
- &#91;Likely\] The ICU analysis plugin may improve normalization. It is not required in v1. Decide using the relevance test below.

### 12.4 Identity and versioning

- Notice `_id` is the notice id. Writes use `version = notice.search_version` with `version_type = external_gte`, so a late or replayed message cannot overwrite newer data.
- Chunk `_id` is `{digital_object_id}:{ordinal}`.

### 12.5 Rebuildable by design

The index is a function of PostgreSQL plus pipeline artifacts. Full reindex and alias swap are routine operations (section 9.4). An Elasticsearch snapshot repository MAY be configured to speed recovery. It is not a backup.

### 12.6 Chunk index and access filtering

- Fields: `digital_object_id`, `notice_id`, `ordinal`, `page_start`, `page_end`, `lang`, `text` (language subfields), `access_level`, `model_id`. The vector field arrives in `chunks_v2` when embeddings are enabled (section 14).
- **Access rule:** `access_level` 0 is staff only, 1 is logged-in users, 2 is anyone on campus. A caller has a clearance: anonymous 2, logged-in 1, staff 0. A chunk is visible when `access_level >= clearance`.
- **Enforcement:** a single `ISearchGateway` is the only code allowed to query Elasticsearch, and it adds this filter to **every** query, including the chatbot's retrieval. No controller builds queries itself. A change of `digital_object.access_level` queues `search.digital.access_changed`, which updates the chunks.

### 12.7 Autocomplete

`GET /api/search/suggest?q=` on `title_suggest` and `authors_suggest`. Minimum 2 characters, 8 results, cached 30 seconds. The UI debounces by 150 ms. It is covered by the session limiter (section 16).

### 12.8 Staff-side duplicate check

When staff create a notice, the form runs an ISBN lookup, then a fuzzy title plus author query, and warns about likely duplicates before saving.

### 12.9 Operations

- JVM heap set to 2-4 GB with equal min and max, never more than half the RAM.
- Refresh interval 1 s normally and 30 s during bulk loads.
- Two API keys: the Worker can write to `notices*` and `chunks*`. The API can only read the aliases.

### 12.10 Relevance acceptance test

A set of 50 known-item queries (titles in Arabic, French and English, authors, ISBNs, typos) with expected top-3 results runs in CI against a fixture index. Target: at least 90% of queries return an expected result in the top 3. A change to analyzers or boosts MUST NOT lower the score without a written reason.

## 13. Digitization and ingestion pipeline

### 13.1 States

A `digital_object` moves through: `uploaded`, `classifying`, `extracting` or `ocr`, `needs_review`, `rendering`, `chunking`, `embedding` (flag), `indexing`, `published`. Side states: `failed`, `cancelled`, `rejected`. `published` means searchable. A new object starts with `access_level = 0` (staff only) until staff record the rights.

### 13.2 Intake paths

- **Upload by staff:** PDF, EPUB, or a scan set (ZIP or multipart of page images), attached to an existing notice or to a notice created in the same form.
- **Pilot content** (PDFs and images you fetch manually for testing) is tagged `source = manual_test` and `access_level = 0`. Nothing of it is visible in the OPAC until rights are recorded, and one script can purge all of it.
- **Automated discovery** is a later phase (13.5). It does not exist in the pilot.

### 13.3 Metadata and matching

- Extraction produces `metadata_proposal` rows: field, proposed value, source (`pdf_info`, `first_pages`, `isbn_pattern`) and confidence. Staff accept or reject each field. **Nothing overwrites catalog data automatically.**
- The system scores the match between file and notice: title similarity, ISBN equality, year, and page count against the notice's collation extent (within about 15%). It suggests `match_status` (`exact`, `other_edition`, `partial`). Staff confirm.
- Objects that are not `exact` are not shown in the OPAC unless staff approve them, and then they carry a visible label (for example "other edition, 2011"). This handles the cases you listed: wrong edition, wrong year, incomplete file, wrong language.

### 13.4 Review gate

The job pauses in `needs_review` when any of these hold: OCR confidence is below the threshold on more than 10% of pages, the page count differs from the collation by more than 15%, the detected language differs from the notice's languages, many pages are empty, or the file is `mixed`. The review screen shows a page grid with thumbnails and confidence, with actions: approve, rescan selected pages (upload replacements, then OCR re-runs for that range only), reject.

### 13.5 Legal source policy

- Only two sources are allowed: files staff upload with known rights, and, later, automated discovery limited to a **configured allowlist of open-access sources** (a `discovery_source` table).
- Every discovered file stores `source_url`, `license`, `retrieved_at` and `sha256`.
- Downloads: HTTPS only, certificate validated, public addresses only (SSRF guard), size and time caps, content-type check.
- Untrusted files are processed under systemd sandboxing: `NoNewPrivileges`, `ProtectSystem=strict`, read-only access to `raw/`, and no network access in local mode.
- Discovery sits behind `IOpenAccessDiscovery` with a mock implementation until the allowlist and legal review exist.

### 13.6 Pilot and OCR evaluation (100-200 notices)

- **Selection:** about 60% born-digital PDFs across Arabic, French and English, about 25% scanned book samples, about 15% theses and reports.
- **Measurement:** manually transcribe about 30 pages per language and condition (clean and dirty) as ground truth. Measure word accuracy, pages per minute per core, and the review rate.
- **Targets** (adjust after the first run): \[Guessing\] word accuracy of at least 95% on clean French and English, at least 90% on clean Arabic. Dirty scans are reported separately and are allowed to fail into review.
- **Output:** a short decision record naming the OCR engine and settings. If Tesseract misses the Arabic target, evaluate alternatives on the same pages before scaling.

### 13.7 Summaries

The `summarize` stage (flag) stores `digital_object_summary` rows: language, text, model, prompt version, `approved`. A summary shows on the notice page only after staff approval, and always labeled AI-generated.

### 13.8 Reprocessing

Any stage can be re-run from stored artifacts by an admin action, for example re-chunking with new settings or re-embedding with a new model. Re-runs are idempotent and never re-OCR unless asked.

## 14. RAG and chatbot (phase-gated)

### 14.1 Feature flags

`Features:Chatbot`, `Features:Embeddings`, `Features:Summaries`, all default `false`. With them off the OPAC offers keyword search and search inside documents, and the chatbot widget is hidden. Nothing else changes.

### 14.2 Capability ladder

1. Keyword search over chunks (no model required).
2. Embeddings plus hybrid retrieval (`chunks_v2`).
3. LLM answers with citations.

### 14.3 Clients

`ILlmClient` and `IEmbeddingClient` speak the OpenAI-compatible protocol (`/v1/chat/completions`, `/v1/embeddings`) against a configurable base URL and model names, with timeouts and a circuit breaker. When the model server is down the chatbot answers "assistant unavailable" and shows plain search results.

### 14.4 Chat flow

1. The request passes the session limiter (section 16).
2. A rules-first router classifies it. \[Likely\] Most questions are "do you have X", "is it available", "where is it". Those are answered by deterministic tools (`find_notice`, `availability`, and `my_loans` for logged-in users) from PostgreSQL and Elasticsearch, with no model involved in the facts.
3. Content questions: embed the query (if enabled), run hybrid search on chunks through `ISearchGateway` with the caller's clearance filter, take the top 8 chunks, and build the prompt.
4. The answer streams back (SSE) with citations: notice title and page range.

### 14.5 Answer rules

- Answer only from retrieved text. If it is not enough, say so.
- Cite sources by page. Quote at most about 300 characters per source.
- Never put names, school IDs or other personal data in prompts.
- Keep only the last few turns of history. Use a low temperature.

### 14.6 Security

Chunk text is untrusted input and may contain prompt injection. It is wrapped in delimiters with an instruction hierarchy, control characters are stripped, tools are triggered only by the router (never by chunk content), and output is treated as plain text with no HTML.

### 14.7 Logging

Log session hash, latency, retrieved chunk ids and model. Question text is kept 30 days (configurable) for quality review and is never linked to a school ID for anonymous users.

### 14.8 Evaluation before enabling

A golden set of 100-200 questions in Arabic, French and English with expected source passages. Metrics: recall@8, citation correctness, and correct refusal when the answer is not in the corpus. It runs before enabling the flag and after any change of model, chunking or analyzers.

### 14.9 Choosing the embedding model

It MUST be multilingual including Arabic and cross-lingual (a French question finding an Arabic passage). Choose it by running the pilot set, not by reputation. Record `model_id` on every vector. Changing the model means a new `chunks_v2`-style index, re-embedding from stored chunk artifacts, then an alias swap.

### 14.10 Recommendations (no graph database)

- **Similar items:** nightly job computes the top 10 nearest notices from notice-level embeddings (title, summary, keywords, Dewey) into `notice_similar`. It needs only 50,000 vectors, which is tiny.
- **Borrowed together:** a materialized view from the loan table.
- **Personalization** from a person's own history is opt-in (`pref_personalization`, default off).
- A graph database is reconsidered only if these measurably fall short after real usage.

## 15. Read-online and watermarking

### 15.1 Eligibility and scope

An object is readable when it is `published`, the caller's clearance allows its `access_level`, and it has reading copies. v1 supports PDF and scan sets. EPUB is search-only until a conversion decision is made (OPEN).

### 15.2 Reading copies

The `render` stage produces one image per page (WebP, about 1,200 px on the long edge, quality about 70) with **no text layer**, stored in `reading/`. Originals never leave `raw/`.

### 15.3 Serving a page

`GET /api/reading/{objectId}/pages/{n}` (and `/manifest` for page count).

1. Check: published, clearance, page in range, and the session limits of section 16.
2. Load the reading copy, decode it, draw the watermark (15.4), re-encode.
3. Respond with `Cache-Control: no-store`, `X-Content-Type-Options: nosniff` and no `Content-Disposition`. Pages are never served as static files.
4. Write a `reading_log` row.

The frontend fetches each page with its token (or the session cookie for anonymous readers) and shows it as a blob URL.

### 15.4 Watermark specification

Burned into the pixels on the server for every request. A CSS overlay is trivial to remove and is not used.

- **Layer 1, diagonal tiled text** at about -30 degrees. Font size about 2.4% of the image height, opacity 14-18%, dark text with a light outline so it shows on any background. Tile spacing about 22% of the height, with a random phase offset per request so no two copies match pixel for pixel.
- **Layer 2, footer stamp** across the bottom, about 1.6% of the height, on a semi-transparent band.
- **Text for a logged-in reader:** `last name first name | school id | yyyy-MM-dd HH:mm | #req6`.
- **Text for an anonymous reader:** `OPAC | sid6 | yyyy-MM-dd HH:mm | #req6`.
- `req6` is the first 6 characters of the request id. It is stored in `reading_log` with the actor, object, page, time and IP, so any leaked image can be traced to who, what and when.
- **Library:** \[Likely\] SkiaSharp (MIT license) with its HarfBuzz text shaper. Names can be Arabic, so a bundled Arabic-capable font and correct right-to-left shaping are required, and a test with Arabic names is part of acceptance.
- **Cost:** \[Guessing\] 30-80 ms per page on one core. A global cap of 4 concurrent renders protects the API.
- **Limit:** \[Certain\] a watermark deters and traces. It does not prevent screenshots.

### 15.5 Budgets

- Token bucket per actor: burst 5 pages, refill 1 page every 2 seconds.
- Daily cap per (actor, object), stored in `reading_session`: logged-in 100 pages, anonymous 40 pages (configurable).
- Changing `access_level` to 0 takes effect on the next request because the check runs every time.
- The admin dashboard flags actors reading more than a configurable number of pages per hour.

## 16. Rate limiting by session

### 16.1 Scope

Only the OPAC's expensive endpoints are limited: chat, page images, suggest, search, and the auth callback. Staff circulation endpoints are not limited.

### 16.2 Why not by IP

On the campus network many students share one address, and lab computers share it too. An IP limit would punish everyone for one person's behavior. IP is logged and never used as a limit key.

### 16.3 Who is the actor

- **Logged in:** `p:{person_id}` from the token.
- **Anonymous:** `s:{sid}` from the `ils_sid` cookie. It is a random 128-bit value, httpOnly, `SameSite=Lax`, 30 days, created by middleware the first time a limited endpoint is called. The browser sends it to the API on the other port because cookies are per host, not per port. CORS allows credentials for the two Nuxt origins.
- **No cookie:** the request falls into a shared `nocookie` bucket of about 2 requests per minute. A real browser gets its cookie on the first response and moves on. A script without a cookie jar gets almost nothing.

### 16.4 Default policies (all configurable)

- `chat`: token bucket, burst 5, refill one every 12 s, 1 concurrent request per actor, and a global concurrency of 3 to protect the model server.
- `page`: burst 5, refill one every 2 s, global concurrency 4, plus the daily cap of 15.5.
- `suggest`: 60 per minute per actor. `search`: 30 per minute per actor.
- `auth-callback`: 20 per minute globally.
- Rejections return `429` with `Retry-After` and code `RATE_LIMITED`. The UI shows a friendly wait message.

### 16.5 Implementation

ASP.NET Core's built-in rate limiting middleware with a partitioned limiter. The partition key resolver reads the token claim or the `ils_sid` cookie. Endpoints opt in by policy name. Counters are in memory, which is correct for a single API instance. If the API is ever scaled out, the counters move to a shared store. Daily page caps are database-backed.

### 16.6 Abuse resistance

Clearing cookies resets a personal bucket. The damage is bounded by the global concurrency caps, and by the fact that in-copyright content requires login. The dashboard shows 429 counts and distinct session ids per hour, with an alert threshold.

### 16.7 Tests

Two browsers behind one IP get independent budgets. A cookie-less client is throttled hard. The global caps hold under a simulated burst.

## 17. Notification integration (school pull)

### 17.1 Model

Every producer writes a `notification` row. Delivery channels read the same table. v1 has one channel, the school platform pulling from us. Future channels (a push webhook, email) become additional consumers without changing producers.

### 17.2 Types

`reservation_ready`, `reservation_expired`, `loan_due_soon`, `loan_overdue`, `penalty_started`, `penalty_ended`. Each carries `params` (notice title, dates) and pre-rendered `texts` in Arabic, French and English, so the school platform needs no knowledge of our templates. Payloads contain only the school ID, notice title and dates.

### 17.3 Endpoints (consumed by the school server)

- `GET /integration/v1/notifications?limit=100` returns unacknowledged notifications ordered by id: `id`, `school_uid`, `type`, `created_at`, `expires_at`, `texts`, `params`, `deep_link`.
- `POST /integration/v1/notifications/ack` with `{ids:[...]}`. Idempotent.
- `GET /integration/v1/health`.
- **Authentication:** `X-Api-Key` (stored hashed, rotatable) plus an optional source-address allowlist. Uniform 401 on failure. Calls are audited.

### 17.4 Semantics

At-least-once. The consumer MUST deduplicate by `id` and acknowledge after delivering to the user. Unacknowledged items older than 7 days expire. The endpoint returns the unacknowledged set, not "after id N", because identity values can commit out of order and a cursor could skip rows.

### 17.5 Status

The producing side and endpoints are built and tested with a mock consumer. The real agreement with the school team (authentication, polling interval, payload) is OPEN (B-2).

## 18. Frontend architecture (Nuxt 4)

### 18.1 Repository

One monorepo (pnpm workspaces): `apps/opac`, `apps/staff`, `layers/base` (UI kit, API client, auth composable, i18n, error handling) and `packages/api-types` (TypeScript types generated from the API's OpenAPI document, so the contract cannot drift).

### 18.2 Rendering

- **OPAC:** server-side rendered for public pages (home, results, notice page) for fast first paint. User-specific pages render in the browser. During SSR the server calls the API on `127.0.0.1` (internal base URL). The browser uses the public base URL. Both come from configuration.
- **Staff:** `ssr: false`. It has no public pages.

### 18.3 Auth in the browser

- The access token lives in memory (a Pinia store), never in localStorage or a readable cookie.
- On app load and on a 401, the client calls `/api/auth/refresh` once, with a single-flight guard so parallel requests share one refresh.
- Route guards by role claim are a convenience only. The API enforces authorization.

### 18.4 API client

Generated from OpenAPI. It adds the Authorization header, provides `useIdempotentAction()` (one `Idempotency-Key` per user action, reused on retries), and maps `problem+json` codes to localized messages.

### 18.5 Languages and direction

French, Arabic and English through `@nuxtjs/i18n`. Right-to-left via the `dir` attribute and CSS logical properties. Fonts are bundled locally, because the campus network may have no internet. Dates and numbers use the active locale.

### 18.6 Desk ergonomics

The card field is focused on load. A barcode scanner behaves like a keyboard that types the code and presses Enter, so the profile appears immediately. The photo is shown large for visual checking. Destructive actions ask for confirmation.

### 18.7 OPAC features and their API

Search with facets, autocomplete, notice page with live availability, reserve, wishlist, my account (loans, reservations, penalties, history), reading viewer, new acquisitions and curated selections, and the chatbot widget (flag).

### 18.8 Staff modules

- **Administration:** people and roles, categories (loan days, quota, penalty multiplier), settings, holidays, audit log viewer, dashboards (queue health, failed jobs, drift, backup status), statistics.
- **Circulation:** card lookup, loan, return, renew, reservation queue, held copies, penalties (with revoke), overdue list.
- **Acquisition:** notice and copy editor, suppliers and orders, digital upload, review screen, pipeline monitor.

### 18.9 Build and run

`nuxt build` with the Node server preset, run by systemd. Configuration through `/etc/ils/*.env`. No secret ever enters a client bundle.

## 19. Security and privacy

### 19.1 Controls that MUST hold

- **TLS validation is never disabled** on outbound calls (including to the auth server). Install the school's CA into the OS trust store instead.
- **Secrets** live only in `/etc/ils/*.env` (mode 0600) or user secrets in development. Never in the repository or logs.
- **Log redaction:** `AuthToken`, `key`, `Authorization`, and cookies are masked in every log line. Do not log full auth URLs.
- **Outbound HTTP** uses `IHttpClientFactory`, with timeouts and no per-call client creation.
- **Web:** strict CORS allowlist, security headers on the Nuxt apps (CSP with `default-src 'self'`, `frame-ancestors 'none'`, `nosniff`), output encoding, and validated inputs.
- **Database:** parameterized queries only through EF Core or Dapper parameters.
- **Uploads and downloads:** section 11.3 and 13.5.
- **Dependencies:** `npm audit`, `dotnet list package --vulnerable` and `pip-audit` run in CI, and security updates apply through `unattended-upgrades`.
- **Services:** PostgreSQL, Elasticsearch and RabbitMQ require authentication and listen on localhost.
- **No account enumeration:** login errors are generic.

### 19.2 Audit

Audited: every staff mutation, role changes, card issue and retire, person merge, penalty revoke, `access_level` changes, settings, and integration endpoint calls. Only ADMIN can read the audit log. The database role used by the API cannot update or delete audit rows.

### 19.3 Privacy

- **Data held:** name, school ID, category, loan and penalty history (kept, per D-02), reading logs, chat questions.
- **Access:** loan history is visible to the person themself and to CIRCULATION and ADMIN staff.
- **Retention:** reading logs 90 days, chat questions 30 days, idempotency keys 24 hours, refresh tokens until expiry. All are configuration values.
- **Opt-in:** personalized recommendations.
- &#91;Certain\] Reading history is sensitive. Confirm the school's data-protection obligations with its responsible contact (OPEN).

### 19.4 The photo key

The AES key and IV for the school image endpoint are secrets in the environment file, are never logged, and have a documented rotation procedure.

## 20. Operations

### 20.1 Install runbook (order)

1. Update Ubuntu. Create user `ils`. Install the school CA certificate. Enable time sync (`chrony`). Due dates depend on a correct clock.
2. PostgreSQL from the PGDG repository. Database with UTF8 and an ICU collation. Create the roles of 5.2 and the extensions. Set `listen_addresses = '127.0.0.1'` and `scram-sha-256`.
3. Elasticsearch from the package repository. Set the heap, enable security, create the two API keys of 12.9.
4. RabbitMQ with Erlang from the distribution packages. Create the vhost and users of 8.3, set `consumer_timeout`.
5. Tesseract with Arabic, French and English data, `uv`, Node LTS, .NET 10 runtime.
6. Create `/opt/ils`, `/var/lib/ils/blobs`, `/var/log/ils`, `/etc/ils`. Install the systemd units. Configure `ufw` (section 2.3).
7. Run migrations, seed reference data, run smoke tests (13.6 fixtures included).

### 20.2 systemd units

`ils-api`, `ils-worker`, `ils-opac`, `ils-staff`, `ils-py@classify`, `ils-py@extract`, `ils-py@ocr`, `ils-py@render`, `ils-py@chunk`, and later `ils-py@embed`, `ils-py@summarize`. Each has `Restart=always`, a dedicated environment file, and resource limits where relevant. PostgreSQL, Elasticsearch and RabbitMQ use their package units.

### 20.3 Configuration keys (the main groups)

`Auth:*` (server URL, `idApp`, key, cookie `Secure`, token lifetimes), `Image:*` (URL, key, IV), `Features:*`, `RateLimit:*`, `Reading:*` (caps, watermark options), `Storage:RootPath`, `Pipeline:*` (timeouts, thresholds, page-range size), `Search:*`, `Integration:ApiKeyHash`, `Library:*` (timezone, weekend days, hold hours, max renewals). Defaults are safe, and secrets have no defaults, so startup fails if one is missing.

### 20.4 Monitoring

- Logs to journald with rotation. Each service has a health endpoint on localhost.
- The admin dashboard is the primary view: queue depth, failed jobs, DLQ, drift, disk space, last successful backup.
- A small external check script (cron) tests the three public ports and the database, and writes a status file the dashboard shows. Prometheus and Grafana MAY be added later.

### 20.5 Release process

CI builds and tests, then a deploy script: dump the database, run migrations as `ils_owner`, switch the `current` symlink, restart units, run smoke tests. Rollback is the symlink revert. Migrations follow expand-then-contract so the previous release still works with the new schema.

### 20.6 Test strategy

Unit tests. Integration tests against a real PostgreSQL (containers are fine on dev and CI machines). Contract tests for messages and the school endpoints. A load smoke test for the OPAC (about 50 concurrent users, target p95 for search under 300 ms on pilot data). The concurrency and idempotency tests of 6.6 and 7.5 are mandatory.

### 20.7 Capacity notes

&#91;Guessing\] 200 documents give about 60,000 chunks, which is small. Scaling to 5,000 documents gives about 1.5 million chunks. At 1,024 dimensions of float32 that is roughly 6 GB of raw vectors before index overhead. Plan RAM and consider quantization before reaching that size.

## 21. Migration and cutover

### 21.1 Approach

1. Copy Oracle into a `legacy` schema in PostgreSQL (ora2pg or equivalent), unchanged.
2. Profile it (21.2).
3. Transform with versioned SQL scripts into the new schema.
4. Reconcile (21.4).
5. Repeat from scratch for each rehearsal. The whole run is scripted and repeatable.

### 21.2 Profiling checklist

- Oracle `NLS_CHARACTERSET`, and a scan for garbled Arabic and French text.
- Orphans for every relationship in 5.6.
- Duplicates in `NOTICE.COTE`, `ID_EXEMPLAIRE` and `ISBN`.
- `PRET` rows whose adherent or copy does not exist. More than one open loan per copy.
- `RESERVATION` rows without a notice.
- Adherents with a category, position or state that is not in its lookup.
- Text dates and prices that do not parse.
- **Page estimate:** parse `COLLATION_IMP_MATERIELLE` (extents like "350 p.") across all notices. That gives you the corpus size in pages without scanning anything.

### 21.3 History attribution (D-01 and D-02)

`ADHERENT` has no registration date (only id, name, forename, position, category, state). Closed-loan history therefore cannot be split by holder from this table alone.

- **Open loans, active penalties and waiting reservations** belong to the current holder of the code. They go to the migrated person.
- **Closed loans and historical penalties** go to a `legacy_placeholder` person per code (`last_name = 'LEGACY'`, its card closed with reason `legacy_history`), **unless** a boundary date can be established. `HISTORIQUE_AUTH` records administrator operations on adherents with dates. If its `OPERATION` values include creation or modification of an adherent, the latest such date per code is the likely start of the current holder, and loans after it go to the current holder. Review `OPERATION` and a sample of `HISTORIQUE_AUTH` before deciding (OPEN).
- **Why:** attaching a stranger's loans to a person is worse than not linking them. Notice statistics keep every loan either way. The UI shows "history before \<date> is not attributed".

### 21.4 Reconciliation (all must match before cutover)

Counts of notices, copies, people, categories. Open loans per person. Active penalties per person. Waiting reservations per notice. A sample of full records compared field by field. Every difference is listed with its reason. The target is zero unexplained differences.

### 21.5 Cutover in plain terms

**Cutover** is the day staff stop using the old Oracle system and start using the new one. **Rollback** is how you go back if the new one fails. The plan:

1. **Two weeks before:** first full rehearsal on a copy of production data, with reconciliation.
2. **One week before:** second rehearsal and staff training on the test environment.
3. **The day before:** announce the freeze.
4. **Cutover day (library closed):** set Oracle read-only, run the final migration, reconcile, and have the circulation lead sign off. Then open the new system.
5. **First seven days:** staff also keep a paper loan log, as a safety net.
6. **Rollback window, the first 3 days:** if reconciliation was not signed off or a critical defect has no workaround, reopen the old system and re-enter the new transactions from the paper log. After the window there is no rollback, only fixing forward.
7. Keep Oracle read-only for 90 days.

### 21.6 Required before go-live

- Admin enters the real category rules (loan days, quota, penalty multiplier), holidays and weekend days.
- Sequences are restarted above the migrated maximums.
- A real backup is running and one restore drill has passed (11.4).

## 22. Delivery phases and acceptance

- **Phase 0, foundations:** repository, CI, database roles, migrations, auth flow against the mock, audit, idempotency, outbox, health endpoints. *Accepted when:* the concurrency tests of 6.6 and 7.5 pass on an empty database.
- **Phase 1, circulation parity and cutover:** migration, circulation module, people and card flows, penalties, reservations, holidays, staff app desk screens. *Accepted when:* rehearsal reconciliation shows zero unexplained differences, and the old and new systems produce the same penalty dates on a replay of historical returns.
- **Phase 2, catalog and OPAC:** notice editor, search and autocomplete, notice page with availability, wishlist, my account, notification endpoint with mock consumer. *Accepted when:* the 50-query relevance test reaches 90%.
- **Phase 3, digital pilot (200 notices):** upload, classify, extract, OCR, review, render, chunk, index, read-online with the watermark, session limits. *Accepted when:* the OCR targets of 13.6 are met or documented, and the Arabic-name watermark test passes.
- **Phase 4, model server:** embeddings, hybrid search, chatbot, summaries, similar items. *Accepted when:* the evaluation set of 14.8 passes.
- **Phase 5, scale:** open-access discovery under the allowlist, wider digitization, real notification delivery, capacity review.

## 23. Open items, in priority order

1. **Auth server answers to A1-A5** (section 4.2). Blocks D-01. Owner: auth team.
2. **The service layer source** (`PretService`, `PenaliteAdherentService`, `ReservationService`, `NoticeService`, `AdherentService`) to confirm A-1, A-3 and A-7 (B-4).
3. **`OPERATION` table values and a sample of `HISTORIQUE_AUTH`** (history attribution, 21.3).
4. **Row counts per table and the profiling results** of 21.2.
5. **Meaning and values:** `ETAT_DUREE`, the unit of `DUREE_RESERVATION`, `PENALITE` contents, `ETAT_ADHERENT`, `POSITION`, `ETAT_EXEMPLAIRE`.
6. **Calendar and policy:** weekend days, holidays, library timezone, whether the due date rolls over weekends and holidays (A-7), whether the hold clock pauses on closed days, whether penalized people may reserve, maximum renewals.
7. **HTTP or HTTPS policy** (B-3).
8. **Notification contract** with the school team (B-2).
9. **VM specification** (CPU, RAM, disk) and the real backup target. The backup must run before go-live.
10. **Scanner model and output format.** EPUB read-online decision.
11. **Rights:** who sets access tiers, which sources are open access, and the thesis deposit agreement.
12. **Data protection contact** and retention confirmation.
13. **Embedding and LLM model choice,** after the workstation exists.

## Appendix A. Mini-project carry-over map

- **AuthController:** rewritten per section 4. Defects to remove: certificate validation disabled, JWT in a JavaScript-readable cookie with `Secure=false`, auth URLs (including the app key) written to the console, a new `HttpClient` per call, a 404 that reveals whether an account exists, and default fallback secrets (`AppKey`).
- **MockAuthController:** moves to a test-only project (4.7).
- **AdherentController:** becomes People and Cards. `Pret/Check` and `Restitution/Check` become the card lookup (4.6). Create and update become person administration plus card operations. The placeholder photo URL becomes the photo proxy.
- **NoticeController:** Catalog. The `CheckNotice` rules move into borrow eligibility (6.2). `Exemplaire/Bloques` becomes the list of copies held by `ready` reservations.
- **PretController:** the atomic borrow of 6.3.
- **RestitutionController:** return and renewal of 6.4 (the misspelled `Renouvler` route is renamed).
- **ReservationController:** the reservation module of 6.5. `Relances` becomes the notification flow.
- **PenaliteAdherentController:** penalty revoke replaces delete. `GetRelancesRetard` becomes the `overdue_reminders` job.
- **PenaliteController and CategorieController:** merged into category administration with the penalty multiplier.
- **JoursFeriesController:** holiday administration.
- **EtatAdherentController and PositionController:** lookups.
- **ImageController:** becomes the mock `IPhotoProvider`, test-only.
- **WeatherForecastController:** deleted.
- **Everywhere:** every endpoint declares an explicit authorization policy, every list is paginated with a server-side cap, and business failures return typed errors instead of HTTP 200.
