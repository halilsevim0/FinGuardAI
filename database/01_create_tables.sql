/* =====================================================================
   FinGuard AI — Credit Risk & NPL Early Warning
   01_create_tables.sql : database, schema and integrity constraints
   Re-runnable: drops the tables in dependency order and recreates them.
   ===================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;   -- required for persisted computed columns and filtered indexes
GO

IF DB_ID('FinGuardDB') IS NULL
    CREATE DATABASE FinGuardDB;
GO
USE FinGuardDB;
GO

/* Drop order = reverse of the foreign-key chain. Output tables first. */
DROP TABLE IF EXISTS dbo.EarlyWarningActions;   -- created by 08_app_objects.sql, references EarlyWarnings
DROP TABLE IF EXISTS dbo.RiskScores;
DROP TABLE IF EXISTS dbo.EarlyWarnings;
DROP TABLE IF EXISTS dbo.LoanMonthEnd;
DROP TABLE IF EXISTS dbo.Payments;
DROP TABLE IF EXISTS dbo.Installments;
DROP TABLE IF EXISTS dbo.Loans;
DROP TABLE IF EXISTS dbo.BureauScores;
DROP TABLE IF EXISTS dbo.LoanProducts;
DROP TABLE IF EXISTS dbo.Customers;
GO

/* ---------------------------------------------------------------------
   1. Customers
   One table for both retail and SME borrowers. The columns that only
   make sense for one type are NULL for the other, and a CHECK makes
   sure each type has exactly its own attributes.
   No names or national IDs: the model does not need them, so they are
   not stored (data minimisation, KVKK/GDPR).
   --------------------------------------------------------------------- */
CREATE TABLE dbo.Customers (
    CustomerId     INT IDENTITY(1,1) CONSTRAINT PK_Customers PRIMARY KEY,
    CustomerCode   CHAR(8)        NOT NULL CONSTRAINT UQ_Customers_Code UNIQUE,   -- e.g. C0001234
    CustomerType   VARCHAR(6)     NOT NULL,
    City           NVARCHAR(40)   NOT NULL,
    BirthYear      SMALLINT       NULL,     -- retail only
    FoundedYear    SMALLINT       NULL,     -- SME only
    Sector         VARCHAR(30)    NULL,     -- SME only
    MonthlyIncome  DECIMAL(18,2)  NOT NULL, -- retail: net salary; SME: average monthly operating cash flow (not turnover), so the debt-service ratio means the same for both
    OnboardDate    DATE           NOT NULL,
    CONSTRAINT CK_Customers_Type   CHECK (CustomerType IN ('Retail','SME')),
    CONSTRAINT CK_Customers_Income CHECK (MonthlyIncome > 0),
    CONSTRAINT CK_Customers_TypeAttributes CHECK (
           (CustomerType = 'Retail' AND BirthYear   IS NOT NULL AND FoundedYear IS NULL AND Sector IS NULL)
        OR (CustomerType = 'SME'    AND FoundedYear IS NOT NULL AND BirthYear   IS NULL AND Sector IS NOT NULL)),
    CONSTRAINT CK_Customers_Sector CHECK (Sector IS NULL OR Sector IN
        ('Construction','Tourism','Retail Trade','Manufacturing','Agriculture','Transport','Services','Technology'))
);

/* ---------------------------------------------------------------------
   2. LoanProducts — reference data
   LGD (loss given default) belongs to the product because it depends on
   collateral: a mortgage loses far less than an unsecured loan.
   Keeping it here (not hard-coded in a query) lets risk management change
   one row instead of editing SQL.
   --------------------------------------------------------------------- */
CREATE TABLE dbo.LoanProducts (
    ProductCode    VARCHAR(20)   NOT NULL CONSTRAINT PK_LoanProducts PRIMARY KEY,
    ProductName    NVARCHAR(60)  NOT NULL,
    CustomerType   VARCHAR(6)    NOT NULL,
    IsSecured      BIT           NOT NULL,
    LGD            DECIMAL(5,4)  NOT NULL,   -- 0.7500 = 75% of the exposure is lost on default
    MinTermMonths  TINYINT       NOT NULL,
    MaxTermMonths  TINYINT       NOT NULL,
    CONSTRAINT CK_LoanProducts_Type CHECK (CustomerType IN ('Retail','SME')),
    CONSTRAINT CK_LoanProducts_LGD  CHECK (LGD > 0 AND LGD <= 1),
    CONSTRAINT CK_LoanProducts_Term CHECK (MinTermMonths >= 1 AND MaxTermMonths >= MinTermMonths)
);

/* ---------------------------------------------------------------------
   3. BureauScores — monthly credit-bureau score per customer (1–1900,
   the range Turkish bureau scores use). A falling score is one of the
   earliest warning signs, so we keep the history, not just the latest value.
   --------------------------------------------------------------------- */
CREATE TABLE dbo.BureauScores (
    CustomerId     INT       NOT NULL CONSTRAINT FK_BureauScores_Customer REFERENCES dbo.Customers(CustomerId),
    SnapshotDate   DATE      NOT NULL,   -- always a month-end
    Score          SMALLINT  NOT NULL,
    CONSTRAINT PK_BureauScores PRIMARY KEY (CustomerId, SnapshotDate),
    CONSTRAINT CK_BureauScores_Range    CHECK (Score BETWEEN 1 AND 1900),
    CONSTRAINT CK_BureauScores_MonthEnd CHECK (SnapshotDate = EOMONTH(SnapshotDate))
);

/* ---------------------------------------------------------------------
   4. Loans — the contract. Only what was agreed at disbursement.
   There is deliberately NO "Status" or "DaysPastDue" column: those change
   every day and are derived from Installments + Payments (LoanMonthEnd).
   A stored status would sooner or later disagree with the payments.
   --------------------------------------------------------------------- */
CREATE TABLE dbo.Loans (
    LoanId                  INT IDENTITY(1,1) CONSTRAINT PK_Loans PRIMARY KEY,
    LoanRef                 CHAR(10)      NOT NULL CONSTRAINT UQ_Loans_Ref UNIQUE,   -- e.g. L000012345
    CustomerId              INT           NOT NULL CONSTRAINT FK_Loans_Customer REFERENCES dbo.Customers(CustomerId),
    ProductCode             VARCHAR(20)   NOT NULL CONSTRAINT FK_Loans_Product  REFERENCES dbo.LoanProducts(ProductCode),
    Channel                 VARCHAR(7)    NOT NULL,
    DisbursementDate        DATE          NOT NULL,
    Principal               DECIMAL(18,2) NOT NULL,
    AnnualInterestRate      DECIMAL(7,4)  NOT NULL,   -- 0.4200 = 42% per year
    TermMonths              TINYINT       NOT NULL,
    InstallmentAmount       DECIMAL(18,2) NOT NULL,   -- annuity payment fixed in the contract
    CollateralValue         DECIMAL(18,2) NULL,       -- secured products only
    ApplicationBureauScore  SMALLINT      NOT NULL,   -- score seen by the credit officer
    ApplicationIncome       DECIMAL(18,2) NOT NULL,   -- income declared at application
    CONSTRAINT CK_Loans_Channel    CHECK (Channel IN ('Branch','Digital')),
    CONSTRAINT CK_Loans_Principal  CHECK (Principal > 0),
    CONSTRAINT CK_Loans_Rate       CHECK (AnnualInterestRate >= 0 AND AnnualInterestRate < 2),
    CONSTRAINT CK_Loans_Term       CHECK (TermMonths BETWEEN 1 AND 180),
    CONSTRAINT CK_Loans_Instalment CHECK (InstallmentAmount > 0),
    CONSTRAINT CK_Loans_Collateral CHECK (CollateralValue IS NULL OR CollateralValue > 0),
    CONSTRAINT CK_Loans_AppScore   CHECK (ApplicationBureauScore BETWEEN 1 AND 1900),
    CONSTRAINT CK_Loans_AppIncome  CHECK (ApplicationIncome > 0)
);
CREATE INDEX IX_Loans_Customer ON dbo.Loans(CustomerId);
CREATE INDEX IX_Loans_Vintage  ON dbo.Loans(DisbursementDate) INCLUDE (ProductCode, Channel, Principal);

/* ---------------------------------------------------------------------
   5. Installments — the repayment schedule.
   Natural composite key (LoanId, InstallmentNo): installment 3 of loan 17
   can exist only once, and the key itself says so. A surrogate IDENTITY
   would allow the same installment to be loaded twice.
   --------------------------------------------------------------------- */
CREATE TABLE dbo.Installments (
    LoanId         INT           NOT NULL CONSTRAINT FK_Installments_Loan REFERENCES dbo.Loans(LoanId),
    InstallmentNo  TINYINT       NOT NULL,
    DueDate        DATE          NOT NULL,
    PrincipalDue   DECIMAL(18,2) NOT NULL,
    InterestDue    DECIMAL(18,2) NOT NULL,
    AmountDue      AS (PrincipalDue + InterestDue) PERSISTED,
    CONSTRAINT PK_Installments PRIMARY KEY (LoanId, InstallmentNo),
    CONSTRAINT CK_Installments_No      CHECK (InstallmentNo >= 1),
    CONSTRAINT CK_Installments_Amounts CHECK (PrincipalDue >= 0 AND InterestDue >= 0 AND PrincipalDue + InterestDue > 0)
);
CREATE INDEX IX_Installments_Due ON dbo.Installments(DueDate) INCLUDE (PrincipalDue, InterestDue);

/* ---------------------------------------------------------------------
   6. Payments — money received, against the LOAN, not an installment.
   Borrowers pay amounts ("I paid 5,000"), not installment numbers. The bank
   allocates each payment to the oldest unpaid installment first (FIFO).
   Days past due is computed from that allocation in Phase 3.
   --------------------------------------------------------------------- */
CREATE TABLE dbo.Payments (
    PaymentId      INT IDENTITY(1,1) CONSTRAINT PK_Payments PRIMARY KEY,
    LoanId         INT           NOT NULL CONSTRAINT FK_Payments_Loan REFERENCES dbo.Loans(LoanId),
    PaymentDate    DATE          NOT NULL,
    Amount         DECIMAL(18,2) NOT NULL,
    CONSTRAINT CK_Payments_Amount CHECK (Amount > 0)
);
CREATE INDEX IX_Payments_Loan_Date ON dbo.Payments(LoanId, PaymentDate) INCLUDE (Amount);

/* =====================================================================
   OUTPUT TABLES — written by the engine (Phase 3) and the model (Phase 4)
   ===================================================================== */

/* ---------------------------------------------------------------------
   7. LoanMonthEnd — one row per loan per month-end: the "photo" the risk
   team reports on (DPD, bucket, IFRS 9 stage, exposure).
   Stage is derived from DPD by rule; the CHECK makes a contradicting row
   impossible (e.g. DPD 120 in Stage 1).
   --------------------------------------------------------------------- */
CREATE TABLE dbo.LoanMonthEnd (
    SnapshotDate          DATE          NOT NULL,
    LoanId                INT           NOT NULL CONSTRAINT FK_LoanMonthEnd_Loan REFERENCES dbo.Loans(LoanId),
    DPD                   SMALLINT      NOT NULL,   -- days past due
    OverdueAmount         DECIMAL(18,2) NOT NULL,   -- due so far minus paid so far (if positive)
    OutstandingPrincipal  DECIMAL(18,2) NOT NULL,   -- principal not yet repaid (exposure, EAD basis)
    DpdBucket             VARCHAR(6)    NOT NULL,
    Stage                 TINYINT       NOT NULL,
    IsClosed              BIT           NOT NULL,   -- fully repaid by this date
    CONSTRAINT PK_LoanMonthEnd PRIMARY KEY (SnapshotDate, LoanId),
    CONSTRAINT CK_LoanMonthEnd_MonthEnd CHECK (SnapshotDate = EOMONTH(SnapshotDate)),
    CONSTRAINT CK_LoanMonthEnd_Values   CHECK (DPD >= 0 AND OverdueAmount >= 0 AND OutstandingPrincipal >= 0),
    CONSTRAINT CK_LoanMonthEnd_Bucket   CHECK (DpdBucket = CASE WHEN DPD = 0 THEN '0'
                                                                WHEN DPD <= 30 THEN '1-30'
                                                                WHEN DPD <= 60 THEN '31-60'
                                                                WHEN DPD <= 90 THEN '61-90'
                                                                ELSE '90+' END),
    CONSTRAINT CK_LoanMonthEnd_Stage    CHECK (Stage = CASE WHEN DPD > 90 THEN 3
                                                            WHEN DPD > 30 THEN 2
                                                            ELSE 1 END),
    CONSTRAINT CK_LoanMonthEnd_Closed   CHECK (IsClosed = 0 OR (DPD = 0 AND OverdueAmount = 0 AND OutstandingPrincipal = 0))
);
CREATE INDEX IX_LoanMonthEnd_Loan ON dbo.LoanMonthEnd(LoanId, SnapshotDate) INCLUDE (DPD, Stage);

/* ---------------------------------------------------------------------
   8. EarlyWarnings — rule hits that put a loan on the watchlist, plus the
   collection team's follow-up. Same pattern as PayFlow's exceptions:
   a closed item must say who closed it, when and why.
   --------------------------------------------------------------------- */
CREATE TABLE dbo.EarlyWarnings (
    WarningId      INT IDENTITY(1,1) CONSTRAINT PK_EarlyWarnings PRIMARY KEY,
    LoanId         INT            NOT NULL CONSTRAINT FK_EarlyWarnings_Loan REFERENCES dbo.Loans(LoanId),
    SnapshotDate   DATE           NOT NULL,   -- month-end on which the rule fired
    RuleCode       VARCHAR(20)    NOT NULL,
    Detail         NVARCHAR(200)  NOT NULL,
    Status         VARCHAR(12)    NOT NULL CONSTRAINT DF_EarlyWarnings_Status DEFAULT ('Open'),
    Outcome        VARCHAR(20)    NULL,
    ActionNote     NVARCHAR(500)  NULL,
    ActionBy       NVARCHAR(60)   NULL,
    ActionAt       DATETIME2(0)   NULL,
    CONSTRAINT UQ_EarlyWarnings UNIQUE (LoanId, SnapshotDate, RuleCode),   -- re-runs cannot duplicate a hit
    CONSTRAINT CK_EarlyWarnings_Rule    CHECK (RuleCode IN ('FIRST_MISS','ROLL_FORWARD','PARTIAL_PAYER','SCORE_DROP')),
    CONSTRAINT CK_EarlyWarnings_Status  CHECK (Status IN ('Open','Contacted','Closed')),
    CONSTRAINT CK_EarlyWarnings_Outcome CHECK (Outcome IS NULL OR Outcome IN
        ('PromiseToPay','Restructure','Cured','Legal','NoContact')),
    CONSTRAINT CK_EarlyWarnings_Audit   CHECK (
           (Status = 'Open'  AND Outcome IS NULL AND ActionBy IS NULL AND ActionAt IS NULL)
        OR (Status <> 'Open' AND ActionNote IS NOT NULL AND ActionBy IS NOT NULL AND ActionAt IS NOT NULL)),
    CONSTRAINT CK_EarlyWarnings_ClosedHasOutcome CHECK (Status <> 'Closed' OR Outcome IS NOT NULL)
);

/* ---------------------------------------------------------------------
   9. RiskScores — model output: probability of default in the next
   12 months, the grade it maps to, and the expected loss.
   EL = PD x LGD x EAD is stored together with its parts, so anyone can
   recompute it; a CHECK keeps the three consistent (to the kuruş).
   --------------------------------------------------------------------- */
CREATE TABLE dbo.RiskScores (
    ScoreDate      DATE          NOT NULL,   -- month-end the score refers to
    LoanId         INT           NOT NULL CONSTRAINT FK_RiskScores_Loan REFERENCES dbo.Loans(LoanId),
    ModelVersion   VARCHAR(20)   NOT NULL,
    PD             DECIMAL(9,6)  NOT NULL,   -- 0.034500 = 3.45%
    RiskGrade      CHAR(1)       NOT NULL,
    EAD            DECIMAL(18,2) NOT NULL,
    LGD            DECIMAL(5,4)  NOT NULL,
    ExpectedLoss   DECIMAL(18,2) NOT NULL,
    TopFactors     NVARCHAR(200) NULL,       -- the 3 features that raised the PD most (explainability)
    CONSTRAINT PK_RiskScores PRIMARY KEY (ScoreDate, LoanId, ModelVersion),
    CONSTRAINT CK_RiskScores_PD    CHECK (PD >= 0 AND PD <= 1),
    CONSTRAINT CK_RiskScores_Grade CHECK (RiskGrade = CASE WHEN PD < 0.01 THEN 'A'
                                                           WHEN PD < 0.03 THEN 'B'
                                                           WHEN PD < 0.07 THEN 'C'
                                                           WHEN PD < 0.15 THEN 'D'
                                                           WHEN PD < 0.30 THEN 'E'
                                                           ELSE 'F' END),
    CONSTRAINT CK_RiskScores_EL    CHECK (EAD >= 0 AND LGD > 0 AND LGD <= 1
                                          AND ABS(ExpectedLoss - ROUND(PD * LGD * EAD, 2)) <= 0.01)
);
GO

/* ---------------------------------------------------------------------
   Reference data: the product catalogue (part of the schema, not test data)
   LGD values are illustrative, in the range banks use for these products.
   --------------------------------------------------------------------- */
INSERT INTO dbo.LoanProducts (ProductCode, ProductName, CustomerType, IsSecured, LGD, MinTermMonths, MaxTermMonths) VALUES
 ('CONSUMER',      N'Consumer loan (unsecured)',     'Retail', 0, 0.7500,  6,  36),
 ('VEHICLE',       N'Vehicle loan',                  'Retail', 1, 0.4500, 12,  48),
 ('MORTGAGE',      N'Mortgage',                      'Retail', 1, 0.2500, 60, 120),
 ('SME_WORKING',   N'SME working capital',           'SME',    0, 0.7000,  6,  24),
 ('SME_INVEST',    N'SME investment (secured)',      'SME',    1, 0.4000, 24,  60);
GO

PRINT 'FinGuardDB schema created.';
