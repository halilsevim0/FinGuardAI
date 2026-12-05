# Functional Requirements Document — FinGuard AI

**Credit Risk Scoring & NPL Early Warning**
Version 0.4 (Phase 4) · Reference date **2026-12-01** · All data synthetic

---

## 1. Purpose

VeraBank A.Ş. (fictional) lends to retail customers and SMEs. Over the last year its non-performing loan (NPL) ratio has risen, and the collection team only hears about a problem loan once it is already 90 days late, when recovery is hardest and the loan has to be provisioned in full.

FinGuard AI answers three questions:

| # | Question | Users |
|---|---|---|
| Q1 | **Why is the NPL ratio rising?** Which products, segments, sectors, channels and disbursement periods (vintages) drive it? | Risk management, credit policy |
| Q2 | **Which loans are likely to default in the next 12 months?** A probability of default (PD) per loan, a risk grade and the reasons. | Risk management, collections |
| Q3 | **What should we do today?** A watchlist of loans that show early warning signs while they can still be saved, with the follow-up recorded. | Collections team |

It also quantifies the money at stake: **expected loss** = PD × LGD × EAD for the portfolio, by segment.

## 2. Scope

### In scope (v1)
- Retail (consumer, vehicle, mortgage) and SME (working capital, investment) amortising loans in TRY.
- Monthly month-end snapshots: days past due (DPD), bucket, IFRS 9-style stage, exposure.
- Portfolio analytics: NPL ratio trend, vintage curves, roll rates, segment breakdowns.
- Four rule-based early-warning signals (§6).
- A logistic-regression PD model trained and validated in Python, scores written back to SQL (§7).
- Web app: portfolio dashboard, watchlist work queue, loan detail (Phase 5).

### Out of scope (v1)
- Credit cards and overdrafts (revolving products have no installment schedule).
- Restructuring, early repayment, write-off and recovery cash flows. A loan in default keeps its schedule.
- Regulatory capital (Basel IRB) and the full IFRS 9 lifetime-ECL calculation. v1 uses 12-month EL as an indicator.
- Foreign-currency loans.

## 3. Stakeholders & Users

| Role | Uses | Needs |
|---|---|---|
| Chief Risk Officer | Dashboard | NPL trend, expected loss, which segment is getting worse |
| Credit policy analyst | Dashboard, SQL views | Vintage and channel analysis to change approval rules |
| Collections officer | Watchlist | Who to call today, why, and a place to record the outcome |
| Model validator | Model report | Discrimination (AUC/Gini), calibration, stability on unseen months |

## 4. Data Requirements

### 4.1 Entities

| Table | Type | Grain | Notes |
|---|---|---|---|
| `Customers` | master | one borrower | Retail or SME. No names or IDs (data minimisation). `MonthlyIncome` is net salary for retail and average monthly operating cash flow for SMEs, so the debt-service ratio (installment / income) means the same thing for both. |
| `LoanProducts` | reference | one product | Carries LGD and allowed terms. |
| `BureauScores` | history | customer × month-end | Credit bureau score 1–1900. |
| `Loans` | contract | one loan | What was agreed at disbursement, including the application score and income. |
| `Installments` | schedule | loan × installment no | Principal and interest due per month (annuity). |
| `Payments` | transactions | one payment | Paid against the loan, not a specific installment. |
| `LoanMonthEnd` | output | loan × month-end | DPD, bucket, stage, exposure. Built by the engine. |
| `EarlyWarnings` | output + workflow | loan × month-end × rule | Watchlist items and their follow-up. |
| `RiskScores` | output | loan × score date × model version | PD, grade, EAD, LGD, EL, top factors. |

### 4.2 Design decisions

- **No stored loan status or DPD on `Loans`.** Both change every day and follow from the schedule and the payments. Storing them would create a second truth that eventually disagrees with the payments. They are derived into `LoanMonthEnd`.
- **Payments belong to the loan, and are allocated FIFO.** Customers pay amounts, not installment numbers. The bank applies each payment to the oldest unpaid installment first. This is the convention that makes DPD well defined (§5.1).
- **Composite natural key on `Installments` (LoanId, InstallmentNo).** The key itself prevents loading the same installment twice.
- **Application data is frozen on the loan** (`ApplicationBureauScore`, `ApplicationIncome`). The model must use only what was known at the time. Using today's score to explain a decision made a year ago would leak the future into the model.
- **LGD lives in `LoanProducts`**, so a policy change is a data change, not a code change.
- **Output tables carry CHECK constraints that restate the rules** (bucket from DPD, stage from DPD, grade from PD, EL = PD × LGD × EAD). A row that contradicts the rule cannot be stored, whatever code writes it.

### 4.3 Personal data
No names, national ID numbers, phone numbers or addresses are generated or stored. A customer is a code, a type, a city and the financial attributes the model needs. Birth year is kept instead of a date of birth.

### 4.4 Integrity rules enforced by the database

| Rule | Constraint |
|---|---|
| Retail has birth year and no sector; SME has founded year and a sector | `CK_Customers_TypeAttributes` |
| Bureau score in 1–1900, snapshot on a month-end | `CK_BureauScores_*` |
| One row per installment | `PK_Installments` |
| Payment amount > 0 | `CK_Payments_Amount` |
| Bucket and stage match DPD; a closed loan has nothing overdue or outstanding | `CK_LoanMonthEnd_*` |
| An early-warning item that is no longer Open records note, analyst and time; a Closed item records an outcome; one hit per loan, month and rule | `CK_EarlyWarnings_*`, `UQ_EarlyWarnings` |
| Grade matches PD; EL = PD × LGD × EAD (±0.01) | `CK_RiskScores_*` |

Tested in Phase 1: 22 of 22 constraint tests pass (valid rows accepted, invalid rows rejected).

## 5. Delinquency Rules

### 5.1 Definitions

All amounts in TRY. Snapshot date *D* is a month-end.

- **Cumulative due** at installment *i*: sum of `AmountDue` for installments 1..*i*.
- **Paid by D**: sum of `Payments.Amount` with `PaymentDate <= D`.
- **Overdue amount at D**: (sum of `AmountDue` with `DueDate <= D`) − (paid by D), floored at 0.
- **Oldest unpaid installment at D**: the first installment *i* whose cumulative due exceeds paid-by-D + materiality threshold, with `DueDate <= D`. Because payments are allocated FIFO, this is exactly the installment that is still open.
- **DPD at D**: *D* − `DueDate` of the oldest unpaid installment; 0 if there is none.
- **Materiality threshold: 10 TRY.** An unpaid remainder of 10 TRY or less does not make a loan past due (it is usually rounding or a bank fee). Without the threshold a 3-kuruş shortfall would count as a delinquent loan.
- **Outstanding principal at D**: `Principal` − (principal portion repaid by D), where repaid principal is allocated FIFO in the same way (interest of an installment is settled before its principal).
- **Closed**: every installment fully paid by *D*.
- **Rows per loan:** a loan has a month-end row from the month-end of its disbursement month up to and including the month-end at which it is closed.

### 5.2 Buckets and stages

| DPD | Bucket | Stage | Meaning |
|---|---|---|---|
| 0 | `0` | 1 | Performing |
| 1–30 | `1-30` | 1 | Performing, late |
| 31–60 | `31-60` | 2 | Significant increase in credit risk |
| 61–90 | `61-90` | 2 | Significant increase in credit risk |
| > 90 | `90+` | 3 | **Non-performing (NPL)** |

The 30- and 90-day thresholds follow the backstops in IFRS 9 and the Turkish provisioning regulation. v1 uses DPD only; qualitative triggers (restructuring, bankruptcy) are out of scope.

### 5.3 Portfolio measures

- **NPL ratio at D** = outstanding principal of Stage 3 loans / outstanding principal of all open loans. Measured by amount, not count, because one large SME loan matters more than ten small consumer loans.
- **Vintage curve**: for loans disbursed in the same quarter, the share (by original principal) that has ever reached 90+ DPD, by months on book. Comparing vintages at the *same* age is the only fair comparison; a 3-month-old vintage always looks better than a 2-year-old one.
- **Roll rate** from bucket *a* to bucket *b*: share of loans in *a* at *D* that are in *b* at *D* + 1 month.

## 6. Early-Warning Rules

Evaluated at every month-end, for open loans in Stage 1 or 2 (a Stage 3 loan is already a default; it belongs to legal follow-up, not early warning).

| Code | Condition at month-end D | Rationale |
|---|---|---|
| `FIRST_MISS` | DPD > 0 at D, and DPD was 0 at every earlier month-end of the loan | The first missed payment of a loan with a clean history: the cheapest moment to call |
| `ROLL_FORWARD` | Bucket worsened at D compared with D−1, and also at D−1 compared with D−2 | Two consecutive steps toward default |
| `PARTIAL_PAYER` | In each of the last 3 calendar months, the loan received at least one payment but less than 90% of the installment due that month | Willing but unable to pay: candidate for restructuring |
| `SCORE_DROP` | Customer's bureau score fell by 150 points or more over the last 3 month-ends | Problems at other banks show up in the bureau before they reach us |

Thresholds (150 points, 90%, 3 months) are parameters of the procedure, not literals in the rules.

- **A rule fires on the month-end on which its condition becomes true** (false at the previous month-end). A loan whose score stays low for three months creates one watchlist item, not three.
- The procedure runs for the latest month-end in operation, or for a date range as a **back-test**. The back-test over the whole history is stored in `EarlyWarnings`. It is what the lead-time and precision figures in §9.1 are measured on.
- **Precision of a rule** = share of its alerts after which the loan reached 90+ DPD within 6 months. Only alerts with a full 6-month window are counted (`vw_EarlyWarningPrecision`).

**Watchlist workflow** (Phase 5): `Open → Contacted → Closed`, or `Open → Closed`. Closing requires an outcome (`PromiseToPay`, `Restructure`, `Cured`, `Legal`, `NoContact`), a note and the officer's name. Re-running the engine never changes an item an officer has worked on.

## 7. PD Model (Phase 4)

- **Target (default flag):** the loan reaches 90+ DPD at any month-end within the 12 months after the observation date.
- **Observation points:** every month-end at which the loan is open and not yet in Stage 3. Observations from 2024-12 to 2025-11 have a full 12-month outcome window ending at 2026-11; later ones are only scored.
- **Features (known at the observation date only),** built in SQL in `vw_ModelObservations`: current bureau score and its 3-month change, debt-service ratio (installment / income) and a flag for DSR > 45%, loan-to-value for secured products, first-3-months flag, current DPD bucket, 30+ DPD in the last 6 months, product, channel, and flags for the Construction and Tourism sectors (added after the Phase 3 sector analysis). The application score is not used next to the current score; the two are highly correlated.
- **Method:** logistic regression implemented in Python with numpy, fitted by Newton–Raphson (IRLS) with a small L2 penalty (0.5) that is not applied to the intercept. No black box: each coefficient can be read and explained. Continuous variables enter linearly in v1; binning is a v2 candidate (§9.2).
- **Validation:** out-of-time. Train on observation months 2024-12 … 2025-05, test on 2025-06 … 2025-11. Report AUC, Gini, KS, and calibration (predicted vs. observed default rate by grade).
- **Grades:** A < 1% · B 1–3% · C 3–7% · D 7–15% · E 15–30% · F ≥ 30% (12-month PD).
- **Scoring:** the final model is refitted on all labelled months (2024-12 … 2025-11) and scores every open loan at 2026-11-30. Stage 3 loans are already in default and get PD = 100%.
- **Expected loss:** EL = PD × LGD × EAD, with EAD = outstanding principal at the score date and LGD from `LoanProducts`. Overdue interest is left out of EAD in v1; adding the overdue amount would count overdue principal twice.
- **Explainability:** `TopFactors` lists the (up to) three features that push the loan's log-odds most above the portfolio average (coefficient × (value − mean)).

## 8. Synthetic Data Plan (Phase 2)

Generator: `scripts/generate_data.py`, fixed seed (2026), Python standard library only. Money is handled as integer kuruş throughout, so sums over thousands of installments are exact.

| Item | Generated |
|---|---:|
| Customers (borrowers) | 6,161 (≈75% retail, 25% SME) |
| Loans, disbursed 2024-06 … 2026-10 | 9,019 |
| Installments (full schedules) | 238,110 (82,441 due by 2026-11-30) |
| Payments | 78,628 |
| Bureau score snapshots (month-ends 2024-05 … 2026-11) | 190,991 |
| Expected month-end rows (answer key) | 92,279 |

The SQL file is about 22 MB and loads in about 60 seconds. It is not committed; it is regenerated from the script.

Each loan gets a **true monthly default hazard** from a known formula (logistic function of score, debt-service ratio, product, channel, sector and macro period). Whether and when it defaults is drawn from that hazard. Default happens at customer level: a customer who defaults stops paying all of their loans (cross-default), and loans that would have been disbursed after the default are never booked.

The answer key is written to the `qa` schema, as in PayFlow Recon:

| Table | Content | Used by |
|---|---|---|
| `qa.TrueParameters` | The 14 coefficients of the true monthly hazard (logit scale) | AC5: does the model recover the drivers? |
| `qa.LoanTruth` | Per loan: true DSR and LTV, default pattern (`Sudden`, `SignaledStop`, `SignaledPartial`), installment at which default started, cure episode, first 90+ month-end | AC2, AC3 |
| `qa.ExpectedMonthEnd` | Per loan and month-end: DPD, overdue amount, outstanding principal, closed flag, recomputed in Python from §5.1 | AC1: the SQL engine must reproduce it exactly |

Default patterns: 25% `Sudden` (stops paying, no prior signal), 40% `SignaledStop` (bureau score falls 170–380 points over 2–4 months, then stops), 35% `SignaledPartial` (score falls, then pays 30–70% of the installment for 2–4 months before stopping).

**False alarms.** 158 customers who never default get a temporary bureau-score drop of 150–300 points that recovers within 4–6 months (trouble at another bank that never reaches our loans). Without them a score drop would predict default perfectly, which no real signal does. They are drawn from a separate random stream (seed + 1), so adding them changed no payment or default.

**Planted stories** (what the analysis must uncover):

1. **Digital channel policy loosening.** From 2025-07 the minimum application score for digital consumer loans drops from 1,300 to 1,100. Digital vintages from Q3 2025 default about twice as often as earlier ones.
2. **Sector shock.** From 2026-03, Construction and Tourism SMEs see their default hazard roughly triple (high financing costs, weak season). Their bureau scores fall 2–4 months earlier.
3. **Debt-service stress.** Borrowers whose installment exceeds 45% of income default far more often, regardless of channel.
4. **Early signals precede default.** Most defaulters show a score drop and/or partial payments 2–4 months before reaching 90+ DPD; a minority (sudden defaults) show none.
5. **Cures exist.** Some loans reach 31–60 DPD and then catch up, so a single late payment is not a death sentence and the model has to learn the difference.

### 8.1 Generated data: story checks (Phase 2)

The generator recomputes each story from the data and refuses to write the file if one is not visible. Results for seed 2026:

| Story | Measure | Result |
|---|---|---|
| Portfolio | NPL ratio at 2026-11-30, by outstanding principal | **8.07%** (416 of 7,220 open loans) |
| 1. Digital policy | 12-month default rate of digital consumer loans: disbursed before 2025-07 vs. from 2025-07 (branch for comparison) | 2.95% → **5.13%** (branch 2.95%) |
| 2. Sector shock | SME NPL ratio, Construction + Tourism vs. other SMEs, Feb-2026 → Nov-2026 | 3.10% → **17.31%** vs. 4.02% → 5.93% |
| 3. Debt service | 12-month default rate, DSR > 45% vs. ≤ 45% | **8.94%** vs. 3.54% |
| 4. Early signals | Loans that reached 90+ DPD: 419. Share with a score drop ≥ 150 or partial payments before 90+ | **68.3%** |
| 5. Cures | Loans that reached 31+ DPD, returned to 0 and never reached 90+ | **185** |

`database/tests/02_seed_data_checks.sql` checks the loaded data independently in SQL: the schedule repays the principal exactly, application scores match the bureau history, products match customer types, collateral exists exactly for secured products, terms are within product limits, no loan is overpaid, payment dates are in range, and the answer key is complete and consistent. 9 of 9 checks pass; the SQL NPL ratio equals the generator's (8.07%).

## 9. Acceptance Criteria

| # | Criterion |
|---|---|
| AC1 | `LoanMonthEnd` DPD and overdue amounts match an independent Python recomputation for every loan and month-end (0 differences). |
| AC2 | Each planted story is visible in the analysis output: digital Q3-2025+ vintage curve above earlier vintages; Construction/Tourism NPL ratio rising from 2026-03. |
| AC3 | Early-warning rules: of loans that default, the share flagged at least one month before reaching 90+ DPD is reported, with the median lead time; re-running the engine adds no duplicates and keeps worked items. |
| AC4 | PD model on the out-of-time sample: AUC ≥ 0.75, and predicted default rate within ±30% (relative) of the observed rate in each grade with ≥ 100 observations. |
| AC5 | The model recovers the planted drivers: the signs of the score, debt-service, LTV, seasoning, product and channel coefficients match the true parameters. The digital-policy change (2025-07) and the sector shock (2026-03) happen after the training window, so no model trained on it can know them; they are tested as **drift** instead: the out-of-time calibration by segment must show where the model under-predicts. |
| AC6 | Every row in `RiskScores` satisfies EL = PD × LGD × EAD (enforced by constraint). |
| AC7 | The whole pipeline rebuilds from an empty database by following the README. |

### 9.1 Implementation and test results (Phase 3)

| Object | Purpose |
|---|---|
| `03_month_end_engine.sql` · `usp_BuildLoanMonthEnd` | Set-based rebuild of `LoanMonthEnd`: running totals with `SUM() OVER`, FIFO via cumulative-due comparisons, oldest unpaid installment via `OUTER APPLY TOP (1)` on an index. 92,279 rows in about 3 s. |
| `04_portfolio_views.sql` | `vw_LoanMonthEndDetail`, `vw_PortfolioMonthly`, `vw_NplBySegment` (four dimensions unpivoted with `CROSS APPLY (VALUES ...)`), `vw_VintageCurve`, `vw_RollRates` |
| `05_early_warning.sql` · `usp_RunEarlyWarnings` | The four rules, "becomes true" logic with `LAG`/self-join, safe re-run; `vw_EarlyWarningPrecision` |
| `06_engine_tests.sql` | Acceptance tests below. The whole script runs in about 9 s. |

| Test | Result |
|---|---|
| AC1 month-end rows vs. answer key, both directions (`EXCEPT`) | 92,279 rows · 0 missing · 0 extra |
| AC2 story 1, digital consumer ever-90+ at month-on-book 9, vintages from 2025-Q3 vs. before | 4.90% vs. 2.11% (2.3×); branch control group 2.11% vs. 2.00% (unchanged) |
| AC2 story 2, Construction + Tourism SME NPL ratio | 3.10% (Feb-26) → 17.31% (Nov-26); other SMEs 5.93% |
| AC2 portfolio NPL ratio Nov-26, view vs. answer key | 8.07% = 8.07% |
| AC3 re-run idempotent, officer's work kept, no alert on Stage 3/closed loans, FIRST_MISS once per loan, every SCORE_DROP verified against the bureau, rules fire only when they become true | pass (15 of 15 tests) |

**Early-warning back-test** (4,126 alerts over 2024-06 … 2026-11; 419 loans reached 90+ DPD):

| Rule | Defaults warned in the 6 months before 90+ | Median lead | Precision (90+ within 6 months) |
|---|---:|---:|---:|
| `ROLL_FORWARD` | 96.4% | 2 months | 67.2% |
| `FIRST_MISS` | 84.5% | 3 months | 15.7% |
| `SCORE_DROP` | 66.6% | **4 months** | 77.8% |
| `PARTIAL_PAYER` | 17.2% | 2 months | 100% (*) |
| Any rule | 100% | 4 months | |

How to read it:
- **Coverage near 100% is built in.** A loan cannot reach 90 DPD without first passing the 1–30 and 31–60 buckets, so the delinquency rules always fire before default. What matters is lead time and precision.
- **The bureau score is the earliest signal.** It warns a month before our own payment data does. It catches 95% of the signaled defaults and none of the sudden ones (planted `Sudden` pattern: 0%). Sudden defaults are what the PD model in Phase 4 has to add.
- **`FIRST_MISS` is noisy:** only 1 in 6 first misses becomes a default. It is a good trigger for a reminder SMS, not for a collector's call.
- (*) `PARTIAL_PAYER` precision is 100% because the generator plants partial payments only before defaults. This is a limitation of the synthetic data, not a property of the rule.

**Other analysis results** (from the views):
- Portfolio NPL ratio by amount: 0.11% (Feb-25) → 2.58% (Nov-25) → 3.54% (Feb-26) → **8.07% (Nov-26)**.
- SME 8.92% vs. retail 4.06% (Nov-26). By sector: Tourism 20.36%, Construction 15.27%; most other sectors stay below 5%.
- Roll rates (Dec-25 … Nov-26): 92.8% of current loans stay current; 21.5% of 1–30 move to 31–60; 73.4% of 31–60 move to 61–90; **89.7% of 61–90 move to 90+**. Only 14.4% of 31–60 cure back to current.

### 9.2 PD model results (Phase 4)

Full output: [`docs/model_report.md`](model_report.md), generated by `scripts/pd_model.py` (about 2 seconds).

| Criterion | Result |
|---|---|
| AC4a AUC out-of-time ≥ 0.75 | **pass**: AUC 0.782, Gini 0.563, KS 0.404 (train AUC 0.803) |
| AC4b calibration within ±30% per grade (≥ 100 obs) | **fail**: grade B predicts 1.93% vs. 3.12% observed (−38%), grade A −29%; C–F within ±20% |
| AC5 signs of the true drivers | **pass**: 9 of 9 |
| AC5 drift visible | **yes**: SME Construction + Tourism observed 14.31% vs. predicted 8.86% (1.62×); digital consumer from 2025-07 1.20× |
| AC6 EL = PD × LGD × EAD | enforced by constraint; 7,220 rows written |

**The model adds information to the single best signal.** On the same out-of-time sample the current bureau score alone reaches AUC 0.741, the application score 0.688, and current DPD 0.601.

**Why AC4b fails, and what it means.**
1. **Sector drift.** The Construction coefficient is −0.79 in the training fit (early 2025, when the sector was healthy) and +0.36 in the final refit, which sees the 2026 shock. The training window could not know about the shock; the out-of-time test is exactly where such a change shows up.
2. **Shape.** Without the shocked sectors grade A is fine (+13%), but B is still −33% and D +34%. The model compresses the middle of the range. The likely cause is the linear score term: in the data, score falls bunch just before default, which a single linear coefficient cannot follow.

v1 is accepted for **ranking** (watchlist order, grades as relative risk), not yet for **provisioning amounts**. Recommended for v2:
- recalibrate on the most recent labelled months;
- bin the bureau score and its change (weight-of-evidence);
- monitor calibration by segment monthly, and apply an overlay for sectors under stress until the model is refitted.

**Portfolio at 2026-11-30:** 7,220 open loans, EAD 6,301 M TRY, **12-month expected loss 548.8 M TRY** (8.71% of EAD).

| Grade | Loans | EAD (M TRY) | EL (M TRY) | Share of EL |
|---|---:|---:|---:|---:|
| A | 765 | 431.9 | 1.38 | 0.3% |
| B | 1,960 | 1,261.9 | 12.96 | 2.4% |
| C | 2,075 | 1,804.6 | 43.13 | 7.9% |
| D | 1,258 | 1,263.0 | 64.18 | 11.7% |
| E | 470 | 689.5 | 66.70 | 12.2% |
| F (incl. 416 Stage 3 loans at PD 100%) | 692 | 850.1 | 360.44 | 65.7% |

Two thirds of the expected loss sits in grade F, mostly loans already in default. Among performing loans, some score F without being late at all: for example a loan at 0 DPD with PD 49%, driven by a low bureau score and an installment above 45% of income. These are the "quiet" risks that the delinquency-based early-warning rules cannot see.

**Limitations.** A loan appears once per month-end, so observations are not independent and the standard errors are too small. The 12-month window leaves only 12 labelled observation months. `prior_30plus_6m` has a negative coefficient because the generator plants cures only on loans that never default; that is a property of the synthetic data.

### 9.3 Web app results (Phase 5)

`FinGuardWeb` (.NET 8 MVC, EF Core 8, database-first) reads the reporting views and writes only the watchlist workflow. Checked in the browser against the SQL results:

| Check | Result |
|---|---|
| Dashboard figures equal the SQL views | NPL 8.07% (2.58% a year earlier), EL 548.8 M TRY (8.71% of EAD), 344 warnings at 2026-11-30, 459 quiet risks with EL 80.4 M TRY |
| Watchlist totals count each loan once | 4,126 open warnings sit on 2,889 loans with EL 386.1 M TRY; the same figure from SQL with `GROUP BY LoanId` |
| Closing without an outcome is refused | "Choose an outcome to close a warning." |
| Acting on all warnings of a loan | 2 warnings moved Open → Contacted, 2 audit rows |
| A stale form is refused | resubmitting the same form: "Expected 2 warning(s) in status Open, found 0", nothing saved |
| Contacted → Closed with an outcome | status, outcome and audit row saved; the closed warning shows no further actions |

The test actions were rolled back afterwards, so the demo database again has all 4,126 warnings Open.

## 10. Open Questions

- Should restructured loans be modelled in v2 (they would need a separate "forborne" flag and cure-period rules)?
- Is 12-month PD enough for the dashboard, or does credit policy want lifetime PD by vintage?
- Should the watchlist be assigned to officers (queue ownership) or remain a shared queue as in PayFlow?
