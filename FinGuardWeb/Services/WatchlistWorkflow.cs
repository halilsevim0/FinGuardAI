using FinGuardWeb.Data;
using FinGuardWeb.Models;
using Microsoft.EntityFrameworkCore;

namespace FinGuardWeb.Services;

public record WorkflowResult(bool Success, string Message, int Affected = 0);

/// <summary>
/// The watchlist lifecycle from FRD section 6, in ONE place. Controllers never set a status
/// themselves, so a future screen cannot bypass the rules.
///
///   Open ──► Contacted ──► Closed
///     └───────────────────► Closed
///
/// Closing requires an outcome. Every change needs the officer's name and a note, and writes an
/// EarlyWarningActions row in the same transaction.
/// </summary>
public class WatchlistWorkflow
{
    private static readonly Dictionary<string, string[]> Allowed = new()
    {
        [WarningStatuses.Open] = new[] { WarningStatuses.Contacted, WarningStatuses.Closed },
        [WarningStatuses.Contacted] = new[] { WarningStatuses.Closed },
        [WarningStatuses.Closed] = Array.Empty<string>(),              // closed items are final
    };

    public const int MinNoteLength = 10;
    private readonly FinGuardContext _db;

    public WatchlistWorkflow(FinGuardContext db) => _db = db;

    public static IReadOnlyList<string> NextStatuses(string current) =>
        Allowed.TryGetValue(current, out var next) ? next : Array.Empty<string>();

    private static string? Validate(string from, string to, string? outcome, string? note, string? officer)
    {
        if (!NextStatuses(from).Contains(to)) return $"A warning cannot move from {from} to {to}.";
        if (string.IsNullOrWhiteSpace(officer)) return "Enter your name: every action is recorded.";
        if (string.IsNullOrWhiteSpace(note) || note.Trim().Length < MinNoteLength)
            return $"Describe what was done in at least {MinNoteLength} characters.";
        if (to == WarningStatuses.Closed && string.IsNullOrEmpty(outcome))
            return "Choose an outcome to close a warning.";
        if (!string.IsNullOrEmpty(outcome) && !WarningOutcomes.All.Contains(outcome))
            return $"Unknown outcome '{outcome}'.";
        return null;
    }

    /// <summary>
    /// Move warnings from <paramref name="from"/> to <paramref name="to"/>.
    /// <paramref name="items"/> is one warning or all warnings of a loan; <paramref name="expectedCount"/> is
    /// how many the officer saw in status <paramref name="from"/>. If that changed meanwhile, nothing is saved.
    /// </summary>
    public async Task<WorkflowResult> ApplyAsync(IQueryable<EarlyWarning> items, string from, string to,
        string? outcome, string? note, string? officer, int expectedCount, CancellationToken ct)
    {
        var error = Validate(from, to, outcome, note, officer);
        if (error is not null) return new(false, error);
        note = note!.Trim();
        officer = officer!.Trim();
        outcome = string.IsNullOrEmpty(outcome) ? null : outcome;
        var now = DateTime.Now;

        await using var tx = await _db.Database.BeginTransactionAsync(ct);

        var ids = await items.Where(w => w.Status == from).Select(w => w.WarningId).ToListAsync(ct);
        if (ids.Count != expectedCount)
            return new(false, $"Expected {expectedCount} warning(s) in status {from}, found {ids.Count}. " +
                              "Someone may have acted on them meanwhile. Reload the page and try again.");

        // Compare-and-set: the WHERE repeats "Status == from". If another officer changed a row between
        // our read and this UPDATE, it is not updated, the counts differ, and everything rolls back.
        var updated = await _db.EarlyWarnings
            .Where(w => ids.Contains(w.WarningId) && w.Status == from)
            .ExecuteUpdateAsync(s => s
                .SetProperty(w => w.Status, to)
                .SetProperty(w => w.Outcome, w => outcome ?? w.Outcome)      // keep an earlier outcome if none given
                .SetProperty(w => w.ActionNote, note)
                .SetProperty(w => w.ActionBy, officer)
                .SetProperty(w => w.ActionAt, now), ct);
        if (updated != ids.Count)
        {
            await tx.RollbackAsync(ct);
            return new(false, "Another user acted on some of these warnings at the same time. Nothing was saved.");
        }

        _db.EarlyWarningActions.AddRange(ids.Select(id => new EarlyWarningAction
        {
            WarningId = id, FromStatus = from, ToStatus = to, Outcome = outcome, Note = note, ActionBy = officer, ActionAt = now
        }));
        await _db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);

        return new(true, $"{updated} warning(s) moved from {from} to {to}.", updated);
    }
}
