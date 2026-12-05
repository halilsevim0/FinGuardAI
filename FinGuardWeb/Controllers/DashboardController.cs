using FinGuardWeb.Data;
using FinGuardWeb.Models;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;

namespace FinGuardWeb.Controllers;

/// <summary>
/// Portfolio risk dashboard. Every ratio is computed in the SQL views (04, 05, 07, 08);
/// this controller only picks the rows it needs and pools them where a pooled figure is required.
/// </summary>
public class DashboardController : Controller
{
    private readonly FinGuardContext _db;
    public DashboardController(FinGuardContext db) => _db = db;

    public async Task<IActionResult> Index(CancellationToken ct)
    {
        var vm = new DashboardViewModel();

        vm.Trend = await _db.PortfolioMonthly.AsNoTracking().OrderBy(r => r.SnapshotDate).ToListAsync(ct);
        if (vm.Trend.Count == 0) return View("NoData");
        vm.Now = vm.Trend[^1];
        vm.LastMonthEnd = vm.Now.SnapshotDate;
        var yearAgo = vm.LastMonthEnd.AddDays(1).AddYears(-1).AddDays(-1);      // same month end, one year earlier
        vm.YearAgo = vm.Trend.FirstOrDefault(r => r.SnapshotDate == yearAgo);

        // Segment NPL: now vs one year ago, side by side.
        var seg = await _db.NplBySegment.AsNoTracking()
            .Where(r => r.SnapshotDate == vm.LastMonthEnd || r.SnapshotDate == yearAgo)
            .ToListAsync(ct);
        vm.Sectors = seg.Where(r => r.Dimension == "Sector" && r.SnapshotDate == vm.LastMonthEnd)
                        .OrderByDescending(r => r.NplRatioPct).ToList();
        vm.ProductAndType = seg.Where(r => r.Dimension is "Customer type" or "Product" or "Channel" or "Sector")
            .GroupBy(r => (r.Dimension, r.Segment))
            .Select(g => new SegmentCompare(g.Key.Dimension, g.Key.Segment,
                g.FirstOrDefault(x => x.SnapshotDate == yearAgo)?.NplRatioPct,
                g.FirstOrDefault(x => x.SnapshotDate == vm.LastMonthEnd)?.NplRatioPct,
                g.FirstOrDefault(x => x.SnapshotDate == vm.LastMonthEnd)?.Outstanding ?? 0))
            .OrderBy(r => r.Dimension).ThenByDescending(r => r.NplNow).ToList();

        // Story 1 (FRD section 8): difference-in-differences on consumer vintages at month-on-book 9.
        // Digital is the treated group (score cut-off lowered from 2025-07), Branch is the control group.
        vm.VintageMob = 9;
        var vint = await _db.VintageCurve.AsNoTracking()
            .Where(r => r.ProductCode == "CONSUMER" && r.MonthsOnBook == vm.VintageMob)
            .ToListAsync(ct);
        vm.Vintage = vint
            .GroupBy(r => (r.Channel, After: string.CompareOrdinal(r.Vintage, "2025-Q3") >= 0))
            .Select(g => new VintageCell(g.Key.Channel, g.Key.After, g.Sum(x => x.Loans), g.Sum(x => x.EverNplLoans)))
            .OrderBy(c => c.Channel).ThenBy(c => c.AfterPolicy).ToList();

        // Expected loss by grade, latest model run.
        var lastScore = await _db.RiskScores.MaxAsync(r => (DateTime?)r.ScoreDate, ct);
        if (lastScore is not null)
        {
            var el = await _db.ExpectedLossSummary.AsNoTracking()
                .Where(r => r.ScoreDate == lastScore && r.Dimension == "Grade").OrderBy(r => r.Segment).ToListAsync(ct);
            vm.ElByGrade = el;
            vm.TotalEad = el.Sum(r => r.EAD);
            vm.TotalEl = el.Sum(r => r.ExpectedLoss);
        }

        vm.Precision = await _db.EarlyWarningPrecision.AsNoTracking().OrderByDescending(r => r.PrecisionPct).ToListAsync(ct);
        vm.NewWarningsByRule = await _db.EarlyWarnings.Where(w => w.SnapshotDate == vm.LastMonthEnd)
            .GroupBy(w => w.RuleCode).Select(g => new { g.Key, N = g.Count() })
            .ToDictionaryAsync(x => x.Key, x => x.N, ct);
        vm.OpenWarnings = await _db.EarlyWarnings.CountAsync(w => w.Status == WarningStatuses.Open, ct);
        vm.QuietRiskCount = await _db.QuietRisks.CountAsync(ct);
        vm.QuietRiskEl = await _db.QuietRisks.SumAsync(r => (decimal?)r.ExpectedLoss, ct) ?? 0;

        // Roll rates, last 12 transitions pooled. We sum loan COUNTS and divide again;
        // averaging the 12 monthly percentages would give a small month the same weight as a big one.
        var rollFrom = vm.LastMonthEnd.AddDays(1).AddYears(-1).AddDays(-1);
        var rolls = await _db.RollRates.AsNoTracking().Where(r => r.FromDate >= rollFrom)
            .GroupBy(r => new { r.FromBucket, r.ToBucket })
            .Select(g => new { g.Key.FromBucket, g.Key.ToBucket, Loans = g.Sum(x => x.Loans) })
            .ToListAsync(ct);
        foreach (var from in DashboardViewModel.Buckets)
        {
            var total = rolls.Where(r => r.FromBucket == from).Sum(r => r.Loans);
            vm.RollFromCounts[from] = total;
            vm.RollMatrix[from] = DashboardViewModel.ToBuckets.ToDictionary(
                to => to,
                to => total == 0 ? 0m : 100m * rolls.Where(r => r.FromBucket == from && r.ToBucket == to).Sum(r => r.Loans) / total);
        }

        return View(vm);
    }
}
