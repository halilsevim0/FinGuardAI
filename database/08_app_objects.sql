/* =====================================================================
   FinGuard AI — 08_app_objects.sql
   Objects used by the web app (Phase 5):
   - EarlyWarningActions: one row per status change of a watchlist item.
     EarlyWarnings keeps only the latest action; this table keeps the history.
   - vw_Watchlist: warnings with the loan's risk score and current state.
   - vw_QuietRisks: loans the model rates E or F that no early-warning rule
     has flagged, because they are not late yet.
   ===================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
USE FinGuardDB;
GO

DROP TABLE IF EXISTS dbo.EarlyWarningActions;
GO
CREATE TABLE dbo.EarlyWarningActions (
    ActionId     INT IDENTITY(1,1) CONSTRAINT PK_EarlyWarningActions PRIMARY KEY,
    WarningId    INT           NOT NULL
                 CONSTRAINT FK_EarlyWarningActions_Warning REFERENCES dbo.EarlyWarnings(WarningId) ON DELETE CASCADE,
    FromStatus   VARCHAR(12)   NOT NULL,
    ToStatus     VARCHAR(12)   NOT NULL,
    Outcome      VARCHAR(20)   NULL,
    Note         NVARCHAR(500) NOT NULL,
    ActionBy     NVARCHAR(60)  NOT NULL,
    ActionAt     DATETIME2(0)  NOT NULL,
    CONSTRAINT CK_EarlyWarningActions_Move CHECK (
           (FromStatus = 'Open'      AND ToStatus IN ('Contacted','Closed'))
        OR (FromStatus = 'Contacted' AND ToStatus = 'Closed')),
    CONSTRAINT CK_EarlyWarningActions_ClosedHasOutcome CHECK (ToStatus <> 'Closed' OR Outcome IS NOT NULL)
);
CREATE INDEX IX_EarlyWarningActions_Warning ON dbo.EarlyWarningActions(WarningId);
GO

/* ---------------------------------------------------------------------
   Watchlist: every warning with what the officer needs to prioritise it.
   The score is the latest one for the loan; the state is the latest
   month-end. LEFT JOIN on the score: a warning must stay visible even if
   the model has not scored the loan.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_Watchlist AS
WITH LatestScore AS (
    SELECT r.*, ROW_NUMBER() OVER (PARTITION BY r.LoanId ORDER BY r.ScoreDate DESC, r.ModelVersion DESC) AS rn
    FROM dbo.RiskScores AS r
), LatestState AS (
    SELECT m.*, ROW_NUMBER() OVER (PARTITION BY m.LoanId ORDER BY m.SnapshotDate DESC) AS rn
    FROM dbo.LoanMonthEnd AS m
)
SELECT w.WarningId, w.LoanId, l.LoanRef, c.CustomerCode, c.CustomerType, c.Sector, l.ProductCode, l.Channel,
       w.SnapshotDate, w.RuleCode, w.Detail, w.Status, w.Outcome, w.ActionBy, w.ActionAt,
       s.Stage AS CurrentStage, s.DPD AS CurrentDpd, s.OutstandingPrincipal, s.IsClosed,
       r.PD, r.RiskGrade, r.ExpectedLoss
FROM dbo.EarlyWarnings AS w
JOIN dbo.Loans     AS l ON l.LoanId = w.LoanId
JOIN dbo.Customers AS c ON c.CustomerId = l.CustomerId
JOIN LatestState   AS s ON s.LoanId = w.LoanId AND s.rn = 1
LEFT JOIN LatestScore AS r ON r.LoanId = w.LoanId AND r.rn = 1;
GO

/* ---------------------------------------------------------------------
   Quiet risks: performing loans (Stage 1) that the model grades E or F at
   the latest score date and that no rule has flagged in the last 3 months.
   NOT EXISTS rather than LEFT JOIN ... IS NULL: it says "no such warning"
   directly and cannot multiply rows.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_QuietRisks AS
SELECT d.ScoreDate, d.LoanId, d.LoanRef, d.CustomerCode, d.CustomerType, d.Sector, d.ProductCode, d.Channel,
       d.Stage, d.DPD, d.PD, d.RiskGrade, d.EAD, d.ExpectedLoss, d.TopFactors
FROM dbo.vw_RiskScoreDetail AS d
WHERE d.ScoreDate = (SELECT MAX(ScoreDate) FROM dbo.RiskScores)
  AND d.Stage = 1
  AND d.RiskGrade IN ('E', 'F')
  AND NOT EXISTS (SELECT 1 FROM dbo.EarlyWarnings AS w
                  WHERE w.LoanId = d.LoanId
                    AND w.SnapshotDate > EOMONTH(d.ScoreDate, -3));
GO

PRINT 'App objects created.';
