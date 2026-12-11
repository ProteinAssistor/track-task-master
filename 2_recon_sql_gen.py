import csv
from pathlib import Path

CONFIG_CSV = Path("configs/recon_config.csv")
OUT_DIR = Path("output/recon_sql")

SQL_TEMPLATE = """-- =====================================================================
-- Reconciliation Script: {domain}
-- Legacy (OWB):  {legacy_table}
-- Target (Infa): {new_table}
-- Usage (SQL*Plus / SQLcl): @{filename} 2026-12-01
-- =====================================================================
DEFINE BIZ_DT = '&1'

PROMPT === 1. ROW COUNT PARITY ({domain}) ===
SELECT 'LEGACY_OWB' AS SOURCE_SYS, COUNT(*) AS ROW_CNT
  FROM {legacy_table}
 WHERE {date_col} = TO_DATE('&BIZ_DT', 'YYYY-MM-DD')
UNION ALL
SELECT 'NEW_INFA' AS SOURCE_SYS, COUNT(*) AS ROW_CNT
  FROM {new_table}
 WHERE {date_col} = TO_DATE('&BIZ_DT', 'YYYY-MM-DD');

PROMPT === 2. KEY & AGGREGATE CHECKSUMS ({domain}) ===
SELECT 'LEGACY_OWB' AS SOURCE_SYS,
       COUNT(DISTINCT {first_key}) AS DISTINCT_KEYS{sum_select}
  FROM {legacy_table}
 WHERE {date_col} = TO_DATE('&BIZ_DT', 'YYYY-MM-DD')
UNION ALL
SELECT 'NEW_INFA' AS SOURCE_SYS,
       COUNT(DISTINCT {first_key}) AS DISTINCT_KEYS{sum_select}
  FROM {new_table}
 WHERE {date_col} = TO_DATE('&BIZ_DT', 'YYYY-MM-DD');

PROMPT === 3. ROWS IN LEGACY_OWB BUT MISSING/DIFFERENT IN NEW_INFA (Top 100) ===
SELECT * FROM (
    SELECT {key_cols_sql}{sum_cols_plain}
      FROM {legacy_table}
     WHERE {date_col} = TO_DATE('&BIZ_DT', 'YYYY-MM-DD')
    MINUS
    SELECT {key_cols_sql}{sum_cols_plain}
      FROM {new_table}
     WHERE {date_col} = TO_DATE('&BIZ_DT', 'YYYY-MM-DD')
) WHERE ROWNUM <= 100;

PROMPT === 4. ROWS IN NEW_INFA BUT MISSING/DIFFERENT IN LEGACY_OWB (Top 100) ===
SELECT * FROM (
    SELECT {key_cols_sql}{sum_cols_plain}
      FROM {new_table}
     WHERE {date_col} = TO_DATE('&BIZ_DT', 'YYYY-MM-DD')
    MINUS
    SELECT {key_cols_sql}{sum_cols_plain}
      FROM {legacy_table}
     WHERE {date_col} = TO_DATE('&BIZ_DT', 'YYYY-MM-DD')
) WHERE ROWNUM <= 100;
"""

def generate_recon_sql():
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    with CONFIG_CSV.open("r", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            keys = [k.strip() for k in row["key_cols"].split(";") if k.strip()]
            sums = [s.strip() for s in row["sum_cols"].split(";") if s.strip()]

            sum_select = "".join([f",\n       SUM(NVL({c}, 0)) AS SUM_{c}" for c in sums])
            sum_cols_plain = "".join([f", {c}" for c in sums])
            filename = f"recon_{row['domain'].lower()}.sql"

            sql_body = SQL_TEMPLATE.format(
                domain=row["domain"],
                legacy_table=row["legacy_table"],
                new_table=row["new_table"],
                date_col=row["date_col"],
                first_key=keys[0],
                key_cols_sql=", ".join(keys),
                sum_select=sum_select,
                sum_cols_plain=sum_cols_plain,
                filename=filename
            )
            (OUT_DIR / filename).write_text(sql_body, encoding="utf-8")
            print(f"Generated {OUT_DIR / filename}")

if __name__ == "__main__":
    generate_recon_sql()