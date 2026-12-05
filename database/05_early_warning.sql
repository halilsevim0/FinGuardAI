/* =====================================================================
   FinGuard AI — 05_early_warning.sql
   dbo.usp_RunEarlyWarnings: the four early-warning rules of FRD section 6,
   evaluated on dbo.LoanMonthEnd, written to dbo.EarlyWarnings.

   - A rule fires on the month-end on which its condition BECOMES true (it was
     false at the previous month-end). A condition that stays true does not
     create a new watchlist item every month.
   - Only open loans in Stage 1 or 2 can be flagged: a Stage 3 loan is already
     a default and belongs to legal follow-up, not early warning.
   - Re-running is safe: items an officer has worked on (Status <> 'Open') are
     never touched; untouched Open items that no longer fire are removed;
     new hits are inserted.

   Run it for the latest month-end (operational use) or for a range
   (back-test, used to measure how early the rules warn).
   ===================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
USE FinGuardDB;
GO

CREATE OR ALTER PROCEDURE dbo.usp_RunEarlyWarnings
    @FromDate         DATE         = NULL,   -- default: the latest month-end
    @ToDate           DATE         = NULL,   -- default: the latest month-end
    @ScoreDropPoints  SMALLINT     = 150,
    @ScoreDropMonths  TINYINT      = 3,
    @PartialShare     DECIMAL(4,2) = 0.90,
    @PartialMonths    TINYINT      = 3
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @ToDate   = EOMONTH(ISNULL(@ToDate, (SELECT MAX(SnapshotDate) FROM dbo.LoanMonthEnd)));
    SET @FromDate = EOMONTH(ISNULL(@FromDate, @ToDate));

    /* ---------------------------------------------------------------
       1. Payment behaviour per loan and calendar month: paid vs. due.
       A month is "partial" when the borrower paid something, but less
       than @PartialShare of what fell due that month.
       --------------------------------------------------------------- */
    CREATE TABLE #Monthly (
        LoanId    INT           NOT NULL,
        MonthEnd  DATE          NOT NULL,
        Paid      DECIMAL(18,2) NOT NULL,
        Due       DECIMAL(18,2) NOT NULL,
        IsPartial BIT           NOT NULL,
        PRIMARY KEY (LoanId, MonthEnd));

    INSERT INTO #Monthly
    SELECT m.LoanId, m.SnapshotDate, ISNULL(p.Paid, 0), ISNULL(d.Due, 0),
           CASE WHEN ISNULL(p.Paid, 0) > 0 AND ISNULL(d.Due, 0) > 0
                     AND p.Paid < @PartialShare * d.Due THEN 1 ELSE 0 END
    FROM dbo.LoanMonthEnd AS m
    LEFT JOIN (SELECT LoanId, EOMONTH(PaymentDate) AS MonthEnd, SUM(Amount) AS Paid
               FROM dbo.Payments GROUP BY LoanId, EOMONTH(PaymentDate)) AS p
           ON p.LoanId = m.LoanId AND p.MonthEnd = m.SnapshotDate
    LEFT JOIN (SELECT LoanId, EOMONTH(DueDate) AS MonthEnd, SUM(AmountDue) AS Due
               FROM dbo.Installments GROUP BY LoanId, EOMONTH(DueDate)) AS d
           ON d.LoanId = m.LoanId AND d.MonthEnd = m.SnapshotDate
    WHERE m.SnapshotDate <= @ToDate;

    /* ---------------------------------------------------------------
       2. Rule conditions at every month-end (history is needed even for a
       one-month run, because "becomes true" looks one month back and the
       rules themselves look up to 3 months back).
       Bucket rank turns the bucket text into something LAG can compare.
       --------------------------------------------------------------- */
    CREATE TABLE #Cond (
        LoanId        INT           NOT NULL,
        SnapshotDate  DATE          NOT NULL,
        Eligible      BIT           NOT NULL,
        DPD           SMALLINT      NOT NULL,
        OverdueAmount DECIMAL(18,2) NOT NULL,
        FirstMiss     BIT           NOT NULL,
        RollForward   BIT           NOT NULL,
        PartialPayer  BIT           NOT NULL,
        ScoreDrop     BIT           NOT NULL,
        BucketPath    VARCHAR(30)   NULL,
        ScoreNow      SMALLINT      NULL,
        ScoreBefore   SMALLINT      NULL,
        PaidNow       DECIMAL(18,2) NULL,
        DueNow        DECIMAL(18,2) NULL,
        PRIMARY KEY (LoanId, SnapshotDate));

    WITH Ranked AS (
        SELECT m.LoanId, m.SnapshotDate, m.DPD, m.OverdueAmount, m.DpdBucket, m.Stage, m.IsClosed,
               CASE m.DpdBucket WHEN '0' THEN 0 WHEN '1-30' THEN 1 WHEN '31-60' THEN 2
                                WHEN '61-90' THEN 3 ELSE 4 END AS BucketRank
        FROM dbo.LoanMonthEnd AS m
        WHERE m.SnapshotDate <= @ToDate
    ), WithHistory AS (
        SELECT r.*,
               MAX(r.DPD) OVER (PARTITION BY r.LoanId ORDER BY r.SnapshotDate
                                ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS MaxEarlierDpd,
               LAG(r.BucketRank, 1) OVER (PARTITION BY r.LoanId ORDER BY r.SnapshotDate) AS Rank1,
               LAG(r.BucketRank, 2) OVER (PARTITION BY r.LoanId ORDER BY r.SnapshotDate) AS Rank2,
               LAG(r.DpdBucket, 1)  OVER (PARTITION BY r.LoanId ORDER BY r.SnapshotDate) AS Bucket1,
               LAG(r.DpdBucket, 2)  OVER (PARTITION BY r.LoanId ORDER BY r.SnapshotDate) AS Bucket2
        FROM Ranked AS r
    )
    INSERT INTO #Cond
    SELECT h.LoanId, h.SnapshotDate,
           CASE WHEN h.IsClosed = 0 AND h.Stage IN (1, 2) THEN 1 ELSE 0 END,
           h.DPD, h.OverdueAmount,
           -- FIRST_MISS: late now, never late at an earlier month-end
           CASE WHEN h.DPD > 0 AND ISNULL(h.MaxEarlierDpd, 0) = 0 THEN 1 ELSE 0 END,
           -- ROLL_FORWARD: two consecutive steps to a worse bucket
           CASE WHEN h.BucketRank > h.Rank1 AND h.Rank1 > h.Rank2 THEN 1 ELSE 0 END,
           -- PARTIAL_PAYER: the last @PartialMonths calendar months were all partial
           CASE WHEN (SELECT COUNT(*) FROM #Monthly AS x
                      WHERE x.LoanId = h.LoanId AND x.IsPartial = 1
                        AND x.MonthEnd BETWEEN EOMONTH(h.SnapshotDate, 1 - @PartialMonths) AND h.SnapshotDate)
                     = @PartialMonths THEN 1 ELSE 0 END,
           -- SCORE_DROP: bureau score down by @ScoreDropPoints or more over @ScoreDropMonths
           CASE WHEN s0.Score - s1.Score >= @ScoreDropPoints THEN 1 ELSE 0 END,
           CONCAT(h.Bucket2, ' -> ', h.Bucket1, ' -> ', h.DpdBucket),
           s1.Score, s0.Score, mo.Paid, mo.Due
    FROM WithHistory AS h
    JOIN dbo.Loans AS l ON l.LoanId = h.LoanId
    LEFT JOIN dbo.BureauScores AS s1 ON s1.CustomerId = l.CustomerId AND s1.SnapshotDate = h.SnapshotDate
    LEFT JOIN dbo.BureauScores AS s0 ON s0.CustomerId = l.CustomerId
                                    AND s0.SnapshotDate = EOMONTH(h.SnapshotDate, -@ScoreDropMonths)
    LEFT JOIN #Monthly AS mo ON mo.LoanId = h.LoanId AND mo.MonthEnd = h.SnapshotDate;

    /* ---------------------------------------------------------------
       3. Hits: condition true now, false (or no row) at the previous
       month-end, loan eligible now, month-end inside the requested range.
       CROSS APPLY (VALUES ...) turns the four rule columns into rows.
       --------------------------------------------------------------- */
    CREATE TABLE #Hits (
        LoanId       INT           NOT NULL,
        SnapshotDate DATE          NOT NULL,
        RuleCode     VARCHAR(20)   NOT NULL,
        Detail       NVARCHAR(200) NOT NULL,
        PRIMARY KEY (LoanId, SnapshotDate, RuleCode));

    INSERT INTO #Hits
    SELECT c.LoanId, c.SnapshotDate, r.RuleCode, r.Detail
    FROM #Cond AS c
    LEFT JOIN #Cond AS p ON p.LoanId = c.LoanId AND p.SnapshotDate = EOMONTH(c.SnapshotDate, -1)
    CROSS APPLY (VALUES
        ('FIRST_MISS',    c.FirstMiss,    ISNULL(p.FirstMiss, 0),
            CONCAT(N'First missed payment: ', c.DPD, N' days past due, ', FORMAT(c.OverdueAmount, 'N2', 'en-US'), N' TRY overdue')),
        ('ROLL_FORWARD',  c.RollForward,  ISNULL(p.RollForward, 0),
            CONCAT(N'Delinquency bucket worsened twice: ', c.BucketPath)),
        ('PARTIAL_PAYER', c.PartialPayer, ISNULL(p.PartialPayer, 0),
            CONCAT(N'Paid under ', CAST(@PartialShare * 100 AS INT), N'% of the installment ', @PartialMonths,
                   N' months in a row (this month ', FORMAT(c.PaidNow, 'N2', 'en-US'), N' of ', FORMAT(c.DueNow, 'N2', 'en-US'), N' TRY)')),
        ('SCORE_DROP',    c.ScoreDrop,    ISNULL(p.ScoreDrop, 0),
            CONCAT(N'Bureau score fell ', c.ScoreBefore - c.ScoreNow, N' points in ', @ScoreDropMonths,
                   N' months (', c.ScoreBefore, N' -> ', c.ScoreNow, N')'))
    ) AS r (RuleCode, IsTrue, WasTrue, Detail)
    WHERE c.SnapshotDate BETWEEN @FromDate AND @ToDate
      AND c.Eligible = 1
      AND r.IsTrue = 1
      AND r.WasTrue = 0;

    /* ---------------------------------------------------------------
       4. Synchronise. Worked items (Status <> 'Open') are never touched.
       --------------------------------------------------------------- */
    DECLARE @Removed INT, @Added INT;
    BEGIN TRANSACTION;

    DELETE w
    FROM dbo.EarlyWarnings AS w
    WHERE w.Status = 'Open'
      AND w.SnapshotDate BETWEEN @FromDate AND @ToDate
      AND NOT EXISTS (SELECT 1 FROM #Hits AS h
                      WHERE h.LoanId = w.LoanId AND h.SnapshotDate = w.SnapshotDate AND h.RuleCode = w.RuleCode);
    SET @Removed = @@ROWCOUNT;

    INSERT INTO dbo.EarlyWarnings (LoanId, SnapshotDate, RuleCode, Detail)
    SELECT h.LoanId, h.SnapshotDate, h.RuleCode, h.Detail
    FROM #Hits AS h
    WHERE NOT EXISTS (SELECT 1 FROM dbo.EarlyWarnings AS w
                      WHERE w.LoanId = h.LoanId AND w.SnapshotDate = h.SnapshotDate AND w.RuleCode = h.RuleCode);
    SET @Added = @@ROWCOUNT;

    COMMIT;

    SELECT @FromDate AS FromDate, @ToDate AS ToDate, @Added AS Added, @Removed AS Removed,
           (SELECT COUNT(*) FROM #Hits) AS HitsInRange,
           (SELECT COUNT(*) FROM #Hits WHERE RuleCode = 'FIRST_MISS')    AS FirstMiss,
           (SELECT COUNT(*) FROM #Hits WHERE RuleCode = 'ROLL_FORWARD')  AS RollForward,
           (SELECT COUNT(*) FROM #Hits WHERE RuleCode = 'PARTIAL_PAYER') AS PartialPayer,
           (SELECT COUNT(*) FROM #Hits WHERE RuleCode = 'SCORE_DROP')    AS ScoreDrop;
END;
GO

/* ---------------------------------------------------------------------
   How good is each rule? For alerts old enough to have a 6-month outcome
   window, the share whose loan reached Stage 3 within 6 months (precision),
   and the number of such true alarms.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_EarlyWarningPrecision AS
WITH LastMonth AS (SELECT MAX(SnapshotDate) AS LastMonthEnd FROM dbo.LoanMonthEnd),
FirstNpl AS (
    SELECT LoanId, MIN(SnapshotDate) AS FirstNplDate
    FROM dbo.LoanMonthEnd WHERE Stage = 3 GROUP BY LoanId
)
SELECT w.RuleCode,
       COUNT(*)                                                                              AS Alerts,
       SUM(CASE WHEN f.FirstNplDate <= EOMONTH(w.SnapshotDate, 6) THEN 1 ELSE 0 END)          AS NplWithin6m,
       CAST(100.0 * SUM(CASE WHEN f.FirstNplDate <= EOMONTH(w.SnapshotDate, 6) THEN 1 ELSE 0 END)
                  / COUNT(*) AS DECIMAL(5,1))                                                AS PrecisionPct
FROM dbo.EarlyWarnings AS w
CROSS JOIN LastMonth AS lm
LEFT JOIN FirstNpl AS f ON f.LoanId = w.LoanId
WHERE w.SnapshotDate <= EOMONTH(lm.LastMonthEnd, -6)      -- full 6-month outcome window only
GROUP BY w.RuleCode;
GO

PRINT 'Early-warning procedure and view created.';
