#!/usr/bin/env python3
"""
FinGuard AI - synthetic loan portfolio generator (Phase 2)

Writes database/02_seed_data.sql: customers, monthly bureau scores, loans,
repayment schedules and payments for VeraBank A.S. (fictional), June 2024 -
November 2026, plus an answer key in the `qa` schema:

  qa.TrueParameters    the coefficients of the true default-hazard formula
  qa.LoanTruth         per loan: true DSR / LTV, whether and how it defaulted
  qa.ExpectedMonthEnd  per loan and month-end: DPD, overdue amount, outstanding
                       principal - recomputed here from the FRD definitions,
                       independently of the SQL engine that Phase 3 will build

Design notes
- Money is handled in integer kurus everywhere. Floats would drift over
  thousands of installments and break the 10 TRY materiality threshold.
- Default is drawn month by month from a known logistic hazard, at customer
  level: a customer who defaults stops paying every loan (cross-default).
- The planted stories (FRD section 8) are checked at the end. The script
  refuses to write the file if one of them is not visible in the data.

Standard library only. Deterministic: same seed -> same file.
    python scripts/generate_data.py
"""
from __future__ import annotations

import argparse
import math
import random
from bisect import bisect_left, bisect_right
from calendar import monthrange
from dataclasses import dataclass, field
from datetime import date, timedelta
from pathlib import Path

SEED = 2026
DATA_END = date(2026, 11, 30)          # last day with data; reference date is 2026-12-01
DISB_FIRST_MONTH = (2024, 6)
DISB_LAST_MONTH = (2026, 10)
POLICY_CHANGE = date(2025, 7, 1)       # digital consumer cutoff 1300 -> 1100
SHOCK_START = date(2026, 3, 1)         # Construction & Tourism stress
MATERIALITY = 10_00                    # 10 TRY in kurus
N_CUSTOMERS = 8000

# ----------------------------------------------------------------------------
# Calendar helpers. Month-end index 0 = 2024-05-31 (application scores for
# June 2024 disbursements), index 30 = 2026-11-30.
# ----------------------------------------------------------------------------
def eom(y: int, m: int) -> date:
    return date(y, m, monthrange(y, m)[1])

def add_months(d: date, n: int) -> date:
    y, m = divmod(d.month - 1 + n, 12)
    y += d.year
    return date(y, m + 1, min(d.day, monthrange(y, m + 1)[1]))

def _month_end_at(i: int) -> date:
    y, m0 = divmod(2024 * 12 + 4 + i, 12)        # i = 0 -> May 2024
    return eom(y, m0 + 1)

MONTH_ENDS = [_month_end_at(i) for i in range(31)]

def me_index(d: date) -> int:
    """Index of the month-end of d's month."""
    return (d.year - 2024) * 12 + d.month - 5

SHOCK_SECTORS = ("Construction", "Tourism")

# ----------------------------------------------------------------------------
# The true model. Monthly default hazard = sigmoid(logit). These are the
# numbers Phase 4 should (approximately) rediscover.
# ----------------------------------------------------------------------------
TRUE = {
    "intercept":         (-5.45, "Baseline monthly log-odds of default"),
    "score_per_100":     (-0.55, "Per 100 application-score points above 1300"),
    "dsr":               ( 3.00, "Per 1.00 of debt-service ratio above 0.30"),
    "dsr_over_45":       ( 0.70, "Extra if installment > 45% of income"),
    "prod_CONSUMER":     ( 0.30, "Product effect"),
    "prod_VEHICLE":      ( 0.00, "Product effect (reference)"),
    "prod_MORTGAGE":     (-0.90, "Product effect"),
    "prod_SME_WORKING":  ( 0.50, "Product effect"),
    "prod_SME_INVEST":   ( 0.10, "Product effect"),
    "digital":           ( 0.15, "Digital channel"),
    "digital_policy":    ( 0.70, "Digital consumer loan disbursed on/after 2025-07-01 (thin-file applicants)"),
    "sector_shock":      ( 1.60, "Construction/Tourism SME, calendar month on/after 2026-03"),
    "ltv":               ( 1.50, "Per 1.00 of loan-to-value above 0.60 (secured only)"),
    "seasoning_mob_le3": (-0.80, "First 3 months on book"),
}
B = {k: v[0] for k, v in TRUE.items()}

@dataclass
class Product:
    code: str
    ctype: str
    secured: bool
    terms: tuple
    rate: tuple
    principal: tuple            # TRY
    cutoff_branch: int
    cutoff_digital: int
    cutoff_digital_post: int
    digital_share: float
    ltv: tuple = (0, 0)

PRODUCTS = {
    "CONSUMER":    Product("CONSUMER", "Retail", False, (6, 12, 18, 24, 36), (0.42, 0.60), (20_000, 400_000), 1200, 1300, 1100, 0.55),
    "VEHICLE":     Product("VEHICLE", "Retail", True, (12, 24, 36, 48), (0.36, 0.50), (200_000, 1_500_000), 1150, 1150, 1150, 0.20, (0.45, 0.80)),
    "MORTGAGE":    Product("MORTGAGE", "Retail", True, (60, 96, 120), (0.30, 0.40), (750_000, 6_000_000), 1250, 1250, 1250, 0.05, (0.45, 0.80)),
    "SME_WORKING": Product("SME_WORKING", "SME", False, (6, 12, 18, 24), (0.40, 0.55), (250_000, 5_000_000), 1100, 1100, 1100, 0.35),
    "SME_INVEST":  Product("SME_INVEST", "SME", True, (24, 36, 48, 60), (0.35, 0.48), (1_000_000, 15_000_000), 1100, 1100, 1100, 0.10, (0.50, 0.90)),
}
RETAIL_MIX = (("CONSUMER", 0.60), ("VEHICLE", 0.28), ("MORTGAGE", 0.12))
SME_MIX = (("SME_WORKING", 0.65), ("SME_INVEST", 0.35))
CITIES = (("İstanbul", 30), ("Ankara", 12), ("İzmir", 9), ("Bursa", 6), ("Antalya", 6), ("Kocaeli", 5),
          ("Konya", 5), ("Adana", 5), ("Gaziantep", 4), ("Kayseri", 4), ("Eskişehir", 3), ("Trabzon", 3))
SECTORS = (("Construction", 15), ("Tourism", 10), ("Retail Trade", 20), ("Manufacturing", 18),
           ("Agriculture", 8), ("Transport", 9), ("Services", 12), ("Technology", 8))
MAX_DSR = 0.60

def pick(rng, pairs):
    return rng.choices([p[0] for p in pairs], weights=[p[1] for p in pairs])[0]

def sigmoid(x: float) -> float:
    return 1.0 / (1.0 + math.exp(-x))

# ----------------------------------------------------------------------------
# Domain objects
# ----------------------------------------------------------------------------
@dataclass
class Loan:
    cust: "Customer"
    product: Product
    channel: str
    disb: date
    principal: int              # kurus
    rate: float
    term: int
    installment: int            # kurus
    app_score: int
    app_income: int             # kurus
    dsr: float
    ltv: float | None
    collateral: int | None      # kurus
    due: list = field(default_factory=list)       # due dates
    prin: list = field(default_factory=list)      # principal per installment (kurus)
    intr: list = field(default_factory=list)      # interest per installment (kurus)
    default_inst: int | None = None               # 0-based installment index where default starts
    pattern: str | None = None
    cure: bool = False
    payments: list = field(default_factory=list)  # (date, kurus)
    loan_id: int = 0
    first90: date | None = None

@dataclass
class Customer:
    ctype: str
    city: str
    birth_year: int | None
    founded_year: int | None
    sector: str | None
    income: int                 # kurus: retail net salary / SME monthly operating cash flow
    onboard: date
    scores: list                # 31 month-end scores
    loans: list = field(default_factory=list)
    defaulted_me: int | None = None
    cust_id: int = 0

def build_schedule(loan: Loan) -> None:
    """Annuity schedule in kurus. The last installment absorbs the rounding."""
    r = loan.rate / 12
    bal = loan.principal
    for i in range(1, loan.term + 1):
        interest = round(bal * r)
        principal = bal if i == loan.term else loan.installment - interest
        bal -= principal
        loan.due.append(add_months(loan.disb, i))
        loan.prin.append(principal)
        loan.intr.append(interest)

def annuity(principal_kurus: int, rate: float, term: int) -> int:
    r = rate / 12
    return round(principal_kurus * r / (1 - (1 + r) ** -term))

# ----------------------------------------------------------------------------
# 1. Customers, score paths and loan applications
# ----------------------------------------------------------------------------
def make_customers(rng: random.Random) -> list[Customer]:
    disb_months = []
    for i in range(me_index(date(*DISB_FIRST_MONTH, 1)), me_index(date(*DISB_LAST_MONTH, 1)) + 1):
        disb_months.append((i, 1 + 0.04 * i))            # the portfolio grows over time

    customers = []
    for _ in range(N_CUSTOMERS):
        sme = rng.random() < 0.25
        sector = pick(rng, SECTORS) if sme else None
        if sme:
            income = int(min(max(rng.lognormvariate(math.log(600_000), 0.8), 80_000), 15_000_000) * 100)
        else:
            income = int(min(max(rng.lognormvariate(math.log(45_000), 0.5), 17_000), 400_000) * 100)

        # Bureau score path: mean-reverting random walk; stressed sectors drift down from 2026-01.
        s0 = min(max(rng.gauss(1330, 210), 300), 1880)
        path, s = [], s0
        for i in range(31):
            if i > 0:
                s += 0.05 * (s0 - s) + rng.gauss(0, 18)
                if sector in SHOCK_SECTORS and MONTH_ENDS[i] >= date(2026, 1, 31):
                    s -= 6
            path.append(int(min(max(round(s), 1), 1900)))

        c = Customer(
            ctype="SME" if sme else "Retail", city=pick(rng, CITIES),
            birth_year=None if sme else rng.randint(1961, 2005),
            founded_year=rng.randint(1990, 2023) if sme else None,
            sector=sector, income=income, onboard=date(2024, 1, 1), scores=path)

        n_apps = rng.choices((1, 2, 3), weights=(50, 35, 15))[0]
        first = rng.choices([m for m, _ in disb_months], weights=[w for _, w in disb_months])[0]
        months = sorted({first} | {min(first + rng.randint(3, 14) * k, disb_months[-1][0]) for k in range(1, n_apps)})
        for mi in months:
            loan = apply_for_loan(rng, c, mi)
            if loan:
                c.loans.append(loan)
        if c.loans:
            c.onboard = c.loans[0].disb - timedelta(days=rng.randint(0, 3 * 365))
            customers.append(c)
    return customers

def apply_for_loan(rng: random.Random, c: Customer, mi: int) -> Loan | None:
    me = MONTH_ENDS[mi]
    disb = date(me.year, me.month, rng.randint(1, 28))
    p = PRODUCTS[pick(rng, RETAIL_MIX if c.ctype == "Retail" else SME_MIX)]
    channel = "Digital" if rng.random() < p.digital_share else "Branch"
    app_score = c.scores[mi - 1]                       # score at the previous month-end

    # Credit policy: score cutoff (the digital consumer cutoff is loosened on 2025-07-01).
    if channel == "Branch":
        cutoff = p.cutoff_branch
    else:
        cutoff = p.cutoff_digital_post if disb >= POLICY_CHANGE else p.cutoff_digital
    if app_score < cutoff:
        return None

    rate = round(rng.uniform(*p.rate), 4)
    term = rng.choice(p.terms)
    target_dsr = 0.08 + rng.betavariate(2, 4) * 0.60
    r = rate / 12
    principal_try = target_dsr * c.income / 100 * (1 - (1 + r) ** -term) / r
    principal_try = min(max(principal_try, p.principal[0]), p.principal[1])
    principal = int(round(principal_try / 1000) * 1000) * 100
    inst = annuity(principal, rate, term)
    dsr = inst / c.income
    if dsr > MAX_DSR:                                  # credit policy: debt-service cap
        return None

    ltv = collateral = None
    if p.secured:
        ltv = round(rng.uniform(*p.ltv), 4)
        collateral = int(round(principal / 100 / ltv / 1000) * 1000) * 100
        ltv = principal / collateral
    loan = Loan(c, p, channel, disb, principal, rate, term, inst, app_score, c.income, dsr, ltv, collateral)
    build_schedule(loan)
    return loan

# ----------------------------------------------------------------------------
# 2. Default simulation (customer level, month by month)
# ----------------------------------------------------------------------------
def loan_logit(loan: Loan, month_start: date) -> float:
    p, c = loan.product, loan.cust
    x = B["intercept"]
    x += B["score_per_100"] * (loan.app_score - 1300) / 100
    x += B["dsr"] * (loan.dsr - 0.30)
    x += B["dsr_over_45"] * (loan.dsr > 0.45)
    x += B["prod_" + p.code]
    x += B["digital"] * (loan.channel == "Digital")
    x += B["digital_policy"] * (loan.channel == "Digital" and p.code == "CONSUMER" and loan.disb >= POLICY_CHANGE)
    x += B["sector_shock"] * (c.sector in SHOCK_SECTORS and month_start >= SHOCK_START)
    if loan.ltv is not None:
        x += B["ltv"] * (loan.ltv - 0.60)
    mob = (month_start.year - loan.disb.year) * 12 + month_start.month - loan.disb.month
    x += B["seasoning_mob_le3"] * (mob <= 3)
    return x

def simulate_defaults(rng: random.Random, customers: list[Customer]) -> None:
    for c in customers:
        for mi in range(me_index(date(2024, 7, 1)), 31):
            ms = MONTH_ENDS[mi].replace(day=1)
            at_risk = []
            for loan in c.loans:
                # A loan is at risk in a month in which one of its installments falls due.
                k = bisect_left(loan.due, ms)
                if k < len(loan.due) and loan.due[k] <= MONTH_ENDS[mi]:
                    at_risk.append(loan)
            if not at_risk:
                continue
            survive = 1.0
            for loan in at_risk:
                survive *= 1 - sigmoid(loan_logit(loan, ms))
            if rng.random() < 1 - survive:
                c.defaulted_me = mi
                break

        if c.defaulted_me is None:
            continue
        ms = MONTH_ENDS[c.defaulted_me].replace(day=1)
        # Loans disbursed after the default month never happened (the bureau would show the default).
        c.loans = [l for l in c.loans if l.disb < ms]
        r = rng.random()
        pattern = "Sudden" if r < 0.25 else ("SignaledStop" if r < 0.65 else "SignaledPartial")
        for loan in c.loans:
            k = bisect_left(loan.due, ms)
            if k < len(loan.due):                     # loans already repaid are not affected
                loan.default_inst = k
                loan.pattern = pattern

        # Planted story 4: a signaled default shows in the bureau score before it shows in our payments.
        if pattern != "Sudden":
            last_disb_me = max(me_index(l.disb) for l in c.loans)
            span = rng.choice((2, 3, 4))
            start = max(c.defaulted_me - span + 1, last_disb_me)   # never touches a score used for an application
            drop = rng.uniform(170, 380)
            steps = c.defaulted_me - start + 1
            for i in range(start, 31):
                done = min(i - start + 1, steps) / steps
                extra = 15 * max(0, i - c.defaulted_me)           # keeps sliding afterwards
                c.scores[i] = int(min(max(c.scores[i] - drop * done - min(extra, 60), 1), 1900))

def add_false_alarm_score_drops(rng: random.Random, customers: list[Customer], share: float = 0.04) -> int:
    """
    Real bureau scores also fall for people who never default with us: a late
    card payment at another bank, a short cash squeeze. Without these, a score
    drop would predict default perfectly, which no real rule does.
    A separate RNG is used so that adding this noise does not change any
    payment or default drawn before.
    Only months after the customer's last disbursement are touched, so the
    application scores stay equal to the bureau history.
    """
    n = 0
    for c in customers:
        if c.defaulted_me is not None or rng.random() >= share:
            continue
        last_disb_me = max(me_index(l.disb) for l in c.loans)
        if last_disb_me > 27:
            continue
        start = rng.randint(max(last_disb_me, 3), 28)
        span, recover = rng.choice((2, 3)), rng.choice((4, 5, 6))
        drop = rng.uniform(150, 300)
        for i in range(start, 31):
            k = i - start + 1
            frac = k / span if k <= span else max(0.0, 1 - (k - span) / recover)   # falls, then recovers
            c.scores[i] = int(min(max(c.scores[i] - drop * frac, 1), 1900))
        n += 1
    return n

# ----------------------------------------------------------------------------
# 3. Payments
# ----------------------------------------------------------------------------
def payment_delay(rng: random.Random) -> int:
    r = rng.random()
    if r < 0.70:
        return -rng.randint(0, 5)        # paid a few days early or on the day
    if r < 0.92:
        return rng.randint(0, 3)
    if r < 0.985:
        return rng.randint(4, 20)
    return rng.randint(21, 45)           # occasional late payer who still pays

def make_payments(rng: random.Random, customers: list[Customer]) -> None:
    for c in customers:
        for loan in c.loans:
            amounts = [p + i for p, i in zip(loan.prin, loan.intr)]
            n = len(amounts)
            skip, catch_up = set(), None
            # Planted story 5: some healthy loans miss 1-2 installments and then catch up (a cure).
            if loan.default_inst is None and n >= 6 and rng.random() < 0.08:
                start = rng.randint(2, n - 3)
                k = rng.choice((1, 2, 2, 3))
                skip = set(range(start, start + k))
                catch_up = start + k
                loan.cure = True
            partial_months = rng.choice((2, 3, 4)) if loan.pattern == "SignaledPartial" else 0
            pays = []
            carried = 0
            for i in range(n):
                due = loan.due[i]
                if loan.default_inst is not None and i >= loan.default_inst:
                    if i < loan.default_inst + partial_months:   # willing but unable: 30-70% of the installment
                        pays.append((due + timedelta(days=rng.randint(0, 5)), int(amounts[i] * rng.uniform(0.30, 0.70))))
                        continue
                    break                                  # stops paying for good
                if i in skip:
                    carried += amounts[i]
                    continue
                amt = amounts[i] + (carried if i == catch_up else 0)
                if i == catch_up:
                    carried = 0
                pays.append((due + timedelta(days=payment_delay(rng)), amt))
            loan.payments = sorted((d, a) for d, a in pays if d <= DATA_END and a > 0)

# ----------------------------------------------------------------------------
# 4. Expected month-end state, straight from the FRD section 5.1 definitions
# ----------------------------------------------------------------------------
def month_end_states(loan: Loan):
    amounts = [p + i for p, i in zip(loan.prin, loan.intr)]
    cum_due = []
    t = 0
    for a in amounts:
        t += a
        cum_due.append(t)
    total_due = t
    pay_dates = [d for d, _ in loan.payments]
    cum_paid, t = [], 0
    for _, a in loan.payments:
        t += a
        cum_paid.append(t)

    for mi in range(me_index(loan.disb), 31):
        d = MONTH_ENDS[mi]
        k = bisect_right(pay_dates, d)
        paid = cum_paid[k - 1] if k else 0
        n_due = bisect_right(loan.due, d)
        due_so_far = cum_due[n_due - 1] if n_due else 0
        overdue = max(0, due_so_far - paid)
        # Oldest unpaid installment: first one whose cumulative due exceeds paid + threshold.
        j = bisect_right(cum_due, paid + MATERIALITY)
        dpd = (d - loan.due[j]).days if j < len(loan.due) and loan.due[j] <= d else 0
        # FIFO allocation inside each installment: interest first, then principal.
        rem, prin_repaid = paid, 0
        for p, i in zip(loan.prin, loan.intr):
            if rem <= 0:
                break
            rem -= min(rem, i)
            take = min(rem, p)
            prin_repaid += take
            rem -= take
        closed = paid >= total_due
        yield d, dpd, overdue, loan.principal - prin_repaid, closed
        if closed:
            break

# ----------------------------------------------------------------------------
# 5. Story checks - the data must contain what the FRD promises
# ----------------------------------------------------------------------------
def check_stories(customers, loans, states) -> list[str]:
    report, failures = [], []

    def rate(sel):
        sel = list(sel)
        return (sum(1 for l in sel if l.first90 and l.first90 <= add_months(l.disb, 12)) / len(sel), len(sel)) if sel else (0, 0)

    # Overall NPL ratio (by amount) at the last month-end
    def npl(sel, d):
        tot = bad = 0
        for l in sel:
            s = states[l.loan_id].get(d)
            if s and not s[3]:
                tot += s[2]
                bad += s[2] if s[0] > 90 else 0
        return bad / tot if tot else 0

    last = MONTH_ENDS[30]
    overall = npl(loans, last)
    report.append(f"Loans {len(loans):,} | customers {len(customers):,} | reached 90+ DPD {sum(1 for l in loans if l.first90):,}")
    report.append(f"NPL ratio {last}: {overall:.2%} (by outstanding principal)")
    if not 0.03 <= overall <= 0.09:
        failures.append("overall NPL ratio outside 3-9%")

    # Story 1: digital consumer vintages after the policy change
    seen12 = [l for l in loans if add_months(l.disb, 12) <= last]
    dc = [l for l in seen12 if l.product.code == "CONSUMER" and l.channel == "Digital"]
    pre, n_pre = rate(l for l in dc if l.disb < POLICY_CHANGE)
    post, n_post = rate(l for l in dc if l.disb >= POLICY_CHANGE)
    br, n_br = rate(l for l in seen12 if l.product.code == "CONSUMER" and l.channel == "Branch")
    report.append(f"Story 1  12m default, digital consumer: before {pre:.2%} (n={n_pre}) | from 2025-07 {post:.2%} (n={n_post}) | branch {br:.2%}")
    if post < 1.6 * pre:
        failures.append("story 1: digital post-policy vintage not ~2x worse")

    # Story 2: Construction/Tourism NPL ratio vs other SMEs, before and after the shock
    sme = [l for l in loans if l.cust.ctype == "SME"]
    shock = [l for l in sme if l.cust.sector in SHOCK_SECTORS]
    other = [l for l in sme if l.cust.sector not in SHOCK_SECTORS]
    feb = MONTH_ENDS[me_index(date(2026, 2, 1))]
    s_feb, s_nov, o_feb, o_nov = npl(shock, feb), npl(shock, last), npl(other, feb), npl(other, last)
    report.append(f"Story 2  SME NPL ratio Construction+Tourism: {s_feb:.2%} (Feb-26) -> {s_nov:.2%} (Nov-26) | other SMEs {o_feb:.2%} -> {o_nov:.2%}")
    if not (s_nov >= 2 * o_nov and s_nov > s_feb * 1.5):
        failures.append("story 2: sector shock not visible")

    # Story 3: debt-service ratio above 45%
    hi, n_hi = rate(l for l in seen12 if l.dsr > 0.45)
    lo, n_lo = rate(l for l in seen12 if l.dsr <= 0.45)
    report.append(f"Story 3  12m default, DSR > 45%: {hi:.2%} (n={n_hi}) | DSR <= 45%: {lo:.2%} (n={n_lo})")
    if hi < 2 * lo:
        failures.append("story 3: DSR > 45% not at least 2x riskier")

    # Story 4: early signals before 90+ DPD
    defaulted = [l for l in loans if l.first90]
    signal = 0
    for l in defaulted:
        c = l.cust
        i90 = me_index(l.first90)
        drop = any(c.scores[i - 3] - c.scores[i] >= 150 for i in range(max(3, i90 - 6), i90))
        partial = l.pattern == "SignaledPartial"
        signal += drop or partial
    share = signal / len(defaulted) if defaulted else 0
    report.append(f"Story 4  defaulted loans (reached 90+): {len(defaulted)}; with a score drop >= 150 or partial payments before 90+: {share:.1%}")
    if share < 0.55:
        failures.append("story 4: too few defaults have an early signal")

    # Story 5: cures - reached 31+ DPD, later back to 0, never 90+
    cures = 0
    for l in loans:
        seq = [v[0] for _, v in sorted(states[l.loan_id].items())]
        hit = next((i for i, x in enumerate(seq) if x > 30), None)
        if hit is not None and not l.first90 and any(x == 0 for x in seq[hit:]):
            cures += 1
    report.append(f"Story 5  cured loans (31+ DPD, then back to 0, never 90+): {cures}")
    if cures < 100:
        failures.append("story 5: fewer than 100 cures")

    # Consistency: the score a loan was approved on must be the score in BureauScores
    bad = sum(1 for l in loans if l.cust.scores[me_index(l.disb) - 1] != l.app_score)
    if bad:
        failures.append(f"{bad} loans whose application score differs from the bureau history")
    return report, failures

# ----------------------------------------------------------------------------
# 6. SQL writer
# ----------------------------------------------------------------------------
def money(k: int) -> str:
    return f"{k // 100}.{k % 100:02d}"

def sql_str(s: str) -> str:
    return "N'" + s.replace("'", "''") + "'"

class Writer:
    def __init__(self, path: Path):
        self.f = path.open("w", encoding="utf-8", newline="\n")
        self.rows = 0
    def line(self, s=""):
        self.f.write(s + "\n")
    def insert(self, table: str, cols: str, rows, batch=1000, identity=False):
        rows = list(rows)
        if identity:
            self.line(f"SET IDENTITY_INSERT {table} ON;")
        for i in range(0, len(rows), batch):
            self.line(f"INSERT INTO {table} ({cols}) VALUES")
            self.line(",\n".join("(" + ",".join(r) + ")" for r in rows[i:i + batch]) + ";")
        if identity:
            self.line(f"SET IDENTITY_INSERT {table} OFF;")
        self.line("GO")
        self.rows += len(rows)
    def close(self):
        self.f.close()

def write_sql(path: Path, customers, loans, states) -> dict:
    w = Writer(path)
    w.line("/* FinGuard AI - generated by scripts/generate_data.py. Do not edit; regenerate. */")
    w.line("SET NOCOUNT ON;\nSET ANSI_NULLS ON;\nSET QUOTED_IDENTIFIER ON;\nUSE FinGuardDB;\nGO")
    for t in ("RiskScores", "EarlyWarnings", "LoanMonthEnd", "Payments", "Installments", "Loans", "BureauScores", "Customers"):
        w.line(f"DELETE FROM dbo.{t};")
    w.line("GO")

    w.insert("dbo.Customers", "CustomerId,CustomerCode,CustomerType,City,BirthYear,FoundedYear,Sector,MonthlyIncome,OnboardDate",
             ([str(c.cust_id), f"'C{c.cust_id:07d}'", f"'{c.ctype}'", sql_str(c.city),
               str(c.birth_year) if c.birth_year else "NULL", str(c.founded_year) if c.founded_year else "NULL",
               f"'{c.sector}'" if c.sector else "NULL", money(c.income), f"'{c.onboard}'"] for c in customers), identity=True)

    w.insert("dbo.BureauScores", "CustomerId,SnapshotDate,Score",
             ([str(c.cust_id), f"'{MONTH_ENDS[i]}'", str(s)] for c in customers for i, s in enumerate(c.scores)))

    w.insert("dbo.Loans", "LoanId,LoanRef,CustomerId,ProductCode,Channel,DisbursementDate,Principal,AnnualInterestRate,TermMonths,"
             "InstallmentAmount,CollateralValue,ApplicationBureauScore,ApplicationIncome",
             ([str(l.loan_id), f"'L{l.loan_id:09d}'", str(l.cust.cust_id), f"'{l.product.code}'", f"'{l.channel}'", f"'{l.disb}'",
               money(l.principal), f"{l.rate:.4f}", str(l.term), money(l.installment),
               money(l.collateral) if l.collateral else "NULL", str(l.app_score), money(l.app_income)] for l in loans), identity=True)

    w.insert("dbo.Installments", "LoanId,InstallmentNo,DueDate,PrincipalDue,InterestDue",
             ([str(l.loan_id), str(i + 1), f"'{l.due[i]}'", money(l.prin[i]), money(l.intr[i])]
              for l in loans for i in range(l.term)))

    pays = sorted(((d, l.loan_id, a) for l in loans for d, a in l.payments))
    w.insert("dbo.Payments", "PaymentId,LoanId,PaymentDate,Amount",
             ([str(n + 1), str(lid), f"'{d}'", money(a)] for n, (d, lid, a) in enumerate(pays)), identity=True)

    # ---- answer key ----
    w.line("IF SCHEMA_ID('qa') IS NULL EXEC('CREATE SCHEMA qa');\nGO")
    w.line("DROP TABLE IF EXISTS qa.ExpectedMonthEnd;\nDROP TABLE IF EXISTS qa.LoanTruth;\nDROP TABLE IF EXISTS qa.TrueParameters;\nGO")
    w.line("""CREATE TABLE qa.TrueParameters (Parameter VARCHAR(30) PRIMARY KEY, Value DECIMAL(9,4) NOT NULL, Description NVARCHAR(200) NOT NULL);
CREATE TABLE qa.LoanTruth (
    LoanId INT PRIMARY KEY, DSR DECIMAL(7,4) NOT NULL, LTV DECIMAL(7,4) NULL,
    DefaultPattern VARCHAR(16) NULL, DefaultInstallmentNo TINYINT NULL, DefaultStartDate DATE NULL,
    HasCureEpisode BIT NOT NULL, First90PlusDate DATE NULL);
CREATE TABLE qa.ExpectedMonthEnd (
    SnapshotDate DATE NOT NULL, LoanId INT NOT NULL, DPD SMALLINT NOT NULL, OverdueAmount DECIMAL(18,2) NOT NULL,
    OutstandingPrincipal DECIMAL(18,2) NOT NULL, IsClosed BIT NOT NULL, PRIMARY KEY (SnapshotDate, LoanId));
GO""")
    w.insert("qa.TrueParameters", "Parameter,Value,Description",
             ([f"'{k}'", f"{v:.4f}", sql_str(d)] for k, (v, d) in TRUE.items()))
    w.insert("qa.LoanTruth", "LoanId,DSR,LTV,DefaultPattern,DefaultInstallmentNo,DefaultStartDate,HasCureEpisode,First90PlusDate",
             ([str(l.loan_id), f"{l.dsr:.4f}", f"{l.ltv:.4f}" if l.ltv else "NULL",
               f"'{l.pattern}'" if l.default_inst is not None else "NULL",
               str(l.default_inst + 1) if l.default_inst is not None else "NULL",
               f"'{l.due[l.default_inst]}'" if l.default_inst is not None else "NULL",
               "1" if l.cure else "0", f"'{l.first90}'" if l.first90 else "NULL"] for l in loans))
    w.insert("qa.ExpectedMonthEnd", "SnapshotDate,LoanId,DPD,OverdueAmount,OutstandingPrincipal,IsClosed",
             ([f"'{d}'", str(l.loan_id), str(s[0]), money(s[1]), money(s[2]), "1" if s[3] else "0"]
              for l in loans for d, s in sorted(states[l.loan_id].items())))
    w.line("PRINT 'FinGuardDB seed data loaded.';")
    w.close()
    return {"customers": len(customers), "bureau": len(customers) * 31, "loans": len(loans),
            "installments": sum(l.term for l in loans), "payments": len(pays),
            "month_end_rows": sum(len(s) for s in states.values())}

# ----------------------------------------------------------------------------
def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[1])
    ap.add_argument("--out", default=str(Path(__file__).resolve().parent.parent / "database" / "02_seed_data.sql"))
    ap.add_argument("--seed", type=int, default=SEED)
    ap.add_argument("--check-only", action="store_true", help="print the story checks without writing the file")
    args = ap.parse_args()

    rng = random.Random(args.seed)
    customers = make_customers(rng)
    simulate_defaults(rng, customers)
    customers = [c for c in customers if c.loans]
    false_alarms = add_false_alarm_score_drops(random.Random(args.seed + 1), customers)
    print(f"Temporary score drops for customers who do not default: {false_alarms}")
    make_payments(rng, customers)

    for n, c in enumerate(customers, 1):
        c.cust_id = n
    loans = sorted((l for c in customers for l in c.loans), key=lambda l: (l.disb, l.cust.cust_id))
    states = {}
    for n, l in enumerate(loans, 1):
        l.loan_id = n
        st = {d: (dpd, od, outp, closed) for d, dpd, od, outp, closed in month_end_states(l)}
        states[n] = st
        l.first90 = next((d for d, s in sorted(st.items()) if s[0] > 90), None)

    report, failures = check_stories(customers, loans, states)
    print("\n".join(report))
    if failures:
        print("\nSTORY CHECK FAILED:\n  - " + "\n  - ".join(failures))
        return 1
    if args.check_only:
        return 0
    counts = write_sql(Path(args.out), customers, loans, states)
    print("\nWrote", args.out)
    for k, v in counts.items():
        print(f"  {k:15s} {v:>9,}")
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
