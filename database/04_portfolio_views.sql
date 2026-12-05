/* =====================================================================
   FinGuard AI — 04_portfolio_views.sql
   Reporting views over dbo.LoanMonthEnd (FRD section 5.3). They answer Q1:
   why is the NPL ratio rising, and where?
   ===================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
USE FinGuardDB;
GO

/* ---------------------------------------------------------------------
   Base view: each month-end row with the attributes we slice by.
   Vintage = disbursement quarter; MonthsOnBook = age of the loan at D.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_LoanMonthEndDetail AS
SELECT m.SnapshotDate, m.LoanId, l.LoanRef, c.CustomerId, c.CustomerCode,
       l.ProductCode, p.ProductName, c.CustomerType, c.Sector, l.Channel, c.City,
       l.DisbursementDate,
       CONCAT(YEAR(l.DisbursementDate), '-Q', DATEPART(QUARTER, l.DisbursementDate)) AS Vintage,
       DATEDIFF(MONTH, l.DisbursementDate, m.SnapshotDate)                          AS MonthsOnBook,
       l.Principal, m.DPD, m.DpdBucket, m.Stage, m.OverdueAmount, m.OutstandingPrincipal, m.IsClosed
FROM dbo.LoanMonthEnd AS m
JOIN dbo.Loans        AS l ON l.LoanId = m.LoanId
JOIN dbo.Customers    AS c ON c.CustomerId = l.CustomerId
JOIN dbo.LoanProducts AS p ON p.ProductCode = l.ProductCode;
GO

/* ---------------------------------------------------------------------
   Portfolio by month-end. The NPL ratio is by AMOUNT (outstanding
   principal), not by count: one large SME loan matters more than ten small
   consumer loans. NULLIF guards the division in an empty month.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_PortfolioMonthly AS
SELECT SnapshotDate,
       COUNT(*)                                                       AS OpenLoans,
       SUM(OutstandingPrincipal)                                      AS Outstanding,
       SUM(CASE WHEN Stage = 1 THEN OutstandingPrincipal ELSE 0 END)  AS Stage1Outstanding,
       SUM(CASE WHEN Stage = 2 THEN OutstandingPrincipal ELSE 0 END)  AS Stage2Outstanding,
       SUM(CASE WHEN Stage = 3 THEN OutstandingPrincipal ELSE 0 END)  AS Stage3Outstanding,
       SUM(CASE WHEN Stage = 3 THEN 1 ELSE 0 END)                     AS NplLoans,
       CAST(100.0 * SUM(CASE WHEN Stage = 3 THEN OutstandingPrincipal ELSE 0 END)
                  / NULLIF(SUM(OutstandingPrincipal), 0) AS DECIMAL(6,2)) AS NplRatioPct,
       CAST(100.0 * SUM(CASE WHEN Stage = 2 THEN OutstandingPrincipal ELSE 0 END)
                  / NULLIF(SUM(OutstandingPrincipal), 0) AS DECIMAL(6,2)) AS Stage2RatioPct
FROM dbo.LoanMonthEnd
WHERE IsClosed = 0
GROUP BY SnapshotDate;
GO

/* ---------------------------------------------------------------------
   NPL ratio by segment, for four dimensions at once.
   CROSS APPLY (VALUES ...) unpivots each row into one row per dimension,
   so a single GROUP BY produces product, customer type, channel and sector
   breakdowns, instead of four nearly identical queries glued with UNION.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_NplBySegment AS
SELECT d.SnapshotDate, s.Dimension, s.Segment,
       COUNT(*)                                                         AS OpenLoans,
       SUM(d.OutstandingPrincipal)                                      AS Outstanding,
       SUM(CASE WHEN d.Stage = 3 THEN d.OutstandingPrincipal ELSE 0 END) AS NplOutstanding,
       CAST(100.0 * SUM(CASE WHEN d.Stage = 3 THEN d.OutstandingPrincipal ELSE 0 END)
                  / NULLIF(SUM(d.OutstandingPrincipal), 0) AS DECIMAL(6,2)) AS NplRatioPct
FROM dbo.vw_LoanMonthEndDetail AS d
CROSS APPLY (VALUES ('Product',       CAST(d.ProductCode  AS VARCHAR(30))),
                    ('Customer type', CAST(d.CustomerType AS VARCHAR(30))),
                    ('Channel',       CAST(d.Channel      AS VARCHAR(30))),
                    ('Sector',        CAST(d.Sector       AS VARCHAR(30)))) AS s (Dimension, Segment)
WHERE d.IsClosed = 0
  AND s.Segment IS NOT NULL            -- retail customers have no sector
GROUP BY d.SnapshotDate, s.Dimension, s.Segment;
GO

/* ---------------------------------------------------------------------
   Vintage curves: of the loans disbursed in a quarter, what share had
   EVER reached 90+ DPD by month-on-book m?
   Comparing vintages at the same age is the only fair comparison.
   A point is shown only when every loan of the vintage has reached age m
   (vintage quarter-end + m <= last month-end); otherwise the denominator
   would change along the curve.
   LEFT JOIN: a loan that never defaulted still belongs in the denominator.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_VintageCurve AS
WITH LoanFirstNpl AS (
    SELECT l.LoanId, l.ProductCode, l.Channel, c.CustomerType, l.Principal,
           CONCAT(YEAR(l.DisbursementDate), '-Q', DATEPART(QUARTER, l.DisbursementDate)) AS Vintage,
           EOMONTH(DATEFROMPARTS(YEAR(l.DisbursementDate), DATEPART(QUARTER, l.DisbursementDate) * 3, 1)) AS VintageEnd,
           MIN(CASE WHEN m.Stage = 3 THEN DATEDIFF(MONTH, l.DisbursementDate, m.SnapshotDate) END) AS FirstNplMob
    FROM dbo.Loans AS l
    JOIN dbo.Customers AS c ON c.CustomerId = l.CustomerId
    LEFT JOIN dbo.LoanMonthEnd AS m ON m.LoanId = l.LoanId
    GROUP BY l.LoanId, l.ProductCode, l.Channel, c.CustomerType, l.Principal, l.DisbursementDate
), Horizon AS (
    SELECT MAX(SnapshotDate) AS LastMonthEnd FROM dbo.LoanMonthEnd
), Mob AS (
    SELECT TOP (36) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS MonthsOnBook FROM sys.all_objects
)
SELECT f.Vintage, f.ProductCode, f.Channel, f.CustomerType, mob.MonthsOnBook,
       COUNT(*)                                                                  AS Loans,
       SUM(f.Principal)                                                          AS DisbursedPrincipal,
       SUM(CASE WHEN f.FirstNplMob <= mob.MonthsOnBook THEN 1 ELSE 0 END)        AS EverNplLoans,
       SUM(CASE WHEN f.FirstNplMob <= mob.MonthsOnBook THEN f.Principal ELSE 0 END) AS EverNplPrincipal
FROM LoanFirstNpl AS f
CROSS JOIN Horizon AS h
JOIN Mob AS mob ON EOMONTH(f.VintageEnd, mob.MonthsOnBook) <= h.LastMonthEnd
GROUP BY f.Vintage, f.ProductCode, f.Channel, f.CustomerType, mob.MonthsOnBook;
GO

/* ---------------------------------------------------------------------
   Roll rates: where do loans in bucket a at D stand one month later?
   Self-join on the next month-end. Share = loans / all loans that started
   in the same bucket that month (window SUM over the partition).
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_RollRates AS
WITH Pairs AS (
    SELECT a.SnapshotDate AS FromDate, a.DpdBucket AS FromBucket,
           CASE WHEN b.IsClosed = 1 THEN 'Closed' ELSE b.DpdBucket END AS ToBucket,
           COUNT(*) AS Loans, SUM(a.OutstandingPrincipal) AS FromOutstanding
    FROM dbo.LoanMonthEnd AS a
    JOIN dbo.LoanMonthEnd AS b ON b.LoanId = a.LoanId AND b.SnapshotDate = EOMONTH(a.SnapshotDate, 1)
    WHERE a.IsClosed = 0
    GROUP BY a.SnapshotDate, a.DpdBucket, CASE WHEN b.IsClosed = 1 THEN 'Closed' ELSE b.DpdBucket END
)
SELECT FromDate, FromBucket, ToBucket, Loans, FromOutstanding,
       CAST(100.0 * Loans / SUM(Loans) OVER (PARTITION BY FromDate, FromBucket) AS DECIMAL(6,2)) AS SharePct
FROM Pairs;
GO

PRINT 'Portfolio views created.';
