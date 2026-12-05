# FinGuard AI — Credit Risk Scoring & NPL Early Warning

FinGuard AI analyses a bank's loan portfolio to explain why non-performing loans (NPL) are rising, predicts which loans are likely to default in the next 12 months, and gives the collections team a watchlist of loans that can still be saved.

> **Stack:** MS SQL Server · T-SQL · Python (numpy) · ASP.NET Core MVC (.NET 8) · Chart.js
>
> **Docs:** [Functional Requirements (FRD)](docs/FRD.md) · [PD model report](docs/model_report.md)
>
> All data is synthetic. No personal data is generated or stored.

## Status

| Phase | Content | Status |
|---|---|---|
| 1 | Data model, integrity constraints, business rules (FRD) | done |
| 2 | Synthetic portfolio with planted risk stories and an answer key | done |
| 3 | Month-end DPD / stage engine, NPL & vintage analysis, early-warning rules | done |
| 4 | Logistic-regression PD model, out-of-time validation, expected loss | done |
| 5 | Web app: risk dashboard, watchlist, loan detail | planned |

## Run (Phases 1–4)

```powershell
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\01_create_tables.sql
sqlcmd -S .\SQLEXPRESS -E -C -f 65001 -i database\tests\01_schema_constraint_tests.sql
python scripts\generate_data.py              # writes database\02_seed_data.sql (~22 MB)
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\02_seed_data.sql
sqlcmd -S .\SQLEXPRESS -E -C -f 65001 -i database\tests\02_seed_data_checks.sql
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\03_month_end_engine.sql
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\04_portfolio_views.sql
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\05_early_warning.sql
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\06_engine_tests.sql   # builds month-ends, back-tests the rules, runs the acceptance tests
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\07_model_dataset.sql
pip install numpy pyodbc
python scripts\pd_model.py --server .\SQLEXPRESS   # fits, validates, scores 2026-11-30, writes docs\model_report.md
```
