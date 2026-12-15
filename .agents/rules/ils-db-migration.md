# ILS database migration rules (always on)

## Safety
- Never connect to the production Oracle database. Work only from files in this repo.
  Anything that must run on production is delivered as a script for a human to run,
  and it must be read-only unless it is explicitly named `*_apply_*.sql`.
- Never read, print, store or migrate passwords (ADMIN.PASSWORD, UTILISATEUR.MOTDEPASSE).
- Secrets come from environment variables. Never hardcode a DSN, user or password.
- Never invent facts about production data (row counts, values, charset). If a fact is
  missing, write it as an OPEN item with the safest default, and give the SQL that
  would answer it.

## Oracle 11g compatibility (the source system)
- All SQL meant for the source must run on 11.2: identifiers max 30 characters, no
  IDENTITY columns, no FETCH FIRST / OFFSET, no JSON, no VARCHAR2 over 4000.
- Production is live. Constraints are added `ENABLE NOVALIDATE` first, indexes with
  `CREATE INDEX ... ONLINE`, and every change comes with its rollback statement.
- Oracle drivers: python-oracledb thin mode does NOT support 11g. Use thick mode with
  Instant Client 19.x, or export CSV with SQL*Plus/SQLcl.

## PostgreSQL target
- PostgreSQL 14+. Schema `ils`, legacy staging in schema `legacy`.
- Every foreign key is enforced. Every FK column has an index unless justified.
- Text columns are `text`, timestamps are `timestamptz`, ids are `bigint GENERATED ALWAYS AS IDENTITY`.
- Migrations are idempotent, run in one transaction per step, and end with a
  reconciliation check that aborts on any mismatch.
- Bad source rows are reported and decided by a human (delete, repair, archive to legacy).
  Never truncate or drop data silently.

## Decisions already made (do not reopen without a written reason)
- Identity is `person`. The old ID_ADHERENT is a reusable card code in `card.code`.
- `person.compte` is the school account (compteUtilisateur). It is nullable for adherents
  without a school account. `person.school_uid` is the permanent school id.
- Authentication is delegated to the school auth server. The app issues its own JWT
  plus refresh token. No passwords in our database.
- Roles and permissions are rows (`app_role`, `permission`, `role_permission`, `person_role`).
  Starting roles: ADMIN, CIRCULATION, ACQUISITION. "Adherent" is implicit, not a role.
- Staff use a separate app from the OPAC. Staff roles live in `person_role`.
- HISTORIQUE_AUTH + OPERATION become `audit_log` + `audit_action`. `audit_log` is
  append-only and partitioned by month. A fuller audit system comes later, so keep
  the table generic.
- Closed-loan history is not attributed to a person unless a boundary date proves it
  (contract section 21.3).

## Output conventions
- Each deliverable is a file in the repo, not only text in chat.
- Every claim about the existing schema cites the file in `DB_schema/` it came from.
- At the end of every task, produce a Walkthrough artifact listing what was run and the real output.