/* Schema constraint tests: valid rows must be accepted, invalid rows rejected.
   Runs inside a transaction and rolls back, so the database is left unchanged.
   sqlcmd -S .SQLEXPRESS -E -C -f 65001 -i database	ests01_schema_constraint_tests.sql */
USE FinGuardDB;
SET NOCOUNT ON;
SET XACT_ABORT OFF;
DECLARE @t TABLE (Test VARCHAR(60), Expect VARCHAR(6), Got VARCHAR(6));
BEGIN TRAN;

-- valid baseline rows
INSERT dbo.Customers (CustomerCode,CustomerType,City,BirthYear,MonthlyIncome,OnboardDate) VALUES ('C0000001','Retail',N'Ankara',1990,30000,'2024-01-10');
INSERT dbo.Customers (CustomerCode,CustomerType,City,FoundedYear,Sector,MonthlyIncome,OnboardDate) VALUES ('C0000002','SME',N'İzmir',2015,'Tourism',400000,'2024-02-01');
DECLARE @c INT = (SELECT CustomerId FROM dbo.Customers WHERE CustomerCode='C0000001');
INSERT dbo.Loans (LoanRef,CustomerId,ProductCode,Channel,DisbursementDate,Principal,AnnualInterestRate,TermMonths,InstallmentAmount,ApplicationBureauScore,ApplicationIncome)
 VALUES ('L000000001',@c,'CONSUMER','Digital','2025-01-15',100000,0.42,12,10400,1350,30000);
DECLARE @l INT = SCOPE_IDENTITY();
INSERT @t VALUES ('valid baseline rows','ok','ok');

DECLARE @tests TABLE (Name VARCHAR(60), Expect VARCHAR(6), Sql NVARCHAR(MAX));
INSERT @tests VALUES
 ('retail with sector',               'reject', N'INSERT dbo.Customers (CustomerCode,CustomerType,City,BirthYear,Sector,MonthlyIncome,OnboardDate) VALUES (''C0000003'',''Retail'',N''X'',1990,''Tourism'',1,''2024-01-01'')'),
 ('SME without founded year',         'reject', N'INSERT dbo.Customers (CustomerCode,CustomerType,City,Sector,MonthlyIncome,OnboardDate) VALUES (''C0000004'',''SME'',N''X'',''Tourism'',1,''2024-01-01'')'),
 ('unknown sector',                   'reject', N'INSERT dbo.Customers (CustomerCode,CustomerType,City,FoundedYear,Sector,MonthlyIncome,OnboardDate) VALUES (''C0000005'',''SME'',N''X'',2010,''Casino'',1,''2024-01-01'')'),
 ('bureau score 2000',                'reject', N'INSERT dbo.BureauScores VALUES (@c,''2025-01-31'',2000)'),
 ('bureau score not month-end',       'reject', N'INSERT dbo.BureauScores VALUES (@c,''2025-01-15'',1200)'),
 ('bureau score valid',               'accept', N'INSERT dbo.BureauScores VALUES (@c,''2025-01-31'',1200)'),
 ('loan unknown product',             'reject', N'INSERT dbo.Loans (LoanRef,CustomerId,ProductCode,Channel,DisbursementDate,Principal,AnnualInterestRate,TermMonths,InstallmentAmount,ApplicationBureauScore,ApplicationIncome) VALUES (''L000000002'',@c,''CRYPTO'',''Branch'',''2025-01-01'',1,0.1,12,1,1000,1)'),
 ('loan bad channel',                 'reject', N'INSERT dbo.Loans (LoanRef,CustomerId,ProductCode,Channel,DisbursementDate,Principal,AnnualInterestRate,TermMonths,InstallmentAmount,ApplicationBureauScore,ApplicationIncome) VALUES (''L000000003'',@c,''CONSUMER'',''Phone'',''2025-01-01'',1,0.1,12,1,1000,1)'),
 ('duplicate installment',            'reject', N'INSERT dbo.Installments (LoanId,InstallmentNo,DueDate,PrincipalDue,InterestDue) VALUES (@l,1,''2025-02-15'',1,1); INSERT dbo.Installments (LoanId,InstallmentNo,DueDate,PrincipalDue,InterestDue) VALUES (@l,1,''2025-02-15'',1,1)'),
 ('zero payment',                     'reject', N'INSERT dbo.Payments (LoanId,PaymentDate,Amount) VALUES (@l,''2025-02-15'',0)'),
 ('month-end DPD 120 in stage 1',     'reject', N'INSERT dbo.LoanMonthEnd VALUES (''2025-06-30'',@l,120,5000,80000,''90+'',1,0)'),
 ('month-end wrong bucket',           'reject', N'INSERT dbo.LoanMonthEnd VALUES (''2025-06-30'',@l,45,5000,80000,''1-30'',2,0)'),
 ('month-end closed but overdue',     'reject', N'INSERT dbo.LoanMonthEnd VALUES (''2025-06-30'',@l,0,10,0,''0'',1,1)'),
 ('month-end valid stage 2',          'accept', N'INSERT dbo.LoanMonthEnd VALUES (''2025-07-31'',@l,45,5000,80000,''31-60'',2,0)'),
 ('warning closed without audit',     'reject', N'INSERT dbo.EarlyWarnings (LoanId,SnapshotDate,RuleCode,Detail,Status,Outcome) VALUES (@l,''2025-06-30'',''FIRST_MISS'',N''x'',''Closed'',''Cured'')'),
 ('warning closed without outcome',   'reject', N'INSERT dbo.EarlyWarnings (LoanId,SnapshotDate,RuleCode,Detail,Status,ActionNote,ActionBy,ActionAt) VALUES (@l,''2025-06-30'',''FIRST_MISS'',N''x'',''Closed'',N''called'',N''Ayse'',SYSDATETIME())'),
 ('warning valid open',               'accept', N'INSERT dbo.EarlyWarnings (LoanId,SnapshotDate,RuleCode,Detail) VALUES (@l,''2025-06-30'',''FIRST_MISS'',N''first missed installment'')'),
 ('warning duplicate hit',            'reject', N'INSERT dbo.EarlyWarnings (LoanId,SnapshotDate,RuleCode,Detail) VALUES (@l,''2025-06-30'',''FIRST_MISS'',N''again'')'),
 ('score grade inconsistent with PD', 'reject', N'INSERT dbo.RiskScores VALUES (''2025-06-30'',@l,''v1'',0.2000,''A'',80000,0.75,12000,NULL)'),
 ('score EL != PD*LGD*EAD',           'reject', N'INSERT dbo.RiskScores VALUES (''2025-06-30'',@l,''v1'',0.2000,''E'',80000,0.75,9999,NULL)'),
 ('score valid',                      'accept', N'INSERT dbo.RiskScores VALUES (''2025-06-30'',@l,''v1'',0.2000,''E'',80000,0.75,12000,N''score drop, DPD'')');

DECLARE @n VARCHAR(60), @e VARCHAR(6), @s NVARCHAR(MAX);
DECLARE cur CURSOR LOCAL FAST_FORWARD FOR SELECT Name, Expect, Sql FROM @tests;
OPEN cur; FETCH NEXT FROM cur INTO @n, @e, @s;
WHILE @@FETCH_STATUS = 0
BEGIN
    SAVE TRAN sp;
    BEGIN TRY
        EXEC sp_executesql @s, N'@c INT, @l INT', @c, @l;
        INSERT @t VALUES (@n, @e, 'accept');
    END TRY
    BEGIN CATCH
        ROLLBACK TRAN sp;
        INSERT @t VALUES (@n, @e, 'reject');
    END CATCH
    FETCH NEXT FROM cur INTO @n, @e, @s;
END
CLOSE cur;

ROLLBACK;   -- leave the database empty

SELECT CASE WHEN Expect = Got THEN 'PASS' ELSE 'FAIL' END AS Result, Test, Expect, Got FROM @t;
SELECT SUM(CASE WHEN Expect = Got THEN 1 ELSE 0 END) AS Passed, COUNT(*) AS Total FROM @t;
SELECT (SELECT COUNT(*) FROM dbo.Customers) AS CustomersLeft, (SELECT COUNT(*) FROM dbo.Loans) AS LoansLeft;
