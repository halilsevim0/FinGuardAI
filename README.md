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
| 5 | Web app: risk dashboard, watchlist, loan detail | done |

## Run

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
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\08_app_objects.sql   # watchlist audit table + views for the web app
dotnet run --project FinGuardWeb --urls http://localhost:5085
```

The connection string is in `FinGuardWeb/appsettings.json` (`Server=.\SQLEXPRESS`, Windows authentication); change the server name if yours differs.

## Web app (Phase 5)

| Screen | What it answers |
|---|---|
| **Risk dashboard** | Is the portfolio getting worse, and where? NPL trend, NPL by sector, segment NPL one year apart, the digital-channel difference-in-differences, expected loss by grade, back-tested precision of each early-warning rule, and a 12-month pooled roll-rate matrix. |
| **Watchlist · Early warnings** | Who should collections call today? Warnings of the chosen month end, filtered by rule, status and grade, worst expected loss first. |
| **Watchlist · Quiet risks** | Which performing loans does the model rate E/F although no rule has fired? 459 loans, 80.4 M TRY expected loss at 2026-11-30. |
| **Loan detail** | Everything before the call: contract, debt-service ratio, current DPD and stage, PD with the formula EL = PD × LGD × EAD and the top risk factors, the warnings with a suggested action, month-end and bureau-score history, payments, schedule and the customer's other loans. |

**Watchlist workflow** (`Services/WatchlistWorkflow.cs`): Open → Contacted → Closed, or Open → Closed. Closing needs an outcome (promise to pay, restructure, cured, legal, no contact); every change needs the officer's name and a note of at least 10 characters. An officer can act on one warning or on all warnings of the loan in the same status. The update is compare-and-set: it only changes rows still in the status the officer saw, so two officers cannot overwrite each other. Each change writes an `EarlyWarningActions` row in the same transaction; the database also enforces the allowed transitions with CHECK constraints.

**Limitations.** No login: the officer's name is typed in and remembered in a cookie for convenience, it is not authentication. The model, rules and month-end engine are run from SQL/Python, not from the web app.
