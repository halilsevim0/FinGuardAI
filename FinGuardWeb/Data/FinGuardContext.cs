using FinGuardWeb.Models;
using Microsoft.EntityFrameworkCore;

namespace FinGuardWeb.Data;

/// <summary>
/// Database-first context: maps existing tables and views, creates nothing.
/// Composite keys mirror the SQL primary keys, so EF Core identifies rows exactly as the database does.
/// </summary>
public class FinGuardContext : DbContext
{
    public FinGuardContext(DbContextOptions<FinGuardContext> options) : base(options) { }

    public DbSet<Customer> Customers => Set<Customer>();
    public DbSet<LoanProduct> LoanProducts => Set<LoanProduct>();
    public DbSet<Loan> Loans => Set<Loan>();
    public DbSet<Installment> Installments => Set<Installment>();
    public DbSet<Payment> Payments => Set<Payment>();
    public DbSet<BureauScore> BureauScores => Set<BureauScore>();
    public DbSet<LoanMonthEnd> LoanMonthEnds => Set<LoanMonthEnd>();
    public DbSet<EarlyWarning> EarlyWarnings => Set<EarlyWarning>();
    public DbSet<EarlyWarningAction> EarlyWarningActions => Set<EarlyWarningAction>();
    public DbSet<RiskScore> RiskScores => Set<RiskScore>();

    public DbSet<PortfolioMonthlyRow> PortfolioMonthly => Set<PortfolioMonthlyRow>();
    public DbSet<NplBySegmentRow> NplBySegment => Set<NplBySegmentRow>();
    public DbSet<VintageCurveRow> VintageCurve => Set<VintageCurveRow>();
    public DbSet<RollRateRow> RollRates => Set<RollRateRow>();
    public DbSet<EarlyWarningPrecisionRow> EarlyWarningPrecision => Set<EarlyWarningPrecisionRow>();
    public DbSet<ExpectedLossSummaryRow> ExpectedLossSummary => Set<ExpectedLossSummaryRow>();
    public DbSet<WatchlistRow> Watchlist => Set<WatchlistRow>();
    public DbSet<QuietRiskRow> QuietRisks => Set<QuietRiskRow>();

    protected override void ConfigureConventions(ModelConfigurationBuilder b)
    {
        // Money columns are DECIMAL(18,2) in SQL; the few exceptions are set below.
        b.Properties<decimal>().HavePrecision(18, 2);
    }

    protected override void OnModelCreating(ModelBuilder m)
    {
        m.Entity<Customer>().ToTable("Customers").HasKey(x => x.CustomerId);
        m.Entity<LoanProduct>().ToTable("LoanProducts").HasKey(x => x.ProductCode);
        m.Entity<LoanProduct>().Property(x => x.LGD).HasPrecision(5, 4);
        m.Entity<Loan>().ToTable("Loans").HasKey(x => x.LoanId);
        m.Entity<Loan>().Property(x => x.AnnualInterestRate).HasPrecision(7, 4);
        m.Entity<Installment>().ToTable("Installments").HasKey(x => new { x.LoanId, x.InstallmentNo });
        m.Entity<Installment>().Property(x => x.AmountDue).ValueGeneratedOnAddOrUpdate();   // computed in SQL
        m.Entity<Payment>().ToTable("Payments").HasKey(x => x.PaymentId);
        m.Entity<BureauScore>().ToTable("BureauScores").HasKey(x => new { x.CustomerId, x.SnapshotDate });
        m.Entity<LoanMonthEnd>().ToTable("LoanMonthEnd").HasKey(x => new { x.SnapshotDate, x.LoanId });
        m.Entity<EarlyWarning>().ToTable("EarlyWarnings").HasKey(x => x.WarningId);
        m.Entity<EarlyWarningAction>().ToTable("EarlyWarningActions").HasKey(x => x.ActionId);
        m.Entity<RiskScore>().ToTable("RiskScores").HasKey(x => new { x.ScoreDate, x.LoanId, x.ModelVersion });
        m.Entity<RiskScore>().Property(x => x.PD).HasPrecision(9, 6);
        m.Entity<RiskScore>().Property(x => x.LGD).HasPrecision(5, 4);

        // Views: keyless, read-only.
        m.Entity<PortfolioMonthlyRow>().HasNoKey().ToView("vw_PortfolioMonthly");
        m.Entity<NplBySegmentRow>().HasNoKey().ToView("vw_NplBySegment");
        m.Entity<VintageCurveRow>().HasNoKey().ToView("vw_VintageCurve");
        m.Entity<RollRateRow>().HasNoKey().ToView("vw_RollRates");
        m.Entity<EarlyWarningPrecisionRow>().HasNoKey().ToView("vw_EarlyWarningPrecision");
        m.Entity<ExpectedLossSummaryRow>().HasNoKey().ToView("vw_ExpectedLossSummary");
        m.Entity<WatchlistRow>().HasNoKey().ToView("vw_Watchlist");
        m.Entity<QuietRiskRow>().HasNoKey().ToView("vw_QuietRisks");
        m.Entity<QuietRiskRow>().Property(x => x.PD).HasPrecision(9, 6);
        m.Entity<WatchlistRow>().Property(x => x.PD).HasPrecision(9, 6);
    }
}
