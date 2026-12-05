namespace FinGuardWeb.Models;

/* Entities mapped to the tables created by the SQL scripts (database-first).
   The database owns the schema and the business rules (CHECK constraints);
   EF Core never creates or migrates anything. */

public class Customer
{
    public int CustomerId { get; set; }
    public string CustomerCode { get; set; } = "";
    public string CustomerType { get; set; } = "";
    public string City { get; set; } = "";
    public short? BirthYear { get; set; }
    public short? FoundedYear { get; set; }
    public string? Sector { get; set; }
    public decimal MonthlyIncome { get; set; }
    public DateTime OnboardDate { get; set; }
}

public class LoanProduct
{
    public string ProductCode { get; set; } = "";
    public string ProductName { get; set; } = "";
    public string CustomerType { get; set; } = "";
    public bool IsSecured { get; set; }
    public decimal LGD { get; set; }
}

public class Loan
{
    public int LoanId { get; set; }
    public string LoanRef { get; set; } = "";
    public int CustomerId { get; set; }
    public string ProductCode { get; set; } = "";
    public string Channel { get; set; } = "";
    public DateTime DisbursementDate { get; set; }
    public decimal Principal { get; set; }
    public decimal AnnualInterestRate { get; set; }
    public byte TermMonths { get; set; }
    public decimal InstallmentAmount { get; set; }
    public decimal? CollateralValue { get; set; }
    public short ApplicationBureauScore { get; set; }
    public decimal ApplicationIncome { get; set; }
}

public class Installment
{
    public int LoanId { get; set; }
    public byte InstallmentNo { get; set; }
    public DateTime DueDate { get; set; }
    public decimal PrincipalDue { get; set; }
    public decimal InterestDue { get; set; }
    public decimal AmountDue { get; set; }          // computed column in SQL
}

public class Payment
{
    public int PaymentId { get; set; }
    public int LoanId { get; set; }
    public DateTime PaymentDate { get; set; }
    public decimal Amount { get; set; }
}

public class BureauScore
{
    public int CustomerId { get; set; }
    public DateTime SnapshotDate { get; set; }
    public short Score { get; set; }
}

public class LoanMonthEnd
{
    public DateTime SnapshotDate { get; set; }
    public int LoanId { get; set; }
    public short DPD { get; set; }
    public decimal OverdueAmount { get; set; }
    public decimal OutstandingPrincipal { get; set; }
    public string DpdBucket { get; set; } = "";
    public byte Stage { get; set; }
    public bool IsClosed { get; set; }
}

public class EarlyWarning
{
    public int WarningId { get; set; }
    public int LoanId { get; set; }
    public DateTime SnapshotDate { get; set; }
    public string RuleCode { get; set; } = "";
    public string Detail { get; set; } = "";
    public string Status { get; set; } = WarningStatuses.Open;
    public string? Outcome { get; set; }
    public string? ActionNote { get; set; }
    public string? ActionBy { get; set; }
    public DateTime? ActionAt { get; set; }
}

public class EarlyWarningAction
{
    public int ActionId { get; set; }
    public int WarningId { get; set; }
    public string FromStatus { get; set; } = "";
    public string ToStatus { get; set; } = "";
    public string? Outcome { get; set; }
    public string Note { get; set; } = "";
    public string ActionBy { get; set; } = "";
    public DateTime ActionAt { get; set; }
}

public class RiskScore
{
    public DateTime ScoreDate { get; set; }
    public int LoanId { get; set; }
    public string ModelVersion { get; set; } = "";
    public decimal PD { get; set; }
    public string RiskGrade { get; set; } = "";
    public decimal EAD { get; set; }
    public decimal LGD { get; set; }
    public decimal ExpectedLoss { get; set; }
    public string? TopFactors { get; set; }
}

public static class WarningStatuses
{
    public const string Open = "Open";
    public const string Contacted = "Contacted";
    public const string Closed = "Closed";
    public static readonly string[] All = { Open, Contacted, Closed };
}

/// <summary>The outcomes allowed by CK_EarlyWarnings_Outcome (FRD section 6).</summary>
public static class WarningOutcomes
{
    public static readonly string[] All = { "PromiseToPay", "Restructure", "Cured", "Legal", "NoContact" };
}
