namespace FinGuardWeb.Models;

public record SegmentCompare(string Dimension, string Segment, decimal? NplBefore, decimal? NplNow, decimal OutstandingNow);

public record VintageCell(string Channel, bool AfterPolicy, int Loans, int EverNpl)
{
    public decimal RatePct => Loans == 0 ? 0 : 100m * EverNpl / Loans;
}

public class DashboardViewModel
{
    public DateTime LastMonthEnd { get; set; }
    public PortfolioMonthlyRow Now { get; set; } = new();
    public PortfolioMonthlyRow? YearAgo { get; set; }
    public List<PortfolioMonthlyRow> Trend { get; set; } = new();
    public List<NplBySegmentRow> Sectors { get; set; } = new();
    public List<SegmentCompare> ProductAndType { get; set; } = new();
    public List<VintageCell> Vintage { get; set; } = new();
    public int VintageMob { get; set; }
    public List<ExpectedLossSummaryRow> ElByGrade { get; set; } = new();
    public decimal TotalEad { get; set; }
    public decimal TotalEl { get; set; }
    public List<EarlyWarningPrecisionRow> Precision { get; set; } = new();
    public Dictionary<string, int> NewWarningsByRule { get; set; } = new();
    public int OpenWarnings { get; set; }
    public int QuietRiskCount { get; set; }
    public decimal QuietRiskEl { get; set; }
    public static readonly string[] Buckets = { "0", "1-30", "31-60", "61-90", "90+" };
    public static readonly string[] ToBuckets = { "0", "1-30", "31-60", "61-90", "90+", "Closed" };
    /// <summary>Roll-rate matrix, last 12 months pooled: [from][to] = share in %.</summary>
    public Dictionary<string, Dictionary<string, decimal>> RollMatrix { get; set; } = new();
    public Dictionary<string, int> RollFromCounts { get; set; } = new();
}

public class WatchlistFilter
{
    public string Tab { get; set; } = "warnings";        // warnings | quiet
    /// <summary>"yyyy-MM-dd" month end, "all", or empty for the latest month.</summary>
    public string? Month { get; set; }
    public bool AllMonths => Month == "all";
    public DateTime? MonthDate => DateTime.TryParse(Month, System.Globalization.CultureInfo.InvariantCulture,
        System.Globalization.DateTimeStyles.None, out var d) ? d : null;
    public string? Rule { get; set; }
    public string? Status { get; set; }
    public string? Grade { get; set; }
    public int Page { get; set; } = 1;
}

public class WatchlistViewModel
{
    public WatchlistFilter Filter { get; set; } = new();
    public List<DateTime> Months { get; set; } = new();
    public List<WatchlistRow> Warnings { get; set; } = new();
    public List<QuietRiskRow> Quiet { get; set; } = new();
    public int Total { get; set; }
    public decimal TotalEl { get; set; }
    /// <summary>Distinct loans behind the rows: a loan can have several warnings.</summary>
    public int Loans { get; set; }
    public int WarningCount { get; set; }
    public int QuietCount { get; set; }
    public const int PageSize = 50;
    public int Pages => Math.Max(1, (int)Math.Ceiling(Total / (double)PageSize));
}

public record HistoryRow(DateTime Date, short Dpd, string Bucket, byte Stage, decimal Overdue, decimal Outstanding, short? Score);

public class LoanDetailViewModel
{
    public Loan Loan { get; set; } = new();
    public Customer Customer { get; set; } = new();
    public LoanProduct Product { get; set; } = new();
    public LoanMonthEnd? Current { get; set; }
    public RiskScore? Score { get; set; }
    public List<HistoryRow> History { get; set; } = new();
    public List<Installment> Installments { get; set; } = new();
    public List<Payment> Payments { get; set; } = new();
    public List<EarlyWarning> Warnings { get; set; } = new();
    public List<EarlyWarningAction> Actions { get; set; } = new();
    public List<Loan> OtherLoans { get; set; } = new();
    public string? Officer { get; set; }
    public decimal Dsr => Loan.ApplicationIncome == 0 ? 0 : Loan.InstallmentAmount / Loan.ApplicationIncome;
    public decimal? Ltv => Loan.CollateralValue is > 0 ? Loan.Principal / Loan.CollateralValue : null;
    public decimal PaidToDate => Payments.Sum(p => p.Amount);
}

public class WarningActionInput
{
    public int LoanId { get; set; }
    public int WarningId { get; set; }
    public string ExpectedStatus { get; set; } = "";
    public string NewStatus { get; set; } = "";
    public string? Outcome { get; set; }
    public string? Note { get; set; }
    public string? Officer { get; set; }
    /// <summary>"one" = this warning; "loan" = every warning of this loan in ExpectedStatus.</summary>
    public string Scope { get; set; } = "one";
    /// <summary>How many warnings of this loan were in ExpectedStatus when the page was drawn (used when Scope = "loan").</summary>
    public int LoanCount { get; set; } = 1;
    public int ExpectedCount => Scope == "loan" ? LoanCount : 1;
}
