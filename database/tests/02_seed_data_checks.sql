/* Seed data integrity checks (run after 02_seed_data.sql).
   Each check counts violations; every row of the result must show 0.
   sqlcmd -S .\SQLEXPRESS -E -C -f 65001 -i database\tests\02_seed_data_checks.sql */
USE FinGuardDB;
SET NOCOUNT ON;

WITH Checks AS (
    -- 1. The annuity schedule repays exactly the principal (to the kurus).
    SELECT 'schedule principal = loan principal' AS CheckName, COUNT(*) AS Violations
    FROM dbo.Loans l
    JOIN (SELECT LoanId, SUM(PrincipalDue) AS SumPrincipal, COUNT(*) AS N FROM dbo.Installments GROUP BY LoanId) s
      ON s.LoanId = l.LoanId
    WHERE s.SumPrincipal <> l.Principal OR s.N <> l.TermMonths

    -- 2. The score the officer saw is the score in the bureau history (previous month-end).
    UNION ALL
    SELECT 'application score = bureau history', COUNT(*)
    FROM dbo.Loans l
    JOIN dbo.BureauScores b
      ON b.CustomerId = l.CustomerId AND b.SnapshotDate = EOMONTH(l.DisbursementDate, -1)
    WHERE b.Score <> l.ApplicationBureauScore

    -- 3. Product matches customer type (retail products to retail customers only).
    UNION ALL
    SELECT 'product type = customer type', COUNT(*)
    FROM dbo.Loans l
    JOIN dbo.Customers c     ON c.CustomerId = l.CustomerId
    JOIN dbo.LoanProducts p  ON p.ProductCode = l.ProductCode
    WHERE p.CustomerType <> c.CustomerType

    -- 4. Secured products have collateral, unsecured do not (cross-table, so not a CHECK).
    UNION ALL
    SELECT 'collateral iff secured product', COUNT(*)
    FROM dbo.Loans l
    JOIN dbo.LoanProducts p ON p.ProductCode = l.ProductCode
    WHERE (p.IsSecured = 1 AND l.CollateralValue IS NULL) OR (p.IsSecured = 0 AND l.CollateralValue IS NOT NULL)

    -- 5. Term within the product's limits.
    UNION ALL
    SELECT 'term within product limits', COUNT(*)
    FROM dbo.Loans l
    JOIN dbo.LoanProducts p ON p.ProductCode = l.ProductCode
    WHERE l.TermMonths NOT BETWEEN p.MinTermMonths AND p.MaxTermMonths

    -- 6. Nobody pays more than the whole schedule.
    UNION ALL
    SELECT 'no loan overpaid', COUNT(*)
    FROM (SELECT LoanId, SUM(Amount) AS Paid FROM dbo.Payments GROUP BY LoanId) p
    JOIN (SELECT LoanId, SUM(AmountDue) AS Due FROM dbo.Installments GROUP BY LoanId) i ON i.LoanId = p.LoanId
    WHERE p.Paid > i.Due

    -- 7. No payment before disbursement or after the data cut-off.
    UNION ALL
    SELECT 'payment dates in range', COUNT(*)
    FROM dbo.Payments p JOIN dbo.Loans l ON l.LoanId = p.LoanId
    WHERE p.PaymentDate < l.DisbursementDate OR p.PaymentDate > '2026-11-30'

    -- 8. Answer key covers every loan.
    UNION ALL
    SELECT 'answer key has every loan', COUNT(*)
    FROM dbo.Loans l LEFT JOIN qa.LoanTruth t ON t.LoanId = l.LoanId
    WHERE t.LoanId IS NULL

    -- 9. Expected month-end rows obey the same rules the output table enforces.
    UNION ALL
    SELECT 'expected month-ends consistent', COUNT(*)
    FROM qa.ExpectedMonthEnd
    WHERE SnapshotDate <> EOMONTH(SnapshotDate)
       OR (IsClosed = 1 AND (DPD <> 0 OR OverdueAmount <> 0 OR OutstandingPrincipal <> 0))
       OR DPD < 0 OR OverdueAmount < 0 OR OutstandingPrincipal < 0
)
SELECT CASE WHEN Violations = 0 THEN 'PASS' ELSE 'FAIL' END AS Result, CheckName, Violations FROM Checks;

-- Volumes and the portfolio at the last month-end, for the record
SELECT (SELECT COUNT(*) FROM dbo.Customers) AS Customers, (SELECT COUNT(*) FROM dbo.Loans) AS Loans,
       (SELECT COUNT(*) FROM dbo.Installments) AS Installments,
       (SELECT COUNT(*) FROM dbo.Installments WHERE DueDate <= '2026-11-30') AS InstallmentsDueByCutoff,
       (SELECT COUNT(*) FROM dbo.Payments) AS Payments, (SELECT COUNT(*) FROM dbo.BureauScores) AS BureauScores,
       (SELECT COUNT(*) FROM qa.ExpectedMonthEnd) AS ExpectedMonthEndRows;

SELECT COUNT(*) AS OpenLoans,
       SUM(CASE WHEN DPD > 90 THEN 1 ELSE 0 END) AS NplLoans,
       CAST(SUM(OutstandingPrincipal) / 1e6 AS DECIMAL(10,1)) AS OutstandingMillionTRY,
       CAST(100.0 * SUM(CASE WHEN DPD > 90 THEN OutstandingPrincipal ELSE 0 END) / SUM(OutstandingPrincipal) AS DECIMAL(5,2)) AS NplRatioPct
FROM qa.ExpectedMonthEnd
WHERE SnapshotDate = '2026-11-30' AND IsClosed = 0;
