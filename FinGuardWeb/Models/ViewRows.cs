namespace FinGuardWeb.Models;

/* Keyless rows read from the SQL views. The views hold the business logic
   (NPL ratio, vintage curves, roll rates); the app only reads and formats. */

public class PortfolioMonthlyRow
{
    public DateTime SnapshotDate { get; set; }
    public int OpenLoans { get; set; }
    public decimal Outstanding { get; set; }
    public decimal Stage1Outstanding { get; set; }
    public decimal Stage2Outstanding { get; set; }
    public decimal Stage3Outstanding { get; set; }
    public int NplLoans { get; set; }
    public decimal? NplRatioPct { get; set; }
    public decimal? Stage2RatioPct { get; set; }
}

public class NplBySegmentRow
{
    public DateTime SnapshotDate { get; set; }
    public string Dimension { get; set; } = "";
    public string Segment { get; set; } = "";
    public int OpenLoans { get; set; }
    public decimal Outstanding { get; set; }
    public decimal NplOutstanding { get; set; }
    public decimal? NplRatioPct { get; set; }
}

public class VintageCurveRow
{
    public string Vintage { get; set; } = "";
    public string ProductCode { get; set; } = "";
    public string Channel { get; set; } = "";
    public string CustomerType { get; set; } = "";
    public long MonthsOnBook { get; set; }
    public int Loans { get; set; }
    public decimal DisbursedPrincipal { get; set; }
    public int EverNplLoans { get; set; }
    public decimal EverNplPrincipal { get; set; }
}

public class RollRateRow
{
    public DateTime FromDate { get; set; }
    public string FromBucket { get; set; } = "";
    public string ToBucket { get; set; } = "";
    public int Loans { get; set; }
    public decimal FromOutstanding { get; set; }
    public decimal? SharePct { get; set; }
}

public class EarlyWarningPrecisionRow
{
    public string RuleCode { get; set; } = "";
    public int Alerts { get; set; }
    public int NplWithin6m { get; set; }
    public decimal? PrecisionPct { get; set; }
}

public class ExpectedLossSummaryRow
{
    public DateTime ScoreDate { get; set; }
    public string ModelVersion { get; set; } = "";
    public string Dimension { get; set; } = "";
    public string Segment { get; set; } = "";
    public int Loans { get; set; }
    public decimal EAD { get; set; }
    public decimal ExpectedLoss { get; set; }
    public decimal? ElRatePct { get; set; }
    public decimal? AvgPdPct { get; set; }
}

public class WatchlistRow
{
    public int WarningId { get; set; }
    public int LoanId { get; set; }
    public string LoanRef { get; set; } = "";
    public string CustomerCode { get; set; } = "";
    public string CustomerType { get; set; } = "";
    public string? Sector { get; set; }
    public string ProductCode { get; set; } = "";
    public string Channel { get; set; } = "";
    public DateTime SnapshotDate { get; set; }
    public string RuleCode { get; set; } = "";
    public string Detail { get; set; } = "";
    public string Status { get; set; } = "";
    public string? Outcome { get; set; }
    public string? ActionBy { get; set; }
    public DateTime? ActionAt { get; set; }
    public byte CurrentStage { get; set; }
    public short CurrentDpd { get; set; }
    public decimal OutstandingPrincipal { get; set; }
    public bool IsClosed { get; set; }
    public decimal? PD { get; set; }
    public string? RiskGrade { get; set; }
    public decimal? ExpectedLoss { get; set; }
}

public class QuietRiskRow
{
    public DateTime ScoreDate { get; set; }
    public int LoanId { get; set; }
    public string LoanRef { get; set; } = "";
    public string CustomerCode { get; set; } = "";
    public string CustomerType { get; set; } = "";
    public string? Sector { get; set; }
    public string ProductCode { get; set; } = "";
    public string Channel { get; set; } = "";
    public byte Stage { get; set; }
    public short DPD { get; set; }
    public decimal PD { get; set; }
    public string RiskGrade { get; set; } = "";
    public decimal EAD { get; set; }
    public decimal ExpectedLoss { get; set; }
    public string? TopFactors { get; set; }
}
