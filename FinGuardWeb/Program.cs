using FinGuardWeb.Data;
using FinGuardWeb.Services;
using Microsoft.EntityFrameworkCore;

var builder = WebApplication.CreateBuilder(args);

builder.Services.AddControllersWithViews();

var connectionString = builder.Configuration.GetConnectionString("DefaultConnection")
    ?? throw new InvalidOperationException("Connection string 'DefaultConnection' not found.");
builder.Services.AddDbContext<FinGuardContext>(options => options.UseSqlServer(connectionString));

// Scoped = one instance per HTTP request, sharing that request's DbContext (and its transaction).
builder.Services.AddScoped<WatchlistWorkflow>();

var app = builder.Build();

if (!app.Environment.IsDevelopment())
{
    app.UseExceptionHandler("/Home/Error");
}
// The UI is in English, so dates and numbers are too ("30 Nov 2026"), whatever the server's Windows language.
app.UseRequestLocalization("en-US");

app.UseStaticFiles();
app.UseRouting();
app.UseAuthorization();

app.MapControllerRoute(
    name: "default",
    pattern: "{controller=Dashboard}/{action=Index}/{id?}");

app.Run();
