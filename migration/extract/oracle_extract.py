#!/usr/bin/env python3
"""
migration/extract/oracle_extract.py
Production extractor: Oracle 11g Release 2 (MATAOUI) -> PostgreSQL `legacy` schema.

Requirements & Safety Invariants:
  1. Uses python-oracledb in THICK MODE (Instant Client 19.x required for 11gR2;
     thin mode does not connect to Oracle 11.2).
  2. Explicit column lists for all 61 tables. NEVER runs SELECT *.
  3. Hard security block: ADMIN.PASSWORD and UTILISATEUR.MOTDEPASSE are omitted
     and guarded by a runtime assertion before any SQL executes.
  4. All connection settings come from environment variables:
       ORACLE_CLIENT_LIB_DIR  (e.g. /opt/oracle/instantclient_19_23)
       ORACLE_DSN             (e.g. host:1521/ORCL)
       ORACLE_USER            (read-only user or MATAOUI)
       ORACLE_AUTH_SECRET     (env var holding Oracle login secret; never logged)
       ORACLE_SCHEMA          (defaults to MATAOUI)
       PG_DSN                 (e.g. host=127.0.0.1 port=5432 dbname=catlib_ils user=ils_owner)
  5. Opens Oracle in `SET TRANSACTION READ ONLY` so all 61 tables and row-count
     checks reflect a single point-in-time SCN snapshot.
  6. Verifies `oracle_count == staged_count` for every table and writes
     `legacy.extract_manifest`. Aborts loudly on any mismatch.
"""

from __future__ import annotations

import os
import re
import sys
from typing import Dict, List, Tuple

FORBIDDEN_COLUMNS = frozenset({"PASSWORD", "MOTDEPASSE"})

# Explicit column allowlist for all 61 Oracle MATAOUI tables (alphabetical).
# ADMIN.PASSWORD and UTILISATEUR.MOTDEPASSE are excluded by design.
TABLE_COLUMNS: List[Tuple[str, List[str]]] = [
    ("ADHERENT", ["ID_ADHERENT", "NOM", "PRENOM", "ID_POSITION", "ID_CATEGORIE", "ETAT_ADHERENT"]),
    ("ADMIN", ["ID_ADMIN"]),
    ("AQUISITION", ["NUM_COMMANDE", "ID_EXEMPLAIRE", "PRIX_UNITAIRE"]),
    ("AUTEUR", ["ID_NOTICE", "ID_MENTION_RES"]),
    ("AUTEUR_SECONDAIRE", ["ID_NOTICE", "ID_MENTION_RES", "ID_FONCTION"]),
    ("CATEGORIE", ["ID_CATEGORIE", "LIBELLE_CATEGORIE", "NOMBRE_DOCUMENT", "DUREE_PRET"]),
    ("COLLECTION", ["ID_COLLECTION", "TITRE_COLLECTION", "SOUS_TITRE_COLLECTION", "ISSN_COLLECTION"]),
    ("COMMANDE", ["NUM_COMMANDE", "OBSERVATION", "DATE_RECEPTION", "MONTANT_GLOBAL", "ID_FOURNISSEUR"]),
    ("COPIE_HISTO_PENALITE_ADHERENT", ["ID_ADHERENT", "DATE_PENALITE", "NOMBRE_JOURS_PENALITE"]),
    ("CO_AUTEUR", ["ID_NOTICE", "ID_MENTION_RES"]),
    ("DIPLOME", ["ID_DIPLOME", "DIPLOME"]),
    ("DISCIPLINE", ["ID_DISCIPLINE", "DISCIPLINE"]),
    ("EDITEUR", ["ID_EDITEUR", "EDITEUR"]),
    ("ETABLISSEMENT", ["ID_ETABLISSEMENT", "ETABLISSEMENT"]),
    ("ETAT_ADHERENT", ["ID_ETAT", "DESC_ETAT"]),
    ("ETAT_EXEMPLAIRE", ["ID_ETAT", "LIBELLE_ETAT"]),
    ("EXEMPLAIRE", ["ID_EXEMPLAIRE", "ID_ETAT", "COTE"]),
    ("FONCTION", ["ID_FONCTION", "FONCTION"]),
    ("FOURNISSEUR", ["ID_FOURNISSEUR", "RAISON_SOCIALE", "ADRESSE", "NUM_TEL", "MAIL"]),
    ("HISTORIQUE_AUTH", ["ID_ADMIN", "DATE_OPERATION", "ID_ADHERENT", "ID_TYPE_OPERATION"]),
    ("HISTORIQUE_PENALITE_ADHERENT", ["ID_ADHERENT", "DATE_PENALITE", "NOMBRE_JOURS_PENALITE"]),
    ("HISTORIQUE_PRET", ["ID_ADHERENT", "ID_EXEMPLAIRE", "DATE_PRET", "DATE_RETOUR"]),
    ("JOURS_FERIES", ["DATE_JOUR_FERIE"]),
    ("LANGUE", ["ID_LANGUE", "LANGUE"]),
    ("MENTION_EDITION", ["ID_NOTICE", "MENTION"]),
    ("MENTION_RESPONSABILITE", ["ID_MENTION_RES", "NOM", "AUTRE_PARTIE", "COLLECTIVITE"]),
    ("MENTION_RES_COLLECTION", ["ID_COLLECTION", "ID_MENTION_RES"]),
    ("MOTS_CLES", ["ID_MOT_CLE", "MOT_CLE", "IS_INDEXED"]),
    ("MOTS_VIDES", ["MOT_VIDE"]),
    ("NEWACQUIS", ["ID_NOTICE"]),
    (
        "NOTICE",
        [
            "ID_NOTICE",
            "ID_SOURCE_ARTICLE",
            "ID_TYPE",
            "ID_PERIODICITE",
            "TITRE_PROPRE",
            "SOUS_TITRE",
            "N_PARTIE",
            "COLLATION_IMP_MATERIELLE",
            "COLLATION_AUTRES_CAR_MAT",
            "COLLATION_FORMAT",
            "NBR_EXEMPLE",
            "COTE",
            "LOCALISATION",
            "CDD",
            "RESUME",
            "ISBN",
            "DATE_1ER_PUB",
            "TITRE_CLE",
            "NUMERO_VOL",
            "ISSN_NOTICE",
            "NOTE_GENERALE",
            "IS_INDEXED",
            "ACCESSIBILITE",
            "EXEMPLAIRE_EXISTE",
            "TYPE_DONNEES_RESOURCE_ELEC",
        ],
    ),
    ("NOTICE_COLLECTION", ["ID_NOTICE", "ID_COLLECTION", "NUMERO_DANS_COLLECTION"]),
    ("NOTICE_DIP_DIS_ETAB", ["ID_DIPLOME", "ID_ETABLISSEMENT", "ID_DISCIPLINE", "ID_NOTICE", "NOTE_TEXTE", "ANNE_SOUTENANCE"]),
    ("NOTICE_EDITION", ["ID_VILLE", "ID_EDITEUR", "ID_NOTICE", "DATE_EDITION"]),
    ("NOTICE_LANGUE", ["ID_NOTICE", "ID_LANGUE"]),
    ("NOTICE_MENTION_EDITION", ["ID_NOTICE", "MENTION_EDITION"]),
    ("NOTICE_MOT_CLE", ["ID_NOTICE", "ID_MOT_CLE"]),
    ("NOTICE_TERME", ["ID_TERME", "ID_NOTICE", "POIDS_TERME"]),
    ("NOTICE_TERME_EXACT", ["ID_TERME_EXACT", "ID_NOTICE", "POIDS_TERME"]),
    ("NOTICE_THEME", ["ID_NOTICE", "ID_THEME"]),
    ("OPERATION", ["ID_OPERATION", "OPERATION"]),
    ("PARAMETRES_CATLIB_PRET", ["DUREE_RESERVATION"]),
    ("PAYS", ["ID_PAYS", "PAYS"]),
    ("PAYS_PUBLICATION", ["ID_NOTICE", "ID_PAYS"]),
    ("PENALITE", ["ID_CATEGORIE", "JOURS_RETARD", "NOMBRE_JOURS_RETARD"]),
    ("PENALITE_ADHERENT", ["ID_ADHERENT", "DATE_PENALITE", "NOMBRE_JOURS_PENALITE"]),
    ("PENALITE_ADHERENT_TEMP", ["ID_ADHERENT", "DATE_PENALITE", "NOMBRE_JOURS_PENALITE"]),
    ("PERIODICITE", ["ID_PERIODICITE", "PERIODICITE"]),
    ("POSITION", ["ID_POSITION", "LIBELLE_POSITION"]),
    ("PRET", ["ID_ADHERENT", "ID_EXEMPLAIRE", "DATE_PRET", "ETAT_DUREE"]),
    ("RESERVATION", ["ID_ADHERENT", "COTE", "HEURE_RESERVATION"]),
    ("SELECTION", ["ID_SELECTION", "LIBELLE_SELECTION"]),
    ("SELECTION_NOTICE", ["ID_SELECTION", "ID_NOTICE"]),
    ("SOURCE_ARTICLE", ["ID_SOURCE_ARTICLE", "TITRE_SOURCE_ARTICLE", "DATE_PUB_ARTICLE", "INTERVALE_PAGE", "NUMERO_REVUE", "ISSN_REVUE"]),
    ("TABLE_CDD", ["CDD", "LIBELLE"]),
    ("TERME", ["ID_TERME", "TERME"]),
    ("TERME_EXACT", ["ID_TERME_EXACT", "TERME_EXACT"]),
    ("THEME", ["ID_THEME", "THEME"]),
    ("TYPE_NOTICE", ["ID_TYPE", "TYPE_NOTICE"]),
    ("UTILISATEUR", ["COMPTE", "NOM", "COLUMN1", "EMAIL", "DATECRERATIONCOMPTE"]),
    ("VILLE", ["ID_VILLE", "VILLE"]),
]

IDENT_RE = re.compile(r"^[A-Z][A-Z0-9_]{0,29}$")


def validate_manifest_spec() -> None:
    if len(TABLE_COLUMNS) != 61:
        raise RuntimeError(f"Expected 61 Oracle tables, found {len(TABLE_COLUMNS)}")
    for table, cols in TABLE_COLUMNS:
        if not IDENT_RE.match(table):
            raise RuntimeError(f"Invalid Oracle 11g table identifier: {table}")
        if not cols:
            raise RuntimeError(f"Empty column list for {table}")
        for col in cols:
            if col.upper() in FORBIDDEN_COLUMNS:
                raise RuntimeError(f"SECURITY ABORT: forbidden credential column {table}.{col}")
            if not IDENT_RE.match(col):
                raise RuntimeError(f"Invalid Oracle 11g column identifier: {table}.{col}")


def require_env(name: str) -> str:
    val = os.environ.get(name, "").strip()
    if not val:
        raise RuntimeError(f"Missing required environment variable: {name}")
    return val


def run_extract() -> None:
    validate_manifest_spec()

    import oracledb  # type: ignore
    import psycopg  # type: ignore

    client_dir = require_env("ORACLE_CLIENT_LIB_DIR")
    ora_dsn = require_env("ORACLE_DSN")
    ora_user = require_env("ORACLE_USER")
    ora_secret = require_env("ORACLE_AUTH_SECRET")
    ora_schema = os.environ.get("ORACLE_SCHEMA", "MATAOUI").strip().upper()
    pg_dsn = require_env("PG_DSN")

    if not IDENT_RE.match(ora_schema):
        raise RuntimeError(f"Invalid ORACLE_SCHEMA: {ora_schema}")

    # Mandatory thick mode for Oracle 11gR2
    oracledb.init_oracle_client(lib_dir=client_dir)

    batch_size = int(os.environ.get("EXTRACT_BATCH_SIZE", "2000"))
    summary: Dict[str, Tuple[int, int]] = {}

    with oracledb.connect(user=ora_user, password=ora_secret, dsn=ora_dsn) as ora_conn:
        with ora_conn.cursor() as ora_cur:
            # Pin consistent SCN snapshot across all 61 tables and row-count queries
            ora_cur.execute("SET TRANSACTION READ ONLY")

            with psycopg.connect(pg_dsn) as pg_conn:
                with pg_conn.cursor() as pg_cur:
                    pg_cur.execute("TRUNCATE TABLE legacy.extract_manifest")

                    for table, cols in TABLE_COLUMNS:
                        ora_cols_sql = ", ".join(f'"{c}"' for c in cols)
                        pg_table = table.lower()
                        pg_cols_sql = ", ".join(c.lower() for c in cols)

                        ora_cur.execute(f'SELECT COUNT(*) FROM "{ora_schema}"."{table}"')
                        ora_count = int(ora_cur.fetchone()[0])

                        pg_cur.execute(f"TRUNCATE TABLE legacy.{pg_table}")

                        ora_cur.arraysize = batch_size
                        ora_cur.execute(f'SELECT {ora_cols_sql} FROM "{ora_schema}"."{table}"')

                        with pg_cur.copy(f"COPY legacy.{pg_table} ({pg_cols_sql}) FROM STDIN") as copy:
                            while True:
                                rows = ora_cur.fetchmany(batch_size)
                                if not rows:
                                    break
                                for row in rows:
                                    # Strip embedded NUL bytes if any corrupt Pascal string exists
                                    cleaned = tuple(
                                        v.replace("\x00", "") if isinstance(v, str) else v
                                        for v in row
                                    )
                                    copy.write_row(cleaned)

                        pg_cur.execute(f"SELECT COUNT(*) FROM legacy.{pg_table}")
                        staged_count = int(pg_cur.fetchone()[0])

                        if ora_count != staged_count:
                            raise RuntimeError(
                                f"ROW COUNT MISMATCH on {table}: Oracle={ora_count}, PostgreSQL={staged_count}"
                            )

                        pg_cur.execute(
                            """
                            INSERT INTO legacy.extract_manifest (table_name, oracle_row_count, staged_row_count)
                            VALUES (%s, %s, %s)
                            """,
                            (pg_table, ora_count, staged_count),
                        )
                        summary[table] = (ora_count, staged_count)
                        print(f"[OK] {table:<32} oracle={ora_count:>8} staged={staged_count:>8}")

                pg_conn.commit()

    print(f"\nExtraction complete: {len(summary)} tables verified with 0 row-count differences.")


if __name__ == "__main__":
    if "--check-spec" in sys.argv:
        validate_manifest_spec()
        print("Spec check OK: 61 tables, explicit columns, zero credential columns.")
        sys.exit(0)
    run_extract()
