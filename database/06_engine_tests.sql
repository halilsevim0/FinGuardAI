/* =====================================================================
   FinGuard AI — 06_engine_tests.sql
   Acceptance tests for Phase 3 (FRD section 9: AC1, AC2, AC3).
   Rebuilds LoanMonthEnd, back-tests the early-warning rules over the whole
   history, compares with the answer key in the qa schema and fails with an
   error if any test fails. Leaves the database in its demo state:
   month-ends built, all warnings Open.
       sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\06_engine_tests.sql
   ===================================================================== */
USE FinGuardDB;
SET NOCOUNT ON;

CREATE TABLE #Results (Test VARCHAR(80), Expected VARCHAR(40), Actual VARCHAR(40), Passed BIT);

/* ---------------------------------------------------------------------
   AC1  Month-end engine = independent Python recomputation, both ways.
   expected EXCEPT built -> rows the engine got wrong or missed
   built EXCEPT expected -> rows the engine invented
   --------------------------------------------------------------------- */
EXEC dbo.usp_BuildLoanMonthEnd @ToDate = '2026-11-30';

DECLARE @missing INT = (SELECT COUNT(*) FROM (
        SELECT SnapshotDate, LoanId, DPD, OverdueAmount, OutstandingPrincipal, IsClosed FROM qa.ExpectedMonthEnd
        EXCEPT
        SELECT SnapshotDate, LoanId, DPD, OverdueAmount, OutstandingPrincipal, IsClosed FROM dbo.LoanMonthEnd) AS x);
DECLARE @extra INT = (SELECT COUNT(*) FROM (
        SELECT SnapshotDate, LoanId, DPD, OverdueAmount, OutstandingPrincipal, IsClosed FROM dbo.LoanMonthEnd
        EXCEPT
        SELECT SnapshotDate, LoanId, DPD, OverdueAmount, OutstandingPrincipal, IsClosed FROM qa.ExpectedMonthEnd) AS y);
DECLARE @rows INT = (SELECT COUNT(*) FROM dbo.LoanMonthEnd), @expRows INT = (SELECT COUNT(*) FROM qa.ExpectedMonthEnd);

INSERT #Results VALUES
 ('AC1a expected month-end rows missing or different', '0', CONCAT(@missing, ''), IIF(@missing = 0, 1, 0)),
 ('AC1b month-end rows not in the answer key',         '0', CONCAT(@extra, ''),   IIF(@extra = 0, 1, 0)),
 ('AC1c row count',                                     @expRows, CONCAT(@rows, ''), IIF(@rows = @expRows, 1, 0));

/* ---------------------------------------------------------------------
   AC2  The planted stories are visible in the reporting views.
   Story 1, difference-in-differences at month-on-book 9: digital consumer
   vintages from 2025-Q3 vs. earlier ones, with branch vintages as the
   control group. If both channels worsened, it would be the economy, not
   the policy.
   --------------------------------------------------------------------- */
DECLARE @dPre DECIMAL(9,4), @dPost DECIMAL(9,4), @bPre DECIMAL(9,4), @bPost DECIMAL(9,4);
SELECT @dPre  = 1.0 * SUM(CASE WHEN Channel = 'Digital' AND Vintage <  '2025-Q3' THEN EverNplLoans END) / SUM(CASE WHEN Channel = 'Digital' AND Vintage <  '2025-Q3' THEN Loans END),
       @dPost = 1.0 * SUM(CASE WHEN Channel = 'Digital' AND Vintage >= '2025-Q3' THEN EverNplLoans END) / SUM(CASE WHEN Channel = 'Digital' AND Vintage >= '2025-Q3' THEN Loans END),
       @bPre  = 1.0 * SUM(CASE WHEN Channel = 'Branch'  AND Vintage <  '2025-Q3' THEN EverNplLoans END) / SUM(CASE WHEN Channel = 'Branch'  AND Vintage <  '2025-Q3' THEN Loans END),
       @bPost = 1.0 * SUM(CASE WHEN Channel = 'Branch'  AND Vintage >= '2025-Q3' THEN EverNplLoans END) / SUM(CASE WHEN Channel = 'Branch'  AND Vintage >= '2025-Q3' THEN Loans END)
FROM dbo.vw_VintageCurve
WHERE ProductCode = 'CONSUMER' AND MonthsOnBook = 9;

INSERT #Results VALUES
 ('AC2a digital consumer MOB9 ever-90+: from 2025-Q3 / before', '>= 1.5x',
     CONCAT(FORMAT(@dPost, 'P2'), ' / ', FORMAT(@dPre, 'P2')), IIF(@dPost >= 1.5 * @dPre, 1, 0)),
 ('AC2b branch consumer (control group): from 2025-Q3 / before', '< 1.3x',
     CONCAT(FORMAT(@bPost, 'P2'), ' / ', FORMAT(@bPre, 'P2')), IIF(@bPost < 1.3 * @bPre, 1, 0));

/* Story 2: Construction + Tourism SMEs after the March 2026 shock */
DECLARE @sFeb DECIMAL(9,4), @sNov DECIMAL(9,4), @oNov DECIMAL(9,4);
SELECT @sFeb = SUM(CASE WHEN Shock = 1 AND SnapshotDate = '2026-02-28' THEN Npl END) / SUM(CASE WHEN Shock = 1 AND SnapshotDate = '2026-02-28' THEN Outstanding END),
       @sNov = SUM(CASE WHEN Shock = 1 AND SnapshotDate = '2026-11-30' THEN Npl END) / SUM(CASE WHEN Shock = 1 AND SnapshotDate = '2026-11-30' THEN Outstanding END),
       @oNov = SUM(CASE WHEN Shock = 0 AND SnapshotDate = '2026-11-30' THEN Npl END) / SUM(CASE WHEN Shock = 0 AND SnapshotDate = '2026-11-30' THEN Outstanding END)
FROM (SELECT SnapshotDate, CASE WHEN Sector IN ('Construction', 'Tourism') THEN 1 ELSE 0 END AS Shock,
             CASE WHEN Stage = 3 THEN OutstandingPrincipal ELSE 0 END AS Npl, OutstandingPrincipal AS Outstanding
      FROM dbo.vw_LoanMonthEndDetail
      WHERE CustomerType = 'SME' AND IsClosed = 0 AND SnapshotDate IN ('2026-02-28', '2026-11-30')) AS s;

INSERT #Results VALUES
 ('AC2c Construction+Tourism SME NPL Nov-26 vs other SMEs', '>= 2x',
     CONCAT(FORMAT(@sNov, 'P2'), ' vs ', FORMAT(@oNov, 'P2')), IIF(@sNov >= 2 * @oNov, 1, 0)),
 ('AC2d Construction+Tourism SME NPL Nov-26 vs Feb-26',  '>= 1.5x',
     CONCAT(FORMAT(@sNov, 'P2'), ' vs ', FORMAT(@sFeb, 'P2')), IIF(@sNov >= 1.5 * @sFeb, 1, 0));

/* Portfolio NPL ratio from the view equals the one implied by the answer key */
DECLARE @nplView DECIMAL(6,2) = (SELECT NplRatioPct FROM dbo.vw_PortfolioMonthly WHERE SnapshotDate = '2026-11-30');
DECLARE @nplKey  DECIMAL(6,2) = (SELECT CAST(100.0 * SUM(CASE WHEN DPD > 90 THEN OutstandingPrincipal ELSE 0 END) / SUM(OutstandingPrincipal) AS DECIMAL(6,2))
                                 FROM qa.ExpectedMonthEnd WHERE SnapshotDate = '2026-11-30' AND IsClosed = 0);
INSERT #Results VALUES ('AC2e NPL ratio Nov-26: view = answer key', CONCAT(@nplKey, '%'), CONCAT(@nplView, '%'), IIF(@nplView = @nplKey, 1, 0));

/* ---------------------------------------------------------------------
   AC3  Early-warning rules: correctness, idempotency, analysts' work kept.
   --------------------------------------------------------------------- */
DELETE FROM dbo.EarlyWarnings;
CREATE TABLE #Run (FromDate DATE, ToDate DATE, Added INT, Removed INT, HitsInRange INT, FirstMiss INT, RollForward INT, PartialPayer INT, ScoreDrop INT);
INSERT #Run EXEC dbo.usp_RunEarlyWarnings @FromDate = '2024-06-30', @ToDate = '2026-11-30';
DECLARE @w1 INT = (SELECT COUNT(*) FROM dbo.EarlyWarnings);

-- An officer works one item, then the engine runs again.
DECLARE @worked INT = (SELECT TOP (1) WarningId FROM dbo.EarlyWarnings WHERE RuleCode = 'SCORE_DROP' ORDER BY WarningId);
UPDATE dbo.EarlyWarnings
SET Status = 'Contacted', ActionNote = N'Test: called the customer, promised to pay', ActionBy = N'test', ActionAt = SYSDATETIME()
WHERE WarningId = @worked;

DELETE FROM #Run;
INSERT #Run EXEC dbo.usp_RunEarlyWarnings @FromDate = '2024-06-30', @ToDate = '2026-11-30';
DECLARE @w2 INT = (SELECT COUNT(*) FROM dbo.EarlyWarnings), @added2 INT = (SELECT Added + Removed FROM #Run);
DECLARE @stillWorked VARCHAR(12) = (SELECT Status FROM dbo.EarlyWarnings WHERE WarningId = @worked);

DECLARE @ineligible INT = (SELECT COUNT(*) FROM dbo.EarlyWarnings AS w
                           JOIN dbo.LoanMonthEnd AS m ON m.LoanId = w.LoanId AND m.SnapshotDate = w.SnapshotDate
                           WHERE m.Stage = 3 OR m.IsClosed = 1);
DECLARE @firstMissTwice INT = (SELECT COUNT(*) FROM (SELECT LoanId FROM dbo.EarlyWarnings WHERE RuleCode = 'FIRST_MISS'
                                                      GROUP BY LoanId HAVING COUNT(*) > 1) AS x);
DECLARE @badDrop INT = (SELECT COUNT(*) FROM dbo.EarlyWarnings AS w
                        JOIN dbo.Loans AS l ON l.LoanId = w.LoanId
                        JOIN dbo.BureauScores AS s1 ON s1.CustomerId = l.CustomerId AND s1.SnapshotDate = w.SnapshotDate
                        JOIN dbo.BureauScores AS s0 ON s0.CustomerId = l.CustomerId AND s0.SnapshotDate = EOMONTH(w.SnapshotDate, -3)
                        WHERE w.RuleCode = 'SCORE_DROP' AND s0.Score - s1.Score < 150);
DECLARE @repeat INT = (SELECT COUNT(*) FROM dbo.EarlyWarnings AS a
                       JOIN dbo.EarlyWarnings AS b ON b.LoanId = a.LoanId AND b.RuleCode = a.RuleCode
                                                  AND b.SnapshotDate = EOMONTH(a.SnapshotDate, 1));

INSERT #Results VALUES
 ('AC3a back-test produced warnings',                          '> 0',  CONCAT(@w1, ''), IIF(@w1 > 0, 1, 0)),
 ('AC3b re-run adds or removes nothing',                       '0',    CONCAT(@added2, ''), IIF(@added2 = 0 AND @w2 = @w1, 1, 0)),
 ('AC3c re-run keeps the officer''s work',                     'Contacted', @stillWorked, IIF(@stillWorked = 'Contacted', 1, 0)),
 ('AC3d no warning on a Stage 3 or closed loan',               '0',    CONCAT(@ineligible, ''), IIF(@ineligible = 0, 1, 0)),
 ('AC3e FIRST_MISS at most once per loan',                     '0',    CONCAT(@firstMissTwice, ''), IIF(@firstMissTwice = 0, 1, 0)),
 ('AC3f every SCORE_DROP is a real drop of >= 150 points',     '0',    CONCAT(@badDrop, ''), IIF(@badDrop = 0, 1, 0)),
 ('AC3g a rule fires when it becomes true, not every month',   '0',    CONCAT(@repeat, ''), IIF(@repeat = 0, 1, 0));

-- Back to the demo state: every warning Open
UPDATE dbo.EarlyWarnings SET Status = 'Open', ActionNote = NULL, ActionBy = NULL, ActionAt = NULL WHERE WarningId = @worked;

/* ---------------------------------------------------------------------
   Results
   --------------------------------------------------------------------- */
SELECT CASE WHEN Passed = 1 THEN 'PASS' ELSE 'FAIL' END AS Result, Test, Expected, Actual FROM #Results;

/* ---------------------------------------------------------------------
   AC3 report: how early do the rules warn?
   For every loan that reached 90+ DPD: was there a warning in the 6
   month-ends before its first 90+ month-end, and how many months before?
   (An alert years earlier, from a one-off late payment, does not count as
   a warning for this default.)
   --------------------------------------------------------------------- */
WITH FirstNpl AS (
    SELECT LoanId, MIN(SnapshotDate) AS FirstNplDate FROM dbo.LoanMonthEnd WHERE Stage = 3 GROUP BY LoanId
), Alerts AS (
    SELECT f.LoanId, w.RuleCode, DATEDIFF(MONTH, MIN(w.SnapshotDate), f.FirstNplDate) AS LeadMonths
    FROM FirstNpl AS f
    JOIN dbo.EarlyWarnings AS w ON w.LoanId = f.LoanId
                               AND w.SnapshotDate <  f.FirstNplDate
                               AND w.SnapshotDate >= EOMONTH(f.FirstNplDate, -6)
    GROUP BY f.LoanId, f.FirstNplDate, w.RuleCode
), PerLoan AS (
    SELECT LoanId, RuleCode, LeadMonths FROM Alerts
    UNION ALL
    SELECT LoanId, 'ANY RULE', MAX(LeadMonths) FROM Alerts GROUP BY LoanId
)
SELECT DISTINCT p.RuleCode,
       COUNT(*) OVER (PARTITION BY p.RuleCode)                                                AS DefaultsWarned,
       (SELECT COUNT(*) FROM FirstNpl)                                                        AS DefaultsTotal,
       CAST(100.0 * COUNT(*) OVER (PARTITION BY p.RuleCode) / (SELECT COUNT(*) FROM FirstNpl) AS DECIMAL(5,1)) AS CoveragePct,
       PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY p.LeadMonths) OVER (PARTITION BY p.RuleCode) AS MedianLeadMonths
FROM PerLoan AS p
ORDER BY CoveragePct DESC;

/* The same, by the planted default pattern: a 'Sudden' default should be
   caught later than a 'Signaled' one. */
WITH FirstNpl AS (
    SELECT LoanId, MIN(SnapshotDate) AS FirstNplDate FROM dbo.LoanMonthEnd WHERE Stage = 3 GROUP BY LoanId
), Earliest AS (
    SELECT f.LoanId, DATEDIFF(MONTH, MIN(w.SnapshotDate), f.FirstNplDate) AS LeadMonths,
           MAX(CASE WHEN w.RuleCode = 'SCORE_DROP' THEN 1 ELSE 0 END) AS HadScoreDrop
    FROM FirstNpl AS f
    LEFT JOIN dbo.EarlyWarnings AS w ON w.LoanId = f.LoanId
                                    AND w.SnapshotDate <  f.FirstNplDate
                                    AND w.SnapshotDate >= EOMONTH(f.FirstNplDate, -6)
    GROUP BY f.LoanId, f.FirstNplDate
)
SELECT ISNULL(t.DefaultPattern, '(cure episode)') AS DefaultPattern,
       COUNT(*)                                                 AS Defaults,
       CAST(100.0 * SUM(CASE WHEN e.LeadMonths IS NOT NULL THEN 1 ELSE 0 END) / COUNT(*) AS DECIMAL(5,1)) AS WarnedPct,
       CAST(100.0 * SUM(e.HadScoreDrop) / COUNT(*) AS DECIMAL(5,1)) AS ScoreDropPct,
       CAST(AVG(1.0 * e.LeadMonths) AS DECIMAL(4,1))           AS AvgLeadMonths
FROM Earliest AS e
JOIN qa.LoanTruth AS t ON t.LoanId = e.LoanId
GROUP BY t.DefaultPattern
ORDER BY Defaults DESC;

/* Precision: of the alerts with a full 6-month outcome window, how many were followed by 90+ DPD? */
SELECT RuleCode, Alerts, NplWithin6m, PrecisionPct FROM dbo.vw_EarlyWarningPrecision ORDER BY PrecisionPct DESC;

IF EXISTS (SELECT 1 FROM #Results WHERE Passed = 0)
    RAISERROR('One or more FinGuard engine tests FAILED.', 16, 1);
ELSE
    PRINT 'All FinGuard engine tests passed.';
