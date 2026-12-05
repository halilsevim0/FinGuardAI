using FinGuardWeb.Data;
using FinGuardWeb.Models;
using FinGuardWeb.Services;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;

namespace FinGuardWeb.Controllers;

/// <summary>Loan detail: everything an officer needs before calling the customer, plus the warning actions.</summary>
public class LoansController : Controller
{
    private readonly FinGuardContext _db;
    private readonly WatchlistWorkflow _workflow;

    public LoansController(FinGuardContext db, WatchlistWorkflow workflow)
    {
        _db = db;
        _workflow = workflow;
    }

    public async Task<IActionResult> Details(int id, CancellationToken ct)
    {
        var loan = await _db.Loans.AsNoTracking().FirstOrDefaultAsync(l => l.LoanId == id, ct);
        if (loan is null) return NotFound();

        var vm = new LoanDetailViewModel
        {
            Loan = loan,
            Customer = await _db.Customers.AsNoTracking().FirstAsync(c => c.CustomerId == loan.CustomerId, ct),
            Product = await _db.LoanProducts.AsNoTracking().FirstAsync(p => p.ProductCode == loan.ProductCode, ct),
            Officer = OfficerCookie.Read(Request),
        };

        var months = await _db.LoanMonthEnds.AsNoTracking().Where(m => m.LoanId == id)
            .OrderBy(m => m.SnapshotDate).ToListAsync(ct);
        vm.Current = months.LastOrDefault();

        // Bureau scores belong to the CUSTOMER (one snapshot per month end); join them to the loan's months in memory.
        var scores = await _db.BureauScores.AsNoTracking().Where(s => s.CustomerId == loan.CustomerId)
            .ToDictionaryAsync(s => s.SnapshotDate, s => (short?)s.Score, ct);
        vm.History = months.Select(m => new HistoryRow(m.SnapshotDate, m.DPD, m.DpdBucket, m.Stage,
            m.OverdueAmount, m.OutstandingPrincipal, scores.GetValueOrDefault(m.SnapshotDate))).ToList();

        vm.Score = await _db.RiskScores.AsNoTracking().Where(r => r.LoanId == id)
            .OrderByDescending(r => r.ScoreDate).FirstOrDefaultAsync(ct);
        vm.Installments = await _db.Installments.AsNoTracking().Where(i => i.LoanId == id).OrderBy(i => i.InstallmentNo).ToListAsync(ct);
        vm.Payments = await _db.Payments.AsNoTracking().Where(p => p.LoanId == id).OrderBy(p => p.PaymentDate).ToListAsync(ct);
        vm.Warnings = await _db.EarlyWarnings.AsNoTracking().Where(w => w.LoanId == id).OrderByDescending(w => w.SnapshotDate).ToListAsync(ct);
        var warningIds = vm.Warnings.Select(w => w.WarningId).ToList();
        vm.Actions = await _db.EarlyWarningActions.AsNoTracking().Where(a => warningIds.Contains(a.WarningId))
            .OrderByDescending(a => a.ActionAt).ThenByDescending(a => a.ActionId).ToListAsync(ct);
        // Cross-default: in the data a customer in trouble stops paying ALL loans, so show the siblings.
        vm.OtherLoans = await _db.Loans.AsNoTracking().Where(l => l.CustomerId == loan.CustomerId && l.LoanId != id)
            .OrderBy(l => l.DisbursementDate).ToListAsync(ct);
        return View(vm);
    }

    [HttpPost, ValidateAntiForgeryToken]
    public async Task<IActionResult> Act(WarningActionInput input, CancellationToken ct)
    {
        OfficerCookie.Remember(Response, input.Officer);
        var items = input.Scope == "loan"
            ? _db.EarlyWarnings.Where(w => w.LoanId == input.LoanId)
            : _db.EarlyWarnings.Where(w => w.WarningId == input.WarningId && w.LoanId == input.LoanId);

        var result = await _workflow.ApplyAsync(items, input.ExpectedStatus, input.NewStatus,
            input.Outcome, input.Note, input.Officer, input.ExpectedCount, ct);
        TempData[result.Success ? "Message" : "Error"] = result.Message;
        return RedirectToAction(nameof(Details), new { id = input.LoanId });
    }
}
