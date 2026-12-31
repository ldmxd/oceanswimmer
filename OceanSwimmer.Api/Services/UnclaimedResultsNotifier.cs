using Dapper;
using Microsoft.Data.SqlClient;
using System.Globalization;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using static System.Net.WebUtility;

namespace OceanSwimmer.Api.Services;

// Monthly "are these results yours?" email.
// ⚠️  Requires: dbo.vw_Notify_UnclaimedResults (FarmResults\Notify_unclaimed.sql)
// ⚠️  Requires: auth_migration_008.sql
//
// Config (appsettings "Notify" section):
//   Mode  Off | DryRun | Live. DryRun records who would be emailed in
//         auth.NotificationEmails without sending anything.
//
// Each result is offered once: only results loaded since the member's last
// email are included, or since they opted in if they've never had one.
//
// Runs from 9am Sydney time on the 1st. If the site is down then, or a send
// fails, it catches up within the first three days of the month. Each member
// gets at most one scheduled email per month.
public class UnclaimedResultsNotifier : BackgroundService
{
    public const int LinkValidDays = 90;
    private const int MaxInEmail = 20;
    private const int MaxAttempts = 3;
    private static readonly TimeSpan CatchUpWindow = TimeSpan.FromDays(3);
    private static readonly TimeZoneInfo Sydney = TimeZoneInfo.FindSystemTimeZoneById("Australia/Sydney");
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(30) };

    private readonly string _connStr;
    private readonly IConfiguration _config;
    private readonly IHostEnvironment _env;
    private readonly ILogger<UnclaimedResultsNotifier> _logger;
    private readonly SemaphoreSlim _sendLock = new(1, 1);

    public UnclaimedResultsNotifier(string connStr, IConfiguration config,
        IHostEnvironment env, ILogger<UnclaimedResultsNotifier> logger)
    {
        _connStr = connStr;
        _config  = config;
        _env     = env;
        _logger  = logger;
    }

    public string BaseUrl => (_config["App:BaseUrl"] ?? "https://oceanswimmer.com.au").TrimEnd('/');

    // The view supplies the matches. On top of it we drop results that were
    // already loaded last time we emailed them, results the member said
    // weren't theirs, hidden races, and races where they already claimed
    // a different result (only one claim per race is allowed).
    private const string CandidateFilter = @"
        FROM dbo.vw_Notify_UnclaimedResults NUR
        JOIN auth.Users USR ON USR.UserId = NUR.UserId
        LEFT JOIN dbo.Race RAC ON RAC.raceid = NUR.RaceId
        WHERE NUR.LoadedAt > COALESCE(USR.NotifyLastSentAt, USR.NotifyOptedInAt, USR.CreatedAt)
          AND (RAC.IsVisible IS NULL OR RAC.IsVisible = 1)
          AND NOT EXISTS (
              SELECT 1 FROM auth.NotMyResults NMR
              WHERE NMR.UserId = NUR.UserId AND NMR.OceanSwimsId = NUR.OceanSwimsId)
          AND NOT EXISTS (
              SELECT 1 FROM auth.AthleteResults ARS
              JOIN dbo.OceanSwims OSW ON OSW.oceanswimsid = ARS.OceanSwimsId
              WHERE ARS.UserId = NUR.UserId AND OSW.raceid = NUR.RaceId)";

    // ── Schedule ─────────────────────────────────────────────────────────────

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        _logger.LogInformation("[Notify] Unclaimed-results email mode: {Mode}", ScheduledMode());
        try
        {
            await Task.Delay(TimeSpan.FromMinutes(1), stoppingToken);
            while (true)
            {
                var period = DuePeriod(DateTime.UtcNow);
                if (period != null && ScheduledMode() != "Off")
                {
                    try { await RunMonthlyAsync(period, stoppingToken); }
                    catch (Exception ex) when (ex is not OperationCanceledException)
                    {
                        _logger.LogError(ex, "[Notify] Monthly run failed; will retry.");
                    }
                }
                await Task.Delay(TimeSpan.FromMinutes(30), stoppingToken);
            }
        }
        catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested) { }
    }

    // Development sites use the live database, so the schedule never
    // sends from one.
    private string ScheduledMode()
    {
        var mode = _config["Notify:Mode"] ?? "Off";
        if (mode.Equals("Live", StringComparison.OrdinalIgnoreCase))
            return _env.IsDevelopment() ? "DryRun" : "Live";
        return mode.Equals("DryRun", StringComparison.OrdinalIgnoreCase) ? "DryRun" : "Off";
    }

    /// <summary>"yyyy-MM" while this month's email is due, otherwise null.</summary>
    public static string? DuePeriod(DateTime utcNow)
    {
        var local = TimeZoneInfo.ConvertTimeFromUtc(utcNow, Sydney);
        var due   = new DateTime(local.Year, local.Month, 1, 9, 0, 0);
        return local >= due && local < due + CatchUpWindow
            ? local.ToString("yyyy-MM", CultureInfo.InvariantCulture)
            : null;
    }

    private async Task RunMonthlyAsync(string period, CancellationToken ct)
    {
        var dryRun = ScheduledMode() == "DryRun";

        using var conn = new SqlConnection(_connStr);

        // 'Sending' counts as done: if we crashed mid-send we don't know whether
        // it went out, and a missed email is better than a duplicate.
        var userIds = (await conn.QueryAsync<int>($@"
            SELECT DISTINCT NUR.UserId
            {CandidateFilter}
              AND NOT EXISTS (
                  SELECT 1 FROM auth.NotificationEmails NEM
                  WHERE NEM.UserId = NUR.UserId AND NEM.Period = @period
                    AND (NEM.Status IN ('Sent', 'Sending')
                         OR (@dryRun = 1 AND NEM.Status = 'DryRun')))
              AND (SELECT COUNT(*) FROM auth.NotificationEmails NEM
                   WHERE NEM.UserId = NUR.UserId AND NEM.Period = @period
                     AND NEM.Status = 'Failed') < @maxAttempts",
            new { period, dryRun, maxAttempts = MaxAttempts }, commandTimeout: 120)).AsList();

        foreach (var userId in userIds)
        {
            ct.ThrowIfCancellationRequested();
            try
            {
                var outcome = await SendToUserAsync(userId, period, dryRun);
                if (outcome != "Skipped")
                    _logger.LogInformation("[Notify] {Period} user {UserId}: {Outcome}", period, userId, outcome);
            }
            catch (Exception ex)
            {
                // One member's failure mustn't stop everyone else's email
                _logger.LogError(ex, "[Notify] {Period} user {UserId} failed", period, userId);
            }
            await Task.Delay(600, ct); // stay under Resend's per-second limit
        }
    }

    // ── Sending ──────────────────────────────────────────────────────────────

    /// <summary>
    /// Emails one member. period is null for a manual send from /admin/notify,
    /// which doesn't use up their scheduled email for the month.
    /// Returns Sent, Failed, DryRun, Skipped (nothing to send) or Console only.
    /// </summary>
    public async Task<string> SendToUserAsync(int userId, string? period, bool dryRun, string? baseUrl = null)
    {
        await _sendLock.WaitAsync();
        try
        {
            using var conn = new SqlConnection(_connStr);

            // Read the clock before the results, so anything loaded while we're
            // sending still counts as new next month.
            var asOf = await conn.ExecuteScalarAsync<DateTime>("SELECT SYSDATETIME()");

            var results = await GetCandidatesAsync(conn, userId);
            if (results.Count == 0) return "Skipped";

            // Only the hash is stored, so a database copy can't be used to
            // act on members' behalf.
            var token = Convert.ToHexString(RandomNumberGenerator.GetBytes(32)).ToLowerInvariant();

            var notificationId = await conn.QuerySingleAsync<int>(@"
                SET XACT_ABORT ON;
                BEGIN TRAN;
                DECLARE @id int;
                INSERT INTO auth.NotificationEmails (UserId, Period, Status, TokenHash, ResultCount)
                VALUES (@userId, @period, @status, @hash, @count);
                SET @id = SCOPE_IDENTITY();
                INSERT INTO auth.NotificationEmailResults (NotificationId, OceanSwimsId)
                SELECT @id, CAST(JSN.value AS int) FROM OPENJSON(@ids) JSN;
                COMMIT;
                SELECT @id;",
                new
                {
                    userId, period,
                    status = dryRun ? "DryRun" : "Sending",
                    hash   = HashToken(token),
                    count  = results.Count,
                    ids    = JsonSerializer.Serialize(results.Select(r => r.OceanSwimsId))
                });

            if (dryRun) return "DryRun";

            var url  = baseUrl ?? BaseUrl;
            var mail = BuildEmail(results, url, token);
            var error = await PostToResendAsync(results[0].Email, mail, $"{url}/notify/unsubscribe?t={token}");

            if (error != null)
            {
                _logger.LogError("[Notify] Resend refused email to user {UserId}: {Error}", userId, error);
                await conn.ExecuteAsync(
                    "UPDATE auth.NotificationEmails SET Status = 'Failed', Error = @error WHERE NotificationId = @notificationId",
                    new { notificationId, error = error.Length > 1000 ? error[..1000] : error });
                return "Failed";
            }

            // Without a Resend key the email only went to the console. Don't mark
            // the member as emailed: a local site may be using the live database,
            // and they would never hear about these results.
            var emailed = ResendConfigured;
            await conn.ExecuteAsync(@"
                SET XACT_ABORT ON;
                BEGIN TRAN;
                UPDATE auth.NotificationEmails SET Status = 'Sent', SentAt = SYSDATETIME(),
                       Error = CASE WHEN @emailed = 0 THEN 'Console only, not emailed' END
                WHERE NotificationId = @notificationId;
                IF @emailed = 1
                    UPDATE auth.Users SET NotifyLastSentAt = @asOf WHERE UserId = @userId;
                COMMIT;",
                new { notificationId, userId, asOf, emailed });
            return emailed ? "Sent" : "Console only";
        }
        finally { _sendLock.Release(); }
    }

    // vw_OceanSwims_Search supplies the race name and date exactly as the site shows them.
    private static async Task<List<UnclaimedResult>> GetCandidatesAsync(SqlConnection conn, int userId) =>
        (await conn.QueryAsync<UnclaimedResult>($@"
            SELECT CAN.Email, CAN.SwimmerForename, CAN.OceanSwimsId,
                   SWM.RaceName, SWM.RaceDate, SWM.RaceTime, SWM.Category,
                   SWM.OverallPosition, SWM.OverallCompetitors
            FROM (
                SELECT NUR.UserId, NUR.Email, NUR.SwimmerForename, NUR.OceanSwimsId
                {CandidateFilter}
                  AND NUR.UserId = @userId
            ) CAN
            JOIN dbo.vw_OceanSwims_Search SWM ON SWM.oceanswimsid = CAN.OceanSwimsId
            ORDER BY SWM.RaceDate DESC, SWM.RaceName, CAN.OceanSwimsId",
            new { userId }, commandTimeout: 120)).AsList();

    private bool ResendConfigured =>
        _config["Resend:ApiKey"] is { Length: > 0 } key && !key.StartsWith("YOUR_");

    /// <summary>Null on success, otherwise the reason Resend refused it.</summary>
    private async Task<string?> PostToResendAsync(string toEmail, EmailContent mail, string unsubscribeUrl)
    {
        if (!ResendConfigured)
        {
            if (!_env.IsDevelopment()) return "Resend:ApiKey is not configured";
            Console.WriteLine($"[DEV] Unclaimed results email to {toEmail}:\n{mail.Text}");
            return null;
        }

        var payload = JsonSerializer.Serialize(new
        {
            from    = $"{_config["Resend:FromName"] ?? "OceanSwimmer"} <{_config["Resend:FromEmail"] ?? "noreply@oceanswimmer.com.au"}>",
            to      = new[] { toEmail },
            subject = mail.Subject,
            text    = mail.Text,
            html    = mail.Html,
            // Gives Gmail / Apple Mail their built-in Unsubscribe button
            headers = new Dictionary<string, string>
            {
                ["List-Unsubscribe"]      = $"<{unsubscribeUrl}>",
                ["List-Unsubscribe-Post"] = "List-Unsubscribe=One-Click"
            }
        });

        using var request = new HttpRequestMessage(HttpMethod.Post, "https://api.resend.com/emails")
        {
            Content = new StringContent(payload, Encoding.UTF8, "application/json")
        };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", _config["Resend:ApiKey"]);

        // A timeout throws, which deliberately leaves the row at 'Sending'
        using var response = await Http.SendAsync(request);
        return response.IsSuccessStatusCode
            ? null
            : $"{(int)response.StatusCode}: {await response.Content.ReadAsStringAsync()}";
    }

    // ── Email content ────────────────────────────────────────────────────────

    public static EmailContent BuildEmail(IReadOnlyList<UnclaimedResult> results, string baseUrl, string token)
    {
        var count    = results.Count;
        var page     = $"{baseUrl}/claim-results.html?t={token}";
        var unsub    = $"{page}&unsubscribe=1";
        var forename = TitleCase(results[0].SwimmerForename);
        var greeting = forename == "" ? "Hi," : $"Hi {forename},";
        var subject  = count == 1 ? "Is this race result yours?" : $"Are these {count} race results yours?";
        var intro    = count == 1
            ? "We've loaded a new race result under your name that nobody has claimed yet. If it's you, claim it and it will be added to your swims."
            : $"We've loaded {count} new race results under your name that nobody has claimed yet. Claim the ones that are you and they'll be added to your swims.";
        const string notMe = "Someone else with your name? Choose \"Not me\" and we won't show you that result again.";
        var more = count > MaxInEmail ? $"Plus {count - MaxInEmail} more on the site." : "";
        // With one result this would only repeat its Claim button
        var allLabel = count == 1 ? "" : $"Review all {count} results";

        var text = new StringBuilder($"{greeting}\n\n{intro}\n\n{notMe}\n\n");
        var rows = new StringBuilder();
        foreach (var r in results.Take(MaxInEmail))
        {
            var link = $"{page}&r={r.OceanSwimsId}";
            text.Append($"{r.RaceName}\n{Details(r)}\n{link}\n\n");
            rows.Append($@"
                <tr><td style=""padding:14px 0;border-top:1px solid #e5e7eb"">
                    <div style=""font-weight:600;font-size:15px;color:#222"">{HtmlEncode(r.RaceName)}</div>
                    <div style=""font-size:13px;color:#555;margin:4px 0 12px"">{HtmlEncode(Details(r))}</div>
                    <a href=""{HtmlEncode(link)}"" style=""display:inline-block;background:#0066cc;color:#fff;padding:9px 16px;border-radius:6px;text-decoration:none;font-weight:600;font-size:14px"">Claim this result</a>
                    <a href=""{HtmlEncode(link + "&a=notme")}"" style=""display:inline-block;padding:9px 14px;color:#555;font-size:14px"">Not me</a>
                </td></tr>");
        }
        if (more != "") text.Append(more + "\n\n");
        if (allLabel != "") text.Append($"{allLabel}: {page}\n\n");
        text.Append($"These links work for {LinkValidDays} days. Please don't forward this email, as anyone with the links can claim results on your account.\n\n");
        text.Append($"You're getting this because you asked OceanSwimmer to email you about results that might be yours.\nUnsubscribe: {unsub}\n\n— The OceanSwimmer team\n{baseUrl}\n");

        var html = $@"<div style=""font-family:system-ui,-apple-system,'Segoe UI',Arial,sans-serif;max-width:560px;margin:0 auto;color:#222;font-size:15px;line-height:1.5"">
            <p>{HtmlEncode(greeting)}</p>
            <p>{HtmlEncode(intro)}</p>
            <p>{HtmlEncode(notMe)}</p>
            <table role=""presentation"" width=""100%"" cellpadding=""0"" cellspacing=""0"" style=""border-bottom:1px solid #e5e7eb"">{rows}</table>
            {(more == "" ? "" : $"<p>{more}</p>")}
            {(allLabel == "" ? "" : $@"<p style=""margin:20px 0""><a href=""{HtmlEncode(page)}"" style=""color:#0066cc;font-weight:600"">{allLabel}</a></p>")}
            <p style=""color:#666;font-size:13px"">These links work for {LinkValidDays} days. Please don't forward this email, as anyone with the links can claim results on your account.</p>
            <p style=""color:#666;font-size:13px"">You're getting this because you asked OceanSwimmer to email you about results that might be yours.
               <a href=""{HtmlEncode(unsub)}"" style=""color:#666"">Unsubscribe</a></p>
            <p style=""color:#666;font-size:13px"">— The OceanSwimmer team<br><a href=""{HtmlEncode(baseUrl)}"" style=""color:#666"">{HtmlEncode(baseUrl.Replace("https://", ""))}</a></p>
        </div>";

        return new EmailContent(subject, text.ToString(), html);
    }

    private static string Details(UnclaimedResult r)
    {
        var parts = new List<string>();
        if (r.RaceDate != null) parts.Add(r.RaceDate.Value.ToString("d MMM yyyy", CultureInfo.InvariantCulture));
        if (r.RaceTime != null) parts.Add(r.RaceTime.Value.ToString(@"h\:mm\:ss", CultureInfo.InvariantCulture));
        if (r.OverallPosition != null)
            parts.Add($"Position {r.OverallPosition}" + (r.OverallCompetitors != null ? $" of {r.OverallCompetitors}" : ""));
        if (!string.IsNullOrWhiteSpace(r.Category)) parts.Add(r.Category);
        return string.Join(" · ", parts);
    }

    // Names are often stored in capitals; leave mixed-case ones (McDonald) alone
    private static string TitleCase(string? name)
    {
        name = (name ?? "").Trim();
        return name == name.ToUpperInvariant()
            ? CultureInfo.InvariantCulture.TextInfo.ToTitleCase(name.ToLowerInvariant())
            : name;
    }

    private static byte[] HashToken(string token) => SHA256.HashData(Encoding.UTF8.GetBytes(token));

    // ── Emailed links (the token stands in for a login) ──────────────────────

    /// <summary>Everything listed in the email and its current state; null if the link is bad or expired.</summary>
    public async Task<object?> GetLinkResultsAsync(string token)
    {
        using var conn = new SqlConnection(_connStr);
        var mail = await FindEmailAsync(conn, token);
        if (mail == null || mail.Expired) return null;

        var results = await conn.QueryAsync($@"
            SELECT SWM.oceanswimsid AS id, SWM.raceid AS raceId, SWM.RaceName AS raceName,
                   CONVERT(varchar(10), SWM.RaceDate, 23) AS raceDate,
                   CONVERT(varchar(8), SWM.RaceTime, 108) AS raceTime,
                   SWM.Category AS category, SWM.OverallPosition AS position,
                   SWM.OverallCompetitors AS competitors, {StateSql} AS state
            FROM auth.NotificationEmailResults NER
            JOIN dbo.vw_OceanSwims_Search SWM ON SWM.oceanswimsid = NER.OceanSwimsId
            LEFT JOIN dbo.Race RAC ON RAC.raceid = SWM.raceid
            WHERE NER.NotificationId = @NotificationId
              AND (RAC.IsVisible IS NULL OR RAC.IsVisible = 1)
            ORDER BY SWM.RaceDate DESC, SWM.RaceName, SWM.oceanswimsid",
            new { mail.NotificationId, mail.UserId }, commandTimeout: 120);

        return new { results };
    }

    // Expects aliases NER (emailed result) and SWM (anything with raceid)
    private const string StateSql = @"
        CASE
            WHEN EXISTS (SELECT 1 FROM auth.AthleteResults ARS
                         WHERE ARS.UserId = @UserId AND ARS.OceanSwimsId = NER.OceanSwimsId) THEN 'claimed'
            WHEN EXISTS (SELECT 1 FROM auth.NotMyResults NMR
                         WHERE NMR.UserId = @UserId AND NMR.OceanSwimsId = NER.OceanSwimsId) THEN 'notme'
            WHEN EXISTS (SELECT 1 FROM auth.AthleteResults ARS
                         WHERE ARS.OceanSwimsId = NER.OceanSwimsId) THEN 'taken'
            WHEN EXISTS (SELECT 1 FROM auth.AthleteResults ARS
                         JOIN dbo.OceanSwims OSW ON OSW.oceanswimsid = ARS.OceanSwimsId
                         WHERE ARS.UserId = @UserId AND OSW.raceid = SWM.raceid) THEN 'raceclaimed'
            ELSE 'open'
        END";

    /// <summary>
    /// action: claim | notme | undo. Only touches results listed in that email.
    /// Returns the result's new state, or null if the link or result isn't valid.
    /// </summary>
    public async Task<string?> RespondAsync(string token, int oceanSwimsId, string action)
    {
        var sql = action switch
        {
            // Only 'open' results can be claimed; for anything else nothing
            // changes and the page is told the current state.
            "claim" => $@"
                DECLARE @state varchar(20) = (
                    SELECT {StateSql}
                    FROM auth.NotificationEmailResults NER
                    JOIN dbo.OceanSwims SWM ON SWM.oceanswimsid = NER.OceanSwimsId
                    WHERE NER.NotificationId = @NotificationId AND NER.OceanSwimsId = @oceanSwimsId);
                IF @state = 'open'
                    INSERT INTO auth.AthleteResults (UserId, OceanSwimsId, ClaimedAt)
                    VALUES (@UserId, @oceanSwimsId, GETUTCDATE());",
            "notme" => @"
                INSERT INTO auth.NotMyResults (UserId, OceanSwimsId)
                SELECT @UserId, @oceanSwimsId
                WHERE NOT EXISTS (SELECT 1 FROM auth.NotMyResults
                                  WHERE UserId = @UserId AND OceanSwimsId = @oceanSwimsId)
                  AND NOT EXISTS (SELECT 1 FROM auth.AthleteResults
                                  WHERE UserId = @UserId AND OceanSwimsId = @oceanSwimsId);",
            "undo" => @"
                DELETE FROM auth.NotMyResults   WHERE UserId = @UserId AND OceanSwimsId = @oceanSwimsId;
                DELETE FROM auth.AthleteResults WHERE UserId = @UserId AND OceanSwimsId = @oceanSwimsId;",
            _ => null
        };
        if (sql == null) return null;

        using var conn = new SqlConnection(_connStr);
        var mail = await FindEmailAsync(conn, token);
        if (mail == null || mail.Expired) return null;

        var args = new { mail.NotificationId, mail.UserId, oceanSwimsId };
        var listed = await conn.ExecuteScalarAsync<int>(@"
            SELECT COUNT(*)
            FROM auth.NotificationEmailResults NER
            JOIN dbo.OceanSwims SWM ON SWM.oceanswimsid = NER.OceanSwimsId
            LEFT JOIN dbo.Race RAC ON RAC.raceid = SWM.raceid
            WHERE NER.NotificationId = @NotificationId AND NER.OceanSwimsId = @oceanSwimsId
              AND (RAC.IsVisible IS NULL OR RAC.IsVisible = 1)", args);
        if (listed == 0) return null;

        await conn.ExecuteAsync(sql, args);
        return await conn.QueryFirstOrDefaultAsync<string>($@"
            SELECT {StateSql}
            FROM auth.NotificationEmailResults NER
            JOIN dbo.OceanSwims SWM ON SWM.oceanswimsid = NER.OceanSwimsId
            WHERE NER.NotificationId = @NotificationId AND NER.OceanSwimsId = @oceanSwimsId", args);
    }

    /// <summary>Works from any email we ever sent; unsubscribe links don't expire.</summary>
    public async Task<bool> UnsubscribeAsync(string token)
    {
        using var conn = new SqlConnection(_connStr);
        var mail = await FindEmailAsync(conn, token);
        if (mail == null) return false;
        await conn.ExecuteAsync(
            "UPDATE auth.Users SET NotifyUnclaimedResults = 0 WHERE UserId = @UserId", new { mail.UserId });
        return true;
    }

    private static Task<EmailLink?> FindEmailAsync(SqlConnection conn, string token) =>
        conn.QueryFirstOrDefaultAsync<EmailLink?>(@"
            SELECT NotificationId, UserId,
                   CAST(CASE WHEN CreatedAt < DATEADD(day, -@days, SYSDATETIME()) THEN 1 ELSE 0 END AS bit) AS Expired
            FROM auth.NotificationEmails
            WHERE TokenHash = @hash AND Status <> 'DryRun'",
            new { hash = HashToken(token), days = LinkValidDays });

    // ── Admin page (/admin/notify) ───────────────────────────────────────────

    public async Task<string?> PreviewAsync(int userId)
    {
        using var conn = new SqlConnection(_connStr);
        var results = await GetCandidatesAsync(conn, userId);
        if (results.Count == 0) return null;
        var mail = BuildEmail(results, BaseUrl, "PREVIEW");
        return $"<!DOCTYPE html><meta charset=\"utf-8\"><title>Preview</title><p style=\"font-family:sans-serif;background:#fff7d6;padding:10px\">Preview only, links won't work. Subject: <b>{HtmlEncode(mail.Subject)}</b></p>{mail.Html}";
    }

    // The database server's clock is UTC
    public static string SydneyTime(DateTime? utc) => utc == null ? "" : TimeZoneInfo
        .ConvertTimeFromUtc(DateTime.SpecifyKind(utc.Value, DateTimeKind.Utc), Sydney)
        .ToString("d MMM yyyy, h:mm tt", CultureInfo.InvariantCulture);

    public async Task<string> AdminPageAsync()
    {
        using var conn = new SqlConnection(_connStr);
        var users = await conn.QueryAsync($@"
            SELECT NUR.UserId, NUR.Email, NUR.NotifyLastSentAt, COUNT(*) AS NewResults
            {CandidateFilter}
            GROUP BY NUR.UserId, NUR.Email, NUR.NotifyLastSentAt
            ORDER BY COUNT(*) DESC", commandTimeout: 120);
        var history = await conn.QueryAsync(@"
            SELECT TOP 50 NEM.CreatedAt, NEM.Period, USR.Email, NEM.Status, NEM.ResultCount, NEM.Error
            FROM auth.NotificationEmails NEM JOIN auth.Users USR ON USR.UserId = NEM.UserId
            ORDER BY NEM.NotificationId DESC");

        static string E(object? v) => HtmlEncode(Convert.ToString(v, CultureInfo.InvariantCulture) ?? "");
        var sb = new StringBuilder($@"<!DOCTYPE html><html lang=""en""><head><meta charset=""utf-8""><meta name=""viewport"" content=""width=device-width""><meta name=""robots"" content=""noindex"">
            <title>Unclaimed results emails</title>
            <style>body{{font-family:system-ui,sans-serif;margin:2rem;color:#222}}table{{border-collapse:collapse;margin-bottom:2rem}}td,th{{text-align:left;padding:6px 12px;border-bottom:1px solid #ddd}}</style></head><body>
            <p style=""display:flex;gap:18px""><a href=""/"">← Back to site</a><b>Emails</b><a href=""/admin-searches.html"">Site stats</a><a href=""/admin-logins.html"">Logins</a></p><h1>Unclaimed results emails</h1><p>Schedule mode: <b>{E(ScheduledMode())}</b></p>
            <h2>Would be emailed now</h2><table><tr><th>User</th><th>Email</th><th>New results</th><th>Last sent</th><th></th><th></th></tr>");
        foreach (var u in users)
            sb.Append($@"<tr><td>{E(u.UserId)}</td><td>{E(u.Email)}</td><td>{E(u.NewResults)}</td><td>{E(SydneyTime((DateTime?)u.NotifyLastSentAt))}</td>
                <td><a href=""/admin/notify/preview/{E(u.UserId)}"" target=""_blank"">Preview</a></td>
                <td><button data-id=""{E(u.UserId)}"" data-email=""{E(u.Email)}"">Send now</button></td></tr>");
        sb.Append("</table><h2>History</h2><table><tr><th>When (Sydney)</th><th>Month</th><th>Email</th><th>Status</th><th>Results</th><th>Error</th></tr>");
        foreach (var h in history)
            sb.Append($"<tr><td>{E(SydneyTime((DateTime?)h.CreatedAt))}</td><td>{E(h.Period ?? "manual")}</td><td>{E(h.Email)}</td><td>{E(h.Status)}</td><td>{E(h.ResultCount)}</td><td>{E(h.Error)}</td></tr>");
        sb.Append(@"</table><script>
            document.querySelectorAll('button').forEach(b => b.onclick = async () => {
                if (!confirm('Send a real email to ' + b.dataset.email + '?')) return;
                b.disabled = true;
                const res = await fetch('/admin/notify/send/' + b.dataset.id, { method: 'POST' });
                b.textContent = res.ok ? (await res.json()).outcome : 'Error ' + res.status;
                // Show the result briefly, then refresh the lists
                if (res.ok) setTimeout(() => location.reload(), 1500);
            });
            </script></body></html>");
        return sb.ToString();
    }

    private sealed class EmailLink
    {
        public int NotificationId { get; set; }
        public int UserId { get; set; }
        public bool Expired { get; set; }
    }
}

public record EmailContent(string Subject, string Text, string Html);

public class UnclaimedResult
{
    public string Email { get; set; } = "";
    public string? SwimmerForename { get; set; }
    public int OceanSwimsId { get; set; }
    public string? RaceName { get; set; }
    public DateTime? RaceDate { get; set; }
    public TimeSpan? RaceTime { get; set; }
    public string? Category { get; set; }
    public int? OverallPosition { get; set; }
    public int? OverallCompetitors { get; set; }
}
