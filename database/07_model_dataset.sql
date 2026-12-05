/* =====================================================================
   FinGuard AI — 07_model_dataset.sql
   The modelling data set and the risk-score reporting views.

   vw_ModelObservations: one row per loan per month-end at which the loan is
   open and not yet in default (Stage 1 or 2). Every feature uses only what
   was known AT that month-end, so the model never sees the future.
   Target Default12m = the loan is in Stage 3 at some month-end within the
   next 12 months. It is NULL when those 12 months are not over yet.

   Feature engineering lives in SQL on purpose: an analyst can open the view
   in SSMS and see exactly the rows and values the model was trained on.
   ===================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
USE FinGuardDB;
GO

CREATE OR ALTER VIEW dbo.vw_ModelObservations AS
WITH Horizon AS (SELECT MAX(SnapshotDate) AS LastMonthEnd FROM dbo.LoanMonthEnd)
SELECT m.SnapshotDate                                        AS ObservationDate,
       m.LoanId,
       l.ProductCode, l.Channel, c.CustomerType, c.Sector,
       l.DisbursementDate,
       l.ApplicationBureauScore                              AS AppScore,
       s.Score                                               AS ScoreNow,
       s.Score - s3.Score                                    AS ScoreChange3m,      -- negative = falling
       CAST(l.InstallmentAmount / l.ApplicationIncome AS DECIMAL(9,4)) AS DSR,      -- debt-service ratio
       CAST(l.Principal / l.CollateralValue AS DECIMAL(9,4)) AS LTV,                -- NULL when unsecured
       DATEDIFF(MONTH, l.DisbursementDate, m.SnapshotDate)   AS MonthsOnBook,
       m.DPD, m.DpdBucket,
       (SELECT MAX(x.DPD) FROM dbo.LoanMonthEnd AS x
        WHERE x.LoanId = m.LoanId
          AND x.SnapshotDate BETWEEN EOMONTH(m.SnapshotDate, -5) AND m.SnapshotDate) AS MaxDpd6m,
       m.OutstandingPrincipal, m.OverdueAmount, m.Stage, p.LGD,
       CASE WHEN EOMONTH(m.SnapshotDate, 12) > h.LastMonthEnd THEN NULL          -- outcome not known yet
            WHEN EXISTS (SELECT 1 FROM dbo.LoanMonthEnd AS f
                         WHERE f.LoanId = m.LoanId AND f.Stage = 3
                           AND f.SnapshotDate >  m.SnapshotDate
                           AND f.SnapshotDate <= EOMONTH(m.SnapshotDate, 12)) THEN 1
            ELSE 0 END                                       AS Default12m
FROM dbo.LoanMonthEnd AS m
JOIN dbo.Loans        AS l  ON l.LoanId = m.LoanId
JOIN dbo.Customers    AS c  ON c.CustomerId = l.CustomerId
JOIN dbo.LoanProducts AS p  ON p.ProductCode = l.ProductCode
JOIN dbo.BureauScores AS s  ON s.CustomerId = c.CustomerId AND s.SnapshotDate = m.SnapshotDate
LEFT JOIN dbo.BureauScores AS s3 ON s3.CustomerId = c.CustomerId AND s3.SnapshotDate = EOMONTH(m.SnapshotDate, -3)
CROSS JOIN Horizon AS h
WHERE m.IsClosed = 0
  AND m.Stage < 3;
GO

/* ---------------------------------------------------------------------
   Latest score per loan with its context, for the dashboard and watchlist.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_RiskScoreDetail AS
SELECT r.ScoreDate, r.ModelVersion, r.LoanId, l.LoanRef, c.CustomerCode, l.ProductCode, c.CustomerType,
       c.Sector, l.Channel, m.Stage, m.DPD, r.PD, r.RiskGrade, r.EAD, r.LGD, r.ExpectedLoss, r.TopFactors
FROM dbo.RiskScores AS r
JOIN dbo.Loans        AS l ON l.LoanId = r.LoanId
JOIN dbo.Customers    AS c ON c.CustomerId = l.CustomerId
JOIN dbo.LoanMonthEnd AS m ON m.LoanId = r.LoanId AND m.SnapshotDate = r.ScoreDate;
GO

/* Expected loss by grade and by product, for one score date and model. */
CREATE OR ALTER VIEW dbo.vw_ExpectedLossSummary AS
SELECT d.ScoreDate, d.ModelVersion, g.Dimension, g.Segment,
       COUNT(*)            AS Loans,
       SUM(d.EAD)          AS EAD,
       SUM(d.ExpectedLoss) AS ExpectedLoss,
       CAST(100.0 * SUM(d.ExpectedLoss) / NULLIF(SUM(d.EAD), 0) AS DECIMAL(6,2)) AS ElRatePct,
       CAST(AVG(d.PD) * 100 AS DECIMAL(6,2)) AS AvgPdPct
FROM dbo.vw_RiskScoreDetail AS d
CROSS APPLY (VALUES ('Grade',   CAST(d.RiskGrade   AS VARCHAR(30))),
                    ('Product', CAST(d.ProductCode AS VARCHAR(30))),
                    ('Stage',   CAST(CONCAT('Stage ', d.Stage) AS VARCHAR(30)))) AS g (Dimension, Segment)
GROUP BY d.ScoreDate, d.ModelVersion, g.Dimension, g.Segment;
GO

PRINT 'Model dataset and risk-score views created.';
