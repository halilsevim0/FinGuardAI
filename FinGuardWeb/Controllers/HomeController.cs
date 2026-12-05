using System.Diagnostics;
using Microsoft.AspNetCore.Mvc;
using FinGuardWeb.Models;

namespace FinGuardWeb.Controllers;

/// <summary>Only the error page is left from the template; the start page is the dashboard.</summary>
public class HomeController : Controller
{
    [ResponseCache(Duration = 0, Location = ResponseCacheLocation.None, NoStore = true)]
    public IActionResult Error() =>
        View(new ErrorViewModel { RequestId = Activity.Current?.Id ?? HttpContext.TraceIdentifier });
}
