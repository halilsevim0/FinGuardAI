# Functional Requirements Document — FinGuard AI

**Credit Risk Scoring & NPL Early Warning**
Version 0.1 (Phase 1) · Reference date **2026-12-01** · All data synthetic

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
| `Customers` | master | one borrower | Retail or SME. No names or IDs (data minimisation). |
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

**Watchlist workflow** (Phase 5): `Open → Contacted → Closed`, or `Open → Closed`. Closing requires an outcome (`PromiseToPay`, `Restructure`, `Cured`, `Legal`, `NoContact`), a note and the officer's name. Re-running the engine never changes an item an officer has worked on.

## 7. PD Model (Phase 4)

- **Target (default flag):** the loan reaches 90+ DPD at any month-end within the 12 months after the observation date.
- **Observation points:** every month-end at which the loan is open and not yet in Stage 3. Observations from 2024-12 to 2025-11 have a full 12-month outcome window ending at 2026-11; later ones are only scored.
- **Features (known at the observation date only):** application bureau score, current bureau score and its 3-month change, debt-service ratio (installment / income), loan-to-value for secured products, months on book, current DPD bucket and the worst DPD in the last 6 months, product, customer type, SME sector, channel, borrower age / company age.
- **Method:** logistic regression implemented in Python with numpy (no black box: each coefficient can be read and explained). Continuous variables are binned (weight-of-evidence style) where the relationship is not monotonic.
- **Validation:** out-of-time. Train on observation months 2024-12 … 2025-05, test on 2025-06 … 2025-11. Report AUC, Gini, KS, and calibration (predicted vs. observed default rate by grade).
- **Grades:** A < 1% · B 1–3% · C 3–7% · D 7–15% · E 15–30% · F ≥ 30% (12-month PD).
- **Expected loss:** EL = PD × LGD × EAD, with EAD = outstanding principal + overdue amount at the score date and LGD from `LoanProducts`.

## 8. Synthetic Data Plan (Phase 2)

Generator: `scripts/generate_data.py`, fixed seed, Python standard library + numpy.

| Item | Target size |
|---|---|
| Customers | ~6,000 (≈75% retail, 25% SME) |
| Loans | ~9,000, disbursed 2024-06 … 2026-10 |
| Installments | ~250,000 |
| Payments | ~200,000 |
| Bureau score snapshots | ~150,000 (monthly, 2024-06 … 2026-11) |

Each loan gets a **true monthly default hazard** from a known formula (logistic function of score, debt-service ratio, product, channel, sector and macro period). Whether and when it defaults is drawn from that hazard. The true parameters and each loan's outcome are written to a `qa` schema, the answer key for Phase 3 and Phase 4 tests, as in PayFlow Recon.

**Planted stories** (what the analysis must uncover):

1. **Digital channel policy loosening.** From 2025-07 the minimum application score for digital consumer loans drops from 1,300 to 1,100. Digital vintages from Q3 2025 default about twice as often as earlier ones.
2. **Sector shock.** From 2026-03, Construction and Tourism SMEs see their default hazard roughly triple (high financing costs, weak season). Their bureau scores fall 2–4 months earlier.
3. **Debt-service stress.** Borrowers whose installment exceeds 45% of income default far more often, regardless of channel.
4. **Early signals precede default.** Most defaulters show a score drop and/or partial payments 2–4 months before reaching 90+ DPD; a minority (sudden defaults) show none.
5. **Cures exist.** Some loans reach 31–60 DPD and then catch up, so a single late payment is not a death sentence and the model has to learn the difference.

## 9. Acceptance Criteria

| # | Criterion |
|---|---|
| AC1 | `LoanMonthEnd` DPD and overdue amounts match an independent Python recomputation for every loan and month-end (0 differences). |
| AC2 | Each planted story is visible in the analysis output: digital Q3-2025+ vintage curve above earlier vintages; Construction/Tourism NPL ratio rising from 2026-03. |
| AC3 | Early-warning rules: of loans that default, the share flagged at least one month before reaching 90+ DPD is reported, with the median lead time; re-running the engine adds no duplicates and keeps worked items. |
| AC4 | PD model on the out-of-time sample: AUC ≥ 0.75, and predicted default rate within ±30% (relative) of the observed rate in each grade with ≥ 100 observations. |
| AC5 | The model recovers the planted drivers: signs of the score, debt-service, channel-vintage and sector-period effects match the true parameters. |
| AC6 | Every row in `RiskScores` satisfies EL = PD × LGD × EAD (enforced by constraint). |
| AC7 | The whole pipeline rebuilds from an empty database by following the README. |

## 10. Open Questions

- Should restructured loans be modelled in v2 (they would need a separate "forborne" flag and cure-period rules)?
- Is 12-month PD enough for the dashboard, or does credit policy want lifetime PD by vintage?
- Should the watchlist be assigned to officers (queue ownership) or remain a shared queue as in PayFlow?
