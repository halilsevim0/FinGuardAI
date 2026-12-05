namespace FinGuardWeb.Services;

/// <summary>
/// Remembers the name the officer typed last time, so they don't retype it on every form.
/// Convenience only, NOT authentication: there is no login in v1 (see README, Limitations).
/// </summary>
public static class OfficerCookie
{
    private const string Name = "fg_officer";

    public static string? Read(HttpRequest request) => request.Cookies[Name];

    public static void Remember(HttpResponse response, string? officer)
    {
        if (string.IsNullOrWhiteSpace(officer)) return;
        response.Cookies.Append(Name, officer.Trim(), new CookieOptions
        {
            HttpOnly = true, SameSite = SameSiteMode.Lax, MaxAge = TimeSpan.FromDays(30)
        });
    }
}
