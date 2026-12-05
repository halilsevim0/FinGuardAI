using FinGuardWeb.Data;
using FinGuardWeb.Models;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;

namespace FinGuardWeb.Controllers;

/// <summary>
/// The collections officer's work queue.
///  - "Early warnings": what the rules flagged (vw_Watchlist), worst expected loss first.
///  - "Quiet risks": loans the PD model rates E/F that NO rule flagged in the last 3 months (vw_QuietRisks).
///    Rules see payment behaviour; the model also sees DSR, sector and score. This tab is where they disagree.
/// </summary>
public class WatchlistController : Controller
{
    private readonly FinGuardContext _db;
    public WatchlistController(FinGuardContext db) => _db = db;

    public async Task<IActionResult> Index([FromQuery] WatchlistFilter f, CancellationToken ct)
    {
        var vm = new WatchlistViewModel { Filter = f };
        vm.Months = await _db.EarlyWarnings.Select(w => w.SnapshotDate).Distinct()
            .OrderByDescending(d => d).Take(12).ToListAsync(ct);
        if (!f.AllMonths && f.MonthDate is null && vm.Months.Count > 0)
            f.Month = vm.Months[0].ToString("yyyy-MM-dd");          // default: the latest month end
        f.Page = Math.Max(1, f.Page);

        IQueryable<WatchlistRow> w = _db.Watchlist.AsNoTracking();
        if (!f.AllMonths && f.MonthDate is DateTime month) w = w.Where(r => r.SnapshotDate == month);
        if (!string.IsNullOrEmpty(f.Rule)) w = w.Where(r => r.RuleCode == f.Rule);
        if (!string.IsNullOrEmpty(f.Status)) w = w.Where(r => r.Status == f.Status);
        if (!string.IsNullOrEmpty(f.Grade)) w = w.Where(r => r.RiskGrade == f.Grade);
        vm.WarningCount = await w.CountAsync(ct);

        IQueryable<QuietRiskRow> q = _db.QuietRisks.AsNoTracking();
        if (!string.IsNullOrEmpty(f.Grade)) q = q.Where(r => r.RiskGrade == f.Grade);
        vm.QuietCount = await q.CountAsync(ct);

        if (f.Tab == "quiet")
        {
            vm.Total = vm.QuietCount;
            vm.Loans = vm.QuietCount;                                  // one row per loan in this view
            vm.TotalEl = await q.SumAsync(r => (decimal?)r.ExpectedLoss, ct) ?? 0;
            vm.Quiet = await q.OrderByDescending(r => r.ExpectedLoss).ThenBy(r => r.LoanId)
                .Skip((f.Page - 1) * WatchlistViewModel.PageSize).Take(WatchlistViewModel.PageSize).ToListAsync(ct);
        }
        else
        {
            f.Tab = "warnings";
            vm.Total = vm.WarningCount;
            // A loan can carry several warnings (e.g. FIRST_MISS and SCORE_DROP). Summing EL per warning row would
            // count the same loan twice, so collapse to one row per loan first (GROUP BY LoanId), then add up.
            var perLoan = w.GroupBy(r => r.LoanId).Select(g => g.Max(r => r.ExpectedLoss));
            vm.Loans = await perLoan.CountAsync(ct);
            vm.TotalEl = await perLoan.SumAsync(ct) ?? 0;
            // Biggest expected loss first: with limited collectors, call where the most money is at risk.
            // Loans without a score (closed before the model run) go last.
            vm.Warnings = await w.OrderBy(r => r.ExpectedLoss == null).ThenByDescending(r => r.ExpectedLoss)
                .ThenBy(r => r.WarningId)
                .Skip((f.Page - 1) * WatchlistViewModel.PageSize).Take(WatchlistViewModel.PageSize).ToListAsync(ct);
        }
        return View(vm);
    }
}
