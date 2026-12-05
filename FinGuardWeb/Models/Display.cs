using System.Globalization;

namespace FinGuardWeb.Models;

/// <summary>Formatting and labels shared by all views, so every screen says the same thing the same way.</summary>
public static class Display
{
    private static readonly CultureInfo En = CultureInfo.GetCultureInfo("en-US");

    public static string Money(decimal v) => $"{v.ToString("N2", En)} TRY";
    public static string Money(decimal? v) => v.HasValue ? Money(v.Value) : "–";
    public static string Millions(decimal v) => $"{(v / 1_000_000m).ToString("N1", En)} M TRY";
    public static string Count(int v) => v.ToString("N0", En);
    public static string Pct(decimal? v) => v.HasValue ? v.Value.ToString("N2", En) + "%" : "–";
    /// <summary>PD is stored as a fraction (0.0345); shown as a percentage.</summary>
    public static string Pd(decimal? pd) => pd.HasValue ? (pd.Value * 100).ToString("N2", En) + "%" : "–";
    public static string Date(DateTime d) => d.ToString("dd MMM yyyy", En);
    public static string Month(DateTime d) => d.ToString("MMM yyyy", En);

    public static string ProductLabel(string code) => code switch
    {
        "CONSUMER" => "Consumer loan",
        "VEHICLE" => "Vehicle loan",
        "MORTGAGE" => "Mortgage",
        "SME_WORKING" => "SME working capital",
        "SME_INVEST" => "SME investment",
        _ => code
    };

    public static string RuleLabel(string code) => code switch
    {
        "FIRST_MISS" => "First missed payment",
        "ROLL_FORWARD" => "Rolling to a worse bucket",
        "PARTIAL_PAYER" => "Partial payments",
        "SCORE_DROP" => "Bureau score drop",
        _ => code
    };

    /// <summary>Suggested first action per rule, based on its back-tested precision (FRD section 9.1).</summary>
    public static string RuleAction(string code) => code switch
    {
        "FIRST_MISS" => "Reminder SMS; call if unpaid in 5 days (only 1 in 6 becomes a default)",
        "ROLL_FORWARD" => "Collector call today; assess restructuring",
        "PARTIAL_PAYER" => "Offer a restructuring plan",
        "SCORE_DROP" => "Proactive call: check for problems at other banks",
        _ => ""
    };

    public static string OutcomeLabel(string? o) => o switch
    {
        "PromiseToPay" => "Promise to pay",
        "Restructure" => "Restructure",
        "Cured" => "Cured",
        "Legal" => "Sent to legal",
        "NoContact" => "No contact",
        null => "",
        _ => o
    };

    /// <summary>Status badges: a colored dot plus the text, so color is never the only cue.</summary>
    public static string StatusClass(string s) => s switch
    {
        "Open" => "fg-status fg-critical",
        "Contacted" => "fg-status fg-warning",
        _ => "fg-status fg-good"
    };

    public static string GradeClass(string? g) => g switch
    {
        "A" or "B" => "fg-status fg-good",
        "C" or "D" => "fg-status fg-warning",
        "E" => "fg-status fg-serious",
        "F" => "fg-status fg-critical",
        _ => "fg-status"
    };

    public static string StageClass(int stage) => stage switch
    {
        1 => "fg-status fg-good",
        2 => "fg-status fg-warning",
        _ => "fg-status fg-critical"
    };

    public static string StageLabel(int stage) => stage switch
    {
        1 => "Stage 1 · performing",
        2 => "Stage 2 · watch",
        _ => "Stage 3 · NPL"
    };
}
