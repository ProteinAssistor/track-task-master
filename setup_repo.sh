#!/usr/bin/env bash
set -e

REPO_URL="<YOUR_GITHUB_REPO_URL>"
PROJECT_DIR="mantas-etl-automation"

mkdir -p "$PROJECT_DIR"/{owb_exports,configs,output}
cd "$PROJECT_DIR"

# .gitignore to prevent pushing sensitive corporate exports or generated outputs
cat << 'EOF' > .gitignore
owb_exports/*
!owb_exports/.gitkeep
output/
__pycache__/
*.pyc
.DS_Store
EOF

touch owb_exports/.gitkeep

# README.md
cat << 'EOF' > README.md
# Mantas ETL Migration Prep Toolkit

Offline Python 3 standard-library utilities to accelerate OWB-to-Informatica migration prep:
1. `1_owb_extractor.py` — Parses exported OWB PL/SQL scripts into a starter STTM CSV.
2. `2_recon_sql_gen.py` — Generates parameterized Oracle SQL parity and `MINUS` reconciliation scripts.
3. `3_infa_ops_gen.py` — Generates Informatica `.par` files, `pmrep` import XMLs, and `pmcmd` execution scripts.
EOF

# Sample configs
cat << 'EOF' > configs/recon_config.csv
domain,legacy_table,new_table,key_cols,sum_cols,date_col
ODS_TXN,MANTAS_STG_OLD.STG_TRXN,MANTAS_STG_NEW.STG_TRXN,TRXN_INTRL_REF_ID,TRXN_BASE_AM;TRXN_FUNC_AM,DATA_DUMP_DT
REDW_CUST,MANTAS_STG_OLD.STG_CUST,MANTAS_STG_NEW.STG_CUST,CUST_INTRL_ID,,DATA_DUMP_DT
REDW_ACCT,MANTAS_STG_OLD.STG_ACCT,MANTAS_STG_NEW.STG_ACCT,ACCT_INTRL_ID,MTH_AVG_BAL_AM,DATA_DUMP_DT
EOF

cat << 'EOF' > configs/infa_workflows.csv
folder,workflow,session,source_conn,target_conn,src_file_dir,src_file_name
MANTAS_AML,wkf_ods_trxn_load,s_m_ods_trxn_load,CNX_ODS_SRC,CNX_MANTAS_STG,/infa_shared/SrcFiles/ODS,ods_trxn_daily.dat
MANTAS_AML,wkf_redw_cust_load,s_m_redw_cust_load,CNX_REDW_T25,CNX_MANTAS_STG,,
MANTAS_AML,wkf_redw_acct_load,s_m_redw_acct_load,CNX_REDW_T25,CNX_MANTAS_STG,,
EOF

# Script 1: OWB Logic Extractor
cat << 'EOF' > 1_owb_extractor.py
import csv
import re
from pathlib import Path

INPUT_DIR = Path("owb_exports")
OUTPUT_CSV = Path("output/owb_sttm_starter.csv")

TARGET_RE = re.compile(r"\b(?:INSERT\s+INTO|MERGE\s+INTO|UPDATE)\s+([A-Z0-9_.$#]+)", re.IGNORECASE)
SOURCE_RE = re.compile(r"\b(?:FROM|JOIN)\s+([A-Z0-9_.$#]+)", re.IGNORECASE)
WHERE_RE = re.compile(r"\bWHERE\b(.*?)(?:\bGROUP\s+BY\b|\bORDER\s+BY\b|\bUNION\b|;)", re.IGNORECASE | re.DOTALL)
CASE_RE = re.compile(r"\bCASE\b.*?\bEND\b", re.IGNORECASE | re.DOTALL)

def clean_sql(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.DOTALL)
    text = re.sub(r"--.*?$", " ", text, flags=re.MULTILINE)
    return text

def parse_owb_files():
    OUTPUT_CSV.parent.mkdir(parents=True, exist_ok=True)
    sql_files = list(INPUT_DIR.glob("*.sql")) + list(INPUT_DIR.glob("*.pkb")) + list(INPUT_DIR.glob("*.pls"))

    rows = []
    for file_path in sorted(sql_files):
        raw_text = file_path.read_text(encoding="utf-8", errors="ignore")
        cleaned = clean_sql(raw_text)

        targets = sorted(set(m.upper() for m in TARGET_RE.findall(cleaned)))
        sources = sorted(set(m.upper() for m in SOURCE_RE.findall(cleaned) if m.upper() not in ("DUAL", "SELECT")))
        where_clauses = [re.sub(r"\s+", " ", w).strip()[:250] for w in WHERE_RE.findall(cleaned)]
        case_blocks = CASE_RE.findall(cleaned)

        rows.append({
            "owb_file": file_path.name,
            "target_tables": "; ".join(targets),
            "source_tables": "; ".join(sources),
            "case_statement_count": len(case_blocks),
            "sample_where_filters": " | ".join(where_clauses[:3]),
            "sttm_status": "Pending Review",
            "infa_mapping_name": f"m_{file_path.stem.lower()}"
        })

    fieldnames = [
        "owb_file", "target_tables", "source_tables",
        "case_statement_count", "sample_where_filters",
        "sttm_status", "infa_mapping_name"
    ]
    with OUTPUT_CSV.open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(rows)

    print(f"Processed {len(rows)} OWB files -> {OUTPUT_CSV}")

if __name__ == "__main__":
    parse_owb_files()
EOF

# Script 2: Reconciliation SQL Generator
cat << 'EOF' > 2_recon_sql_gen.py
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
    with CONFIG_CSV.open("r", encoding="utf-8") as