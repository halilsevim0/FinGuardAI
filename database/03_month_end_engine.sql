/* =====================================================================
   FinGuard AI — 03_month_end_engine.sql
   dbo.usp_BuildLoanMonthEnd: builds dbo.LoanMonthEnd, one row per loan per
   month-end, following FRD section 5.1 exactly:

     Paid by D        = payments with PaymentDate <= D
     Overdue at D     = max(0, installments due by D - paid by D)
     Oldest unpaid    = first installment whose cumulative due > paid + 10 TRY
     DPD at D         = D - due date of that installment (0 if it is not due yet)
     Outstanding      = principal - principal repaid, where every payment is
                        allocated FIFO (oldest installment first, interest
                        before principal inside an installment)
     Rows             = from the disbursement month-end to the closing month-end

   The table is derived data with no human input in it, so the procedure
   simply rebuilds it. (EarlyWarnings is different: analysts work on it, so
   that procedure must never overwrite their work.)
   ===================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
USE FinGuardDB;
GO

CREATE OR ALTER PROCEDURE dbo.usp_BuildLoanMonthEnd
    @ToDate       DATE          = '2026-11-30',
    @Materiality  DECIMAL(18,2) = 10.00
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @ToDate = EOMONTH(@ToDate);

    /* ---------------------------------------------------------------
       1. Calendar: every month-end from the first disbursement to @ToDate.
       A numbers trick (ROW_NUMBER over any big system view) instead of a
       loop: one set-based statement.
       --------------------------------------------------------------- */
    DECLARE @First DATE = (SELECT EOMONTH(MIN(DisbursementDate)) FROM dbo.Loans);

    CREATE TABLE #MonthEnds (MonthEnd DATE PRIMARY KEY);
    INSERT INTO #MonthEnds (MonthEnd)
    SELECT EOMONTH(@First, n.k)
    FROM (SELECT TOP (DATEDIFF(MONTH, @First, @ToDate) + 1)
                 ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS k
          FROM sys.all_objects) AS n;

    /* ---------------------------------------------------------------
       2. Schedule with running totals.
       CumDue     = what must have been paid once installment i is settled
       CumDuePrev = what must be paid before money can reach installment i
       These two numbers turn FIFO allocation into simple comparisons.
       --------------------------------------------------------------- */
    CREATE TABLE #Inst (
        LoanId        INT           NOT NULL,
        InstallmentNo TINYINT       NOT NULL,
        DueDate       DATE          NOT NULL,
        PrincipalDue  DECIMAL(18,2) NOT NULL,
        InterestDue   DECIMAL(18,2) NOT NULL,
        CumDue        DECIMAL(18,2) NOT NULL,
        CumDuePrev    DECIMAL(18,2) NOT NULL,
        PRIMARY KEY (LoanId, InstallmentNo));

    INSERT INTO #Inst
    SELECT LoanId, InstallmentNo, DueDate, PrincipalDue, InterestDue,
           SUM(AmountDue) OVER (PARTITION BY LoanId ORDER BY InstallmentNo ROWS UNBOUNDED PRECEDING),
           SUM(AmountDue) OVER (PARTITION BY LoanId ORDER BY InstallmentNo ROWS UNBOUNDED PRECEDING) - AmountDue
    FROM dbo.Installments;

    CREATE INDEX IX_Inst_CumDue ON #Inst (LoanId, CumDue) INCLUDE (DueDate);   -- serves the "oldest unpaid" seek

    /* ---------------------------------------------------------------
       3. Loan x month-end grid with cumulative paid and cumulative due.
       Payments and installments are first summed per calendar month, then
       a running SUM() OVER (...) turns "paid in month" into "paid by D".
       One pass, no correlated subquery per row.
       --------------------------------------------------------------- */
    CREATE TABLE #Grid (
        LoanId     INT           NOT NULL,
        MonthEnd   DATE          NOT NULL,
        Principal  DECIMAL(18,2) NOT NULL,
        TotalDue   DECIMAL(18,2) NOT NULL,
        Paid       DECIMAL(18,2) NOT NULL,
        DueSoFar   DECIMAL(18,2) NOT NULL,
        PRIMARY KEY (LoanId, MonthEnd));

    WITH PayMonth AS (
        SELECT LoanId, EOMONTH(PaymentDate) AS MonthEnd, SUM(Amount) AS Amount
        FROM dbo.Payments
        WHERE PaymentDate <= @ToDate
        GROUP BY LoanId, EOMONTH(PaymentDate)
    ), DueMonth AS (
        SELECT LoanId, EOMONTH(DueDate) AS MonthEnd, SUM(AmountDue) AS Amount
        FROM dbo.Installments
        WHERE DueDate <= @ToDate
        GROUP BY LoanId, EOMONTH(DueDate)
    ), Total AS (
        SELECT LoanId, SUM(AmountDue) AS TotalDue
        FROM dbo.Installments
        GROUP BY LoanId
    )
    INSERT INTO #Grid (LoanId, MonthEnd, Principal, TotalDue, Paid, DueSoFar)
    SELECT l.LoanId, m.MonthEnd, l.Principal, t.TotalDue,
           SUM(ISNULL(p.Amount, 0)) OVER (PARTITION BY l.LoanId ORDER BY m.MonthEnd ROWS UNBOUNDED PRECEDING),
           SUM(ISNULL(d.Amount, 0)) OVER (PARTITION BY l.LoanId ORDER BY m.MonthEnd ROWS UNBOUNDED PRECEDING)
    FROM dbo.Loans AS l
    JOIN #MonthEnds AS m ON m.MonthEnd >= EOMONTH(l.DisbursementDate)
    JOIN Total      AS t ON t.LoanId = l.LoanId
    LEFT JOIN PayMonth AS p ON p.LoanId = l.LoanId AND p.MonthEnd = m.MonthEnd
    LEFT JOIN DueMonth AS d ON d.LoanId = l.LoanId AND d.MonthEnd = m.MonthEnd;

    /* A closed loan keeps its closing row and disappears afterwards. */
    WITH ClosedAt AS (
        SELECT LoanId, MIN(MonthEnd) AS ClosedMonthEnd
        FROM #Grid
        WHERE Paid >= TotalDue
        GROUP BY LoanId
    )
    DELETE g
    FROM #Grid AS g
    JOIN ClosedAt AS c ON c.LoanId = g.LoanId AND g.MonthEnd > c.ClosedMonthEnd;

    /* ---------------------------------------------------------------
       4. Principal repaid, FIFO.
       Money that reaches installment i = Paid - CumDuePrev(i). Interest is
       settled first, so the principal part covered is
           clamp(Paid - CumDuePrev - InterestDue, 0, PrincipalDue).
       Only installments that money has reached (CumDuePrev < Paid) join.
       --------------------------------------------------------------- */
    CREATE TABLE #PrincipalRepaid (
        LoanId    INT           NOT NULL,
        MonthEnd  DATE          NOT NULL,
        Repaid    DECIMAL(18,2) NOT NULL,
        PRIMARY KEY (LoanId, MonthEnd));

    INSERT INTO #PrincipalRepaid
    SELECT g.LoanId, g.MonthEnd,
           SUM(CASE WHEN g.Paid - i.CumDuePrev - i.InterestDue >= i.PrincipalDue THEN i.PrincipalDue
                    WHEN g.Paid - i.CumDuePrev - i.InterestDue > 0               THEN g.Paid - i.CumDuePrev - i.InterestDue
                    ELSE 0 END)
    FROM #Grid AS g
    JOIN #Inst AS i ON i.LoanId = g.LoanId AND i.CumDuePrev < g.Paid
    GROUP BY g.LoanId, g.MonthEnd;

    /* ---------------------------------------------------------------
       5. Write. Oldest unpaid installment = TOP (1) by CumDue above
       Paid + materiality: an index seek per row thanks to IX_Inst_CumDue.
       Bucket and stage are computed here and re-checked by the table's
       CHECK constraints.
       --------------------------------------------------------------- */
    BEGIN TRANSACTION;

    DELETE FROM dbo.LoanMonthEnd WHERE SnapshotDate <= @ToDate;

    INSERT INTO dbo.LoanMonthEnd
        (SnapshotDate, LoanId, DPD, OverdueAmount, OutstandingPrincipal, DpdBucket, Stage, IsClosed)
    SELECT g.MonthEnd, g.LoanId, x.DPD,
           CASE WHEN g.DueSoFar > g.Paid THEN g.DueSoFar - g.Paid ELSE 0 END,
           g.Principal - ISNULL(pr.Repaid, 0),
           CASE WHEN x.DPD = 0 THEN '0' WHEN x.DPD <= 30 THEN '1-30' WHEN x.DPD <= 60 THEN '31-60'
                WHEN x.DPD <= 90 THEN '61-90' ELSE '90+' END,
           CASE WHEN x.DPD > 90 THEN 3 WHEN x.DPD > 30 THEN 2 ELSE 1 END,
           CASE WHEN g.Paid >= g.TotalDue THEN 1 ELSE 0 END
    FROM #Grid AS g
    LEFT JOIN #PrincipalRepaid AS pr ON pr.LoanId = g.LoanId AND pr.MonthEnd = g.MonthEnd
    OUTER APPLY (SELECT TOP (1) i.DueDate
                 FROM #Inst AS i
                 WHERE i.LoanId = g.LoanId AND i.CumDue > g.Paid + @Materiality
                 ORDER BY i.CumDue) AS oldest
    CROSS APPLY (SELECT CASE WHEN oldest.DueDate <= g.MonthEnd
                             THEN DATEDIFF(DAY, oldest.DueDate, g.MonthEnd) ELSE 0 END AS DPD) AS x;

    COMMIT;

    /* Summary for the operator */
    SELECT COUNT(*)                                           AS RowsWritten,
           COUNT(DISTINCT LoanId)                             AS Loans,
           MIN(SnapshotDate)                                  AS FirstMonthEnd,
           MAX(SnapshotDate)                                  AS LastMonthEnd
    FROM dbo.LoanMonthEnd;
END;
GO
